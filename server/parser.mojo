"""100% pure-Mojo strict CSV and XLSX parser, validator, and template builder.

Uses `perno_web.spi` (`DeflateEncoder`, `DeflateDecoder`, `crc32`,
`DecompressionLimits`, `validate_utf8`) with zero Python dependencies.
"""

from std.collections import Dict, List, Set, Span
from std.math import isfinite

from perno.bytes import Bytes
from perno_web.spi import (
    DecompressionLimits,
    DeflateDecoder,
    DeflateEncoder,
    crc32,
    validate_utf8,
)

from server.models import CapacitorRecord

comptime REQUIRED_COL_0: StaticString = "serial"
comptime REQUIRED_COL_1: StaticString = "capacitance"
comptime REQUIRED_COL_2: StaticString = "deviation"
comptime MIN_FILE_ROWS: Int = 2
comptime MAX_ERRORS_REPORTED: Int = 15
comptime MAX_SERIAL_LEN: Int = 64
comptime MAX_XLSX_ENTRY_BYTES: Int = 64 * 1024 * 1024


@fieldwise_init
struct ParseResult(Copyable, Deinitable, Movable):
    """Structured result of parsing and validating an uploaded CSV or XLSX."""

    var ok: Bool
    var records: List[CapacitorRecord]
    var error_message: String
    var error_details: List[String]

    def __init__(out self, *, copy: Self):
        self.ok = copy.ok
        self.records = copy.records.copy()
        self.error_message = copy.error_message.copy()
        self.error_details = copy.error_details.copy()

    @staticmethod
    def success(var records: List[CapacitorRecord]) -> Self:
        return Self(
            ok=True,
            records=records^,
            error_message=String(),
            error_details=List[String](),
        )

    @staticmethod
    def failure(
        var message: String, var details: List[String] = List[String]()
    ) -> Self:
        return Self(
            ok=False,
            records=List[CapacitorRecord](),
            error_message=message^,
            error_details=details^,
        )


# ===-----------------------------------------------------------------------===#
# Byte & String Utilities
# ===-----------------------------------------------------------------------===#


@inline(.always)
def _is_ws_byte(b: UInt8) -> Bool:
    return (
        b == 0x20
        or b == 0x09
        or b == 0x0A
        or b == 0x0D
        or b == 0x0B
        or b == 0x0C
    )


def _trim_bytes(data: Span[UInt8, _]) -> String:
    var lo = 0
    var hi = len(data)
    while lo < hi and _is_ws_byte(data[lo]):
        lo += 1
    while hi > lo and _is_ws_byte(data[hi - 1]):
        hi -= 1
    if lo >= hi:
        return String()
    return String(StringSpan(unsafe_from_utf8=data[lo:hi]))


def _trim_str(s: StringSpan) -> String:
    return _trim_bytes(s.as_bytes())


def _ascii_lower_str(s: StringSpan) -> String:
    var b = s.as_bytes()
    var out = List[UInt8](capacity=len(b))
    for i in range(len(b)):
        var c = b[i]
        if c >= UInt8(ord("A")) and c <= UInt8(ord("Z")):
            out.append(c + 32)
        else:
            out.append(c)
    return String(unsafe_from_utf8=Span(out))


def _ends_with_bytes(haystack: Span[UInt8, _], needle: StaticString) -> Bool:
    var n = needle.as_bytes()
    if len(haystack) < len(n):
        return False
    var off = len(haystack) - len(n)
    for i in range(len(n)):
        if haystack[off + i] != n[i]:
            return False
    return True


def _starts_with_bytes(haystack: Span[UInt8, _], needle: StaticString) -> Bool:
    var n = needle.as_bytes()
    if len(haystack) < len(n):
        return False
    for i in range(len(n)):
        if haystack[i] != n[i]:
            return False
    return True


def _count_utf8_codepoints(s: StringSpan) -> Int:
    var b = s.as_bytes()
    var count = 0
    for i in range(len(b)):
        if (b[i] & 0xC0) != 0x80:
            count += 1
    return count


def _row_has_non_empty(row: List[String]) -> Bool:
    for i in range(len(row)):
        if row[i].byte_length() > 0:
            return True
    return False


def _append_utf8_codepoint(mut out: List[UInt8], cp: UInt32):
    if cp <= 0x7F:
        out.append(UInt8(cp))
    elif cp <= 0x7FF:
        out.append(UInt8(0xC0 | (cp >> 6)))
        out.append(UInt8(0x80 | (cp & 0x3F)))
    elif cp <= 0xFFFF:
        out.append(UInt8(0xE0 | (cp >> 12)))
        out.append(UInt8(0x80 | ((cp >> 6) & 0x3F)))
        out.append(UInt8(0x80 | (cp & 0x3F)))
    elif cp <= 0x10FFFF:
        out.append(UInt8(0xF0 | (cp >> 18)))
        out.append(UInt8(0x80 | ((cp >> 12) & 0x3F)))
        out.append(UInt8(0x80 | ((cp >> 6) & 0x3F)))
        out.append(UInt8(0x80 | (cp & 0x3F)))


def _hex_digit(b: UInt8) -> Int:
    if b >= UInt8(ord("0")) and b <= UInt8(ord("9")):
        return Int(b - UInt8(ord("0")))
    if b >= UInt8(ord("a")) and b <= UInt8(ord("f")):
        return Int(b - UInt8(ord("a"))) + 10
    if b >= UInt8(ord("A")) and b <= UInt8(ord("F")):
        return Int(b - UInt8(ord("A"))) + 10
    return -1


# ===-----------------------------------------------------------------------===#
# RFC 4180 CSV Reader & Writer
# ===-----------------------------------------------------------------------===#


