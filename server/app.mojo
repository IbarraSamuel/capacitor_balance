"""`perno-web` HTTP/1.1 & HTTP/2 router and handlers for Capacitor Bank Balancer."""

from std.collections import List, Span

from perno.bytes import Bytes
from perno.spi import Send, Sync
from perno_http import Body, HeaderId, HeaderMap, Response, StatusCode
from perno_web import (
    App,
    ConnInfo,
    Cookie,
    CookieJar,
    Cookies,
    Json,
    Multipart,
    SameSite,
    WebContext,
)
from perno_web.metrics import MetricsRegistry
from perno_web.openapi import OpenApiBuilder, OpenApiInfo
from perno_web.spi import (
    WebIo,
    WebLimitsConfig,
    base64_decode,
    bytes_response,
    validate_utf8,
)

from server.db import (
    DB_BAD_REQUEST,
    DB_NOT_FOUND,
    DB_OK,
    MAX_TABS_PER_SESSION,
    BalancerDB,
    DbTabResult,
    DbTabsResult,
)
from server.models import (
    CreateTabReq,
    DisconnectResp,
    ErrorResp,
    HealthResp,
    HeartbeatResp,
    PatchTabReq,
    PlaceReq,
    RemoveReq,
    SolveReq,
    SolveResp,
    StateResp,
    SwapReq,
    TabResp,
    TabsResp,
    TimeoutErrorResp,
    TooManyErrorResp,
    UploadReq,
    UploadResp,
    ValidationErrorResp,
)
from server.parser import (
    build_template_csv,
    build_template_xlsx,
    parse_and_validate_upload,
)
from server.solvers import (
    SOLVE_BAD_REQUEST,
    SOLVE_OK,
    SOLVE_TIMEOUT,
    run_solver_async,
    solver_catalog,
)
from server.views import bank_report_view, too_many_connections_view

comptime MAX_BODY_BYTES: Int = 15 * 1024 * 1024


@fieldwise_init
struct ServerState(Copyable, Deinitable, Movable, Send, Sync):
    """Shared server state stored on `perno_web.App` via `with_state`."""

    var db: BalancerDB
    var ui_bytes: Bytes
    var solve_timeout_s: Float64

    def __init__(out self, *, copy: Self):
        self.db = copy.db.copy()
        self.ui_bytes = copy.ui_bytes.copy()
        self.solve_timeout_s = copy.solve_timeout_s


def _attach_no_store(mut resp: Response):
    resp.headers.append_validated(
        HeaderId.CACHE_CONTROL, Bytes(), Bytes.from_static("no-store")
    )


def _attach_session_cookie(mut resp: Response, session_id: String):
    if session_id.byte_length() == 0:
        return
    try:
        var jar = CookieJar()
        jar.add(
            Cookie.create(
                "cb_session",
                session_id,
                path=Optional(String("/")),
                http_only=True,
                secure=False,
                same_site=Optional(SameSite.Lax),
            )
        )
        jar.apply_to(resp)
        resp.headers.append("X-Session-Id", session_id)
    except:
        pass


def _json_resp[
    T: Deinitable & Movable
](
    var payload: T,
    status: StatusCode = StatusCode.OK,
    session_id: String = String(),
) -> Response:
    var resp = Json[T](payload^).into_response()
    resp.status = status
    _attach_no_store(resp)
    if session_id.byte_length() > 0:
        _attach_session_cookie(resp, session_id)
    return resp^


def _error_json(status: StatusCode, var msg: String) -> Response:
    return _json_resp(ErrorResp(msg^), status)


def _too_many_json(active_users: Int, max_users: Int) -> Response:
    return _json_resp(
        TooManyErrorResp(
            error=String(
                "Too many connections: maximum of ",
                max_users,
                " concurrent users reached.",
            ),
            code=String("TOO_MANY_CONNECTIONS"),
            active_users=Int64(active_users),
            max_users=Int64(max_users),
        ),
        StatusCode.SERVICE_UNAVAILABLE,
    )


