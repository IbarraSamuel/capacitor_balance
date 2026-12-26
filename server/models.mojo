"""Typed DTOs and domain models shared across SQLite, solvers, and HTTP JSON."""

from std.collections import List
from moqlite import sql_attr
from perno.spi import Send, Sync


@fieldwise_init
struct CapacitorRecord(Copyable, Defaultable, Deinitable, Movable, Send, Sync):
    """Validated capacitor record from CSV/XLSX upload or sample DB."""

    var serial: String
    var capacitance: Float64
    var deviation: Int64

    def __init__(out self):
        self.serial = String()
        self.capacitance = 0.0
        self.deviation = 0

    def __init__(out self, *, copy: Self):
        self.serial = copy.serial.copy()
        self.capacitance = copy.capacitance
        self.deviation = copy.deviation


@fieldwise_init
struct CapacitorRow(Copyable, Defaultable, Deinitable, Movable, Send, Sync):
    """Database row for a capacitor belonging to a bank tab."""

    var id: Int64
    var row_index: Int64
    var serial: String
    var capacitance: Float64
    var deviation: Int64
    var slot_position: Optional[Int64]

    def __init__(out self):
        self.id = 0
        self.row_index = 0
        self.serial = String()
        self.capacitance = 0.0
        self.deviation = 0
        self.slot_position = None

    def __init__(out self, *, copy: Self):
        self.id = copy.id
        self.row_index = copy.row_index
        self.serial = copy.serial.copy()
        self.capacitance = copy.capacitance
        self.deviation = copy.deviation
        self.slot_position = copy.slot_position


@fieldwise_init
struct BankTab(Copyable, Defaultable, Deinitable, Movable, Send, Sync):
    """Serialized capacitor bank tab matching the web UI JSON schema."""

    var tab_id: String
    var title: String
    var voltage_kv: Int64
    var series: Int64
    var parallel: Int64
    var source_filename: String
    var solver_used: String
    var last_solve_ms: Optional[Float64]
    var last_fitness: Optional[Float64]

    @__annotation(sql_attr.skip)
    var capacitors: List[CapacitorRow]

    def __init__(out self):
        self.tab_id = String()
        self.title = String()
        self.voltage_kv = 115
        self.series = 6
        self.parallel = 9
        self.source_filename = String()
        self.solver_used = String()
        self.last_solve_ms = None
        self.last_fitness = None
        self.capacitors = List[CapacitorRow]()

    def __init__(out self, *, copy: Self):
        self.tab_id = copy.tab_id.copy()
        self.title = copy.title.copy()
        self.voltage_kv = copy.voltage_kv
        self.series = copy.series
        self.parallel = copy.parallel
        self.source_filename = copy.source_filename.copy()
        self.solver_used = copy.solver_used.copy()
        self.last_solve_ms = copy.last_solve_ms
        self.last_fitness = copy.last_fitness
        self.capacitors = copy.capacitors.copy()


@fieldwise_init
struct SolverInfo(Copyable, Defaultable, Deinitable, Movable, Send, Sync):
    """Metadata describing an available solver, sorted fastest -> slowest."""

    var id: String
    var name: String
    var speed_rank: Int64
    var speed_bars: Int64
    var speed_label: String
    var speed_tier: String
    var description: String

    def __init__(out self):
        self.id = String()
        self.name = String()
        self.speed_rank = 0
        self.speed_bars = 0
        self.speed_label = String()
        self.speed_tier = String()
        self.description = String()

    def __init__(out self, *, copy: Self):
        self.id = copy.id.copy()
        self.name = copy.name.copy()
        self.speed_rank = copy.speed_rank
        self.speed_bars = copy.speed_bars
        self.speed_label = copy.speed_label.copy()
        self.speed_tier = copy.speed_tier.copy()
        self.description = copy.description.copy()


# --- Request DTOs ---


@fieldwise_init
struct CreateTabReq(Copyable, Defaultable, Deinitable, Movable):
    var title: Optional[String]
    var voltage_kv: Optional[Int64]
    var series: Optional[Int64]
    var parallel: Optional[Int64]

    def __init__(out self):
        self.title = None
        self.voltage_kv = None
        self.series = None
        self.parallel = None

    def __init__(out self, *, copy: Self):
        self.title = copy.title.copy()
        self.voltage_kv = copy.voltage_kv
        self.series = copy.series
        self.parallel = copy.parallel


@fieldwise_init
struct PatchTabReq(Copyable, Defaultable, Deinitable, Movable):
    var title: Optional[String]
    var voltage_kv: Optional[Int64]
    var series: Optional[Int64]
    var parallel: Optional[Int64]

    def __init__(out self):
        self.title = None
        self.voltage_kv = None
        self.series = None
        self.parallel = None

    def __init__(out self, *, copy: Self):
        self.title = copy.title.copy()
        self.voltage_kv = copy.voltage_kv
        self.series = copy.series
        self.parallel = copy.parallel


@fieldwise_init
struct UploadReq(Copyable, Defaultable, Deinitable, Movable):
    var filename: String
    var content_base64: String

    def __init__(out self):
        self.filename = String()
        self.content_base64 = String()

    def __init__(out self, *, copy: Self):
        self.filename = copy.filename.copy()
        self.content_base64 = copy.content_base64.copy()


@fieldwise_init
struct SolveReq(Copyable, Defaultable, Deinitable, Movable):
    var solver_id: Optional[String]
    var seed: Optional[Int64]

    def __init__(out self):
        self.solver_id = None
        self.seed = None

    def __init__(out self, *, copy: Self):
        self.solver_id = copy.solver_id.copy()
        self.seed = copy.seed