def _read_csv_rows(
    raw_bytes: Span[UInt8, _],
) -> Tuple[Bool, List[List[String]], String]:
    if not validate_utf8(raw_bytes):
        return (
            False,
            List[List[String]](),
            String("CSV file must be UTF-8 encoded."),
        )

    var start = 0
    if (
        len(raw_bytes) >= 3
        and raw_bytes[0] == 0xEF
        and raw_bytes[1] == 0xBB
        and raw_bytes[2] == 0xBF
    ):
        start = 3

    var rows = List[List[String]]()
    var cur_row = List[String]()
    var cur_cell = List[UInt8]()
    var in_quotes = False
    var n = len(raw_bytes)
    var i = start

    while i < n:
        var b = raw_bytes[i]
        if in_quotes:
            if b == UInt8(ord('"')):
                if i + 1 < n and raw_bytes[i + 1] == UInt8(ord('"')):
                    cur_cell.append(UInt8(ord('"')))
                    i += 2
                    continue
                in_quotes = False
                i += 1
                continue
            cur_cell.append(b)
            i += 1
            continue

        if b == UInt8(ord('"')) and len(cur_cell) == 0:
            in_quotes = True
            i += 1
            continue
        if b == UInt8(ord(",")):
            cur_row.append(_trim_bytes(Span(cur_cell)))
            cur_cell.clear()
            i += 1
            continue
        if b == UInt8(ord("\r")):
            cur_row.append(_trim_bytes(Span(cur_cell)))
            cur_cell.clear()
            if _row_has_non_empty(cur_row):
                rows.append(cur_row^)
            cur_row = List[String]()
            if i + 1 < n and raw_bytes[i + 1] == UInt8(ord("\n")):
                i += 2
            else:
                i += 1
            continue
        if b == UInt8(ord("\n")):
            cur_row.append(_trim_bytes(Span(cur_cell)))
            cur_cell.clear()
            if _row_has_non_empty(cur_row):
                rows.append(cur_row^)
            cur_row = List[String]()
            i += 1
            continue

        cur_cell.append(b)
        i += 1

    if len(cur_cell) > 0 or len(cur_row) > 0:
        cur_row.append(_trim_bytes(Span(cur_cell)))
        if _row_has_non_empty(cur_row):
            rows.append(cur_row^)

    return (True, rows^, String())


def _append_csv_field(mut out: String, field: StringSpan):
    var b = field.as_bytes()
    var needs_quote = False
    for i in range(len(b)):
        var c = b[i]
        if (
            c == UInt8(ord(","))
            or c == UInt8(ord('"'))
            or c == UInt8(ord("\n"))
            or c == UInt8(ord("\r"))
        ):
            needs_quote = True
            break
    if not needs_quote:
        out += field
        return
    out += '"'
    for i in range(len(b)):
        var c = b[i]
        if c == UInt8(ord('"')):
            out += '""'
        else:
            out += String(StringSpan(unsafe_from_utf8=b[i : i + 1]))
    out += '"'


def build_template_csv(records: Span[CapacitorRecord, _]) -> Bytes:
    """Generate a ready-to-upload UTF-8 CSV template matching required schema."""
    var out = String("serial,capacitance,deviation\r\n")
    for i in range(len(records)):
        _append_csv_field(out, records[i].serial)
        out += ","
        out += String(records[i].capacitance)
        out += ","
        out += String(records[i].deviation)
        out += "\r\n"
    return Bytes.copy_from(out.as_bytes())


# ===-----------------------------------------------------------------------===#
# Pure-Mojo ZIP Reader / Writer (for .xlsx OOXML Archives)
# ===-----------------------------------------------------------------------===#


@inline(.always)
def _read_u16_le(data: Span[UInt8, _], off: Int) -> UInt16:
    return UInt16(data[off]) | (UInt16(data[off + 1]) << 8)


@inline(.always)
def _read_u32_le(data: Span[UInt8, _], off: Int) -> UInt32:
    return (
        UInt32(data[off])
        | (UInt32(data[off + 1]) << 8)
        | (UInt32(data[off + 2]) << 16)
        | (UInt32(data[off + 3]) << 24)
    )


@inline(.always)
def _push_u16_le(mut out: List[UInt8], v: UInt16):
    out.append(UInt8(v & 0xFF))
    out.append(UInt8((v >> 8) & 0xFF))


@inline(.always)
def _push_u32_le(mut out: List[UInt8], v: UInt32):
    out.append(UInt8(v & 0xFF))
    out.append(UInt8((v >> 8) & 0xFF))
    out.append(UInt8((v >> 16) & 0xFF))
    out.append(UInt8((v >> 24) & 0xFF))


@inline(.always)
def _push_bytes(mut out: List[UInt8], data: Span[UInt8, _]):
    for i in range(len(data)):
        out.append(data[i])


@fieldwise_init
struct _ZipEntry(Copyable, Movable):
    var name: String
    var method: UInt16
    var crc: UInt32
    var comp_size: Int
    var uncomp_size: Int
    var local_offset: Int

    def __init__(out self, *, copy: Self):
        self.name = copy.name.copy()
        self.method = copy.method
        self.crc = copy.crc
        self.comp_size = copy.comp_size
        self.uncomp_size = copy.uncomp_size
        self.local_offset = copy.local_offset