def _trim_ascii(s: StringSpan) -> String:
    var b = s.as_bytes()
    var lo = 0
    var hi = len(b)
    while lo < hi and (
        b[lo] == 0x20 or b[lo] == 0x09 or b[lo] == 0x0A or b[lo] == 0x0D
    ):
        lo += 1
    while hi > lo and (
        b[hi - 1] == 0x20
        or b[hi - 1] == 0x09
        or b[hi - 1] == 0x0A
        or b[hi - 1] == 0x0D
    ):
        hi -= 1
    if lo >= hi:
        return String()
    return String(StringSpan(unsafe_from_utf8=b[lo:hi]))


def _extract_session_id(ctx: WebContext[WebIo]) -> Optional[String]:
    if case .some(hdr_sp) = ctx.headers().get_span("x-session-id"):
        if validate_utf8(hdr_sp):
            var sid = _trim_ascii(StringSpan(unsafe_from_utf8=hdr_sp))
            if sid.byte_length() > 0:
                return Optional(sid^)
    try:
        var cookies = Cookies.from_headers(ctx.headers())
        if case .some(val) = cookies.get("cb_session"):
            var sid = _trim_ascii(val)
            if sid.byte_length() > 0:
                return Optional(sid^)
    except:
        pass
    return None


def _extract_header_str(ctx: WebContext[WebIo], name: StaticString) -> String:
    if case .some(sp) = ctx.headers().get_span(name):
        if validate_utf8(sp):
            return String(StringSpan(unsafe_from_utf8=sp))
    return String()


def _extract_client_ip(mut ctx: WebContext[WebIo]) -> String:
    try:
        var ci = ctx.conn_info()
        return String(ci.peer_addr())
    except:
        return String()


def _get_state(mut ctx: WebContext[WebIo]) raises -> ServerState:
    return ctx.state[ServerState]()


def _acquire_session(
    mut ctx: WebContext[WebIo], state: ServerState
) -> Tuple[Bool, String, Int, Bool]:
    """Return (ok, session_id, active_users, too_many)."""
    var req_sid = _extract_session_id(ctx)
    var ip = _extract_client_ip(ctx)
    var ua = _extract_header_str(ctx, "user-agent")
    try:
        var res = state.db.acquire_or_touch_session(
            ctx.io_ref(), req_sid, ip, ua, ctx.stop_token
        )
        if res.too_many:
            return (False, String(), res.active_users, True)
        return (True, res.session_id.copy(), res.active_users, False)
    except:
        return (False, String(), 0, False)


def _extract_tab_id(ctx: WebContext[WebIo]) -> String:
    var pb = ctx.uri().path()
    if case .some(val) = ctx.path_params().get("tab_id", pb):
        if validate_utf8(val.as_span()):
            return String(StringSpan(unsafe_from_utf8=val.as_span()))
    return String()


def _map_tab_result(res: DbTabResult, session_id: String) -> Response:
    if res.status == DB_OK:
        return _json_resp(
            TabResp(res.tab.copy()), StatusCode.OK, session_id=session_id
        )
    if res.status == DB_NOT_FOUND:
        return _error_json(StatusCode.NOT_FOUND, res.error_message.copy())
    if res.status == DB_BAD_REQUEST:
        return _error_json(StatusCode.BAD_REQUEST, res.error_message.copy())
    return _error_json(
        StatusCode.INTERNAL_SERVER_ERROR, res.error_message.copy()
    )


def _map_tabs_result(res: DbTabsResult, session_id: String) -> Response:
    if res.status == DB_OK:
        return _json_resp(
            TabsResp(res.tabs.copy()), StatusCode.OK, session_id=session_id
        )
    if res.status == DB_NOT_FOUND:
        return _error_json(StatusCode.NOT_FOUND, res.error_message.copy())
    return _error_json(
        StatusCode.INTERNAL_SERVER_ERROR, res.error_message.copy()
    )


def _contains_ci(haystack: Span[UInt8, _], needle: StaticString) -> Bool:
    var n = needle.as_bytes()
    if len(haystack) < len(n):
        return False
    for i in range(len(haystack) - len(n) + 1):
        var ok = True
        for j in range(len(n)):
            var c = haystack[i + j]
            if c >= UInt8(ord("A")) and c <= UInt8(ord("Z")):
                c += 32
            if c != n[j]:
                ok = False
                break
        if ok:
            return True
    return False


