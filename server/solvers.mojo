"""Pure-Mojo solver catalog and off-reactor execution with TimeoutStopGuard."""

from std.atomic import Atomic, Ordering
from std.collections import List, Span
from std.memory import MutOpaquePointer, MutPointer, Pointer
from std.sys import inlined_assembly

from perno import Duration, StopSource, StopToken, TimeoutStopGuard
from perno.spi import Io, StopCallbackNode, WorkerHandle

from mojo_solver.core import (
    BankConfig,
    run_fast_solver,
    run_ga,
    solve_residual_balance,
)
from server.models import CapacitorRow, SolverInfo

comptime DEFAULT_SOLVE_TIMEOUT_SECONDS: Float64 = 60.0

comptime SOLVE_OK: UInt8 = 0
comptime SOLVE_BAD_REQUEST: UInt8 = 1
comptime SOLVE_TIMEOUT: UInt8 = 2
comptime SOLVE_ERROR: UInt8 = 3


def solver_catalog() -> List[SolverInfo]:
    """Return all native Mojo solvers ordered fastest -> slowest."""
    var cat = List[SolverInfo](capacity=3)
    cat.append(
        SolverInfo(
            id=String("mojo_residual"),
            name=String("Mojo Residual Balancer"),
            speed_rank=1,
            speed_bars=5,
            speed_label=String("Instant (~0.04 ms)"),
            speed_tier=String("instant"),
            description=String(
                "Native Mojo in-process: algebraic max-min residual matching +"
                " binary-searched pool swaps + phase A/B/C reciprocal balancing."
            ),
        )
    )
    cat.append(
        SolverInfo(
            id=String("mojo_fast"),
            name=String("Mojo Local Search 2-Opt"),
            speed_rank=2,
            speed_bars=4,
            speed_label=String("Ultra Fast (~1.5 ms)"),
            speed_tier=String("ultra"),
            description=String(
                "Native Mojo in-process: greedy LPT initialization +"
                " exhaustive incremental 2-opt inter-group swaps and pool replacements."
            ),
        )
    )
    cat.append(
        SolverInfo(
            id=String("mojo_ga"),
            name=String("Mojo Genetic Algorithm"),
            speed_rank=3,
            speed_bars=3,
            speed_label=String("Fast (~0.3 s)"),
            speed_tier=String("fast"),
            description=String(
                "Native Mojo in-process: compiled SIMD genetic algorithm"
                " (1,000 pop x 500 iters)."
            ),
        )
    )
    return cat^


@fieldwise_init
struct SolveOutcome(Copyable, Defaultable, Deinitable, Movable):
    """Outcome of running a solver off-reactor."""

    var status: UInt8
    var ordered_row_indices: List[Int64]
    var fitness: Float64
    var solve_ms: Float64
    var error_message: String

    def __init__(out self):
        self.status = SOLVE_OK
        self.ordered_row_indices = List[Int64]()
        self.fitness = 0.0
        self.solve_ms = 0.0
        self.error_message = String()

    def __init__(out self, *, copy: Self):
        self.status = copy.status
        self.ordered_row_indices = copy.ordered_row_indices.copy()
        self.fitness = copy.fitness
        self.solve_ms = copy.solve_ms
        self.error_message = copy.error_message.copy()


@inline(.always)
def _memory_pin(ptr: MutOpaquePointer[MutUnsafeUntrackedOrigin]):
    inlined_assembly[
        "", NoneType, constraints="r,~{memory}", has_side_effect=True
    ](ptr)


def _on_solve_stop(
    raw: MutOpaquePointer[MutUnsafeUntrackedOrigin], mut worker: WorkerHandle
):
    _ = worker
    var flag_ptr = raw.unsafe_bitcast[Atomic[UInt8]]()
    flag_ptr[].store[ordering=Ordering.release](1)


