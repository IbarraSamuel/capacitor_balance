"""Async SQLite persistence powered by `moqlite` and `moqlite_perno.AsyncPool`."""

from std.collections import List, Set, Span
from std.os import mkdir
from std.os.path import exists

from moqlite import Database, JournalMode, OpenOptions, Synchronous, TransactionMode
from moqlite_perno import AsyncPool, AsyncPoolConfig
from perno import StopToken
from perno.spi import Io, Send, Sync, random_u64
from perno_web.spi import format_hex_u64

from server.models import BankTab, CapacitorRecord, CapacitorRow

comptime NUM_PHASES: Int = 3
comptime MAX_DIM: Int = 24
comptime MAX_TABS_PER_SESSION: Int = 10
comptime DEFAULT_MAX_CONCURRENT_USERS: Int = 50
comptime DEFAULT_SESSION_TTL_SECONDS: Float64 = 60.0

comptime DB_OK: UInt8 = 0
comptime DB_NOT_FOUND: UInt8 = 1
comptime DB_BAD_REQUEST: UInt8 = 2
comptime DB_ERROR: UInt8 = 3

comptime SCHEMA_SQL: StaticString = """
CREATE TABLE IF NOT EXISTS active_sessions (
    session_id TEXT PRIMARY KEY,
    created_at REAL NOT NULL,
    last_seen_at REAL NOT NULL,
    client_ip TEXT NOT NULL DEFAULT '',
    user_agent TEXT NOT NULL DEFAULT ''
);

CREATE TABLE IF NOT EXISTS bank_tabs (
    tab_id TEXT PRIMARY KEY,
    session_id TEXT NOT NULL,
    title TEXT NOT NULL,
    voltage_kv INTEGER NOT NULL DEFAULT 115,
    series INTEGER NOT NULL DEFAULT 6,
    parallel INTEGER NOT NULL DEFAULT 9,
    source_filename TEXT NOT NULL DEFAULT '',
    solver_used TEXT NOT NULL DEFAULT '',
    last_solve_ms REAL,
    last_fitness REAL,
    created_at REAL NOT NULL,
    updated_at REAL NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_tabs_session
    ON bank_tabs(session_id, created_at);

CREATE TABLE IF NOT EXISTS tab_capacitors (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    tab_id TEXT NOT NULL REFERENCES bank_tabs(tab_id)
        ON DELETE CASCADE,
    row_index INTEGER NOT NULL,
    serial TEXT NOT NULL,
    capacitance REAL NOT NULL,
    deviation INTEGER NOT NULL,
    slot_position INTEGER
);

CREATE INDEX IF NOT EXISTS idx_caps_tab
    ON tab_capacitors(tab_id, slot_position, row_index);

CREATE TABLE IF NOT EXISTS solve_runs (
    run_id TEXT PRIMARY KEY,
    tab_id TEXT NOT NULL REFERENCES bank_tabs(tab_id)
        ON DELETE CASCADE,
    session_id TEXT NOT NULL,
    solver_id TEXT NOT NULL,
    series INTEGER NOT NULL,
    parallel INTEGER NOT NULL,
    fitness REAL NOT NULL,
    solve_ms REAL NOT NULL,
    created_at REAL NOT NULL
);
"""


@fieldwise_init
struct SessionAcquireResult(Copyable, Defaultable, Deinitable, Movable):
    """Result of acquiring or refreshing a concurrent user session."""

    var too_many: Bool
    var session_id: String
    var active_users: Int

    def __init__(out self):
        self.too_many = False
        self.session_id = String()
        self.active_users = 0

    def __init__(out self, *, copy: Self):
        self.too_many = copy.too_many
        self.session_id = copy.session_id.copy()
        self.active_users = copy.active_users


@fieldwise_init
struct DbTabResult(Copyable, Defaultable, Deinitable, Movable):
    """Result of a DB operation returning a single `BankTab`."""

    var status: UInt8
    var tab: BankTab
    var error_message: String

    def __init__(out self):
        self.status = DB_OK
        self.tab = BankTab()
        self.error_message = String()

    def __init__(out self, *, copy: Self):
        self.status = copy.status
        self.tab = copy.tab.copy()
        self.error_message = copy.error_message.copy()

    @staticmethod
    def ok(var tab: BankTab) -> Self:
        return Self(status=DB_OK, tab=tab^, error_message=String())

    @staticmethod
    def not_found(var msg: String) -> Self:
        return Self(status=DB_NOT_FOUND, tab=BankTab(), error_message=msg^)

    @staticmethod
    def bad_request(var msg: String) -> Self:
        return Self(status=DB_BAD_REQUEST, tab=BankTab(), error_message=msg^)