@fieldwise_init
struct PlaceReq(Copyable, Defaultable, Deinitable, Movable):
    var cap_id: Int64
    var slot_position: Int64

    def __init__(out self):
        self.cap_id = 0
        self.slot_position = 0


@fieldwise_init
struct RemoveReq(Copyable, Defaultable, Deinitable, Movable):
    var cap_id: Optional[Int64]
    var slot_position: Optional[Int64]

    def __init__(out self):
        self.cap_id = None
        self.slot_position = None


@fieldwise_init
struct SwapReq(Copyable, Defaultable, Deinitable, Movable):
    var cap_id_a: Int64
    var cap_id_b: Int64

    def __init__(out self):
        self.cap_id_a = 0
        self.cap_id_b = 0


# --- Response DTOs ---


@fieldwise_init
struct HealthResp(Copyable, Defaultable, Deinitable, Movable):
    var status: String
    var active_users: Int64
    var max_users: Int64

    def __init__(out self):
        self.status = String("ok")
        self.active_users = 0
        self.max_users = 0

    def __init__(out self, *, copy: Self):
        self.status = copy.status.copy()
        self.active_users = copy.active_users
        self.max_users = copy.max_users


@fieldwise_init
struct StateResp(Copyable, Defaultable, Deinitable, Movable):
    var session_id: String
    var active_users: Int64
    var max_users: Int64
    var max_tabs: Int64
    var solve_timeout_s: Float64
    var required_columns: List[String]
    var solvers: List[SolverInfo]
    var tabs: List[BankTab]

    def __init__(out self):
        self.session_id = String()
        self.active_users = 0
        self.max_users = 0
        self.max_tabs = 10
        self.solve_timeout_s = 60.0
        self.required_columns = List[String]()
        self.solvers = List[SolverInfo]()
        self.tabs = List[BankTab]()

    def __init__(out self, *, copy: Self):
        self.session_id = copy.session_id.copy()
        self.active_users = copy.active_users
        self.max_users = copy.max_users
        self.max_tabs = copy.max_tabs
        self.solve_timeout_s = copy.solve_timeout_s
        self.required_columns = copy.required_columns.copy()
        self.solvers = copy.solvers.copy()
        self.tabs = copy.tabs.copy()


@fieldwise_init
struct HeartbeatResp(Copyable, Defaultable, Deinitable, Movable):
    var session_id: String
    var active_users: Int64
    var max_users: Int64

    def __init__(out self):
        self.session_id = String()
        self.active_users = 0
        self.max_users = 0

    def __init__(out self, *, copy: Self):
        self.session_id = copy.session_id.copy()
        self.active_users = copy.active_users
        self.max_users = copy.max_users


@fieldwise_init
struct DisconnectResp(Copyable, Defaultable, Deinitable, Movable):
    var released: Bool

    def __init__(out self):
        self.released = True


@fieldwise_init
struct TabResp(Copyable, Defaultable, Deinitable, Movable):
    var tab: BankTab

    def __init__(out self):
        self.tab = BankTab()

    def __init__(out self, *, copy: Self):
        self.tab = copy.tab.copy()


@fieldwise_init
struct TabsResp(Copyable, Defaultable, Deinitable, Movable):
    var tabs: List[BankTab]

    def __init__(out self):
        self.tabs = List[BankTab]()

    def __init__(out self, *, copy: Self):
        self.tabs = copy.tabs.copy()


@fieldwise_init
struct UploadResp(Copyable, Defaultable, Deinitable, Movable):
    var tab: BankTab
    var uploaded_count: Int64

    def __init__(out self):
        self.tab = BankTab()
        self.uploaded_count = 0

    def __init__(out self, *, copy: Self):
        self.tab = copy.tab.copy()
        self.uploaded_count = copy.uploaded_count


@fieldwise_init
struct SolveResp(Copyable, Defaultable, Deinitable, Movable):
    var tab: BankTab
    var fitness: Float64
    var solve_ms: Float64
    var solver_id: String

    def __init__(out self):
        self.tab = BankTab()
        self.fitness = 0.0
        self.solve_ms = 0.0
        self.solver_id = String()

    def __init__(out self, *, copy: Self):
        self.tab = copy.tab.copy()
        self.fitness = copy.fitness
        self.solve_ms = copy.solve_ms
        self.solver_id = copy.solver_id.copy()


@fieldwise_init
struct ErrorResp(Copyable, Defaultable, Deinitable, Movable):
    var error: String

    def __init__(out self):
        self.error = String()

    def __init__(out self, *, copy: Self):
        self.error = copy.error.copy()


@fieldwise_init
struct ValidationErrorResp(Copyable, Defaultable, Deinitable, Movable):
    var error: String
    var details: List[String]

    def __init__(out self):
        self.error = String()
        self.details = List[String]()

    def __init__(out self, *, copy: Self):
        self.error = copy.error.copy()
        self.details = copy.details.copy()


@fieldwise_init
struct TooManyErrorResp(Copyable, Defaultable, Deinitable, Movable):
    var error: String
    var code: String
    var active_users: Int64
    var max_users: Int64

    def __init__(out self):
        self.error = String()
        self.code = String("TOO_MANY_CONNECTIONS")
        self.active_users = 0
        self.max_users = 0

    def __init__(out self, *, copy: Self):
        self.error = copy.error.copy()
        self.code = copy.code.copy()
        self.active_users = copy.active_users
        self.max_users = copy.max_users


@fieldwise_init
struct TimeoutErrorResp(Copyable, Defaultable, Deinitable, Movable):
    var error: String
    var code: String

    def __init__(out self):
        self.error = String()
        self.code = String("SOLVER_TIMEOUT")

    def __init__(out self, *, copy: Self):
        self.error = copy.error.copy()
        self.code = copy.code.copy()