# ===-----------------------------------------------------------------------===#
# Handlers
# ===-----------------------------------------------------------------------===#


def _handle_health(mut ctx: WebContext[WebIo]) -> Response:
    try:
        var st = _get_state(ctx)
        var active = st.db.active_session_count(ctx.io_ref(), ctx.stop_token)
        return _json_resp(
            HealthResp(
                status=String("ok"),
                active_users=Int64(active),
                max_users=Int64(st.db.max_concurrent_users),
            )
        )
    except e:
        return _error_json(StatusCode.INTERNAL_SERVER_ERROR, String(e))


def _handle_index(mut ctx: WebContext[WebIo]) -> Response:
    var st: ServerState
    try:
        st = _get_state(ctx)
    except e:
        return _error_json(StatusCode.INTERNAL_SERVER_ERROR, String(e))

    var ok, sid, active, too_many = _acquire_session(ctx, st)
    if too_many:
        return too_many_connections_view(active, st.db.max_concurrent_users)
    if not ok:
        return _error_json(
            StatusCode.INTERNAL_SERVER_ERROR, String("Failed to acquire session")
        )

    var resp = bytes_response(
        st.ui_bytes.copy(), StatusCode.OK, "text/html; charset=utf-8"
    )
    _attach_no_store(resp)
    _attach_session_cookie(resp, sid)
    return resp^


def _handle_state(mut ctx: WebContext[WebIo]) -> Response:
    var st: ServerState
    try:
        st = _get_state(ctx)
    except e:
        return _error_json(StatusCode.INTERNAL_SERVER_ERROR, String(e))

    var ok, sid, active, too_many = _acquire_session(ctx, st)
    if too_many:
        return _too_many_json(active, st.db.max_concurrent_users)
    if not ok:
        return _error_json(
            StatusCode.INTERNAL_SERVER_ERROR, String("Failed to acquire session")
        )

    try:
        var tabs = st.db.list_tabs(ctx.io_ref(), sid, ctx.stop_token)
        var req_cols = List[String](capacity=3)
        req_cols.append(String("serial"))
        req_cols.append(String("capacitance"))
        req_cols.append(String("deviation"))
        return _json_resp(
            StateResp(
                session_id=sid.copy(),
                active_users=Int64(active),
                max_users=Int64(st.db.max_concurrent_users),
                max_tabs=Int64(MAX_TABS_PER_SESSION),
                solve_timeout_s=st.solve_timeout_s,
                required_columns=req_cols^,
                solvers=solver_catalog(),
                tabs=tabs^,
            ),
            StatusCode.OK,
            session_id=sid,
        )
    except e:
        return _error_json(StatusCode.INTERNAL_SERVER_ERROR, String(e))


def _handle_template_csv(mut ctx: WebContext[WebIo]) -> Response:
    var st: ServerState
    try:
        st = _get_state(ctx)
    except e:
        return _error_json(StatusCode.INTERNAL_SERVER_ERROR, String(e))

    var ok, sid, active, too_many = _acquire_session(ctx, st)
    if too_many:
        return _too_many_json(active, st.db.max_concurrent_users)
    if not ok:
        return _error_json(
            StatusCode.INTERNAL_SERVER_ERROR, String("Failed to acquire session")
        )

    var payload = build_template_csv(Span(st.db.sample_records))
    var resp = bytes_response(payload^, StatusCode.OK, "text/csv; charset=utf-8")
    resp.headers.append_validated(
        HeaderId.CONTENT_DISPOSITION,
        Bytes(),
        Bytes.from_static('attachment; filename="capacitor_template.csv"'),
    )
    _attach_no_store(resp)
    _attach_session_cookie(resp, sid)
    return resp^