@fieldwise_init
struct DbTabsResult(Copyable, Defaultable, Deinitable, Movable):
    """Result of a DB operation returning a list of `BankTab`s."""

    var status: UInt8
    var tabs: List[BankTab]
    var error_message: String

    def __init__(out self):
        self.status = DB_OK
        self.tabs = List[BankTab]()
        self.error_message = String()

    def __init__(out self, *, copy: Self):
        self.status = copy.status
        self.tabs = copy.tabs.copy()
        self.error_message = copy.error_message.copy()

    @staticmethod
    def ok(var tabs: List[BankTab]) -> Self:
        return Self(status=DB_OK, tabs=tabs^, error_message=String())

    @staticmethod
    def not_found(var msg: String) -> Self:
        return Self(
            status=DB_NOT_FOUND, tabs=List[BankTab](), error_message=msg^
        )


@fieldwise_init
struct _RawSampleRow(Copyable, Movable):
    var serial: Optional[String]
    var capacitance: Optional[Float64]
    var deviation: Optional[Int64]


@fieldwise_init
struct _CapSlotRow(Copyable, Movable):
    var id: Int64
    var slot_position: Optional[Int64]


def _random_hex_id(length: Int = 32) -> String:
    var buf = Array[UInt8, 32](fill=UInt8(ord("0")))
    var hi: UInt64 = 0x5045524E4F434231
    var lo: UInt64 = 0x9E3779B97F4A7C15
    try:
        hi = random_u64()
        lo = random_u64()
    except:
        pass
    format_hex_u64(hi, buf, 0)
    format_hex_u64(lo, buf, 16)
    var n = length if length <= 32 else 32
    var sp = Span(buf)[0:n]
    return String(StringSpan(unsafe_from_utf8=sp))


def _trim_slice(s: StringSpan, max_chars: Int) -> String:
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
    var end = lo
    var chars = 0
    while end < hi:
        if (b[end] & 0xC0) != 0x80:
            if chars >= max_chars:
                break
            chars += 1
        end += 1
    if end <= lo:
        return String()
    return String(StringSpan(unsafe_from_utf8=b[lo:end]))


def _ensure_parent_dir(db_path: StringSpan):
    var b = db_path.as_bytes()
    var last_slash = -1
    for i in range(len(b)):
        if b[i] == UInt8(ord("/")):
            last_slash = i
    if last_slash <= 0:
        return
    var dir_s = String(StringSpan(unsafe_from_utf8=b[0:last_slash]))
    if not exists(dir_s):
        # Best-effort recursive mkdir for nested paths.
        var cur = String()
        var db_bytes = dir_s.as_bytes()
        for i in range(len(db_bytes)):
            if db_bytes[i] == UInt8(ord("/")) and cur.byte_length() > 0:
                if not exists(cur):
                    try:
                        mkdir(cur)
                    except:
                        pass
            cur += String(StringSpan(unsafe_from_utf8=db_bytes[i : i + 1]))
        if cur.byte_length() > 0 and not exists(cur):
            try:
                mkdir(cur)
            except:
                pass


def load_sample_records(db_path: StringSpan) -> List[CapacitorRecord]:
    """Load unique valid capacitors from the sample SQLite database via `moqlite`."""
    var path_s = String(db_path)
    if not exists(path_s):
        return List[CapacitorRecord]()
    var records = List[CapacitorRecord]()
    try:
        var db = Database.open(path_s, OpenOptions.read_only_defaults())
        var rows = db.query_all[_RawSampleRow](
            'SELECT "N° DE SERIE", "CAPACITANCIA ", "CAP. DESVIACION "'
            ' FROM capacitors WHERE "CAPACITANCIA " IS NOT NULL'
        )
        db^.close()
        var seen = Set[String]()
        for i in range(len(rows)):
            if case .some(cap_val) = rows[i].capacitance:
                var raw_serial = String()
                if case .some(ref s) = rows[i].serial:
                    raw_serial = _trim_slice(s, 64)
                if raw_serial.byte_length() == 0:
                    continue
                if raw_serial in seen:
                    raw_serial += "-B"
                seen.add(raw_serial.copy())
                var dev_val: Int64 = 0
                if case .some(d) = rows[i].deviation:
                    dev_val = d
                records.append(CapacitorRecord(raw_serial^, cap_val, dev_val))
    except:
        return List[CapacitorRecord]()
    return records^


def _load_tab_capacitors(conn: Database, tab_id: StringSpan) raises -> List[CapacitorRow]:
    return conn.query_all_by_name[CapacitorRow](
        "SELECT id, row_index, serial, capacitance, deviation, slot_position"
        " FROM tab_capacitors WHERE tab_id = ? ORDER BY row_index ASC",
        tab_id,
    )


