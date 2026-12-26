"""Pure-Mojo unit tests for CSV and ZIP/OOXML XLSX parser, validator, and templates."""

from std.collections import List, Span
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from perno.bytes import Bytes
from perno_web.spi import DeflateEncoder, crc32

from server.models import CapacitorRecord
from server.parser import (
    _append_zip_entry,
    _push_bytes,
    _push_u16_le,
    _push_u32_le,
    _ZipOutRecord,
    build_template_csv,
    build_template_xlsx,
    parse_and_validate_upload,
)


def _build_custom_xlsx(sst_xml: StaticString, sheet_xml: StaticString) -> Bytes:
    var archive = List[UInt8]()
    var dir_records = List[_ZipOutRecord]()
    _append_zip_entry(archive, dir_records, "xl/sharedStrings.xml", sst_xml)
    _append_zip_entry(archive, dir_records, "xl/worksheets/sheet1.xml", sheet_xml)

    var cd_offset = UInt32(len(archive))
    for i in range(len(dir_records)):
        var rec = dir_records[i].copy()
        var nm_b = rec.name.as_bytes()
        _push_u32_le(archive, 0x02014B50)
        _push_u16_le(archive, 20)
        _push_u16_le(archive, 20)
        _push_u16_le(archive, 0)
        _push_u16_le(archive, 8)
        _push_u16_le(archive, 0)
        _push_u16_le(archive, 0)
        _push_u32_le(archive, rec.crc)
        _push_u32_le(archive, rec.comp_size)
        _push_u32_le(archive, rec.uncomp_size)
        _push_u16_le(archive, UInt16(len(nm_b)))
        _push_u16_le(archive, 0)
        _push_u16_le(archive, 0)
        _push_u16_le(archive, 0)
        _push_u16_le(archive, 0)
        _push_u32_le(archive, 0)
        _push_u32_le(archive, rec.local_offset)
        _push_bytes(archive, nm_b)

    var cd_size = UInt32(len(archive)) - cd_offset
    _push_u32_le(archive, 0x06054B50)
    _push_u16_le(archive, 0)
    _push_u16_le(archive, 0)
    _push_u16_le(archive, UInt16(len(dir_records)))
    _push_u16_le(archive, UInt16(len(dir_records)))
    _push_u32_le(archive, cd_size)
    _push_u32_le(archive, cd_offset)
    _push_u16_le(archive, 0)
    return Bytes.copy_from(Span(archive))


def test_csv_bom_quotes_crlf_and_whole_float_dev() raises:
    var raw = List[UInt8]()
    # UTF-8 BOM
    raw.append(0xEF)
    raw.append(0xBB)
    raw.append(0xBF)
    var text = String(
        'SERIAL , Capacitance , Deviation\r\n'
        '\r\n'
        '"CAP, ""A""-001", 1.0235 , 4.0\r\n'
        'CAP-002,1.019,-2\n'
        '   \n'
    )
    var tb = text.as_bytes()
    for i in range(len(tb)):
        raw.append(tb[i])

    var res = parse_and_validate_upload("caps.CSV", Span(raw))
    assert_true(res.ok, res.error_message)
    assert_equal(len(res.records), 2)
    assert_equal(res.records[0].serial, 'CAP, "A"-001')
    assert_equal(res.records[0].capacitance, 1.0235)
    assert_equal(res.records[0].deviation, Int64(4))
    assert_equal(res.records[1].serial, "CAP-002")
    assert_equal(res.records[1].capacitance, 1.019)
    assert_equal(res.records[1].deviation, Int64(-2))


def test_csv_validation_errors_and_cap() raises:
    var bad_ext = parse_and_validate_upload("data.txt", StaticString("a,b\n1,2\n").as_bytes())
    assert_false(bad_ext.ok)
    assert_true("Unsupported file type" in bad_ext.error_message)

    var too_short = parse_and_validate_upload("a.csv", StaticString("serial,capacitance,deviation\n").as_bytes())
    assert_false(too_short.ok)

    var missing_col = parse_and_validate_upload("a.csv", StaticString("serial,capacitance\nS1,1.02\n").as_bytes())
    assert_false(missing_col.ok)
    assert_true("deviation" in missing_col.error_message)

    var long_serial = String()
    for _ in range(65):
        long_serial += "X"
    var bad_rows = String(
        "serial,capacitance,deviation\n"
        ",1.02,1\n"
        + long_serial
        + ",1.02,1\n"
        "DUP,1.02,1\n"
        "DUP,-1.0,1.5\n"
        "ZERO,0.0,abc\n"
        "NAN,nan,1\n"
        "BAD,xyz,2\n"
    )
    var res = parse_and_validate_upload("bad.csv", bad_rows.as_bytes())
    assert_false(res.ok)
    assert_true(len(res.error_details) >= 7)

    # Verify error cap at 15 errors (+ stopped message = 16).
    var many_bad = String("serial,capacitance,deviation\n")
    for i in range(25):
        many_bad += String("S", i, ",-1.0,1\n")
    var capped = parse_and_validate_upload("many.csv", many_bad.as_bytes())
    assert_false(capped.ok)
    assert_equal(len(capped.error_details), 16)
    assert_true("Validation stopped after 15 errors." in capped.error_details[15])