struct _SolveWorkReq(Movable):
    var solver_kind: UInt8  # 0 = residual, 1 = fast, 2 = ga
    var caps_ptr: MutPointer[List[Float64], MutUnsafeUntrackedOrigin]
    var config: BankConfig
    var seed: UInt64
    var stop_flag: MutPointer[Atomic[UInt8], MutUnsafeUntrackedOrigin]
    var out_indices: List[Int32]
    var out_fitness: Float64
    var out_ms: Float64

    def __init__(
        out self,
        solver_kind: UInt8,
        caps_ptr: MutPointer[List[Float64], MutUnsafeUntrackedOrigin],
        config: BankConfig,
        seed: UInt64,
        stop_flag: MutPointer[Atomic[UInt8], MutUnsafeUntrackedOrigin],
    ):
        self.solver_kind = solver_kind
        self.caps_ptr = caps_ptr
        self.config = config
        self.seed = seed
        self.stop_flag = stop_flag
        self.out_indices = List[Int32]()
        self.out_fitness = 0.0
        self.out_ms = 0.0


def _solve_work_fn(raw: MutOpaquePointer[MutUnsafeUntrackedOrigin]) -> Int32:
    var r = raw.unsafe_bitcast[_SolveWorkReq]()
    if r[].stop_flag[].load[ordering=Ordering.acquire]() != 0:
        return Int32(0)
    var stop_opt = Optional[MutPointer[Atomic[UInt8], MutUnsafeUntrackedOrigin]](
        r[].stop_flag
    )
    if r[].solver_kind == 0:
        var res = solve_residual_balance(r[].caps_ptr[], r[].config)
        r[].out_fitness = res.fitness
        r[].out_ms = Float64(res.solve_ns) / 1_000_000.0
        r[].out_indices = res.genoma.copy()
    elif r[].solver_kind == 1:
        var res = run_fast_solver(
            r[].caps_ptr[], r[].config, 64, r[].seed, False, stop_opt
        )
        r[].out_fitness = res.best_fitness
        r[].out_ms = res.solve_seconds * 1000.0
        r[].out_indices = res.best_genoma.copy()
    else:
        var res = run_ga(
            r[].caps_ptr[], r[].config, 1000, 500, r[].seed, False, stop_opt
        )
        r[].out_fitness = res.best_fitness
        r[].out_ms = res.solve_seconds * 1000.0
        r[].out_indices = res.best_genoma.copy()
    return Int32(0)


