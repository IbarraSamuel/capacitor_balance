"""Compile-time-verified HTML views rendered with `moud`."""

from std.collections import List
from std.math import sqrt

from moud import (
    Label,
    Render,
    attrs,
    button_type,
    cls,
    el,
    html,
    id,
    render_to_string,
    table_of,
)
from perno.bytes import Bytes
from perno_http import Body, HeaderId, HeaderMap, Response, StatusCode

from server.models import BankTab, CapacitorRow


def moud_html_response[
    T: Render
](node: T, status: StatusCode = StatusCode.OK) -> Response:
    """Render any `moud.Render` tree into a non-cached UTF-8 HTML response."""
    var rendered = render_to_string(node).into_string()
    var hdrs = HeaderMap()
    hdrs.append_validated(
        HeaderId.CONTENT_TYPE,
        Bytes(),
        Bytes.from_static("text/html; charset=utf-8"),
    )
    hdrs.append_validated(
        HeaderId.CACHE_CONTROL,
        Bytes(),
        Bytes.from_static("no-store"),
    )
    return Response(
        status=status,
        headers=hdrs^,
        body=Body.full(Bytes.copy_from(rendered.as_bytes())),
    )


def _fmt_fixed(val: Float64, decimals: Int) -> String:
    """Format a finite Float64 with fixed decimal places."""
    if decimals <= 0:
        return String(Int64(val + (0.5 if val >= 0.0 else -0.5)))
    var neg = val < 0.0
    var mag = -val if neg else val
    var scale: Float64 = 1.0
    for _ in range(decimals):
        scale *= 10.0
    var scaled = Int64(mag * scale + 0.5)
    var int_scale: Int64 = 1
    for _ in range(decimals):
        int_scale *= 10
    var whole = scaled // int_scale
    var frac = scaled % int_scale
    var frac_s = String(frac)
    var pad = decimals - frac_s.byte_length()
    var out = String("-") if neg else String()
    out += String(whole)
    out += "."
    for _ in range(pad):
        out += "0"
    out += frac_s
    return out^


def too_many_connections_view(active_users: Int, max_users: Int) -> Response:
    """Dynamic HTTP 503 HTML page parameterized by live active/max user counts."""
    comptime CSS: StaticString = """
    body {
      margin: 0; min-height: 100vh; display: grid; place-items: center;
      background: #080d14; color: #e6eef8;
      font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif;
    }
    .card {
      max-width: 480px; background: #0f1724; border: 1px solid #ef4444;
      border-radius: 14px; padding: 28px; text-align: center;
      box-shadow: 0 20px 50px rgba(0, 0, 0, 0.55);
    }
    .code {
      font-family: ui-monospace, monospace; font-size: 13px; color: #fca5a5;
      background: rgba(239, 68, 68, 0.15); display: inline-block;
      padding: 4px 10px; border-radius: 999px; margin-bottom: 12px;
    }
    h1 { margin: 0 0 10px; font-size: 22px; }
    p { color: #94a3b8; line-height: 1.5; margin: 0 0 18px; }
    button {
      background: #1e293b; border: 1px solid #38bdf8; color: #fff;
      padding: 9px 18px; border-radius: 8px; cursor: pointer; font-weight: 600;
    }
    button:hover { background: #26354d; }
    """
    var cap_msg = String(
        "This Capacitor Bank Balancer server is currently at ",
        active_users,
        " / ",
        max_users,
        " concurrent users. Please wait a moment and try again.",
    )
    var page = html[
        """
        @doctype;
        html lang="en" {
          head {
            meta charset="UTF-8";
            meta name="viewport" content="width=device-width, initial-scale=1.0";
            title { "Too Many Connections — Capacitor Bank Balancer" }
            style { {} }
          }
          body {
            div.card {
              div.code { "HTTP 503 · CONNECTION LIMIT REACHED" }
              h1 { "Too Many Connections" }
              p { {} }
              form method="get" {
                button type="submit" { "Retry Connection" }
              }
            }
          }
        }
        """
    ](CSS, cap_msg)
    return moud_html_response(page, StatusCode.SERVICE_UNAVAILABLE)


