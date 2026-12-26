"""Entrypoint for the pure-Mojo Capacitor Bank Balancer HTTP/1.1 + HTTP/2 server."""

from std.sys import argv

from perno import FiberIo, SockAddr, run
from perno.bytes import Bytes
from perno.spi import DefaultProactor
from perno_web import (
    BodyLimitLayer,
    CompressionLayer,
    RequestIdLayer,
    SecurityHeadersLayer,
    serve,
)
from perno_web.metrics import MetricsLayer, MetricsRegistry

from server.app import MAX_BODY_BYTES, ServerState, build_app
from server.db import (
    DEFAULT_MAX_CONCURRENT_USERS,
    DEFAULT_SESSION_TTL_SECONDS,
    BalancerDB,
)
from server.solvers import DEFAULT_SOLVE_TIMEOUT_SECONDS


def _read_ui_bytes(ui_path: String) raises -> Bytes:
    with open(ui_path, "r") as f:
        var content = f.read()
        return Bytes.copy_from(content.as_bytes())


def main() raises:
    var args = argv()
    var host = String("127.0.0.1")
    var port = 8080
    var db_path = String("server/app_state.db")
    var sample_db_path = String("data/capacitors.db")
    var ui_path = String("visualizer/index.html")
    var max_users = DEFAULT_MAX_CONCURRENT_USERS
    var session_timeout = DEFAULT_SESSION_TTL_SECONDS
    var solve_timeout = DEFAULT_SOLVE_TIMEOUT_SECONDS

    var i = 1
    while i < len(args):
        var arg = String(args[i])
        if arg == "--host" and i + 1 < len(args):
            host = String(args[i + 1])
            i += 2
        elif arg == "--port" and i + 1 < len(args):
            port = Int(String(args[i + 1]))
            i += 2
        elif arg == "--db" and i + 1 < len(args):
            db_path = String(args[i + 1])
            i += 2
        elif arg == "--sample-db" and i + 1 < len(args):
            sample_db_path = String(args[i + 1])
            i += 2
        elif arg == "--ui" and i + 1 < len(args):
            ui_path = String(args[i + 1])
            i += 2
        elif arg == "--max-users" and i + 1 < len(args):
            max_users = Int(String(args[i + 1]))
            i += 2
        elif arg == "--session-timeout" and i + 1 < len(args):
            session_timeout = Float64(String(args[i + 1]))
            i += 2
        elif arg == "--solve-timeout" and i + 1 < len(args):
            solve_timeout = Float64(String(args[i + 1]))
            i += 2
        else:
            i += 1

    var ui_bytes = _read_ui_bytes(ui_path)

    def _open_db(
        mut io: FiberIo[DefaultProactor],
    ) raises {
        imm db_path,
        imm sample_db_path,
        imm max_users,
        imm session_timeout,
    } -> BalancerDB:
        return BalancerDB.open(
            io,
            db_path,
            sample_db_path,
            max_concurrent_users=max_users,
            session_ttl_seconds=session_timeout,
        )

    var db = run(_open_db)
    var db_for_close = db.copy()
    var state = ServerState(db=db^, ui_bytes=ui_bytes^, solve_timeout_s=solve_timeout)

    var metrics = MetricsRegistry()
    var app = build_app(state, metrics)
    var layers = (
        BodyLimitLayer(MAX_BODY_BYTES)
        | CompressionLayer()
        | RequestIdLayer()
        | SecurityHeadersLayer()
        | MetricsLayer(metrics, scrape_path=Optional(StaticString("/metrics")))
    )

    if host == "localhost":
        host = String("127.0.0.1")
    var addr = SockAddr.parse_ip(host, UInt16(port))
    print(
        "Capacitor Bank Balancer (Pure Mojo / perno-web + moqlite-perno + moud)"
        " listening on http://",
        host,
        ":",
        port,
        " (max_users=",
        max_users,
        ", timeout=",
        solve_timeout,
        "s, db=",
        db_path,
        ")",
        sep="",
    )

    try:
        serve(app^, layers^, addr, usable_stack_bytes=256 * 1024)
    finally:

        def _close_db(
            mut io: FiberIo[DefaultProactor],
        ) raises {imm db_for_close} -> Bool:
            db_for_close.close(io)
            return True

        try:
            _ = run(_close_db)
        except:
            pass