def _parse_zip_directory(
    raw: Span[UInt8, _],
) -> Tuple[Bool, List[_ZipEntry], String]:
    var n = len(raw)
    if n < 22:
        return (
            False,
            List[_ZipEntry](),
            String("Invalid .xlsx file (corrupted or not an Excel workbook)."),
        )

    var max_search = 65535 + 22
    var min_pos = n - max_search if n > max_search else 0
    var eocd_pos = -1
    var pos = n - 22
    while pos >= min_pos:
        if (
            raw[pos] == 0x50
            and raw[pos + 1] == 0x4B
            and raw[pos + 2] == 0x05
            and raw[pos + 3] == 0x06
        ):
            var comment_len = Int(_read_u16_le(raw, pos + 20))
            if pos + 22 + comment_len == n:
                eocd_pos = pos
                break
        pos -= 1

    if eocd_pos < 0:
        return (
            False,
            List[_ZipEntry](),
            String("Invalid .xlsx file (corrupted or not an Excel workbook)."),
        )

    var total_entries = Int(_read_u16_le(raw, eocd_pos + 10))
    var cd_size = Int(_read_u32_le(raw, eocd_pos + 12))
    var cd_offset = Int(_read_u32_le(raw, eocd_pos + 16))
    if cd_offset < 0 or cd_size < 0 or cd_offset + cd_size > eocd_pos:
        return (
            False,
            List[_ZipEntry](),
            String("Invalid .xlsx file (corrupted ZIP central directory)."),
        )

    var entries = List[_ZipEntry](capacity=total_entries)
    var cur = cd_offset
    var cd_end = cd_offset + cd_size
    for _ in range(total_entries):
        if cur + 46 > cd_end:
            return (
                False,
                List[_ZipEntry](),
                String("Invalid .xlsx file (truncated central directory)."),
            )
        if (
            raw[cur] != 0x50
            or raw[cur + 1] != 0x4B
            or raw[cur + 2] != 0x01
            or raw[cur + 3] != 0x02
        ):
            return (
                False,
                List[_ZipEntry](),
                String("Invalid .xlsx file (bad central directory signature)."),
            )
        var method = _read_u16_le(raw, cur + 10)
        var entry_crc = _read_u32_le(raw, cur + 16)
        var comp_size = Int(_read_u32_le(raw, cur + 20))
        var uncomp_size = Int(_read_u32_le(raw, cur + 24))
        var name_len = Int(_read_u16_le(raw, cur + 28))
        var extra_len = Int(_read_u16_le(raw, cur + 30))
        var comment_len = Int(_read_u16_le(raw, cur + 32))
        var local_offset = Int(_read_u32_le(raw, cur + 42))
        var header_end = cur + 46 + name_len + extra_len + comment_len
        if header_end > cd_end:
            return (
                False,
                List[_ZipEntry](),
                String("Invalid .xlsx file (truncated ZIP entry metadata)."),
            )
        var name_span = raw[cur + 46 : cur + 46 + name_len]
        if not validate_utf8(name_span):
            return (
                False,
                List[_ZipEntry](),
                String("Invalid .xlsx file (non-UTF-8 entry name)."),
            )
        var name = String(StringSpan(unsafe_from_utf8=name_span))
        entries.append(
            _ZipEntry(
                name=name^,
                method=method,
                crc=entry_crc,
                comp_size=comp_size,
                uncomp_size=uncomp_size,
                local_offset=local_offset,
            )
        )
        cur = header_end

    return (True, entries^, String())


def _extract_zip_entry(
    raw: Span[UInt8, _], entry: _ZipEntry
) -> Tuple[Bool, Bytes, String]:
    var lo = entry.local_offset
    if lo < 0 or lo + 30 > len(raw):
        return (
            False,
            Bytes(),
            String("Invalid .xlsx file (corrupted local file header)."),
        )
    if (
        raw[lo] != 0x50
        or raw[lo + 1] != 0x4B
        or raw[lo + 2] != 0x03
        or raw[lo + 3] != 0x04
    ):
        return (
            False,
            Bytes(),
            String("Invalid .xlsx file (bad local file header signature)."),
        )
    var local_name_len = Int(_read_u16_le(raw, lo + 26))
    var local_extra_len = Int(_read_u16_le(raw, lo + 28))
    var data_start = lo + 30 + local_name_len + local_extra_len
    var data_end = data_start + entry.comp_size
    if entry.comp_size < 0 or data_end > len(raw):
        return (
            False,
            Bytes(),
            String("Invalid .xlsx file (truncated ZIP entry payload)."),
        )
    var comp_slice = raw[data_start:data_end]
    var out_bytes: Bytes
    if entry.method == 0:
        if len(comp_slice) > MAX_XLSX_ENTRY_BYTES:
            return (
                False,
                Bytes(),
                String("Invalid .xlsx file (entry exceeds size limit)."),
            )
        out_bytes = Bytes.copy_from(comp_slice)
    elif entry.method == 8:
        var limits = DecompressionLimits(
            max_compressed_bytes=MAX_XLSX_ENTRY_BYTES,
            max_decompressed_bytes=MAX_XLSX_ENTRY_BYTES,
            max_expansion_ratio=200,
            min_ratio_exempt_bytes=65536,
            max_encoding_layers=1,
        )
        try:
            out_bytes = DeflateDecoder.decode(comp_slice, limits)
        except:
            return (
                False,
                Bytes(),
                String("Invalid .xlsx file (failed to decompress XML entry)."),
            )
    else:
        return (
            False,
            Bytes(),
            String(
                "Unsupported ZIP compression method in .xlsx file: ",
                entry.method,
            ),
        )

    var actual_crc = crc32(out_bytes.as_span())
    if actual_crc != entry.crc:
        return (
            False,
            Bytes(),
            String("Invalid .xlsx file (CRC32 checksum mismatch)."),
        )
    return (True, out_bytes^, String())


# ===-----------------------------------------------------------------------===#
# Minimal OOXML XML Parser (sharedStrings.xml & sheet*.xml)
# ===-----------------------------------------------------------------------===#