def _handle_template_xlsx(mut ctx: WebContext[WebIo]) -> Response:
    var st: ServerState
    try:
        st = _get_state(ctx)
    except e:
        return _error_json(StatusCode.INTERNAL_SERVER_ERROR, String(e))

    var ok, sid, active, too_many = _acquire_session(ctx, st)
    if too_many:
        return _too_many_json(active, st.db.max_concurrent_users)
    if not ok:
        return _error_json(
            StatusCode.INTERNAL_SERVER_ERROR, String("Failed to acquire session")
        )

    var payload = build_template_xlsx(Span(st.db.sample_records))
    var resp = bytes_response(
        payload^,
        StatusCode.OK,
        "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
    )
    resp.headers.append_validated(
        HeaderId.CONTENT_DISPOSITION,
        Bytes(),
        Bytes.from_static('attachment; filename="capacitor_template.xlsx"'),
    )
    _attach_no_store(resp)
    _attach_session_cookie(resp, sid)
    return resp^


def _handle_tab_report(mut ctx: WebContext[WebIo]) -> Response:
    var st: ServerState
    try:
        st = _get_state(ctx)
    except e:
        return _error_json(StatusCode.INTERNAL_SERVER_ERROR, String(e))

    var ok, sid, active, too_many = _acquire_session(ctx, st)
    if too_many:
        return too_many_connections_view(active, st.db.max_concurrent_users)
    if not ok:
        return _error_json(
            StatusCode.INTERNAL_SERVER_ERROR, String("Failed to acquire session")
        )

    var tab_id = _extract_tab_id(ctx)
    try:
        var tab_opt = st.db.get_tab(ctx.io_ref(), sid, tab_id, ctx.stop_token)
        if not tab_opt:
            return _error_json(
                StatusCode.NOT_FOUND, String("Tab '", tab_id, "' not found")
            )
        var resp = bank_report_view(tab_opt.unsafe_take())
        _attach_session_cookie(resp, sid)
        return resp^
    except e:
        return _error_json(StatusCode.INTERNAL_SERVER_ERROR, String(e))


def _handle_disconnect(mut ctx: WebContext[WebIo]) -> Response:
    try:
        var st = _get_state(ctx)
        var sid_opt = _extract_session_id(ctx)
        if case .some(sid) = sid_opt:
            st.db.release_session(ctx.io_ref(), sid, ctx.stop_token)
    except:
        pass
    return _json_resp(DisconnectResp(True))


def _handle_heartbeat(mut ctx: WebContext[WebIo]) -> Response:
    var st: ServerState
    try:
        st = _get_state(ctx)
    except e:
        return _error_json(StatusCode.INTERNAL_SERVER_ERROR, String(e))

    var ok, sid, active, too_many = _acquire_session(ctx, st)
    if too_many:
        return _too_many_json(active, st.db.max_concurrent_users)
    if not ok:
        return _error_json(
            StatusCode.INTERNAL_SERVER_ERROR, String("Failed to acquire session")
        )

    return _json_resp(
        HeartbeatResp(
            session_id=sid.copy(),
            active_users=Int64(active),
            max_users=Int64(st.db.max_concurrent_users),
        ),
        StatusCode.OK,
        session_id=sid,
    )


def _handle_create_tab(mut ctx: WebContext[WebIo]) -> Response:
    var st: ServerState
    try:
        st = _get_state(ctx)
    except e:
        return _error_json(StatusCode.INTERNAL_SERVER_ERROR, String(e))

    var ok, sid, active, too_many = _acquire_session(ctx, st)
    if too_many:
        return _too_many_json(active, st.db.max_concurrent_users)
    if not ok:
        return _error_json(
            StatusCode.INTERNAL_SERVER_ERROR, String("Failed to acquire session")
        )

    var req = CreateTabReq()
    try:
        var raw = ctx.raw_bytes()
        if len(raw) > 0:
            req = Json[CreateTabReq].from_bytes(raw.as_span()).into_value()
    except e:
        return _error_json(StatusCode.BAD_REQUEST, String(e))

    var voltage = req.voltage_kv.value() if req.voltage_kv else Int64(115)
    var series = req.series.value() if req.series else Int64(6)
    var parallel = req.parallel.value() if req.parallel else Int64(9)

    try:
        var res = st.db.create_tab(
            ctx.io_ref(),
            sid,
            req.title,
            voltage,
            series,
            parallel,
            ctx.stop_token,
        )
        if res.status == DB_OK:
            return _json_resp(
                TabResp(res.tab.copy()), StatusCode.CREATED, session_id=sid
            )
        return _map_tab_result(res, sid)
    except e:
        return _error_json(StatusCode.INTERNAL_SERVER_ERROR, String(e))


