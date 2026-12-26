"""End-to-end API tests over live loopback `serve_listener` inside `perno.run`.

Uses real `FiberIo[DefaultProactor]` (rather than `EagerIo`) so `moqlite_perno.AsyncPool`
and `io_blocking` solver offload run with full async fiber scheduling.
"""

from std.collections import List, Span
from std.ffi import c_int, external_call
from std.memory import MutPointer, Pointer
from std.os import remove
from std.os.path import exists
from std.testing import TestSuite, assert_equal, assert_true

from perno import (
    FiberIo,
    IoGroup,
    SockAddr,
    StopSource,
    StopToken,
    TcpListener,
    TcpStream,
    run,
)
from perno.bytes import Bytes
from perno.service import MakeService, Service
from perno.spi import DefaultProactor
from perno_http import DateCache, ServerConfig
from perno_web import BodyLimitLayer, RequestIdLayer, SecurityHeadersLayer
from perno_web.json import Json
from perno_web.metrics import MetricsLayer, MetricsRegistry
from perno_web.spi import base64_encode, serve_listener

from server.app import MAX_BODY_BYTES, ServerState, build_app
from server.db import BalancerDB
from server.models import (
    CapacitorRecord,
    HealthResp,
    SolveResp,
    StateResp,
    TabResp,
    TabsResp,
    UploadResp,
)
from server.parser import build_template_xlsx, parse_and_validate_upload


def _cleanup_db(path: String):
    for suffix in ["", "-wal", "-shm"]:
        var p = String(path, suffix)
        if exists(p):
            try:
                remove(p)
            except:
                pass


def _temp_db_path(tag: StaticString) -> String:
    var pid = Int(external_call["getpid", c_int]())
    return String("/tmp/cb_test_api_", pid, "_", tag, ".db")


struct _SrvArg[S: Copyable & Deinitable & Service](Deinitable, Movable):
    var listener: TcpListener
    var svc: MutPointer[Self.S, MutUnsafeUntrackedOrigin]
    var dc: MutPointer[DateCache, MutUnsafeUntrackedOrigin]
    var tok: StopToken

    def __init__(
        out self,
        var listener: TcpListener,
        svc: MutPointer[Self.S, MutUnsafeUntrackedOrigin],
        dc: MutPointer[DateCache, MutUnsafeUntrackedOrigin],
        tok: StopToken,
    ):
        self.listener = listener^
        self.svc = svc
        self.dc = dc
        self.tok = tok.copy()

    def into_listener(deinit self) -> TcpListener:
        return self.listener^


def _serve[
    S: Copyable & Deinitable & Service,
](mut io: FiberIo[DefaultProactor], var a: _SrvArg[S]) raises:
    var svcp = a.svc
    var dcp = a.dc
    var tok = a.tok.copy()
    serve_listener(
        io,
        a^.into_listener(),
        svcp[],
        dcp[],
        ServerConfig(),
        tok,
        usable_stack_bytes=256 * 1024,
    )


@fieldwise_init
struct HttpReply(Copyable, Deinitable, Movable):
    var status_code: Int
    var raw_headers: String
    var body: Bytes

    def body_str(self) -> String:
        return String(StringSpan(unsafe_from_utf8=self.body.as_span()))

    def extract_cookie_pair(self, cookie_name: StaticString) -> String:
        var lines = self.raw_headers.split("\r\n")
        var prefix = String(cookie_name, "=")
        for i in range(len(lines)):
            var line = String(lines[i])
            if line.lower().startswith("set-cookie:"):
                var val = line[byte=11:].strip()
                if val.startswith(prefix):
                    if case .some(semi) = val.find(";"):
                        return String(val[byte=:semi])
                    return String(val)
        return String()