def test_csv_template_roundtrip() raises:
    var sample = List[CapacitorRecord]()
    sample.append(CapacitorRecord(String("S-001"), 1.021, 3))
    sample.append(CapacitorRecord(String('S-"002",A'), 1.025, -1))
    var csv_bytes = build_template_csv(Span(sample))
    var res = parse_and_validate_upload("template.csv", csv_bytes.as_span())
    assert_true(res.ok, res.error_message)
    assert_equal(len(res.records), 2)
    assert_equal(res.records[0].serial, "S-001")
    assert_equal(res.records[1].serial, 'S-"002",A')
    assert_equal(res.records[1].deviation, Int64(-1))


def test_xlsx_template_roundtrip() raises:
    var sample = List[CapacitorRecord]()
    sample.append(CapacitorRecord(String("A&B<001>"), 1.023, 4))
    sample.append(CapacitorRecord(String("SN-'002'\""), 1.0195, -2))
    sample.append(CapacitorRecord(String("502143701-10-0089"), 1.025, 0))
    var xlsx_bytes = build_template_xlsx(Span(sample))
    assert_true(len(xlsx_bytes) > 100)

    var res = parse_and_validate_upload("template.xlsx", xlsx_bytes.as_span())
    assert_true(res.ok, res.error_message)
    assert_equal(len(res.records), 3)
    assert_equal(res.records[0].serial, "A&B<001>")
    assert_equal(res.records[0].capacitance, 1.023)
    assert_equal(res.records[0].deviation, Int64(4))
    assert_equal(res.records[1].serial, "SN-'002'\"")
    assert_equal(res.records[1].capacitance, 1.0195)
    assert_equal(res.records[1].deviation, Int64(-2))
    assert_equal(res.records[2].serial, "502143701-10-0089")


def test_xlsx_shared_strings_entities_and_aa_col() raises:
    var sst = StaticString(
        '<?xml version="1.0" encoding="UTF-8"?>'
        "<sst>"
        "<si><t>serial</t></si>"
        "<si><t>capacitance</t></si>"
        "<si><t>deviation</t></si>"
        "<si><r><t>CAP &amp; </t></r><r><t>&lt;1&gt; &#39;A&#39; &#x2B;</t></r></si>"
        "</sst>"
    )
    var sheet = StaticString(
        '<?xml version="1.0" encoding="UTF-8"?>'
        "<worksheet><sheetData>"
        '<row r="1">'
        '<c r="A1" t="s"><v>0</v></c>'
        '<c r="B1" t="s"><v>1</v></c>'
        '<c r="AA1" t="s"><v>2</v></c>'
        "</row>"
        '<row r="2">'
        '<c r="A2" t="s"><v>3</v></c>'
        '<c r="B2"><v>1.024</v></c>'
        '<c r="Z2"/>'
        '<c r="AA2"><v>5.0</v></c>'
        "</row>"
        "</sheetData></worksheet>"
    )
    var xlsx = _build_custom_xlsx(sst, sheet)
    var res = parse_and_validate_upload("custom.xlsx", xlsx.as_span())
    assert_true(res.ok, res.error_message)
    assert_equal(len(res.records), 1)
    assert_equal(res.records[0].serial, "CAP & <1> 'A' +")
    assert_equal(res.records[0].capacitance, 1.024)
    assert_equal(res.records[0].deviation, Int64(5))


def test_xlsx_corrupt_and_missing_sheet() raises:
    var corrupt = parse_and_validate_upload(
        "bad.xlsx", StaticString("not a zip archive at all!").as_bytes()
    )
    assert_false(corrupt.ok)

    # Valid ZIP with no worksheet entry.
    var archive = List[UInt8]()
    var dir_records = List[_ZipOutRecord]()
    _append_zip_entry(archive, dir_records, "xl/styles.xml", "<styleSheet/>")
    var cd_offset = UInt32(len(archive))
    var rec = dir_records[0].copy()
    var nm_b = rec.name.as_bytes()
    _push_u32_le(archive, 0x02014B50)
    _push_u16_le(archive, 20)
    _push_u16_le(archive, 20)
    _push_u16_le(archive, 0)
    _push_u16_le(archive, 8)
    _push_u16_le(archive, 0)
    _push_u16_le(archive, 0)
    _push_u32_le(archive, rec.crc)
    _push_u32_le(archive, rec.comp_size)
    _push_u32_le(archive, rec.uncomp_size)
    _push_u16_le(archive, UInt16(len(nm_b)))
    _push_u16_le(archive, 0)
    _push_u16_le(archive, 0)
    _push_u16_le(archive, 0)
    _push_u16_le(archive, 0)
    _push_u32_le(archive, 0)
    _push_u32_le(archive, rec.local_offset)
    _push_bytes(archive, nm_b)
    var cd_size = UInt32(len(archive)) - cd_offset
    _push_u32_le(archive, 0x06054B50)
    _push_u16_le(archive, 0)
    _push_u16_le(archive, 0)
    _push_u16_le(archive, 1)
    _push_u16_le(archive, 1)
    _push_u32_le(archive, cd_size)
    _push_u32_le(archive, cd_offset)
    _push_u16_le(archive, 0)

    var no_sheet = parse_and_validate_upload("empty.xlsx", Span(archive))
    assert_false(no_sheet.ok)
    assert_true("no worksheets" in no_sheet.error_message)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