def _handle_patch_tab(mut ctx: WebContext[WebIo]) -> Response:
    var st: ServerState
    try:
        st = _get_state(ctx)
    except e:
        return _error_json(StatusCode.INTERNAL_SERVER_ERROR, String(e))

    var ok, sid, active, too_many = _acquire_session(ctx, st)
    if too_many:
        return _too_many_json(active, st.db.max_concurrent_users)
    if not ok:
        return _error_json(
            StatusCode.INTERNAL_SERVER_ERROR, String("Failed to acquire session")
        )

    var tab_id = _extract_tab_id(ctx)
    var req = PatchTabReq()
    try:
        var raw = ctx.raw_bytes()
        if len(raw) > 0:
            req = Json[PatchTabReq].from_bytes(raw.as_span()).into_value()
    except e:
        return _error_json(StatusCode.BAD_REQUEST, String(e))

    try:
        var res = st.db.update_tab_config(
            ctx.io_ref(),
            sid,
            tab_id,
            req.title,
            req.voltage_kv,
            req.series,
            req.parallel,
            ctx.stop_token,
        )
        return _map_tab_result(res, sid)
    except e:
        return _error_json(StatusCode.INTERNAL_SERVER_ERROR, String(e))


def _handle_delete_tab(mut ctx: WebContext[WebIo]) -> Response:
    var st: ServerState
    try:
        st = _get_state(ctx)
    except e:
        return _error_json(StatusCode.INTERNAL_SERVER_ERROR, String(e))

    var ok, sid, active, too_many = _acquire_session(ctx, st)
    if too_many:
        return _too_many_json(active, st.db.max_concurrent_users)
    if not ok:
        return _error_json(
            StatusCode.INTERNAL_SERVER_ERROR, String("Failed to acquire session")
        )

    var tab_id = _extract_tab_id(ctx)
    try:
        var res = st.db.delete_tab(ctx.io_ref(), sid, tab_id, ctx.stop_token)
        return _map_tabs_result(res, sid)
    except e:
        return _error_json(StatusCode.INTERNAL_SERVER_ERROR, String(e))