def _http_req(
    mut io: FiberIo[DefaultProactor],
    addr: SockAddr,
    method: StaticString,
    target: StringSpan,
    body: Span[UInt8, _],
    *,
    content_type: StaticString = "application/json",
    cookie: StringSpan = "",
) raises -> HttpReply:
    var req_hdr = String(
        method,
        " ",
        target,
        " HTTP/1.1\r\n"
        "Host: 127.0.0.1\r\n"
        "Connection: close\r\n",
    )
    if len(body) > 0:
        req_hdr += String("Content-Type: ", content_type, "\r\n")
    req_hdr += String("Content-Length: ", len(body), "\r\n")
    if cookie.byte_length() > 0:
        req_hdr += String("Cookie: ", cookie, "\r\n")
    req_hdr += "\r\n"

    var raw_resp = List[UInt8]()
    with TcpStream.connect(io, addr).closing(io) as conn:
        _ = conn.send_all(io, req_hdr.as_bytes())
        if len(body) > 0:
            _ = conn.send_all(io, body)
        var recv_stream = conn.recv_stream()
        while case .some(var chunk) = recv_stream.next_scoped(io):
            with chunk^ as data:
                for i in range(len(data)):
                    raw_resp.append(data[i])

    # Split headers and body at \r\n\r\n.
    var split_idx = -1
    var n = len(raw_resp)
    for i in range(n - 3):
        if (
            raw_resp[i] == 0x0D
            and raw_resp[i + 1] == 0x0A
            and raw_resp[i + 2] == 0x0D
            and raw_resp[i + 3] == 0x0A
        ):
            split_idx = i
            break
    if split_idx < 0:
        raise Error("Malformed HTTP response (no header terminator)")

    var hdr_str = String(
        StringSpan(unsafe_from_utf8=Span(raw_resp)[0:split_idx])
    )
    var body_bytes = Bytes.copy_from(Span(raw_resp)[split_idx + 4 : n])

    # Parse status code from first line: "HTTP/1.1 200 OK"
    var status_line: String
    if case .some(first_end) = hdr_str.find("\r\n"):
        status_line = String(hdr_str[byte=:first_end])
    else:
        status_line = hdr_str.copy()
    var code = 0
    if case .some(sp1) = status_line.find(" "):
        var rest = status_line[byte=sp1 + 1 :]
        if case .some(sp2) = rest.find(" "):
            code = Int(String(rest[byte=:sp2]))
        else:
            code = Int(String(rest))

    return HttpReply(
        status_code=code, raw_headers=hdr_str^, body=body_bytes^
    )


def _http_get(
    mut io: FiberIo[DefaultProactor],
    addr: SockAddr,
    target: StringSpan,
    cookie: StringSpan = "",
) raises -> HttpReply:
    return _http_req(
        io, addr, "GET", target, StaticString("").as_bytes(), cookie=cookie
    )