def _unescape_xml_into(src: Span[UInt8, _], mut out: List[UInt8]):
    var n = len(src)
    var i = 0
    while i < n:
        if src[i] == UInt8(ord("&")):
            var semi = -1
            var max_scan = i + 12 if i + 12 < n else n
            for j in range(i + 1, max_scan):
                if src[j] == UInt8(ord(";")):
                    semi = j
                    break
            if semi > i + 1:
                var ent = src[i + 1 : semi]
                var ent_s = StringSpan(unsafe_from_utf8=ent)
                if ent_s == "amp":
                    out.append(UInt8(ord("&")))
                    i = semi + 1
                    continue
                if ent_s == "lt":
                    out.append(UInt8(ord("<")))
                    i = semi + 1
                    continue
                if ent_s == "gt":
                    out.append(UInt8(ord(">")))
                    i = semi + 1
                    continue
                if ent_s == "quot":
                    out.append(UInt8(ord('"')))
                    i = semi + 1
                    continue
                if ent_s == "apos":
                    out.append(UInt8(ord("'")))
                    i = semi + 1
                    continue
                if ent[0] == UInt8(ord("#")) and len(ent) >= 2:
                    var cp: UInt32 = 0
                    var valid = True
                    if ent[1] == UInt8(ord("x")) or ent[1] == UInt8(ord("X")):
                        if len(ent) < 3:
                            valid = False
                        for k in range(2, len(ent)):
                            var d = _hex_digit(ent[k])
                            if d < 0:
                                valid = False
                                break
                            cp = (cp << 4) | UInt32(d)
                    else:
                        for k in range(1, len(ent)):
                            var ch = ent[k]
                            if ch < UInt8(ord("0")) or ch > UInt8(ord("9")):
                                valid = False
                                break
                            cp = cp * 10 + UInt32(ch - UInt8(ord("0")))
                    if valid and cp <= 0x10FFFF:
                        _append_utf8_codepoint(out, cp)
                        i = semi + 1
                        continue
        out.append(src[i])
        i += 1


def _unescape_xml(src: Span[UInt8, _]) -> String:
    var out = List[UInt8](capacity=len(src))
    _unescape_xml_into(src, out)
    return String(unsafe_from_utf8=Span(out))


def _strip_ns_bounds(
    xml: Span[UInt8, _], start: Int, end: Int
) -> Tuple[Int, Int]:
    for i in range(start, end):
        if xml[i] == UInt8(ord(":")):
            return (i + 1, end)
    return (start, end)


def _find_byte(data: Span[UInt8, _], b: UInt8, start: Int = 0) -> Int:
    for i in range(start, len(data)):
        if data[i] == b:
            return i
    return -1


def _parse_open_tag(
    xml: Span[UInt8, _], lt_pos: Int
) -> Tuple[Bool, Bool, Int, Int, Int, Int]:
    """Parse `<tag ...>` or `</tag>` or `<tag .../>`.

    Returns (is_closing, is_self_closing, end_pos_exclusive, name_start, name_end, attr_start).
    """
    var n = len(xml)
    var i = lt_pos + 1
    if i >= n:
        return (False, False, n, n, n, n)

    var is_closing = False
    if xml[i] == UInt8(ord("/")):
        is_closing = True
        i += 1

    var name_start = i
    while (
        i < n
        and not _is_ws_byte(xml[i])
        and xml[i] != UInt8(ord(">"))
        and xml[i] != UInt8(ord("/"))
    ):
        i += 1
    var name_end = i
    var attr_start = i

    var in_quote: UInt8 = 0
    while i < n:
        var ch = xml[i]
        if in_quote != 0:
            if ch == in_quote:
                in_quote = 0
        elif ch == UInt8(ord('"')) or ch == UInt8(ord("'")):
            in_quote = ch
        elif ch == UInt8(ord(">")):
            var self_close = (
                not is_closing
                and i > lt_pos + 1
                and xml[i - 1] == UInt8(ord("/"))
            )
            var ns_lo, ns_hi = _strip_ns_bounds(xml, name_start, name_end)
            return (is_closing, self_close, i + 1, ns_lo, ns_hi, attr_start)
        i += 1

    var ns_lo, ns_hi = _strip_ns_bounds(xml, name_start, name_end)
    return (is_closing, False, n, ns_lo, ns_hi, attr_start)


def _get_xml_attr(
    attrs_raw: Span[UInt8, _], attr_name: StaticString
) -> Optional[String]:
    var target = attr_name.as_bytes()
    var n = len(attrs_raw)
    var i = 0
    while i < n:
        while i < n and (_is_ws_byte(attrs_raw[i]) or attrs_raw[i] == UInt8(ord("/"))):
            i += 1
        if i >= n:
            break
        var k_start = i
        while i < n and not _is_ws_byte(attrs_raw[i]) and attrs_raw[i] != UInt8(ord("=")) and attrs_raw[i] != UInt8(ord("/")):
            i += 1
        var k_span = attrs_raw[k_start:i]
        while i < n and _is_ws_byte(attrs_raw[i]):
            i += 1
        if i >= n or attrs_raw[i] != UInt8(ord("=")):
            continue
        i += 1
        while i < n and _is_ws_byte(attrs_raw[i]):
            i += 1
        if i >= n:
            break
        var q = attrs_raw[i]
        if q != UInt8(ord('"')) and q != UInt8(ord("'")):
            continue
        i += 1
        var v_start = i
        while i < n and attrs_raw[i] != q:
            i += 1
        var v_span = attrs_raw[v_start:i]
        if i < n:
            i += 1
        var matches = len(k_span) == len(target)
        if matches:
            for j in range(len(target)):
                if k_span[j] != target[j]:
                    matches = False
                    break
        if matches:
            return Optional(_unescape_xml(v_span))
    return None


