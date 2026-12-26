# Capacitor Balance

A **100% pure-Mojo** 3-phase (**A, B, C**) series-parallel HV capacitor bank balancer powered by:

- **[`perno`](https://github.com/IbarraSamuel/perno) (`v1.3.2`) + [`perno-web`](https://github.com/IbarraSamuel/perno-web) (`v1.3.3`)** — multi-shard async HTTP/1.1 & HTTP/2 server, typed JSON, compression, cookies, OpenAPI 3.1, Prometheus metrics, and off-reactor `io_blocking` execution.
- **[`moqlite`](https://github.com/IbarraSamuel/moqlite) + `moqlite-perno` (`v1.3.0`)** — zero-`dlsym`-overhead SQLite3 FFI and WAL-optimized async connection pool (`AsyncPool`) with cooperative cancellation.
- **[`moud`](https://github.com/IbarraSamuel/moud) (`1.3.0`)** — compile-time-verified HTML5 views (dynamic HTTP 503 page and print-ready 3-phase bank placement report).

Given measured capacitances in `data/capacitors.db`, this project selects and arranges **`3 × series × parallel` distinct capacitors** across **3 phases (A, B, C)** (default: **3 phases × 6 series groups × 9 parallel capacitors = 162 units**) so that all parallel groups share capacitance evenly and all three phases achieve near-zero phase-to-phase unbalance.

There is **zero Python code or Python helper** in this repository—CSV parsing, ZIP/DEFLATE/OOXML `.xlsx` reading and template generation, SQLite persistence, optimization solvers, HTML report rendering, and the web server all compile directly into native Mojo `1.3.0` binaries.

![HV Capacitor Bank Balancer Web UI](docs/web_visualizer.png)
*Interactive 3-phase (A, B, C) HV Capacitor Bank Balancer web UI — see [Using the Web Visualizer & Pure-Mojo Server](#using-the-web-visualizer--pure-mojo-server) for how it works and how to launch it.*

## Project Layout

```text
capacitor_balance/
├── data/
│   └── capacitors.db           # Sample SQLite database of measured capacitors (321 valid rows)
├── mojo_solver/
│   ├── __init__.mojo           # Package re-exports for core solver types & algorithms
│   ├── core.mojo               # Shared Mojo solver algorithms (no main, cooperative stop_flag)
│   ├── solver.mojo             # Standalone CLI solver (--mode fast | --mode ga) via moqlite
│   └── residual_solver.mojo    # Standalone CLI sub-millisecond residual solver via moqlite
├── server/
│   ├── __init__.mojo           # Pure-Mojo server package
│   ├── models.mojo             # Typed SQLite + JSON request/response DTOs
│   ├── parser.mojo             # Pure-Mojo RFC 4180 CSV & ZIP/DEFLATE/OOXML .xlsx parser/builder
│   ├── db.mojo                 # Async WAL SQLite store (moqlite_perno.AsyncPool)
│   ├── solvers.mojo            # Speed-ranked solver catalog & off-reactor io_blocking runner
│   ├── views.mojo              # Compile-time-verified moud HTML views (503 & printable report)
│   ├── app.mojo                # perno-web router, REST handlers, OpenAPI 3.1 & cookies
│   └── main.mojo               # CLI entrypoint & graceful shutdown lifecycle
├── visualizer/
│   └── index.html              # Interactive multi-tab 3-phase HV bank web UI
├── tests/
│   ├── test_parser.mojo        # CSV/XLSX parser, validator, sharedStrings & round-trip tests
│   ├── test_db.mojo            # AsyncPool, sessions, TTL, concurrency cap & tab CRUD tests
│   └── test_api.mojo           # Loopback HTTP end-to-end API & moud XSS/503 tests
├── docs/
│   └── web_visualizer.png      # Web UI screenshot shown in this README
├── DESIGN.md                   # Architecture & algorithm evolution (Stages 1–5)
├── BENCHMARK.md                # Timing & accuracy results (Mojo + historical Python baseline)
├── pixi.toml                   # Mojo 1.3.0 & ecosystem dependencies, build & test tasks
└── pixi.lock                   # Locked dependency graph
```

## What the Solver Optimizes

For an ordered selection of 162 capacitors:

1. **Parallel reduction** (18 groups of 9 capacitors): $P_g = \sum_{k=0}^{8} C_{9g+k}$, with sample standard deviation $\sigma_{\text{parallel}}$ (`ddof=1`).
2. **Series reduction** (3 phases A, B, C of 6 groups each): $S_p = \left(\sum_{s=0}^{5} \frac{1}{P_{6p+s}}\right)^{-1}$, with sample standard deviation $\sigma_{\text{phase}}$ (`ddof=1`).
3. **Fitness to minimize**: $F = 20 \cdot \sigma_{\text{phase}} + \sigma_{\text{parallel}}$.

A fitness of `0.0` means every parallel group has the exact same total capacitance and all three phases (A, B, C) have identical equivalent capacitance.

---

## Prerequisites & Setup

- [`pixi`](https://pixi.sh/) (installs pinned **`mojo == 1.3.0`**, `libsqlite >= 3.40`, `perno`, `perno-web`, `moqlite`, `moqlite-perno`, and `moud` automatically).

```bash
# Install Mojo 1.3.0 and all pure-Mojo dependencies
pixi install

# Build all native release binaries (-O3 --Werror)
pixi run build-all

# Run the pure-Mojo test suite (--Werror)
pixi run test
```

### Pixi Tasks

| Task | Command |
|---|---|
| `pixi run build-server` | Builds `build/capacitor-balance-server` (`-O3 --Werror`) |
| `pixi run build-solver` | Builds `build/solver` (`-O3 --Werror`) |
| `pixi run build-residual` | Builds `build/residual_solver` (`-O3 --Werror`) |
| `pixi run build-all` | Builds all three native binaries |
| `pixi run serve` | Runs `server/main.mojo` directly via `mojo run --Werror` |
| `pixi run test-parser` | Runs `tests/test_parser.mojo` |
| `pixi run test-db` | Runs `tests/test_db.mojo` |
| `pixi run test-api` | Runs `tests/test_api.mojo` |
| `pixi run test` | Runs all three test suites |
| `pixi run format` | Formats `mojo_solver/`, `server/`, and `tests/` with `mojo format` |

---

## Using the Standalone CLI Solvers

Both CLI binaries load `data/capacitors.db` through `moqlite` and import shared algorithms from `mojo_solver/core.mojo`.

### Run

```bash
# Microsecond residual-balancing solver (~20–52 µs solve, exact balance across phases A, B, C)
./build/residual_solver
./build/residual_solver --series 4 --parallel 5
./build/residual_solver --bench 1000

# Fast local-search solver (achieves exact 0.0 fitness in a few ms)
./build/solver --mode fast
./build/solver --mode fast --series 10 --parallel 10

# Genetic algorithm mode (1,000 × 500 SIMD GA)
./build/solver --mode ga --series 6 --parallel 9 --seed 42
```

### CLI Options

| Flag | Applies To | Default | Description |
|---|---|---|---|
| `--series <int>` | `solver`, `residual_solver` | `6` | Series-connected parallel groups per phase (3 phases fixed → `3 × series` groups) |
| `--parallel <int>` | `solver`, `residual_solver` | `9` | Capacitors in parallel per group (`3 × series × parallel` total capacitors) |
| `--mode <fast\|ga>` | `solver` | `fast` | `fast`: greedy LPT + 2-opt swap & pool replacement; `ga`: genetic algorithm |
| `--iterations <int>` | `solver` (`ga`) | `500` | Number of GA iterations |
| `--generation-length <int>` | `solver` (`ga`) | `1000` | Population size per generation |
| `--bench <int>` | `residual_solver` | `1` | Repeat pure solve N times and print mean/min microseconds |
| `--db <path>` | `solver`, `residual_solver` | `data/capacitors.db` | Path to the SQLite database containing the `capacitors` table |
| `--out <path>` | `solver`, `residual_solver` | `mojo_solver/*_results.csv` | Destination CSV path for the ordered arrangement |
| `--seed <int>` | `solver` | `42` | Random seed for reproducible runs |
| `--verbose` | `solver` | off | Print per-iteration / per-restart fitness progress |

### Output Format (`mojo_results.csv`)

Each row assigns one physical capacitor to its exact slot in the bank:

```csv
position,phase,series_group,parallel_slot,db_idx,serial,capacitance,deviation
0,A,0,0,104,502143701-10-0089,1.023,4
```

- `phase`: `A`, `B`, `C`
- `series_group`: `0..5` (6 series-connected parallel groups per phase)
- `parallel_slot`: `0..8` (9 parallel capacitors per group)

---

## Using the Web Visualizer & Pure-Mojo Server

The web server (`server/main.mojo`) is built directly on `perno-web` (multi-shard HTTP/1.1 & HTTP/2), `moqlite-perno` (WAL-mode async SQLite `AsyncPool`), and `moud` (compile-time-verified HTML views).

### Start the Server

```bash
# Release binary (recommended)
pixi run build-server
./build/capacitor-balance-server --host 127.0.0.1 --port 8080

# Or run from source
pixi run serve
```

Then open **<http://127.0.0.1:8080>** in your browser.

### Server CLI Flags

| Flag | Default | Description |
|---|---|---|
| `--host <ip>` | `127.0.0.1` | Bind address (`localhost` is normalized to `127.0.0.1`) |
| `--port <int>` | `8080` | Bind port |
| `--db <path>` | `server/app_state.db` | Runtime SQLite state database path |
| `--sample-db <path>` | `data/capacitors.db` | Sample capacitor SQLite DB loaded into memory at startup |
| `--ui <path>` | `visualizer/index.html` | Path to the single-file web UI HTML |
| `--max-users <int>` | `50` | Maximum concurrent user sessions (excess users receive HTTP `503`) |
| `--session-timeout <float>` | `60` | Idle user session TTL in seconds |
| `--solve-timeout <float>` | `60` | Maximum off-reactor solver execution time in seconds |

### Key Endpoints

| Method | Path | Purpose |
|---|---|---|
| `GET` | `/`, `/index.html` | Interactive web UI (issues `cb_session` cookie; dynamic `moud` `503` page at capacity) |
| `GET` | `/api/health` | Health check with live `active_users` / `max_users` |
| `GET` | `/api/state` | Session metadata, solver catalog, and all bank tabs |
| `GET` | `/api/template.csv` | Downloadable pure-Mojo CSV template |
| `GET` | `/api/template.xlsx` | Downloadable pure-Mojo OOXML `.xlsx` template |
| `GET` | `/api/tabs/{tab_id}/report` | Printable, XSS-safe **`moud`** 3-phase engineering & wiring placement report |
| `GET` | `/openapi.json` | Auto-generated OpenAPI 3.1.0 specification |
| `GET` | `/metrics` | Prometheus metrics exposition (`MetricsLayer`) |
| `POST` | `/api/session/heartbeat` | Refresh active session TTL |
| `POST` | `/api/session/disconnect` | Release session slot immediately (supports `navigator.sendBeacon` `text/plain`) |
| `POST` | `/api/tabs` | Create a new bank tab (max 10 per session) |
| `PATCH` | `/api/tabs/{tab_id}` | Update tab title, voltage class, or `S`/`P` dimensions |
| `DELETE` | `/api/tabs/{tab_id}` | Delete a bank tab |
| `POST` | `/api/tabs/{tab_id}/upload` | Strict CSV/XLSX upload (accepts Base64 JSON **or** `multipart/form-data`) |
| `POST` | `/api/tabs/{tab_id}/sample` | Load sample capacitor inventory from `data/capacitors.db` into stock |
| `POST` | `/api/tabs/{tab_id}/solve` | Run selected Mojo solver off-reactor with `TimeoutStopGuard` cancellation |
| `POST` | `/api/tabs/{tab_id}/place` | Place a capacitor into a bank slot |
| `POST` | `/api/tabs/{tab_id}/remove` | Return a placed capacitor back to stock |
| `POST` | `/api/tabs/{tab_id}/swap` | Swap two capacitors (bank↔bank or bank↔stock) |
| `POST` | `/api/tabs/{tab_id}/clear` | Empty all bank slots back to stock |

### Architecture

```mermaid
flowchart LR
    UI["visualizer/index.html (SPA + Live Telemetry)"]
    Web["perno-web Server (HTTP/1.1 & HTTP/2, Middleware, OpenAPI, Metrics)"]
    Parser["server/parser.mojo (Pure-Mojo CSV & ZIP/DEFLATE/OOXML XLSX)"]
    Views["server/views.mojo (moud 503 & Printable Bank Report)"]
    DB["server/db.mojo (moqlite-perno AsyncPool WAL SQLite)"]
    Solvers["server/solvers.mojo (Off-Reactor io_blocking + TimeoutStopGuard)"]
    Core["mojo_solver/core.mojo (Residual, Fast 2-Opt, SIMD GA)"]

    UI -- "REST JSON / Multipart + cb_session cookie" --> Web
    Web --> Parser
    Web --> Views
    Web --> DB
    Web --> Solvers
    Solvers --> Core
```

### Web App Features

- **Pure-Mojo CSV & `.xlsx` Upload Validation**: Accepts both Base64 JSON and `multipart/form-data` uploads. Strictly validates `serial` (unique non-empty string, ≤ 64 UTF-8 chars), `capacitance` (positive finite float), and `deviation` (integer). Built-in `.csv` and `.xlsx` templates are generated directly in Mojo using `perno_web.spi` (`DeflateEncoder` / `DeflateDecoder` / `crc32`).
- **Printable Engineering Report (`moud`)**: Click **Print Report** in the toolbar to open `/api/tabs/{tab_id}/report`, a print-styled, XSS-safe HTML report with phase equivalents, unbalance %, parallel mean/std, per-rack voltage grading, and the full serial-to-slot placement schedule.
- **3 Speed-Ranked Native Mojo Solvers**: `Mojo Residual Balancer` → `Mojo Local Search 2-Opt` → `Mojo Genetic Algorithm`, all executing directly on native Mojo memory off the I/O reactor threads via `io.io_blocking` with cooperative `TimeoutStopGuard` cancellation.
- **Interactive Multi-Tab Editor (Max 10 Tabs)**: Drag-and-drop or click to place, swap, or remove capacitors, filter/search by serial, switch Rack vs. Heatmap coloring and Detailed vs. Compact density.
- **Concurrency Cap (Max 50 Users) & WAL SQLite State**: All sessions, tabs, placements, and solve logs persist in SQLite via `moqlite_perno.AsyncPool`. Connections beyond `--max-users` receive HTTP `503` (dynamic `moud` HTML on `/` and JSON `TOO_MANY_CONNECTIONS` on `/api/*`).

---

## Performance & Documentation

| Implementation | Mean Wall Time | Mean Solve Time | Mean Best Fitness |
|---|---:|---:|---:|
| **Python + Polars GA** *(historical)* | 18.43 s | ~18.4 s | `6.82 × 10⁻⁴` |
| **Mojo GA (`--mode ga`)** | 0.334 s *(55×)* | 0.304 s *(61×)* | `7.30 × 10⁻⁴` |
| **Mojo Fast (`--mode fast`)** | 10.1–17.7 ms | 1.46–8.49 ms | **`0.0`** *(exact balance)* |
| **Mojo Residual (`residual_solver`)** | **1.97 ms** *(moqlite CLI)* | **36–52 µs** cold / **19.7 µs** warm | **`5.44 × 10⁻¹⁵`** *(exact balance, 1 ULP)* |

- See [DESIGN.md](DESIGN.md) for the architecture and algorithm evolution across Stages 1–5.
- See [BENCHMARK.md](BENCHMARK.md) for full benchmark tables, historical Python baseline comparisons, and reproduction commands.