def test_full_api_lifecycle_and_moud_report() raises:
    var db_path = _temp_db_path("lifecycle")
    _cleanup_db(db_path)

    def _entry(mut io: FiberIo[DefaultProactor]) raises {imm db_path} -> Bool:
        var db = BalancerDB.open(
            io,
            db_path,
            "data/capacitors.db",
            max_concurrent_users=50,
            reader_count=2,
        )
        var ui_bytes = Bytes.from_static(
            "<!DOCTYPE html><html><body>UI</body></html>"
        )
        var state = ServerState(
            db=db.copy(), ui_bytes=ui_bytes^, solve_timeout_s=30.0
        )
        var metrics = MetricsRegistry()
        var app = build_app(state, metrics)
        var layers = (
            BodyLimitLayer(MAX_BODY_BYTES)
            | RequestIdLayer()
            | SecurityHeadersLayer()
            | MetricsLayer(
                metrics, scrape_path=Optional(StaticString("/metrics"))
            )
        )
        var make_svc = app^.into_make_service()
        var raw_svc = make_svc.make_service(0)
        var svc = layers^.layer(raw_svc^)
        var date_cache = DateCache()

        var listener = TcpListener.bind(io, SockAddr.loopback(0))
        var addr = listener.local_addr()
        var stop_src = StopSource()
        var grp = IoGroup.for_io(io)
        grp.spawn(
            io,
            _SrvArg(
                listener^,
                Pointer(to=svc).unsafe_origin_cast[MutUnsafeUntrackedOrigin](),
                Pointer(to=date_cache).unsafe_origin_cast[
                    MutUnsafeUntrackedOrigin
                ](),
                stop_src.token(),
            ),
            _serve[type_of(svc)],
            usable_stack_bytes=256 * 1024,
        )

        # 1. /api/health
        var r_health = _http_get(io, addr, "/api/health")
        assert_equal(r_health.status_code, 200)
        var health = Json[HealthResp].from_bytes(
            r_health.body.as_span()
        ).into_value()
        assert_equal(health.status, "ok")
        assert_equal(health.max_users, Int64(50))

        # 2. GET / sets cb_session cookie and returns UI HTML
        var r_idx = _http_get(io, addr, "/")
        assert_equal(r_idx.status_code, 200)
        var cookie = r_idx.extract_cookie_pair("cb_session")
        assert_true(cookie.startswith("cb_session="))
        assert_true("UI" in r_idx.body_str())

        # 3. GET /api/state returns default tab and 3 Mojo solvers
        var r_state = _http_get(io, addr, "/api/state", cookie=cookie)
        assert_equal(r_state.status_code, 200)
        var st_resp = Json[StateResp].from_bytes(
            r_state.body.as_span()
        ).into_value()
        assert_equal(len(st_resp.solvers), 3)
        assert_equal(st_resp.solvers[0].id, "mojo_residual")
        assert_equal(len(st_resp.tabs), 1)
        var tab_id = st_resp.tabs[0].tab_id.copy()

        # 4. Templates (.csv and .xlsx)
        var r_csv = _http_get(io, addr, "/api/template.csv", cookie=cookie)
        assert_equal(r_csv.status_code, 200)
        assert_true(
            r_csv.body_str().startswith("serial,capacitance,deviation")
        )

        var r_xlsx = _http_get(io, addr, "/api/template.xlsx", cookie=cookie)
        assert_equal(r_xlsx.status_code, 200)
        var parsed_tpl = parse_and_validate_upload(
            "template.xlsx", r_xlsx.body.as_span()
        )
        assert_true(parsed_tpl.ok, parsed_tpl.error_message)
        assert_equal(len(parsed_tpl.records), 321)

        # 5. OpenAPI 3.1 & Prometheus /metrics
        var r_oa = _http_get(io, addr, "/openapi.json")
        assert_equal(r_oa.status_code, 200)
        assert_true('"openapi":"3.1.0"' in r_oa.body_str())

        var r_met = _http_get(io, addr, "/metrics")
        assert_equal(r_met.status_code, 200)
        assert_true("perno_web_routes_matched_total" in r_met.body_str())

        # 6. Tab CRUD + XSS title for moud report verification
        var r_new = _http_req(
            io,
            addr,
            "POST",
            "/api/tabs",
            String(
                '{"title":"Tab <script>alert(1)</script>","voltage_kv":230,"series":2,"parallel":2}'
            ).as_bytes(),
            cookie=cookie,
        )
        assert_equal(r_new.status_code, 201)
        var new_tab = Json[TabResp].from_bytes(
            r_new.body.as_span()
        ).into_value().tab.copy()
        var tid2 = new_tab.tab_id.copy()
        assert_equal(new_tab.voltage_kv, Int64(230))

        var r_patch = _http_req(
            io,
            addr,
            "PATCH",
            String("/api/tabs/", tid2),
            String('{"series":3,"parallel":2}').as_bytes(),
            cookie=cookie,
        )
        assert_equal(r_patch.status_code, 200)

        # 7. Load sample stock & solve with all 3 Mojo solvers
        var r_sample = _http_req(
            io,
            addr,
            "POST",
            String("/api/tabs/", tab_id, "/sample"),
            StaticString("{}").as_bytes(),
            cookie=cookie,
        )
        assert_equal(r_sample.status_code, 200)
        var up_sample = Json[UploadResp].from_bytes(
            r_sample.body.as_span()
        ).into_value()
        assert_equal(up_sample.uploaded_count, Int64(321))

        for s_id in ["mojo_residual", "mojo_fast", "mojo_ga"]:
            var solve_body = String('{"solver_id":"', s_id, '"}')
            var r_solve = _http_req(
                io,
                addr,
                "POST",
                String("/api/tabs/", tab_id, "/solve"),
                solve_body.as_bytes(),
                cookie=cookie,
            )
            assert_equal(r_solve.status_code, 200)
            var s_resp = Json[SolveResp].from_bytes(
                r_solve.body.as_span()
            ).into_value()
            if s_id == "mojo_ga":
                assert_true(s_resp.fitness < 1e-2)
            else:
                assert_true(s_resp.fitness < 1e-12)

        # 8. Upload XLSX via Base64 JSON to tid2
        var tiny_recs = List[CapacitorRecord]()
        for i in range(18):
            tiny_recs.append(
                CapacitorRecord(
                    String("XSS<", i, ">"),
                    1.02 + Float64(i % 3) * 0.001,
                    Int64(i),
                )
            )
        var tiny_xlsx = build_template_xlsx(Span(tiny_recs))
        var b64 = base64_encode(tiny_xlsx.as_span())
        var up_json = String(
            '{"filename":"tiny.xlsx","content_base64":"', b64, '"}'
        )
        var r_up = _http_req(
            io,
            addr,
            "POST",
            String("/api/tabs/", tid2, "/upload"),
            up_json.as_bytes(),
            cookie=cookie,
        )
        assert_equal(r_up.status_code, 200)
        var up2 = Json[UploadResp].from_bytes(
            r_up.body.as_span()
        ).into_value()
        assert_equal(up2.uploaded_count, Int64(18))

        # 9. Upload multipart/form-data CSV to tid2
        var mp_body = StaticString(
            "--CBBOUND\r\n"
            'Content-Disposition: form-data; name="file"; filename="mp.csv"\r\n'
            "Content-Type: text/csv\r\n\r\n"
            "serial,capacitance,deviation\n"
            "MP-1,1.021,1\n"
            "MP-2,1.022,2\n"
            "\r\n--CBBOUND--\r\n"
        )
        var r_mp = _http_req(
            io,
            addr,
            "POST",
            String("/api/tabs/", tid2, "/upload"),
            mp_body.as_bytes(),
            content_type="multipart/form-data; boundary=CBBOUND",
            cookie=cookie,
        )
        assert_equal(r_mp.status_code, 200)
        var up_mp = Json[UploadResp].from_bytes(
            r_mp.body.as_span()
        ).into_value()
        assert_equal(up_mp.uploaded_count, Int64(2))

        # 10. Manual place, swap, remove, clear
        var c1 = up_mp.tab.capacitors[0].id
        var c2 = up_mp.tab.capacitors[1].id
        var r_pl = _http_req(
            io,
            addr,
            "POST",
            String("/api/tabs/", tid2, "/place"),
            String('{"cap_id":', c1, ',"slot_position":0}').as_bytes(),
            cookie=cookie,
        )
        assert_equal(r_pl.status_code, 200)
        var r_sw = _http_req(
            io,
            addr,
            "POST",
            String("/api/tabs/", tid2, "/swap"),
            String('{"cap_id_a":', c1, ',"cap_id_b":', c2, '}').as_bytes(),
            cookie=cookie,
        )
        assert_equal(r_sw.status_code, 200)
        var r_rm = _http_req(
            io,
            addr,
            "POST",
            String("/api/tabs/", tid2, "/remove"),
            String('{"cap_id":', c2, '}').as_bytes(),
            cookie=cookie,
        )
        assert_equal(r_rm.status_code, 200)
        var r_clr = _http_req(
            io,
            addr,
            "POST",
            String("/api/tabs/", tid2, "/clear"),
            StaticString("{}").as_bytes(),
            cookie=cookie,
        )
        assert_equal(r_clr.status_code, 200)

        # 11. moud printable report escapes XSS cleanly
        var r_rep = _http_get(
            io, addr, String("/api/tabs/", tid2, "/report"), cookie=cookie
        )
        assert_equal(r_rep.status_code, 200)
        var rep_html = r_rep.body_str()
        assert_true("HV Capacitor Bank Placement" in rep_html)
        assert_true("&lt;script&gt;alert(1)&lt;/script&gt;" in rep_html)
        assert_true("<script>alert(1)</script>" not in rep_html)

        # 12. Delete tid2
        var r_del = _http_req(
            io,
            addr,
            "DELETE",
            String("/api/tabs/", tid2),
            StaticString("").as_bytes(),
            cookie=cookie,
        )
        assert_equal(r_del.status_code, 200)
        var del_resp = Json[TabsResp].from_bytes(
            r_del.body.as_span()
        ).into_value()
        assert_equal(len(del_resp.tabs), 1)

        # 13. Heartbeat & sendBeacon disconnect (text/plain Content-Type)
        var r_hb = _http_req(
            io,
            addr,
            "POST",
            "/api/session/heartbeat",
            StaticString("{}").as_bytes(),
            cookie=cookie,
        )
        assert_equal(r_hb.status_code, 200)

        var r_disc = _http_req(
            io,
            addr,
            "POST",
            "/api/session/disconnect",
            StaticString("{}").as_bytes(),
            content_type="text/plain;charset=UTF-8",
            cookie=cookie,
        )
        assert_equal(r_disc.status_code, 200)

        _ = stop_src.request_stop(io.worker())
        grp.join_all_raising(io)
        svc.on_shard_shutdown(io)
        _ = stop_src
        _ = date_cache
        _ = svc
        db.close(io)
        return True

    assert_true(run(_entry))
    _cleanup_db(db_path)