def _col_letters_to_index(cell_ref: StringSpan) -> Int:
    var b = cell_ref.as_bytes()
    var idx = 0
    var saw_letter = False
    for i in range(len(b)):
        var c = b[i]
        if c >= UInt8(ord("A")) and c <= UInt8(ord("Z")):
            idx = idx * 26 + Int(c - UInt8(ord("A"))) + 1
            saw_letter = True
        elif c >= UInt8(ord("a")) and c <= UInt8(ord("z")):
            idx = idx * 26 + Int(c - UInt8(ord("a"))) + 1
            saw_letter = True
        else:
            break
    if not saw_letter:
        return -1
    return idx - 1


def _parse_shared_strings(xml: Span[UInt8, _]) -> List[String]:
    var result = List[String]()
    var in_si = False
    var in_t = False
    var buf = List[UInt8]()
    var n = len(xml)
    var i = 0
    while i < n:
        var lt = _find_byte(xml, UInt8(ord("<")), i)
        if lt < 0:
            break
        if in_si and in_t and lt > i:
            _unescape_xml_into(xml[i:lt], buf)
        if lt + 3 < n and xml[lt + 1] == UInt8(ord("!")):
            if xml[lt + 2] == UInt8(ord("-")) and xml[lt + 3] == UInt8(ord("-")):
                var end_c = lt + 4
                while end_c + 2 < n and not (
                    xml[end_c] == UInt8(ord("-"))
                    and xml[end_c + 1] == UInt8(ord("-"))
                    and xml[end_c + 2] == UInt8(ord(">"))
                ):
                    end_c += 1
                i = end_c + 3 if end_c + 2 < n else n
                continue
        if lt + 1 < n and xml[lt + 1] == UInt8(ord("?")):
            var gt = _find_byte(xml, UInt8(ord(">")), lt + 2)
            i = gt + 1 if gt >= 0 else n
            continue
        var is_close, self_close, end_pos, ns_lo, ns_hi, _ = _parse_open_tag(
            xml, lt
        )
        var name_s = StringSpan(unsafe_from_utf8=xml[ns_lo:ns_hi])
        if name_s == "si":
            if is_close:
                if in_si:
                    result.append(String(unsafe_from_utf8=Span(buf)))
                    buf.clear()
                in_si = False
                in_t = False
            elif self_close:
                result.append(String())
            else:
                in_si = True
                in_t = False
                buf.clear()
        elif in_si and name_s == "t":
            if is_close:
                in_t = False
            elif not self_close:
                in_t = True
        i = end_pos
    return result^


def _parse_int_simple(s: StringSpan) -> Optional[Int]:
    var trimmed = _trim_str(s)
    var b = trimmed.as_bytes()
    if len(b) == 0:
        return None
    var neg = False
    var i = 0
    if b[0] == UInt8(ord("-")):
        neg = True
        i = 1
    elif b[0] == UInt8(ord("+")):
        i = 1
    if i >= len(b):
        return None
    var val = 0
    while i < len(b):
        var c = b[i]
        if c < UInt8(ord("0")) or c > UInt8(ord("9")):
            return None
        val = val * 10 + Int(c - UInt8(ord("0")))
        i += 1
    return Optional(-val if neg else val)


def _parse_worksheet_rows(
    xml: Span[UInt8, _], shared_strings: List[String]
) -> List[List[String]]:
    var rows = List[List[String]]()
    var in_sheet_data = False
    var in_row = False
    var in_cell = False
    var in_v = False
    var in_t = False

    var cur_cells = Dict[Int, String]()
    var max_col = -1
    var cell_type = String()
    var cell_col = 0
    var cell_v_buf = List[UInt8]()
    var cell_t_buf = List[UInt8]()

    var n = len(xml)
    var i = 0
    while i < n:
        var lt = _find_byte(xml, UInt8(ord("<")), i)
        if lt < 0:
            break
        if in_cell and lt > i:
            if in_v:
                _unescape_xml_into(xml[i:lt], cell_v_buf)
            elif in_t:
                _unescape_xml_into(xml[i:lt], cell_t_buf)

        if lt + 3 < n and xml[lt + 1] == UInt8(ord("!")):
            if xml[lt + 2] == UInt8(ord("-")) and xml[lt + 3] == UInt8(ord("-")):
                var end_c = lt + 4
                while end_c + 2 < n and not (
                    xml[end_c] == UInt8(ord("-"))
                    and xml[end_c + 1] == UInt8(ord("-"))
                    and xml[end_c + 2] == UInt8(ord(">"))
                ):
                    end_c += 1
                i = end_c + 3 if end_c + 2 < n else n
                continue
        if lt + 1 < n and xml[lt + 1] == UInt8(ord("?")):
            var gt = _find_byte(xml, UInt8(ord(">")), lt + 2)
            i = gt + 1 if gt >= 0 else n
            continue

        var is_close, self_close, end_pos, ns_lo, ns_hi, attr_start = (
            _parse_open_tag(xml, lt)
        )
        var name_s = StringSpan(unsafe_from_utf8=xml[ns_lo:ns_hi])
        var attrs_raw = xml[attr_start : end_pos - 1]

        if name_s == "sheetData":
            in_sheet_data = not is_close and not self_close
        elif in_sheet_data and name_s == "row":
            if is_close:
                if in_row and max_col >= 0:
                    var row_list = List[String](capacity=max_col + 1)
                    var any_non_empty = False
                    for c_idx in range(max_col + 1):
                        if c_idx in cur_cells:
                            try:
                                var val = cur_cells[c_idx].copy()
                                if val.byte_length() > 0:
                                    any_non_empty = True
                                row_list.append(val^)
                            except:
                                row_list.append(String())
                        else:
                            row_list.append(String())
                    if any_non_empty:
                        rows.append(row_list^)
                in_row = False
                cur_cells.clear()
                max_col = -1
            elif not self_close:
                in_row = True
                cur_cells.clear()
                max_col = -1
        elif in_row and name_s == "c":
            if is_close:
                if in_cell:
                    var resolved = String()
                    if cell_type == "s":
                        var raw_idx = _trim_bytes(Span(cell_v_buf))
                        if case .some(s_idx) = _parse_int_simple(raw_idx):
                            if s_idx >= 0 and s_idx < len(shared_strings):
                                resolved = _trim_str(shared_strings[s_idx])
                    elif cell_type == "inlineStr":
                        resolved = _trim_bytes(Span(cell_t_buf))
                    else:
                        resolved = _trim_bytes(Span(cell_v_buf))
                    cur_cells[cell_col] = resolved^
                    if cell_col > max_col:
                        max_col = cell_col
                in_cell = False
                in_v = False
                in_t = False
            else:
                var ref_opt = _get_xml_attr(attrs_raw, "r")
                var col_idx = max_col + 1
                if case .some(ref_s) = ref_opt:
                    var parsed_col = _col_letters_to_index(ref_s)
                    if parsed_col >= 0:
                        col_idx = parsed_col
                cell_col = col_idx
                if col_idx > max_col:
                    max_col = col_idx
                var t_opt = _get_xml_attr(attrs_raw, "t")
                cell_type = t_opt.value().copy() if t_opt else String()
                cell_v_buf.clear()
                cell_t_buf.clear()
                if self_close:
                    cur_cells[cell_col] = String()
                    in_cell = False
                else:
                    in_cell = True
                in_v = False
                in_t = False
        elif in_cell and name_s == "v":
            if is_close:
                in_v = False
            elif not self_close:
                in_v = True
        elif in_cell and name_s == "t":
            if is_close:
                in_t = False
            elif not self_close:
                in_t = True

        i = end_pos
    return rows^