def _handle_upload(mut ctx: WebContext[WebIo]) -> Response:
    var st: ServerState
    try:
        st = _get_state(ctx)
    except e:
        return _error_json(StatusCode.INTERNAL_SERVER_ERROR, String(e))

    var ok, sid, active, too_many = _acquire_session(ctx, st)
    if too_many:
        return _too_many_json(active, st.db.max_concurrent_users)
    if not ok:
        return _error_json(
            StatusCode.INTERNAL_SERVER_ERROR, String("Failed to acquire session")
        )

    var tab_id = _extract_tab_id(ctx)
    var filename: String
    var raw_file_bytes: Bytes

    var is_multipart = False
    if case .some(ct_sp) = ctx.headers().get_span(HeaderId.CONTENT_TYPE):
        is_multipart = _contains_ci(ct_sp, "multipart/form-data")

    if is_multipart:
        try:
            var mp = ctx.extract_body[Multipart]()
            var files = mp.collect_files()
            if len(files) == 0:
                return _error_json(
                    StatusCode.BAD_REQUEST,
                    String("Multipart upload contained no file part."),
                )
            if case .some(ref fn_val) = files[0].filename:
                filename = fn_val.copy()
            else:
                filename = String("upload.csv")
            raw_file_bytes = files[0].read_all(ctx.io_ref())
            for i in range(len(files)):
                files[i].async_cleanup(ctx.io_ref())
            mp.async_cleanup()
        except e:
            return _error_json(StatusCode.BAD_REQUEST, String(e))
    else:
        var req: UploadReq
        try:
            var raw_json = ctx.raw_bytes()
            if len(raw_json) == 0:
                return _error_json(
                    StatusCode.BAD_REQUEST,
                    String("Both 'filename' and 'content_base64' are required."),
                )
            req = Json[UploadReq].from_bytes(raw_json.as_span()).into_value()
        except e:
            return _error_json(StatusCode.BAD_REQUEST, String(e))

        filename = _trim_ascii(req.filename)
        if filename.byte_length() == 0 or req.content_base64.byte_length() == 0:
            return _error_json(
                StatusCode.BAD_REQUEST,
                String("Both 'filename' and 'content_base64' are required."),
            )
        try:
            var decoded = base64_decode(req.content_base64.as_bytes())
            raw_file_bytes = Bytes.copy_from(Span(decoded))
        except e:
            return _error_json(
                StatusCode.BAD_REQUEST,
                String("Invalid base64 file content: ", e),
            )

    var parsed = parse_and_validate_upload(filename, raw_file_bytes.as_span())
    if not parsed.ok:
        return _json_resp(
            ValidationErrorResp(
                error=parsed.error_message.copy(),
                details=parsed.error_details.copy(),
            ),
            StatusCode.UNPROCESSABLE_CONTENT,
        )

    var records = parsed.records.copy()
    var uploaded_count = Int64(len(records))
    try:
        var res = st.db.set_tab_inventory(
            ctx.io_ref(),
            sid,
            tab_id,
            filename,
            records^,
            ctx.stop_token,
        )
        if res.status == DB_OK:
            return _json_resp(
                UploadResp(res.tab.copy(), uploaded_count),
                StatusCode.OK,
                session_id=sid,
            )
        return _map_tab_result(res, sid)
    except e:
        return _error_json(StatusCode.INTERNAL_SERVER_ERROR, String(e))


def _handle_sample(mut ctx: WebContext[WebIo]) -> Response:
    var st: ServerState
    try:
        st = _get_state(ctx)
    except e:
        return _error_json(StatusCode.INTERNAL_SERVER_ERROR, String(e))

    var ok, sid, active, too_many = _acquire_session(ctx, st)
    if too_many:
        return _too_many_json(active, st.db.max_concurrent_users)
    if not ok:
        return _error_json(
            StatusCode.INTERNAL_SERVER_ERROR, String("Failed to acquire session")
        )

    var tab_id = _extract_tab_id(ctx)
    var sample_copy = st.db.sample_records.copy()
    var uploaded_count = Int64(len(sample_copy))
    try:
        var res = st.db.set_tab_inventory(
            ctx.io_ref(),
            sid,
            tab_id,
            String("sample_capacitors.csv"),
            sample_copy^,
            ctx.stop_token,
        )
        if res.status == DB_OK:
            return _json_resp(
                UploadResp(res.tab.copy(), uploaded_count),
                StatusCode.OK,
                session_id=sid,
            )
        return _map_tab_result(res, sid)
    except e:
        return _error_json(StatusCode.INTERNAL_SERVER_ERROR, String(e))


