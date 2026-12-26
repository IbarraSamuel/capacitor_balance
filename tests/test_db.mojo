"""Async SQLite persistence tests using `perno.run` and `moqlite_perno.AsyncPool`."""

from std.collections import List, Set
from std.ffi import c_int, external_call
from std.os import remove
from std.os.path import exists
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from perno import Duration, FiberIo, run
from perno.spi import DefaultProactor

from server.db import (
    DB_BAD_REQUEST,
    DB_NOT_FOUND,
    DB_OK,
    MAX_TABS_PER_SESSION,
    BalancerDB,
    load_sample_records,
)
from server.models import CapacitorRecord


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
    return String("/tmp/cb_test_db_", pid, "_", tag, ".db")


def test_sample_db_loading() raises:
    var samples = load_sample_records("data/capacitors.db")
    assert_equal(len(samples), 321)
    var seen = Set[String]()
    for i in range(len(samples)):
        assert_true(samples[i].serial.byte_length() > 0)
        assert_true(samples[i].capacitance > 0.0)
        assert_false(samples[i].serial in seen)
        seen.add(samples[i].serial.copy())


def test_sessions_concurrency_and_ttl() raises:
    var path = _temp_db_path("sessions")
    _cleanup_db(path)

    def _entry(mut io: FiberIo[DefaultProactor]) raises {imm path} -> Bool:
        var db = BalancerDB.open(
            io,
            path,
            "data/capacitors.db",
            max_concurrent_users=2,
            session_ttl_seconds=0.15,
            reader_count=2,
        )
        var s1 = db.acquire_or_touch_session(io, None, "127.0.0.1", "test/1")
        assert_false(s1.too_many)
        assert_equal(s1.active_users, 1)

        # Touching existing session preserves slot count.
        var s1_touch = db.acquire_or_touch_session(
            io, Optional(s1.session_id.copy()), "127.0.0.1", "test/1"
        )
        assert_false(s1_touch.too_many)
        assert_equal(s1_touch.active_users, 1)

        var s2 = db.acquire_or_touch_session(io, None, "127.0.0.1", "test/2")
        assert_false(s2.too_many)
        assert_equal(s2.active_users, 2)

        # 3rd user rejected.
        var s3 = db.acquire_or_touch_session(io, None, "127.0.0.1", "test/3")
        assert_true(s3.too_many)
        assert_equal(s3.active_users, 2)

        # Release frees a slot.
        db.release_session(io, s2.session_id)
        assert_equal(db.active_session_count(io), 1)

        # TTL expiration clears remaining session.
        io.sleep(Duration.ms(220))
        assert_equal(db.active_session_count(io), 0)

        db.close(io)
        return True

    assert_true(run(_entry))
    _cleanup_db(path)