def _read_xlsx_rows(
    raw_bytes: Span[UInt8, _],
) -> Tuple[Bool, List[List[String]], String]:
    var ok, entries, err = _parse_zip_directory(raw_bytes)
    if not ok:
        return (False, List[List[String]](), err^)

    var sst_idx = -1
    var sheet_names = List[String]()
    var sheet_indices = List[Int]()

    for i in range(len(entries)):
        var nm = entries[i].name.as_bytes()
        if entries[i].name == "xl/sharedStrings.xml":
            sst_idx = i
        elif _starts_with_bytes(nm, "xl/worksheets/sheet") and _ends_with_bytes(
            nm, ".xml"
        ):
            sheet_names.append(entries[i].name.copy())
            sheet_indices.append(i)

    if len(sheet_names) == 0:
        return (
            False,
            List[List[String]](),
            String("Excel workbook contains no worksheets."),
        )

    # Pick lexicographically first worksheet (matches Python sorted(sheets)[0]).
    var best_sheet_pos = 0
    for i in range(1, len(sheet_names)):
        if sheet_names[i] < sheet_names[best_sheet_pos]:
            best_sheet_pos = i
    var first_sheet_idx = sheet_indices[best_sheet_pos]

    var shared_strings = List[String]()
    if sst_idx >= 0:
        var sst_ok, sst_bytes, sst_err = _extract_zip_entry(
            raw_bytes, entries[sst_idx]
        )
        if not sst_ok:
            return (False, List[List[String]](), sst_err^)
        if not validate_utf8(sst_bytes.as_span()):
            return (
                False,
                List[List[String]](),
                String("Invalid UTF-8 in sharedStrings.xml."),
            )
        shared_strings = _parse_shared_strings(sst_bytes.as_span())

    var sh_ok, sh_bytes, sh_err = _extract_zip_entry(
        raw_bytes, entries[first_sheet_idx]
    )
    if not sh_ok:
        return (False, List[List[String]](), sh_err^)
    if not validate_utf8(sh_bytes.as_span()):
        return (
            False,
            List[List[String]](),
            String("Invalid UTF-8 in worksheet XML."),
        )

    var rows = _parse_worksheet_rows(sh_bytes.as_span(), shared_strings)
    return (True, rows^, String())


# ===-----------------------------------------------------------------------===#
# Strict Numeric Parsing & Row Validation
# ===-----------------------------------------------------------------------===#


def _parse_float_strict(raw: StringSpan) -> Optional[Float64]:
    var trimmed = _trim_str(raw)
    if trimmed.byte_length() == 0:
        return None
    try:
        var val = Float64(trimmed)
        if not isfinite(val):
            return None
        return Optional(val)
    except:
        return None


def _parse_strict_int(raw: StringSpan) -> Optional[Int64]:
    var trimmed = _trim_str(raw)
    if trimmed.byte_length() == 0:
        return None
    try:
        return Optional(Int64(Int(trimmed)))
    except:
        var f_opt = _parse_float_strict(trimmed)
        if case .some(fv) = f_opt:
            var iv = Int64(fv)
            if Float64(iv) == fv:
                return Optional(iv)
        return None