def _handle_solve(mut ctx: WebContext[WebIo]) -> Response:
    var st: ServerState
    try:
        st = _get_state(ctx)
    except e:
        return _error_json(StatusCode.INTERNAL_SERVER_ERROR, String(e))

    var ok, sid, active, too_many = _acquire_session(ctx, st)
    if too_many:
        return _too_many_json(active, st.db.max_concurrent_users)
    if not ok:
        return _error_json(
            StatusCode.INTERNAL_SERVER_ERROR, String("Failed to acquire session")
        )

    var tab_id = _extract_tab_id(ctx)
    var req = SolveReq()
    try:
        var raw = ctx.raw_bytes()
        if len(raw) > 0:
            req = Json[SolveReq].from_bytes(raw.as_span()).into_value()
    except e:
        return _error_json(StatusCode.BAD_REQUEST, String(e))

    var solver_id = (
        req.solver_id.value().copy()
        if req.solver_id
        else String("mojo_residual")
    )
    var seed = UInt64(req.seed.value()) if req.seed else UInt64(42)

    try:
        var tab_opt = st.db.get_tab(ctx.io_ref(), sid, tab_id, ctx.stop_token)
        if not tab_opt:
            return _error_json(
                StatusCode.NOT_FOUND, String("Tab '", tab_id, "' not found")
            )
        var tab = tab_opt.unsafe_take()
        var outcome = run_solver_async(
            ctx.io_ref(),
            solver_id,
            Span(tab.capacitors),
            Int(tab.series),
            Int(tab.parallel),
            seed,
            st.solve_timeout_s,
            ctx.stop_token,
        )
        if outcome.status == SOLVE_BAD_REQUEST:
            return _error_json(
                StatusCode.BAD_REQUEST, outcome.error_message.copy()
            )
        if outcome.status == SOLVE_TIMEOUT:
            return _json_resp(
                TimeoutErrorResp(
                    outcome.error_message.copy(), String("SOLVER_TIMEOUT")
                ),
                StatusCode.GATEWAY_TIMEOUT,
            )
        if outcome.status != SOLVE_OK:
            return _error_json(
                StatusCode.INTERNAL_SERVER_ERROR, outcome.error_message.copy()
            )

        var fit = outcome.fitness
        var solve_ms = outcome.solve_ms
        var res = st.db.apply_solution(
            ctx.io_ref(),
            sid,
            tab_id,
            solver_id,
            outcome.ordered_row_indices.copy(),
            fit,
            solve_ms,
            ctx.stop_token,
        )
        if res.status == DB_OK:
            return _json_resp(
                SolveResp(
                    res.tab.copy(),
                    fit,
                    solve_ms,
                    solver_id^,
                ),
                StatusCode.OK,
                session_id=sid,
            )
        return _map_tab_result(res, sid)
    except e:
        return _error_json(StatusCode.INTERNAL_SERVER_ERROR, String(e))


def _handle_place(mut ctx: WebContext[WebIo]) -> Response:
    var st: ServerState
    try:
        st = _get_state(ctx)
    except e:
        return _error_json(StatusCode.INTERNAL_SERVER_ERROR, String(e))

    var ok, sid, active, too_many = _acquire_session(ctx, st)
    if too_many:
        return _too_many_json(active, st.db.max_concurrent_users)
    if not ok:
        return _error_json(
            StatusCode.INTERNAL_SERVER_ERROR, String("Failed to acquire session")
        )

    var tab_id = _extract_tab_id(ctx)
    var req: PlaceReq
    try:
        var raw = ctx.raw_bytes()
        req = Json[PlaceReq].from_bytes(raw.as_span()).into_value()
    except e:
        return _error_json(StatusCode.BAD_REQUEST, String(e))

    try:
        var res = st.db.place_capacitor(
            ctx.io_ref(),
            sid,
            tab_id,
            req.cap_id,
            req.slot_position,
            ctx.stop_token,
        )
        return _map_tab_result(res, sid)
    except e:
        return _error_json(StatusCode.INTERNAL_SERVER_ERROR, String(e))


def _handle_remove(mut ctx: WebContext[WebIo]) -> Response:
    var st: ServerState
    try:
        st = _get_state(ctx)
    except e:
        return _error_json(StatusCode.INTERNAL_SERVER_ERROR, String(e))

    var ok, sid, active, too_many = _acquire_session(ctx, st)
    if too_many:
        return _too_many_json(active, st.db.max_concurrent_users)
    if not ok:
        return _error_json(
            StatusCode.INTERNAL_SERVER_ERROR, String("Failed to acquire session")
        )

    var tab_id = _extract_tab_id(ctx)
    var req = RemoveReq()
    try:
        var raw = ctx.raw_bytes()
        if len(raw) > 0:
            req = Json[RemoveReq].from_bytes(raw.as_span()).into_value()
    except e:
        return _error_json(StatusCode.BAD_REQUEST, String(e))

    try:
        var res = st.db.remove_capacitor(
            ctx.io_ref(),
            sid,
            tab_id,
            req.cap_id,
            req.slot_position,
            ctx.stop_token,
        )
        return _map_tab_result(res, sid)
    except e:
        return _error_json(StatusCode.INTERNAL_SERVER_ERROR, String(e))