def run_solver_async[
    I: Io
](
    mut io: I,
    solver_id: StringSpan,
    capacitors: Span[CapacitorRow, _],
    series: Int,
    parallel: Int,
    seed: UInt64 = 42,
    timeout_seconds: Float64 = DEFAULT_SOLVE_TIMEOUT_SECONDS,
    outer_stop: StopToken = StopToken(),
) -> SolveOutcome:
    """Validate inputs and run the chosen Mojo solver off-reactor with timeout."""
    var solver_kind: UInt8
    if solver_id == "mojo_residual":
        solver_kind = 0
    elif solver_id == "mojo_fast":
        solver_kind = 1
    elif solver_id == "mojo_ga":
        solver_kind = 2
    else:
        return SolveOutcome(
            status=SOLVE_BAD_REQUEST,
            ordered_row_indices=List[Int64](),
            fitness=0.0,
            solve_ms=0.0,
            error_message=String("Unknown solver_id: '", solver_id, "'"),
        )

    if series < 1 or parallel < 1:
        return SolveOutcome(
            status=SOLVE_BAD_REQUEST,
            ordered_row_indices=List[Int64](),
            fitness=0.0,
            solve_ms=0.0,
            error_message=String("Series and parallel must be >= 1."),
        )

    var needed = 3 * series * parallel
    if len(capacitors) < needed:
        return SolveOutcome(
            status=SOLVE_BAD_REQUEST,
            ordered_row_indices=List[Int64](),
            fitness=0.0,
            solve_ms=0.0,
            error_message=String(
                "Bank requires 3 x ",
                series,
                " x ",
                parallel,
                " = ",
                needed,
                " capacitors, but only ",
                len(capacitors),
                " uploaded.",
            ),
        )

    var caps_float = List[Float64](capacity=len(capacitors))
    for i in range(len(capacitors)):
        caps_float.append(capacitors[i].capacitance)

    var stop_flag = Atomic[UInt8](0)
    var stop_flag_ptr = Pointer(to=stop_flag).unsafe_origin_cast[
        MutUnsafeUntrackedOrigin
    ]()
    var flag_opaque = stop_flag_ptr.unsafe_bitcast[NoneType]()
    var stop_node = StopCallbackNode(_on_solve_stop, flag_opaque)

    var timeout_guard = TimeoutStopGuard()
    var timeout_ms = Int64(timeout_seconds * 1000.0)
    if timeout_ms < 1:
        timeout_ms = 1
    _ = timeout_guard.arm(
        io.worker(), Duration.ms(UInt64(timeout_ms)), outer_stop
    )
    var combined_tok = timeout_guard.token()

    var stop_armed = False
    if combined_tok.stop_possible():
        var snode_ptr = Pointer(to=stop_node).unsafe_origin_cast[
            MutUnsafeUntrackedOrigin
        ]()
        if not combined_tok.register_callback(snode_ptr, io.worker()):
            timeout_guard.disarm(io.worker())
            _ = stop_node
            return SolveOutcome(
                status=SOLVE_TIMEOUT,
                ordered_row_indices=List[Int64](),
                fitness=0.0,
                solve_ms=0.0,
                error_message=String(
                    "Solver '",
                    solver_id,
                    "' timed out after ",
                    timeout_seconds,
                    " seconds.",
                ),
            )
        stop_armed = True

    var config = BankConfig(series, parallel)
    var req = _SolveWorkReq(
        solver_kind=solver_kind,
        caps_ptr=Pointer(to=caps_float).unsafe_origin_cast[
            MutUnsafeUntrackedOrigin
        ](),
        config=config,
        seed=seed,
        stop_flag=stop_flag_ptr,
    )
    var req_ptr = (
        Pointer(to=req)
        .unsafe_bitcast[NoneType]()
        .unsafe_origin_cast[MutUnsafeUntrackedOrigin]()
    )

    var io_failed = False
    var io_err_msg = String()
    _memory_pin(flag_opaque)
    _memory_pin(req_ptr)
    try:
        _ = io.io_blocking(_solve_work_fn, req_ptr)
    except e:
        io_failed = True
        io_err_msg = String(e)
    _memory_pin(req_ptr)
    _ = caps_float

    if stop_armed:
        combined_tok.unregister_callback(
            Pointer(to=stop_node).unsafe_origin_cast[MutUnsafeUntrackedOrigin]()
        )
    timeout_guard.disarm(io.worker())
    _memory_pin(flag_opaque)
    _ = stop_node

    if stop_flag.load[ordering=Ordering.acquire]() != 0:
        return SolveOutcome(
            status=SOLVE_TIMEOUT,
            ordered_row_indices=List[Int64](),
            fitness=0.0,
            solve_ms=0.0,
            error_message=String(
                "Solver '",
                solver_id,
                "' timed out after ",
                timeout_seconds,
                " seconds. Try a faster Mojo solver.",
            ),
        )
    if io_failed:
        return SolveOutcome(
            status=SOLVE_ERROR,
            ordered_row_indices=List[Int64](),
            fitness=0.0,
            solve_ms=0.0,
            error_message=String("Solver execution failed: ", io_err_msg),
        )

    var ordered_row_indices = List[Int64](capacity=len(req.out_indices))
    for i in range(len(req.out_indices)):
        var local_idx = Int(req.out_indices[i])
        ordered_row_indices.append(capacitors[local_idx].row_index)

    return SolveOutcome(
        status=SOLVE_OK,
        ordered_row_indices=ordered_row_indices^,
        fitness=req.out_fitness,
        solve_ms=req.out_ms,
        error_message=String(),
    )