def parse_and_validate_upload(
    filename: StringSpan, raw_bytes: Span[UInt8, _]
) -> ParseResult:
    """Validate an uploaded CSV or XLSX file against the capacitor schema."""
    var lower = _ascii_lower_str(_trim_str(filename))
    var lower_b = lower.as_bytes()

    var ok: Bool
    var rows: List[List[String]]
    var read_err: String

    if _ends_with_bytes(lower_b, ".csv"):
        ok, rows, read_err = _read_csv_rows(raw_bytes)
    elif _ends_with_bytes(lower_b, ".xlsx"):
        ok, rows, read_err = _read_xlsx_rows(raw_bytes)
    else:
        return ParseResult.failure(
            String("Unsupported file type. Please upload a .csv or .xlsx file.")
        )

    if not ok:
        return ParseResult.failure(read_err^)

    if len(rows) < MIN_FILE_ROWS:
        return ParseResult.failure(
            String("File must include a header row and at least one capacitor row.")
        )

    var headers = List[String](capacity=len(rows[0]))
    var found_headers_str = String()
    for i in range(len(rows[0])):
        var h = _ascii_lower_str(_trim_str(rows[0][i]))
        if i > 0:
            found_headers_str += ", "
        found_headers_str += h
        headers.append(h^)

    var col_serial = -1
    var col_cap = -1
    var col_dev = -1
    for i in range(len(headers)):
        if col_serial < 0 and headers[i] == REQUIRED_COL_0:
            col_serial = i
        elif col_cap < 0 and headers[i] == REQUIRED_COL_1:
            col_cap = i
        elif col_dev < 0 and headers[i] == REQUIRED_COL_2:
            col_dev = i

    if col_serial < 0 or col_cap < 0 or col_dev < 0:
        var missing = String()
        if col_serial < 0:
            missing += "serial"
        if col_cap < 0:
            if missing.byte_length() > 0:
                missing += ", "
            missing += "capacitance"
        if col_dev < 0:
            if missing.byte_length() > 0:
                missing += ", "
            missing += "deviation"
        var details = List[String]()
        details.append(String("Found columns: ", found_headers_str))
        return ParseResult.failure(
            String(
                "Missing required column(s): ",
                missing,
                ". Required columns are: serial, capacitance, deviation.",
            ),
            details^,
        )

    var records = List[CapacitorRecord](capacity=len(rows) - 1)
    var errors = List[String]()
    var seen_serials = Set[String]()

    for r_idx in range(1, len(rows)):
        var line_no = r_idx + 1
        var row = rows[r_idx].copy()
        var serial = (
            _trim_str(row[col_serial]) if col_serial < len(row) else String()
        )
        var cap_raw = (
            _trim_str(row[col_cap]) if col_cap < len(row) else String()
        )
        var dev_raw = (
            _trim_str(row[col_dev]) if col_dev < len(row) else String()
        )

        var row_had_err = False
        if serial.byte_length() == 0:
            errors.append(
                String("Row ", line_no, ": 'serial' must be a non-empty string.")
            )
            row_had_err = True
        elif _count_utf8_codepoints(serial) > MAX_SERIAL_LEN:
            errors.append(
                String(
                    "Row ",
                    line_no,
                    ": 'serial' exceeds ",
                    MAX_SERIAL_LEN,
                    " characters.",
                )
            )
            row_had_err = True
        elif serial in seen_serials:
            errors.append(
                String("Row ", line_no, ": duplicate 'serial' '", serial, "'.")
            )
            row_had_err = True
        else:
            seen_serials.add(serial.copy())

        var cap_opt = _parse_float_strict(cap_raw)
        var cap_val: Float64 = 0.0
        if case .some(cv) = cap_opt:
            if cv <= 0.0:
                errors.append(
                    String(
                        "Row ",
                        line_no,
                        ": 'capacitance' must be a positive finite float, got '",
                        cap_raw,
                        "'.",
                    )
                )
                row_had_err = True
            else:
                cap_val = cv
        else:
            errors.append(
                String(
                    "Row ",
                    line_no,
                    ": 'capacitance' must be a float, got '",
                    cap_raw,
                    "'.",
                )
            )
            row_had_err = True

        var dev_opt = _parse_strict_int(dev_raw)
        var dev_val: Int64 = 0
        if case .some(dv) = dev_opt:
            dev_val = dv
        else:
            errors.append(
                String(
                    "Row ",
                    line_no,
                    ": 'deviation' must be an integer, got '",
                    dev_raw,
                    "'.",
                )
            )
            row_had_err = True

        if not row_had_err:
            records.append(CapacitorRecord(serial^, cap_val, dev_val))

        if len(errors) >= MAX_ERRORS_REPORTED:
            errors.append(
                String("Validation stopped after ", MAX_ERRORS_REPORTED, " errors.")
            )
            break

    if len(errors) > 0:
        return ParseResult.failure(
            String("Validation failed with ", len(errors), " error(s)."),
            errors^,
        )
    if len(records) == 0:
        return ParseResult.failure(
            String("No valid capacitor rows found in file.")
        )
    return ParseResult.success(records^)


# ===-----------------------------------------------------------------------===#
# Minimal Pure-Mojo OOXML (.xlsx) Template Builder
# ===-----------------------------------------------------------------------===#


def _escape_xml(s: StringSpan) -> String:
    var b = s.as_bytes()
    var out = String()
    for i in range(len(b)):
        var c = b[i]
        if c == UInt8(ord("&")):
            out += "&amp;"
        elif c == UInt8(ord("<")):
            out += "&lt;"
        elif c == UInt8(ord(">")):
            out += "&gt;"
        elif c == UInt8(ord('"')):
            out += "&quot;"
        elif c == UInt8(ord("'")):
            out += "&apos;"
        else:
            out += String(StringSpan(unsafe_from_utf8=b[i : i + 1]))
    return out^


@fieldwise_init
struct _ZipOutRecord(Copyable, Movable):
    var name: String
    var crc: UInt32
    var comp_size: UInt32
    var uncomp_size: UInt32
    var local_offset: UInt32

    def __init__(out self, *, copy: Self):
        self.name = copy.name.copy()
        self.crc = copy.crc
        self.comp_size = copy.comp_size
        self.uncomp_size = copy.uncomp_size
        self.local_offset = copy.local_offset