def _handle_swap(mut ctx: WebContext[WebIo]) -> Response:
    var st: ServerState
    try:
        st = _get_state(ctx)
    except e:
        return _error_json(StatusCode.INTERNAL_SERVER_ERROR, String(e))

    var ok, sid, active, too_many = _acquire_session(ctx, st)
    if too_many:
        return _too_many_json(active, st.db.max_concurrent_users)
    if not ok:
        return _error_json(
            StatusCode.INTERNAL_SERVER_ERROR, String("Failed to acquire session")
        )

    var tab_id = _extract_tab_id(ctx)
    var req: SwapReq
    try:
        var raw = ctx.raw_bytes()
        req = Json[SwapReq].from_bytes(raw.as_span()).into_value()
    except e:
        return _error_json(StatusCode.BAD_REQUEST, String(e))

    try:
        var res = st.db.swap_capacitors(
            ctx.io_ref(),
            sid,
            tab_id,
            req.cap_id_a,
            req.cap_id_b,
            ctx.stop_token,
        )
        return _map_tab_result(res, sid)
    except e:
        return _error_json(StatusCode.INTERNAL_SERVER_ERROR, String(e))


def _handle_clear(mut ctx: WebContext[WebIo]) -> Response:
    var st: ServerState
    try:
        st = _get_state(ctx)
    except e:
        return _error_json(StatusCode.INTERNAL_SERVER_ERROR, String(e))

    var ok, sid, active, too_many = _acquire_session(ctx, st)
    if too_many:
        return _too_many_json(active, st.db.max_concurrent_users)
    if not ok:
        return _error_json(
            StatusCode.INTERNAL_SERVER_ERROR, String("Failed to acquire session")
        )

    var tab_id = _extract_tab_id(ctx)
    try:
        var res = st.db.clear_bank(ctx.io_ref(), sid, tab_id, ctx.stop_token)
        return _map_tab_result(res, sid)
    except e:
        return _error_json(StatusCode.INTERNAL_SERVER_ERROR, String(e))


def build_app(state: ServerState, metrics: MetricsRegistry) raises -> App:
    """Build the configured `perno_web.App` with all routes and OpenAPI 3.1."""
    var app = App()
    app.with_state(state.copy())
    app.with_metrics(metrics)
    app.with_limits(
        WebLimitsConfig(
            max_body_bytes=MAX_BODY_BYTES,
            json_max_bytes=MAX_BODY_BYTES,
            multipart_max_bytes=MAX_BODY_BYTES,
        )
    )

    app.get_ctx("/api/health", _handle_health)
    app.get_ctx("/", _handle_index)
    app.get_ctx("/index.html", _handle_index)
    app.get_ctx("/api/state", _handle_state)
    app.get_ctx("/api/template.csv", _handle_template_csv)
    app.get_ctx("/api/template.xlsx", _handle_template_xlsx)
    app.get_ctx("/api/tabs/{tab_id}/report", _handle_tab_report)

    app.post_ctx("/api/session/disconnect", _handle_disconnect)
    app.post_ctx("/api/session/heartbeat", _handle_heartbeat)
    app.post_ctx("/api/tabs", _handle_create_tab)
    app.patch_ctx("/api/tabs/{tab_id}", _handle_patch_tab)
    app.delete_ctx("/api/tabs/{tab_id}", _handle_delete_tab)

    app.post_ctx("/api/tabs/{tab_id}/upload", _handle_upload)
    app.post_ctx("/api/tabs/{tab_id}/sample", _handle_sample)
    app.post_ctx("/api/tabs/{tab_id}/solve", _handle_solve)
    app.post_ctx("/api/tabs/{tab_id}/place", _handle_place)
    app.post_ctx("/api/tabs/{tab_id}/remove", _handle_remove)
    app.post_ctx("/api/tabs/{tab_id}/swap", _handle_swap)
    app.post_ctx("/api/tabs/{tab_id}/clear", _handle_clear)

    var spec = OpenApiBuilder.from_app(
        app,
        OpenApiInfo(String("Capacitor Bank Balancer API"), String("0.2.0")),
    )
    spec.mount(app)
    return app^