def test_503_concurrency_cap_html_and_json() raises:
    var db_path = _temp_db_path("cap503")
    _cleanup_db(db_path)

    def _entry(mut io: FiberIo[DefaultProactor]) raises {imm db_path} -> Bool:
        var db = BalancerDB.open(
            io,
            db_path,
            "data/capacitors.db",
            max_concurrent_users=1,
            reader_count=1,
        )
        var ui_bytes = Bytes.from_static("<html>OK</html>")
        var state = ServerState(
            db=db.copy(), ui_bytes=ui_bytes^, solve_timeout_s=30.0
        )
        var metrics = MetricsRegistry()
        var app = build_app(state, metrics)
        var make_svc = app^.into_make_service()
        var svc = make_svc.make_service(0)
        var date_cache = DateCache()

        var listener = TcpListener.bind(io, SockAddr.loopback(0))
        var addr = listener.local_addr()
        var stop_src = StopSource()
        var grp = IoGroup.for_io(io)
        grp.spawn(
            io,
            _SrvArg(
                listener^,
                Pointer(to=svc).unsafe_origin_cast[MutUnsafeUntrackedOrigin](),
                Pointer(to=date_cache).unsafe_origin_cast[
                    MutUnsafeUntrackedOrigin
                ](),
                stop_src.token(),
            ),
            _serve[type_of(svc)],
            usable_stack_bytes=256 * 1024,
        )

        var r1 = _http_get(io, addr, "/")
        assert_equal(r1.status_code, 200)

        var r2_html = _http_get(io, addr, "/")
        assert_equal(r2_html.status_code, 503)
        assert_true("1 / 1 concurrent users" in r2_html.body_str())

        var r2_json = _http_get(io, addr, "/api/state")
        assert_equal(r2_json.status_code, 503)
        assert_true("TOO_MANY_CONNECTIONS" in r2_json.body_str())

        _ = stop_src.request_stop(io.worker())
        grp.join_all_raising(io)
        svc.on_shard_shutdown(io)
        _ = stop_src
        _ = date_cache
        _ = svc
        db.close(io)
        return True

    assert_true(run(_entry))
    _cleanup_db(db_path)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