def _append_zip_entry(
    mut archive: List[UInt8],
    mut dir_records: List[_ZipOutRecord],
    name: StaticString,
    payload: StringSpan,
):
    var name_b = name.as_bytes()
    var data_b = payload.as_bytes()
    var entry_crc = crc32(data_b)
    var compressed = DeflateEncoder.encode(data_b)
    var comp_b = compressed.as_span()
    var local_off = UInt32(len(archive))

    # Local File Header (30 bytes + name)
    _push_u32_le(archive, 0x04034B50)
    _push_u16_le(archive, 20)  # version needed (2.0)
    _push_u16_le(archive, 0)  # flags
    _push_u16_le(archive, 8)  # method: DEFLATE
    _push_u16_le(archive, 0)  # mod time
    _push_u16_le(archive, 0)  # mod date
    _push_u32_le(archive, entry_crc)
    _push_u32_le(archive, UInt32(len(comp_b)))
    _push_u32_le(archive, UInt32(len(data_b)))
    _push_u16_le(archive, UInt16(len(name_b)))
    _push_u16_le(archive, 0)  # extra len
    _push_bytes(archive, name_b)
    _push_bytes(archive, comp_b)

    dir_records.append(
        _ZipOutRecord(
            name=String(name),
            crc=entry_crc,
            comp_size=UInt32(len(comp_b)),
            uncomp_size=UInt32(len(data_b)),
            local_offset=local_off,
        )
    )


def build_template_xlsx(records: Span[CapacitorRecord, _]) -> Bytes:
    """Generate a valid minimal OOXML .xlsx workbook with inline strings."""
    comptime CONTENT_TYPES: StaticString = (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
        '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
        '<Default Extension="xml" ContentType="application/xml"/>'
        '<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>'
        '<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>'
        '<Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>'
        "</Types>"
    )
    comptime ROOT_RELS: StaticString = (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
        '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>'
        "</Relationships>"
    )
    comptime WORKBOOK_XML: StaticString = (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"'
        ' xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">'
        '<sheets><sheet name="Capacitors" sheetId="1" r:id="rId1"/></sheets>'
        "</workbook>"
    )
    comptime WORKBOOK_RELS: StaticString = (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
        '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>'
        '<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>'
        "</Relationships>"
    )
    comptime STYLES_XML: StaticString = (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">'
        '<fonts count="1"><font><sz val="11"/><name val="Calibri"/></font></fonts>'
        '<fills count="1"><fill><patternFill patternType="none"/></fill></fills>'
        '<borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders>'
        '<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>'
        '<cellXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/></cellXfs>'
        "</styleSheet>"
    )

    var sheet = String(
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">'
        "<sheetData>"
        '<row r="1">'
        '<c r="A1" t="inlineStr"><is><t>serial</t></is></c>'
        '<c r="B1" t="inlineStr"><is><t>capacitance</t></is></c>'
        '<c r="C1" t="inlineStr"><is><t>deviation</t></is></c>'
        "</row>"
    )
    for i in range(len(records)):
        var r_num = i + 2
        var r_str = String(r_num)
        var esc_serial = _escape_xml(records[i].serial)
        sheet += '<row r="'
        sheet += r_str
        sheet += '"><c r="A'
        sheet += r_str
        sheet += '" t="inlineStr"><is><t>'
        sheet += esc_serial
        sheet += '</t></is></c><c r="B'
        sheet += r_str
        sheet += '"><v>'
        sheet += String(records[i].capacitance)
        sheet += '</v></c><c r="C'
        sheet += r_str
        sheet += '"><v>'
        sheet += String(records[i].deviation)
        sheet += "</v></c></row>"
    sheet += "</sheetData></worksheet>"

    var archive = List[UInt8]()
    var dir_records = List[_ZipOutRecord]()

    _append_zip_entry(archive, dir_records, "[Content_Types].xml", CONTENT_TYPES)
    _append_zip_entry(archive, dir_records, "_rels/.rels", ROOT_RELS)
    _append_zip_entry(archive, dir_records, "xl/workbook.xml", WORKBOOK_XML)
    _append_zip_entry(
        archive, dir_records, "xl/_rels/workbook.xml.rels", WORKBOOK_RELS
    )
    _append_zip_entry(archive, dir_records, "xl/styles.xml", STYLES_XML)
    _append_zip_entry(
        archive, dir_records, "xl/worksheets/sheet1.xml", sheet
    )

    var cd_offset = UInt32(len(archive))
    for i in range(len(dir_records)):
        var rec = dir_records[i].copy()
        var nm_b = rec.name.as_bytes()
        _push_u32_le(archive, 0x02014B50)
        _push_u16_le(archive, 20)  # version made by
        _push_u16_le(archive, 20)  # version needed
        _push_u16_le(archive, 0)  # flags
        _push_u16_le(archive, 8)  # method: DEFLATE
        _push_u16_le(archive, 0)  # mod time
        _push_u16_le(archive, 0)  # mod date
        _push_u32_le(archive, rec.crc)
        _push_u32_le(archive, rec.comp_size)
        _push_u32_le(archive, rec.uncomp_size)
        _push_u16_le(archive, UInt16(len(nm_b)))
        _push_u16_le(archive, 0)  # extra len
        _push_u16_le(archive, 0)  # comment len
        _push_u16_le(archive, 0)  # disk start
        _push_u16_le(archive, 0)  # internal attr
        _push_u32_le(archive, 0)  # external attr
        _push_u32_le(archive, rec.local_offset)
        _push_bytes(archive, nm_b)

    var cd_size = UInt32(len(archive)) - cd_offset
    _push_u32_le(archive, 0x06054B50)
    _push_u16_le(archive, 0)  # disk num
    _push_u16_le(archive, 0)  # cd disk num
    _push_u16_le(archive, UInt16(len(dir_records)))
    _push_u16_le(archive, UInt16(len(dir_records)))
    _push_u32_le(archive, cd_size)
    _push_u32_le(archive, cd_offset)
    _push_u16_le(archive, 0)  # comment len

    return Bytes.copy_from(Span(archive))