def _fetch_tab_with_caps(
    conn: Database, session_id: StringSpan, tab_id: StringSpan
) raises -> Optional[BankTab]:
    var tab_opt = conn.query_opt_by_name[BankTab](
        "SELECT tab_id, title, voltage_kv, series, parallel, source_filename,"
        " solver_used, last_solve_ms, last_fitness"
        " FROM bank_tabs WHERE tab_id = ? AND session_id = ?",
        tab_id,
        session_id,
    )
    if not tab_opt:
        return None
    var tab = tab_opt.unsafe_take()
    tab.capacitors = _load_tab_capacitors(conn, tab_id)
    return Optional(tab^)


def _now_seconds[I: Io](mut io: I) -> Float64:
    return Float64(io.io_wall_now_ns()) / 1_000_000_000.0


struct BalancerDB(Copyable, Deinitable, Movable, Send, Sync):
    """Thread-safe async SQLite store backed by `moqlite_perno.AsyncPool`."""

    var pool: AsyncPool
    var max_concurrent_users: Int
    var session_ttl_seconds: Float64
    var sample_records: List[CapacitorRecord]

    def __init__(
        out self,
        var pool: AsyncPool,
        max_concurrent_users: Int,
        session_ttl_seconds: Float64,
        var sample_records: List[CapacitorRecord],
    ):
        self.pool = pool^
        self.max_concurrent_users = max_concurrent_users
        self.session_ttl_seconds = session_ttl_seconds
        self.sample_records = sample_records^

    def __init__(out self, *, copy: Self):
        self.pool = copy.pool.copy()
        self.max_concurrent_users = copy.max_concurrent_users
        self.session_ttl_seconds = copy.session_ttl_seconds
        self.sample_records = copy.sample_records.copy()

    @staticmethod
    def open[
        I: Io
    ](
        mut io: I,
        db_path: StringSpan,
        sample_db_path: StringSpan = "data/capacitors.db",
        *,
        max_concurrent_users: Int = DEFAULT_MAX_CONCURRENT_USERS,
        session_ttl_seconds: Float64 = DEFAULT_SESSION_TTL_SECONDS,
        reader_count: Int = 4,
    ) raises -> Self:
        var path_s = String(db_path)
        if path_s != ":memory:" and not path_s.startswith("file::memory:"):
            _ensure_parent_dir(path_s)
        var cfg = AsyncPoolConfig(
            reader_count=reader_count,
            create=True,
            foreign_keys=True,
            busy_timeout_ms=30_000,
            journal_mode=JournalMode.wal,
            synchronous=Synchronous.normal,
        )
        var pool = AsyncPool.open(io, path_s, cfg)
        pool.exec(io, SCHEMA_SQL)
        var samples = load_sample_records(sample_db_path)
        return Self(
            pool=pool^,
            max_concurrent_users=max_concurrent_users,
            session_ttl_seconds=session_ttl_seconds,
            sample_records=samples^,
        )

    def close[I: Io](self, mut io: I) raises:
        self.pool.close(io)

    def acquire_or_touch_session[
        I: Io
    ](
        self,
        mut io: I,
        session_id: Optional[String],
        client_ip: String,
        user_agent: String,
        stop_token: StopToken = StopToken(),
    ) raises -> SessionAcquireResult:
        var now = _now_seconds(io)
        var cutoff = now - self.session_ttl_seconds
        var max_users = self.max_concurrent_users
        var has_sid = False
        var sid_val = String()
        if case .some(ref s) = session_id:
            if s.byte_length() > 0:
                has_sid = True
                sid_val = s.copy()
        var ua = _trim_slice(user_agent, 200)
        var new_fallback_id = _random_hex_id(32)

        def _tx(
            conn: Database,
        ) raises {
            imm now,
            imm cutoff,
            imm max_users,
            imm has_sid,
            imm sid_val,
            imm client_ip,
            imm ua,
            imm new_fallback_id,
        } -> SessionAcquireResult:
            _ = conn.execute(
                "DELETE FROM active_sessions WHERE last_seen_at < ?", cutoff
            )
            if has_sid:
                var existing = conn.query_opt[Tuple[String]](
                    "SELECT session_id FROM active_sessions WHERE session_id = ?",
                    sid_val,
                )
                if existing:
                    _ = conn.execute(
                        "UPDATE active_sessions SET last_seen_at = ?"
                        " WHERE session_id = ?",
                        now,
                        sid_val,
                    )
                    var count = conn.query_scalar[Int64](
                        "SELECT COUNT(*) FROM active_sessions"
                    )
                    return SessionAcquireResult(
                        too_many=False,
                        session_id=sid_val.copy(),
                        active_users=Int(count),
                    )

            var count = conn.query_scalar[Int64](
                "SELECT COUNT(*) FROM active_sessions"
            )
            if Int(count) >= max_users:
                return SessionAcquireResult(
                    too_many=True,
                    session_id=String(),
                    active_users=Int(count),
                )

            var chosen_id = sid_val.copy() if has_sid else new_fallback_id.copy()
            _ = conn.execute(
                "INSERT INTO active_sessions"
                " (session_id, created_at, last_seen_at, client_ip, user_agent)"
                " VALUES (?, ?, ?, ?, ?)",
                chosen_id,
                now,
                now,
                client_ip,
                ua,
            )
            return SessionAcquireResult(
                too_many=False,
                session_id=chosen_id^,
                active_users=Int(count) + 1,
            )

        return self.pool.write_transaction(
            io, TransactionMode.immediate, _tx, stop_token=stop_token
        )

    def release_session[
        I: Io
    ](
        self,
        mut io: I,
        session_id: String,
        stop_token: StopToken = StopToken(),
    ) raises:
        _ = self.pool.execute(
            io,
            "DELETE FROM active_sessions WHERE session_id = ?",
            session_id,
            stop_token=stop_token,
        )

    def active_session_count[
        I: Io
    ](self, mut io: I, stop_token: StopToken = StopToken()) raises -> Int:
        var cutoff = _now_seconds(io) - self.session_ttl_seconds

        def _tx(conn: Database) raises {imm cutoff} -> Int64:
            _ = conn.execute(
                "DELETE FROM active_sessions WHERE last_seen_at < ?", cutoff
            )
            return conn.query_scalar[Int64](
                "SELECT COUNT(*) FROM active_sessions"
            )

        return Int(
            self.pool.write_transaction(
                io, TransactionMode.immediate, _tx, stop_token=stop_token
            )
        )

    def list_tabs[
        I: Io
    ](
        self,
        mut io: I,
        session_id: String,
        stop_token: StopToken = StopToken(),
    ) raises -> List[BankTab]:
        var now = _now_seconds(io)
        var new_tab_id = _random_hex_id(12)

        def _tx(
            conn: Database,
        ) raises {imm session_id, imm now, imm new_tab_id} -> List[BankTab]:
            var tabs = conn.query_all_by_name[BankTab](
                "SELECT tab_id, title, voltage_kv, series, parallel,"
                " source_filename, solver_used, last_solve_ms, last_fitness"
                " FROM bank_tabs WHERE session_id = ? ORDER BY created_at ASC",
                session_id,
            )
            if len(tabs) == 0:
                _ = conn.execute(
                    "INSERT INTO bank_tabs"
                    " (tab_id, session_id, title, voltage_kv, series, parallel,"
                    " created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                    new_tab_id,
                    session_id,
                    "Bank 1",
                    Int64(115),
                    Int64(6),
                    Int64(9),
                    now,
                    now,
                )
                tabs = conn.query_all_by_name[BankTab](
                    "SELECT tab_id, title, voltage_kv, series, parallel,"
                    " source_filename, solver_used, last_solve_ms, last_fitness"
                    " FROM bank_tabs WHERE session_id = ? ORDER BY created_at ASC",
                    session_id,
                )
            for i in range(len(tabs)):
                tabs[i].capacitors = _load_tab_capacitors(conn, tabs[i].tab_id)
            return tabs^

        return self.pool.write_transaction(
            io, TransactionMode.immediate, _tx, stop_token=stop_token
        )

    def get_tab[
        I: Io
    ](
        self,
        mut io: I,
        session_id: String,
        tab_id: String,
        stop_token: StopToken = StopToken(),
    ) raises -> Optional[BankTab]:
        def _rd(
            conn: Database,
        ) raises {imm session_id, imm tab_id} -> Optional[BankTab]:
            return _fetch_tab_with_caps(conn, session_id, tab_id)

        return self.pool.with_reader(io, _rd, stop_token=stop_token)

    def create_tab[
        I: Io
    ](
        self,
        mut io: I,
        session_id: String,
        title: Optional[String],
        voltage_kv: Int64,
        series: Int64,
        parallel: Int64,
        stop_token: StopToken = StopToken(),
    ) raises -> DbTabResult:
        if (
            series < 1
            or parallel < 1
            or series > Int64(MAX_DIM)
            or parallel > Int64(MAX_DIM)
        ):
            return DbTabResult.bad_request(
                String("Series and parallel must be between 1 and ", MAX_DIM)
            )
        var now = _now_seconds(io)
        var new_tab_id = _random_hex_id(12)
        var has_title = False
        var title_arg = String()
        if case .some(ref t) = title:
            var trimmed = _trim_slice(t, 40)
            if trimmed.byte_length() > 0:
                has_title = True
                title_arg = trimmed^

        def _tx(
            conn: Database,
        ) raises {
            imm session_id,
            imm voltage_kv,
            imm series,
            imm parallel,
            imm now,
            imm new_tab_id,
            imm has_title,
            imm title_arg,
        } -> DbTabResult:
            var count = conn.query_scalar[Int64](
                "SELECT COUNT(*) FROM bank_tabs WHERE session_id = ?",
                session_id,
            )
            if Int(count) >= MAX_TABS_PER_SESSION:
                return DbTabResult.bad_request(
                    String("Maximum of ", MAX_TABS_PER_SESSION, " tabs reached")
                )
            var tab_title = (
                title_arg.copy()
                if has_title
                else String("Bank ", Int(count) + 1)
            )
            _ = conn.execute(
                "INSERT INTO bank_tabs"
                " (tab_id, session_id, title, voltage_kv, series, parallel,"
                " created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                new_tab_id,
                session_id,
                tab_title,
                voltage_kv,
                series,
                parallel,
                now,
                now,
            )
            var created = _fetch_tab_with_caps(conn, session_id, new_tab_id)
            if created:
                return DbTabResult.ok(created.unsafe_take())
            return DbTabResult.not_found(String("Failed to read created tab"))

        return self.pool.write_transaction(
            io, TransactionMode.immediate, _tx, stop_token=stop_token
        )

    def update_tab_config[
        I: Io
    ](
        self,
        mut io: I,
        session_id: String,
        tab_id: String,
        title: Optional[String],
        voltage_kv: Optional[Int64],
        series: Optional[Int64],
        parallel: Optional[Int64],
        stop_token: StopToken = StopToken(),
    ) raises -> DbTabResult:
        var now = _now_seconds(io)

        def _tx(
            conn: Database,
        ) raises {
            imm session_id,
            imm tab_id,
            imm title,
            imm voltage_kv,
            imm series,
            imm parallel,
            imm now,
        } -> DbTabResult:
            var row_opt = conn.query_opt_by_name[BankTab](
                "SELECT tab_id, title, voltage_kv, series, parallel,"
                " source_filename, solver_used, last_solve_ms, last_fitness"
                " FROM bank_tabs WHERE tab_id = ? AND session_id = ?",
                tab_id,
                session_id,
            )
            if not row_opt:
                return DbTabResult.not_found(
                    String("Tab '", tab_id, "' not found")
                )
            var row = row_opt.unsafe_take()
            var new_title = row.title.copy()
            if case .some(ref t) = title:
                var trimmed = _trim_slice(t, 40)
                if trimmed.byte_length() > 0:
                    new_title = trimmed^
            var new_v = voltage_kv.value() if voltage_kv else row.voltage_kv
            var new_s = series.value() if series else row.series
            var new_p = parallel.value() if parallel else row.parallel
            if (
                new_s < 1
                or new_p < 1
                or new_s > Int64(MAX_DIM)
                or new_p > Int64(MAX_DIM)
            ):
                return DbTabResult.bad_request(
                    String(
                        "Series and parallel must be between 1 and ", MAX_DIM
                    )
                )
            var max_slots = Int64(NUM_PHASES) * new_s * new_p
            _ = conn.execute(
                "UPDATE bank_tabs SET title = ?, voltage_kv = ?, series = ?,"
                " parallel = ?, updated_at = ? WHERE tab_id = ?",
                new_title,
                new_v,
                new_s,
                new_p,
                now,
                tab_id,
            )
            _ = conn.execute(
                "UPDATE tab_capacitors SET slot_position = NULL"
                " WHERE tab_id = ? AND slot_position >= ?",
                tab_id,
                max_slots,
            )
            var updated = _fetch_tab_with_caps(conn, session_id, tab_id)
            if updated:
                return DbTabResult.ok(updated.unsafe_take())
            return DbTabResult.not_found(
                String("Tab '", tab_id, "' not found")
            )

        return self.pool.write_transaction(
            io, TransactionMode.immediate, _tx, stop_token=stop_token
        )

    def delete_tab[
        I: Io
    ](
        self,
        mut io: I,
        session_id: String,
        tab_id: String,
        stop_token: StopToken = StopToken(),
    ) raises -> DbTabsResult:
        var now = _now_seconds(io)
        var fallback_tab_id = _random_hex_id(12)

        def _tx(
            conn: Database,
        ) raises {
            imm session_id, imm tab_id, imm now, imm fallback_tab_id
        } -> DbTabsResult:
            var deleted = conn.execute(
                "DELETE FROM bank_tabs WHERE tab_id = ? AND session_id = ?",
                tab_id,
                session_id,
            )
            if deleted == 0:
                return DbTabsResult.not_found(
                    String("Tab '", tab_id, "' not found")
                )
            var tabs = conn.query_all_by_name[BankTab](
                "SELECT tab_id, title, voltage_kv, series, parallel,"
                " source_filename, solver_used, last_solve_ms, last_fitness"
                " FROM bank_tabs WHERE session_id = ? ORDER BY created_at ASC",
                session_id,
            )
            if len(tabs) == 0:
                _ = conn.execute(
                    "INSERT INTO bank_tabs"
                    " (tab_id, session_id, title, voltage_kv, series, parallel,"
                    " created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                    fallback_tab_id,
                    session_id,
                    "Bank 1",
                    Int64(115),
                    Int64(6),
                    Int64(9),
                    now,
                    now,
                )
                tabs = conn.query_all_by_name[BankTab](
                    "SELECT tab_id, title, voltage_kv, series, parallel,"
                    " source_filename, solver_used, last_solve_ms, last_fitness"
                    " FROM bank_tabs WHERE session_id = ? ORDER BY created_at ASC",
                    session_id,
                )
            for i in range(len(tabs)):
                tabs[i].capacitors = _load_tab_capacitors(conn, tabs[i].tab_id)
            return DbTabsResult.ok(tabs^)

        return self.pool.write_transaction(
            io, TransactionMode.immediate, _tx, stop_token=stop_token
        )

    def set_tab_inventory[
        I: Io
    ](
        self,
        mut io: I,
        session_id: String,
        tab_id: String,
        filename: String,
        var records: List[CapacitorRecord],
        stop_token: StopToken = StopToken(),
    ) raises -> DbTabResult:
        var now = _now_seconds(io)
        var clean_filename = _trim_slice(filename, 120)

        def _tx(
            conn: Database,
        ) raises {
            imm session_id,
            imm tab_id,
            imm clean_filename,
            imm records,
            imm now,
        } -> DbTabResult:
            var existing = conn.query_opt[Tuple[String]](
                "SELECT tab_id FROM bank_tabs WHERE tab_id = ? AND session_id = ?",
                tab_id,
                session_id,
            )
            if not existing:
                return DbTabResult.not_found(
                    String("Tab '", tab_id, "' not found")
                )
            _ = conn.execute(
                "DELETE FROM tab_capacitors WHERE tab_id = ?", tab_id
            )
            var stmt = conn.prepare(
                "INSERT INTO tab_capacitors"
                " (tab_id, row_index, serial, capacitance, deviation,"
                " slot_position) VALUES (?, ?, ?, ?, ?, NULL)"
            )
            for i in range(len(records)):
                stmt.reset()
                stmt.clear_bindings()
                stmt.bind_all(
                    tab_id,
                    Int64(i),
                    records[i].serial,
                    records[i].capacitance,
                    records[i].deviation,
                )
                stmt.run()
            _ = conn.execute(
                "UPDATE bank_tabs SET source_filename = ?, solver_used = '',"
                " last_solve_ms = NULL, last_fitness = NULL, updated_at = ?"
                " WHERE tab_id = ?",
                clean_filename,
                now,
                tab_id,
            )
            var updated = _fetch_tab_with_caps(conn, session_id, tab_id)
            if updated:
                return DbTabResult.ok(updated.unsafe_take())
            return DbTabResult.not_found(
                String("Tab '", tab_id, "' not found")
            )

        return self.pool.write_transaction(
            io, TransactionMode.immediate, _tx, stop_token=stop_token
        )

    def apply_solution[
        I: Io
    ](
        self,
        mut io: I,
        session_id: String,
        tab_id: String,
        solver_id: String,
        var ordered_row_indices: List[Int64],
        fitness: Float64,
        solve_ms: Float64,
        stop_token: StopToken = StopToken(),
    ) raises -> DbTabResult:
        var now = _now_seconds(io)
        var run_id = _random_hex_id(12)

        def _tx(
            conn: Database,
        ) raises {
            imm session_id,
            imm tab_id,
            imm solver_id,
            imm ordered_row_indices,
            imm fitness,
            imm solve_ms,
            imm now,
            imm run_id,
        } -> DbTabResult:
            var row_opt = conn.query_opt_by_name[BankTab](
                "SELECT tab_id, title, voltage_kv, series, parallel,"
                " source_filename, solver_used, last_solve_ms, last_fitness"
                " FROM bank_tabs WHERE tab_id = ? AND session_id = ?",
                tab_id,
                session_id,
            )
            if not row_opt:
                return DbTabResult.not_found(
                    String("Tab '", tab_id, "' not found")
                )
            var tab_meta = row_opt.unsafe_take()
            _ = conn.execute(
                "UPDATE tab_capacitors SET slot_position = NULL WHERE tab_id = ?",
                tab_id,
            )
            var stmt = conn.prepare(
                "UPDATE tab_capacitors SET slot_position = ?"
                " WHERE tab_id = ? AND row_index = ?"
            )
            for pos in range(len(ordered_row_indices)):
                stmt.reset()
                stmt.clear_bindings()
                stmt.bind_all(Int64(pos), tab_id, ordered_row_indices[pos])
                stmt.run()
            _ = conn.execute(
                "UPDATE bank_tabs SET solver_used = ?, last_solve_ms = ?,"
                " last_fitness = ?, updated_at = ? WHERE tab_id = ?",
                solver_id,
                solve_ms,
                fitness,
                now,
                tab_id,
            )
            _ = conn.execute(
                "INSERT INTO solve_runs"
                " (run_id, tab_id, session_id, solver_id, series, parallel,"
                " fitness, solve_ms, created_at)"
                " VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
                run_id,
                tab_id,
                session_id,
                solver_id,
                tab_meta.series,
                tab_meta.parallel,
                fitness,
                solve_ms,
                now,
            )
            var updated = _fetch_tab_with_caps(conn, session_id, tab_id)
            if updated:
                return DbTabResult.ok(updated.unsafe_take())
            return DbTabResult.not_found(
                String("Tab '", tab_id, "' not found")
            )

        return self.pool.write_transaction(
            io, TransactionMode.immediate, _tx, stop_token=stop_token
        )

    def place_capacitor[
        I: Io
    ](
        self,
        mut io: I,
        session_id: String,
        tab_id: String,
        cap_id: Int64,
        slot_position: Int64,
        stop_token: StopToken = StopToken(),
    ) raises -> DbTabResult:
        var now = _now_seconds(io)

        def _tx(
            conn: Database,
        ) raises {
            imm session_id, imm tab_id, imm cap_id, imm slot_position, imm now
        } -> DbTabResult:
            var tab_opt = conn.query_opt_by_name[BankTab](
                "SELECT tab_id, title, voltage_kv, series, parallel,"
                " source_filename, solver_used, last_solve_ms, last_fitness"
                " FROM bank_tabs WHERE tab_id = ? AND session_id = ?",
                tab_id,
                session_id,
            )
            if not tab_opt:
                return DbTabResult.not_found(
                    String("Tab '", tab_id, "' not found")
                )
            var tab_meta = tab_opt.unsafe_take()
            var max_slots = (
                Int64(NUM_PHASES) * tab_meta.series * tab_meta.parallel
            )
            if slot_position < 0 or slot_position >= max_slots:
                return DbTabResult.bad_request(
                    String("slot_position must be in [0, ", max_slots - 1, "]")
                )
            var cap_exists = conn.query_opt[Tuple[Int64]](
                "SELECT id FROM tab_capacitors WHERE id = ? AND tab_id = ?",
                cap_id,
                tab_id,
            )
            if not cap_exists:
                return DbTabResult.not_found(
                    String("Capacitor ", cap_id, " not found in tab")
                )
            _ = conn.execute(
                "UPDATE tab_capacitors SET slot_position = NULL"
                " WHERE tab_id = ? AND slot_position = ?",
                tab_id,
                slot_position,
            )
            _ = conn.execute(
                "UPDATE tab_capacitors SET slot_position = ? WHERE id = ?",
                slot_position,
                cap_id,
            )
            _ = conn.execute(
                "UPDATE bank_tabs SET updated_at = ? WHERE tab_id = ?",
                now,
                tab_id,
            )
            var updated = _fetch_tab_with_caps(conn, session_id, tab_id)
            if updated:
                return DbTabResult.ok(updated.unsafe_take())
            return DbTabResult.not_found(
                String("Tab '", tab_id, "' not found")
            )

        return self.pool.write_transaction(
            io, TransactionMode.immediate, _tx, stop_token=stop_token
        )

    def remove_capacitor[
        I: Io
    ](
        self,
        mut io: I,
        session_id: String,
        tab_id: String,
        cap_id: Optional[Int64],
        slot_position: Optional[Int64],
        stop_token: StopToken = StopToken(),
    ) raises -> DbTabResult:
        var now = _now_seconds(io)

        def _tx(
            conn: Database,
        ) raises {
            imm session_id, imm tab_id, imm cap_id, imm slot_position, imm now
        } -> DbTabResult:
            var existing = conn.query_opt[Tuple[String]](
                "SELECT tab_id FROM bank_tabs WHERE tab_id = ? AND session_id = ?",
                tab_id,
                session_id,
            )
            if not existing:
                return DbTabResult.not_found(
                    String("Tab '", tab_id, "' not found")
                )
            if case .some(cid) = cap_id:
                _ = conn.execute(
                    "UPDATE tab_capacitors SET slot_position = NULL"
                    " WHERE id = ? AND tab_id = ?",
                    cid,
                    tab_id,
                )
            elif case .some(spos) = slot_position:
                _ = conn.execute(
                    "UPDATE tab_capacitors SET slot_position = NULL"
                    " WHERE slot_position = ? AND tab_id = ?",
                    spos,
                    tab_id,
                )
            else:
                return DbTabResult.bad_request(
                    String("Provide either cap_id or slot_position")
                )
            _ = conn.execute(
                "UPDATE bank_tabs SET updated_at = ? WHERE tab_id = ?",
                now,
                tab_id,
            )
            var updated = _fetch_tab_with_caps(conn, session_id, tab_id)
            if updated:
                return DbTabResult.ok(updated.unsafe_take())
            return DbTabResult.not_found(
                String("Tab '", tab_id, "' not found")
            )

        return self.pool.write_transaction(
            io, TransactionMode.immediate, _tx, stop_token=stop_token
        )

    def swap_capacitors[
        I: Io
    ](
        self,
        mut io: I,
        session_id: String,
        tab_id: String,
        cap_id_a: Int64,
        cap_id_b: Int64,
        stop_token: StopToken = StopToken(),
    ) raises -> DbTabResult:
        var now = _now_seconds(io)

        def _tx(
            conn: Database,
        ) raises {
            imm session_id, imm tab_id, imm cap_id_a, imm cap_id_b, imm now
        } -> DbTabResult:
            var existing = conn.query_opt[Tuple[String]](
                "SELECT tab_id FROM bank_tabs WHERE tab_id = ? AND session_id = ?",
                tab_id,
                session_id,
            )
            if not existing:
                return DbTabResult.not_found(
                    String("Tab '", tab_id, "' not found")
                )
            var a_opt = conn.query_opt_by_name[_CapSlotRow](
                "SELECT id, slot_position FROM tab_capacitors"
                " WHERE id = ? AND tab_id = ?",
                cap_id_a,
                tab_id,
            )
            var b_opt = conn.query_opt_by_name[_CapSlotRow](
                "SELECT id, slot_position FROM tab_capacitors"
                " WHERE id = ? AND tab_id = ?",
                cap_id_b,
                tab_id,
            )
            if not a_opt or not b_opt:
                return DbTabResult.not_found(
                    String("One or both capacitors not found in tab")
                )
            var slot_a = a_opt.unsafe_take().slot_position
            var slot_b = b_opt.unsafe_take().slot_position
            _ = conn.execute(
                "UPDATE tab_capacitors SET slot_position = ? WHERE id = ?",
                slot_b,
                cap_id_a,
            )
            _ = conn.execute(
                "UPDATE tab_capacitors SET slot_position = ? WHERE id = ?",
                slot_a,
                cap_id_b,
            )
            _ = conn.execute(
                "UPDATE bank_tabs SET updated_at = ? WHERE tab_id = ?",
                now,
                tab_id,
            )
            var updated = _fetch_tab_with_caps(conn, session_id, tab_id)
            if updated:
                return DbTabResult.ok(updated.unsafe_take())
            return DbTabResult.not_found(
                String("Tab '", tab_id, "' not found")
            )

        return self.pool.write_transaction(
            io, TransactionMode.immediate, _tx, stop_token=stop_token
        )

    def clear_bank[
        I: Io
    ](
        self,
        mut io: I,
        session_id: String,
        tab_id: String,
        stop_token: StopToken = StopToken(),
    ) raises -> DbTabResult:
        var now = _now_seconds(io)

        def _tx(
            conn: Database,
        ) raises {imm session_id, imm tab_id, imm now} -> DbTabResult:
            var existing = conn.query_opt[Tuple[String]](
                "SELECT tab_id FROM bank_tabs WHERE tab_id = ? AND session_id = ?",
                tab_id,
                session_id,
            )
            if not existing:
                return DbTabResult.not_found(
                    String("Tab '", tab_id, "' not found")
                )
            _ = conn.execute(
                "UPDATE tab_capacitors SET slot_position = NULL WHERE tab_id = ?",
                tab_id,
            )
            _ = conn.execute(
                "UPDATE bank_tabs SET solver_used = '', last_solve_ms = NULL,"
                " last_fitness = NULL, updated_at = ? WHERE tab_id = ?",
                now,
                tab_id,
            )
            var updated = _fetch_tab_with_caps(conn, session_id, tab_id)
            if updated:
                return DbTabResult.ok(updated.unsafe_take())
            return DbTabResult.not_found(
                String("Tab '", tab_id, "' not found")
            )

        return self.pool.write_transaction(
            io, TransactionMode.immediate, _tx, stop_token=stop_token
        )