def test_tabs_inventory_solve_and_manual_edits() raises:
    var path = _temp_db_path("tabs")
    _cleanup_db(path)

    def _entry(mut io: FiberIo[DefaultProactor]) raises {imm path} -> Bool:
        var db = BalancerDB.open(
            io, path, "data/capacitors.db", max_concurrent_users=10, reader_count=2
        )
        var sess = db.acquire_or_touch_session(io, None, "127.0.0.1", "test")
        var sid = sess.session_id.copy()

        # Default tab auto-created.
        var tabs = db.list_tabs(io, sid)
        assert_equal(len(tabs), 1)
        assert_equal(tabs[0].title, "Bank 1")
        assert_equal(tabs[0].voltage_kv, Int64(115))
        assert_equal(tabs[0].series, Int64(6))
        assert_equal(tabs[0].parallel, Int64(9))
        var tab_id = tabs[0].tab_id.copy()

        # Tab limit enforced at MAX_TABS_PER_SESSION (10).
        for _ in range(MAX_TABS_PER_SESSION - 1):
            var cr = db.create_tab(io, sid, None, 115, 6, 9)
            assert_equal(cr.status, DB_OK)
        var overflow = db.create_tab(io, sid, None, 115, 6, 9)
        assert_equal(overflow.status, DB_BAD_REQUEST)

        # Upload inventory to first tab (starts empty in stock).
        var inv = List[CapacitorRecord]()
        for i in range(12):
            inv.append(
                CapacitorRecord(String("C-", i), 1.0 + Float64(i) * 0.001, Int64(i))
            )
        var up = db.set_tab_inventory(io, sid, tab_id, String("test.csv"), inv^)
        assert_equal(up.status, DB_OK)
        assert_equal(len(up.tab.capacitors), 12)
        for i in range(12):
            assert_false(Bool(up.tab.capacitors[i].slot_position))

        # Shrink geometry to 3 x 2 x 1 = 6 slots and apply a solution.
        var patch_ok = db.update_tab_config(
            io, sid, tab_id, Optional(String("Main Bank")), Optional(Int64(230)), Optional(Int64(2)), Optional(Int64(1))
        )
        assert_equal(patch_ok.status, DB_OK)
        assert_equal(patch_ok.tab.title, "Main Bank")
        assert_equal(patch_ok.tab.voltage_kv, Int64(230))

        var order = List[Int64]()
        for i in range(6):
            order.append(Int64(i))
        var solved = db.apply_solution(
            io, sid, tab_id, String("mojo_residual"), order^, 0.0, 0.04
        )
        assert_equal(solved.status, DB_OK)
        assert_equal(solved.tab.solver_used, "mojo_residual")
        var cap0_id = solved.tab.capacitors[0].id
        var cap1_id = solved.tab.capacitors[1].id
        var cap6_id = solved.tab.capacitors[6].id
        assert_equal(solved.tab.capacitors[0].slot_position.value(), Int64(0))
        assert_false(Bool(solved.tab.capacitors[6].slot_position))

        # Swap placed <-> stock.
        var sw = db.swap_capacitors(io, sid, tab_id, cap0_id, cap6_id)
        assert_equal(sw.status, DB_OK)
        assert_false(Bool(sw.tab.capacitors[0].slot_position))
        assert_equal(sw.tab.capacitors[6].slot_position.value(), Int64(0))

        # Place stock cap into occupied slot (evicts previous occupant).
        var pl = db.place_capacitor(io, sid, tab_id, cap0_id, Int64(1))
        assert_equal(pl.status, DB_OK)
        assert_equal(pl.tab.capacitors[0].slot_position.value(), Int64(1))
        assert_false(Bool(pl.tab.capacitors[1].slot_position))

        # Out-of-bounds slot rejected.
        var bad_pl = db.place_capacitor(io, sid, tab_id, cap1_id, Int64(99))
        assert_equal(bad_pl.status, DB_BAD_REQUEST)

        # Remove by cap_id and shrink clears out-of-range slots.
        var rm = db.remove_capacitor(io, sid, tab_id, Optional(cap0_id), None)
        assert_equal(rm.status, DB_OK)
        assert_false(Bool(rm.tab.capacitors[0].slot_position))

        # Put cap back at slot 5 then shrink to 3 x 1 x 1 = 3 slots -> slot 5 cleared.
        _ = db.place_capacitor(io, sid, tab_id, cap0_id, Int64(5))
        var shrunk = db.update_tab_config(
            io, sid, tab_id, None, None, Optional(Int64(1)), Optional(Int64(1))
        )
        assert_equal(shrunk.status, DB_OK)
        assert_false(Bool(shrunk.tab.capacitors[0].slot_position))

        # Clear bank resets solver metadata.
        var clr = db.clear_bank(io, sid, tab_id)
        assert_equal(clr.status, DB_OK)
        assert_equal(clr.tab.solver_used, "")
        assert_false(Bool(clr.tab.last_fitness))

        # Delete missing tab -> DB_NOT_FOUND.
        var missing_del = db.delete_tab(io, sid, String("no-such-tab"))
        assert_equal(missing_del.status, DB_NOT_FOUND)

        # Delete all tabs -> fresh default Bank 1 auto-created.
        var all_tabs = db.list_tabs(io, sid)
        for i in range(len(all_tabs) - 1):
            var dr = db.delete_tab(io, sid, all_tabs[i].tab_id)
            assert_equal(dr.status, DB_OK)
        var last_del = db.delete_tab(io, sid, all_tabs[len(all_tabs) - 1].tab_id)
        assert_equal(last_del.status, DB_OK)
        assert_equal(len(last_del.tabs), 1)
        assert_equal(last_del.tabs[0].title, "Bank 1")

        db.close(io)
        return True

    assert_true(run(_entry))
    _cleanup_db(path)


def test_in_memory_db_collapse() raises:
    def _entry(mut io: FiberIo[DefaultProactor]) raises -> Bool:
        var db = BalancerDB.open(
            io, ":memory:", "data/capacitors.db", reader_count=2
        )
        var sess = db.acquire_or_touch_session(io, None, "127.0.0.1", "mem")
        var tabs = db.list_tabs(io, sess.session_id)
        assert_equal(len(tabs), 1)
        var fetched = db.get_tab(io, sess.session_id, tabs[0].tab_id)
        assert_true(Bool(fetched))
        db.close(io)
        return True

    assert_true(run(_entry))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