@fieldwise_init
struct _RackSummaryRow(Copyable, Movable):
    @__annotation(Label["Phase"]())
    var phase: String

    @__annotation(Label["Rack"]())
    var rack: String

    @__annotation(Label["Units"]())
    var units: String

    @__annotation(Label["Parallel Sum (ΣC)"]())
    var sum_c: String

    @__annotation(Label["Voltage to N (kV)"]())
    var kv_to_n: String


@fieldwise_init
struct _PlacementRow(Copyable, Movable):
    @__annotation(Label["Slot"]())
    var slot: Int64

    @__annotation(Label["Phase"]())
    var phase: String

    @__annotation(Label["Rack"]())
    var rack: String

    @__annotation(Label["Parallel"]())
    var parallel_slot: String

    @__annotation(Label["Serial ID"]())
    var serial: String

    @__annotation(Label["Capacitance"]())
    var capacitance: String

    @__annotation(Label["Deviation"]())
    var deviation: Int64


@fieldwise_init
struct _KpiItem(Copyable, Movable):
    @__annotation(Label["Metric"]())
    var metric: String

    @__annotation(Label["Value"]())
    var value: String


def bank_report_view(tab: BankTab) -> Response:
    """Render an XSS-safe, print-ready HTML engineering report for a bank tab."""
    comptime REPORT_CSS: StaticString = """
    :root {
      color-scheme: light;
      --bg: #f8fafc;
      --card: #ffffff;
      --ink: #0f172a;
      --muted: #475569;
      --border: #cbd5e1;
      --accent: #0284c7;
    }
    * { box-sizing: border-box; }
    body {
      margin: 0; padding: 24px; background: var(--bg); color: var(--ink);
      font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
      font-size: 13px; line-height: 1.45;
    }
    .sheet { max-width: 1120px; margin: 0 auto; }
    .report-head {
      display: flex; justify-content: space-between; align-items: flex-start;
      gap: 16px; border-bottom: 2px solid var(--ink); padding-bottom: 14px;
      margin-bottom: 18px;
    }
    h1 { margin: 0 0 4px; font-size: 22px; }
    h2 { margin: 22px 0 8px; font-size: 15px; border-bottom: 1px solid var(--border); padding-bottom: 4px; }
    .sub { color: var(--muted); font-family: ui-monospace, monospace; font-size: 12px; }
    .print-btn {
      background: var(--accent); color: #fff; border: none; border-radius: 6px;
      padding: 8px 16px; font-weight: 600; cursor: pointer; font-size: 13px;
    }
    .print-btn:hover { background: #0369a1; }
    table {
      width: 100%; border-collapse: collapse; background: var(--card);
      margin-bottom: 16px; font-variant-numeric: tabular-nums;
    }
    th, td {
      border: 1px solid var(--border); padding: 6px 10px; text-align: left;
    }
    th { background: #e2e8f0; font-size: 11.5px; text-transform: uppercase; letter-spacing: 0.03em; }
    tr:nth-child(even) td { background: #f8fafc; }
    .mono { font-family: ui-monospace, monospace; }
    @media print {
      body { padding: 0; background: #fff; }
      .print-btn { display: none; }
      table { page-break-inside: auto; }
      tr { page-break-inside: avoid; page-break-after: auto; }
      thead { display: table-header-group; }
    }
    """

    var series = Int(tab.series)
    var parallel = Int(tab.parallel)
    var num_groups = 3 * series
    var total_slots = num_groups * parallel

    var slot_filled = List[Bool](length=total_slots, fill=False)
    var slot_caps = List[CapacitorRow](length=total_slots, fill=CapacitorRow())
    var group_sums = List[Float64](length=num_groups, fill=0.0)
    var group_counts = List[Int](length=num_groups, fill=0)

    var placed_count = 0
    var stock_count = 0
    for i in range(len(tab.capacitors)):
        var c = tab.capacitors[i].copy()
        if case .some(pos64) = c.slot_position:
            var pos = Int(pos64)
            if pos >= 0 and pos < total_slots:
                slot_filled[pos] = True
                slot_caps[pos] = c.copy()
                var g = pos // parallel
                group_sums[g] += c.capacitance
                group_counts[g] += 1
                placed_count += 1
            else:
                stock_count += 1
        else:
            stock_count += 1

    var all_filled = total_slots > 0 and placed_count == total_slots
    var v_ln = Float64(tab.voltage_kv) / sqrt(3.0)
    var v_step = v_ln / Float64(series) if series > 0 else 0.0

    var phase_labels = List[String](capacity=3)
    phase_labels.append(String("A"))
    phase_labels.append(String("B"))
    phase_labels.append(String("C"))

    var phase_eq = List[Optional[Float64]](length=3, fill=None)
    for p in range(3):
        var ok = True
        var inv_sum: Float64 = 0.0
        for s in range(series):
            var gs = group_sums[p * series + s]
            if gs <= 0.0:
                ok = False
                break
            inv_sum += 1.0 / gs
        if ok and inv_sum > 0.0:
            phase_eq[p] = Optional(1.0 / inv_sum)

    var par_mean_str = String("--")
    var par_std_str = String("--")
    var unbal_str = String("--")
    var fit_str = String("Bank incomplete")

    if all_filled and num_groups > 0:
        var p_sum: Float64 = 0.0
        for g in range(num_groups):
            p_sum += group_sums[g]
        var p_mean = p_sum / Float64(num_groups)
        par_mean_str = _fmt_fixed(p_mean, 6)

        var p_sq: Float64 = 0.0
        for g in range(num_groups):
            var d = group_sums[g] - p_mean
            p_sq += d * d
        var denom = num_groups - 1 if num_groups > 1 else 1
        var p_std = sqrt(p_sq / Float64(denom)) if p_sq > 0.0 else 0.0
        par_std_str = _fmt_fixed(p_std, 9)

        var pa = phase_eq[0].value()
        var pb = phase_eq[1].value()
        var pc = phase_eq[2].value()
        var ph_mean = (pa + pb + pc) / 3.0
        var ph_sq = (
            (pa - ph_mean) * (pa - ph_mean)
            + (pb - ph_mean) * (pb - ph_mean)
            + (pc - ph_mean) * (pc - ph_mean)
        )
        var ph_std = sqrt(ph_sq / 2.0) if ph_sq > 0.0 else 0.0
        var fitness = 20.0 * ph_std + p_std
        fit_str = String("0.0 (Exact)") if fitness < 1e-12 else String(fitness)

        var ph_min = pa
        if pb < ph_min:
            ph_min = pb
        if pc < ph_min:
            ph_min = pc
        var ph_max = pa
        if pb > ph_max:
            ph_max = pb
        if pc > ph_max:
            ph_max = pc
        if ph_mean > 0.0:
            var pct = ((ph_max - ph_min) / ph_mean) * 100.0
            unbal_str = String(_fmt_fixed(pct, 6), " %")

    var kpis = List[_KpiItem]()
    kpis.append(_KpiItem(String("Bank Geometry"), String("3 × ", series, "S × ", parallel, "P (", total_slots, " slots)")))
    kpis.append(_KpiItem(String("Voltage Class / Grading"), String(tab.voltage_kv, " kV L-L · ", _fmt_fixed(v_ln, 2), " kV L-N · ", _fmt_fixed(v_step, 2), " kV/rack")))
    kpis.append(_KpiItem(String("Placed / Stock"), String(placed_count, " / ", total_slots, " placed · ", stock_count, " in stock")))
    kpis.append(_KpiItem(String("Source File"), tab.source_filename.copy() if tab.source_filename.byte_length() > 0 else String("(none)")))
    var solve_info = tab.solver_used.copy() if tab.solver_used.byte_length() > 0 else String("(manual / unsolved)")
    if case .some(ms) = tab.last_solve_ms:
        solve_info += String(" · ", _fmt_fixed(ms, 3), " ms")
    kpis.append(_KpiItem(String("Solver Used"), solve_info^))
    for p in range(3):
        var eq_str = _fmt_fixed(phase_eq[p].value(), 6) if phase_eq[p] else String("Incomplete")
        kpis.append(_KpiItem(String("Phase ", phase_labels[p], " Equivalent (Ceq)"), eq_str^))
    kpis.append(_KpiItem(String("Phase A-B-C Unbalance"), unbal_str^))
    kpis.append(_KpiItem(String("Fitness Score (20σ_phase + σ_par)"), fit_str^))
    kpis.append(_KpiItem(String("Parallel Group Mean / Std"), String(par_mean_str, " / ", par_std_str)))

    var rack_rows = List[_RackSummaryRow](capacity=num_groups)
    for p in range(3):
        for s in range(series):
            var g = p * series + s
            var kv_from_n = Float64(series - s) * v_step
            rack_rows.append(
                _RackSummaryRow(
                    phase=String("Phase ", phase_labels[p]),
                    rack=String("S", s + 1),
                    units=String(group_counts[g], " / ", parallel),
                    sum_c=_fmt_fixed(group_sums[g], 4),
                    kv_to_n=_fmt_fixed(kv_from_n, 2),
                )
            )

    var placement_rows = List[_PlacementRow](capacity=placed_count)
    for pos in range(total_slots):
        if slot_filled[pos]:
            var g = pos // parallel
            var p_idx = g // series
            var s_idx = g % series
            var p_slot = pos % parallel
            var c = slot_caps[pos].copy()
            placement_rows.append(
                _PlacementRow(
                    slot=Int64(pos),
                    phase=phase_labels[p_idx].copy(),
                    rack=String("S", s_idx + 1),
                    parallel_slot=String("P", p_slot + 1),
                    serial=c.serial.copy(),
                    capacitance=_fmt_fixed(c.capacitance, 4),
                    deviation=c.deviation,
                )
            )

    var page_title = String("Capacitor Bank Report — ", tab.title)
    var subtitle = String(
        tab.title,
        " · ",
        tab.voltage_kv,
        " kV · 3 Phases (A, B, C) × ",
        series,
        "S × ",
        parallel,
        "P",
    )

    var body_content = el[.div](
        cls["sheet"](),
        el[.div](
            cls["report-head"](),
            el[.div](
                el[.h1]("HV Capacitor Bank Placement & Balance Report"),
                el[.div](cls["sub"](), subtitle),
            ),
            el[.button](
                attrs(
                    cls["print-btn"](),
                    id["print-btn"](),
                    button_type[.button](),
                ),
                "Print / Save PDF",
            ),
        ),
        el[.h2]("Bank Summary & Phase Equivalents"),
        table_of[cls="kpi-table"](Span(kpis)),
        el[.h2]("Series Rack Summary (Per Phase)"),
        table_of[cls="rack-table"](Span(rack_rows)),
        el[.h2]("Ordered Placement Schedule"),
        table_of[cls="placement-table"](Span(placement_rows)),
        el[.script](
            "document.getElementById('print-btn').addEventListener('click',function(){window.print();});"
        ),
    )

    var page = html[
        """
        @doctype;
        html lang="en" {
          head {
            meta charset="UTF-8";
            meta name="viewport" content="width=device-width, initial-scale=1.0";
            title { {} }
            style { {} }
          }
          body { {} }
        }
        """
    ](page_title, REPORT_CSS, body_content^)
    return moud_html_response(page, StatusCode.OK)
