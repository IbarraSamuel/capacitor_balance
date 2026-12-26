"""Ultra-fast pure-Mojo CLI residual-balancing solver for 3-phase Capacitor Balance.

Uses `moqlite` for SQLite loading and `mojo_solver.core` for shared algorithms.
"""

from std.collections import Array
from std.sys import argv
from std.time import perf_counter

from moqlite import Database, OpenOptions

from mojo_solver.core import (
    DEFAULT_PARALLEL,
    DEFAULT_SERIES,
    NUM_PHASES,
    BankConfig,
    solve_residual_balance,
)


@fieldwise_init
struct _RawCapRow(Copyable, Movable):
    var serial: Optional[String]
    var cap: Optional[Float64]
    var dev: Optional[Int64]


@fieldwise_init
struct CapacitorData(Movable):
    """Flat struct-of-arrays storage for valid capacitors from SQLite."""

    var db_indices: List[Int]
    var serials: List[String]
    var caps: List[Float64]
    var deviations: List[Int]


def load_capacitors(db_path: String) raises -> CapacitorData:
    """Load valid (non-NULL capacitance) capacitors using `moqlite`."""
    var db = Database.open(db_path, OpenOptions.read_only_defaults())
    var rows = db.query_all[_RawCapRow](
        'SELECT "N° DE SERIE", "CAPACITANCIA ", "CAP. DESVIACION "'
        " FROM capacitors"
    )
    db^.close()

    var db_indices = List[Int](capacity=len(rows))
    var serials = List[String](capacity=len(rows))
    var caps = List[Float64](capacity=len(rows))
    var deviations = List[Int](capacity=len(rows))

    for row_idx in range(len(rows)):
        if case .some(cap_val) = rows[row_idx].cap:
            var serial = String()
            if case .some(ref s) = rows[row_idx].serial:
                serial = s.copy()
            var dev = 0
            if case .some(d) = rows[row_idx].dev:
                dev = Int(d)
            db_indices.append(row_idx)
            serials.append(serial^)
            caps.append(cap_val)
            deviations.append(dev)

    return CapacitorData(
        db_indices=db_indices^,
        serials=serials^,
        caps=caps^,
        deviations=deviations^,
    )


def save_results_csv(
    out_path: String,
    data: CapacitorData,
    genoma: List[Int32],
    config: BankConfig,
) raises:
    """Write the ordered 3-phase (A, B, C) capacitor bank solution to CSV."""
    var phase_names: Array[StaticString, NUM_PHASES] = ["A", "B", "C"]
    var lines = String(
        "position,phase,series_group,parallel_slot,db_idx,serial,capacitance,deviation\n"
    )
    for pos in range(config.genoma_length):
        var c = Int(genoma[pos])
        var group = pos // config.caps_per_group
        var phase = group // config.groups_per_phase
        var series_group = group % config.groups_per_phase
        var slot = pos % config.caps_per_group
        lines += (
            String(pos)
            + ","
            + String(phase_names[phase])
            + ","
            + String(series_group)
            + ","
            + String(slot)
            + ","
            + String(data.db_indices[c])
            + ","
            + data.serials[c]
            + ","
            + String(data.caps[c])
            + ","
            + String(data.deviations[c])
            + "\n"
        )
    with open(out_path, "w") as f:
        f.write(lines)


def main() raises:
    var args = argv()
    var db_path = String("data/capacitors.db")
    var out_path = String("mojo_solver/residual_results.csv")
    var series = DEFAULT_SERIES
    var parallel = DEFAULT_PARALLEL
    var bench_iters = 1

    var i = 1
    while i < len(args):
        var arg = String(args[i])
        if arg == "--series" and i + 1 < len(args):
            series = Int(String(args[i + 1]))
            i += 2
        elif arg == "--parallel" and i + 1 < len(args):
            parallel = Int(String(args[i + 1]))
            i += 2
        elif arg == "--db" and i + 1 < len(args):
            db_path = String(args[i + 1])
            i += 2
        elif arg == "--out" and i + 1 < len(args):
            out_path = String(args[i + 1])
            i += 2
        elif arg == "--bench" and i + 1 < len(args):
            bench_iters = Int(String(args[i + 1]))
            i += 2
        else:
            i += 1

    if series < 1 or parallel < 1:
        raise Error("Both --series and --parallel must be >= 1")

    var config = BankConfig(series, parallel)
    var wall_t0 = perf_counter()
    var data = load_capacitors(db_path)

    if config.genoma_length > len(data.caps):
        raise Error(
            "Requested 3 * "
            + String(series)
            + " * "
            + String(parallel)
            + " = "
            + String(config.genoma_length)
            + " capacitors, but database only has "
            + String(len(data.caps))
            + " valid rows"
        )

    var result = solve_residual_balance(data.caps, config)
    if bench_iters > 1:
        var best_ns = result.solve_ns
        var sum_ns = result.solve_ns
        for _ in range(1, bench_iters):
            var r = solve_residual_balance(data.caps, config)
            sum_ns += r.solve_ns
            if r.solve_ns < best_ns:
                best_ns = r.solve_ns
            result = r^
        print(
            "bench_iters="
            + String(bench_iters)
            + " mean_us="
            + String(Float64(sum_ns) / Float64(bench_iters) / 1000.0)
            + " min_us="
            + String(Float64(best_ns) / 1000.0)
        )

    save_results_csv(out_path, data, result.genoma, config)
    var wall_elapsed = perf_counter() - wall_t0

    print(
        "mode=residual"
        + " bank=3x"
        + String(series)
        + "x"
        + String(parallel)
        + "("
        + String(config.genoma_length)
        + ")"
        + " best_fit="
        + String(result.fitness)
        + " par_std="
        + String(result.par_std)
        + " phase_std="
        + String(result.phase_std)
        + " solve_us="
        + String(Float64(result.solve_ns) / 1000.0)
        + " wall_ms="
        + String(wall_elapsed * 1000.0)
        + " moves="
        + String(result.moves)
    )
