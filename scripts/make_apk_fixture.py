#!/usr/bin/env python3
"""Builds Tests/fixtures/sample.apk: a minimal, valid APK with a hand-crafted
binary AndroidManifest.xml (AXML), a minimal resources.arsc, a real PNG icon
and an assets/ folder. Includes a --verify mode that re-parses the generated
binaries to catch byte-layout mistakes before CI runs the Swift parsers."""

import os
import struct
import sys
import zipfile
import zlib

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FIXTURE = os.path.join(REPO_ROOT, "Tests", "fixtures", "sample.apk")

# ---------------------------------------------------------------------------
# String pool (UTF-8), shared by AXML.
# ---------------------------------------------------------------------------

STRINGS = [
    "manifest",                                    # 0
    "package",                                     # 1
    "com.example.demo",                            # 2
    "versionCode",                                 # 3
    "versionName",                                 # 4
    "uses-permission",                             # 5
    "name",                                        # 6
    "application",                                 # 7
    "label",                                       # 8
    "icon",                                        # 9
    "activity",                                    # 10
    "intent-filter",                               # 11
    "action",                                      # 12
    "category",                                    # 13
    "http://schemas.android.com/apk/res/android",  # 14
    "com.example.demo.MainActivity",               # 15
    "android.permission.INTERNET",                 # 16
    "1.0",                                         # 17
    "android.intent.action.MAIN",                  # 18
    "android.intent.category.LAUNCHER",            # 19
    "uses-sdk",                                    # 20
    "minSdkVersion",                               # 21
    "targetSdkVersion",                            # 22
    "Demo App",                                    # 23
]

NS_ANDROID = 14


def u8(v):
    return struct.pack("<B", v)


def u16(v):
    return struct.pack("<H", v)


def u32(v):
    return struct.pack("<I", v)


def enc_utf8_len(n):
    assert n < 0x80, "fixture strings are ASCII and short"
    return u8(n)


def utf8_string_entry(s):
    b = s.encode("utf-8")
    return enc_utf8_len(len(s)) + enc_utf8_len(len(b)) + b + b"\x00"


def string_pool(strings):
    header = u16(0x0001) + u16(28) + u32(0)  # size patched later
    header += u32(len(strings)) + u32(0)     # stringCount, styleCount
    header += u32(0x100)                     # flags: UTF-8
    header += u32(28 + 4 * len(strings))     # stringsStart
    header += u32(0)                         # stylesStart
    offsets = []
    data = b""
    for s in strings:
        offsets.append(len(data))
        data += utf8_string_entry(s)
    chunk = u16(0x0001) + u16(28) + u32(28 + 4 * len(strings) + len(data))
    chunk += u32(len(strings)) + u32(0) + u32(0x100)
    chunk += u32(28 + 4 * len(strings)) + u32(0)
    chunk += b"".join(u32(o) for o in offsets)
    chunk += data
    assert len(chunk) == 28 + 4 * len(strings) + len(data)
    return chunk


def attribute(name_idx, ns, value_type, value_data, raw_idx):
    """value_type: 'string' | 'int' | 'ref'; value_data: str or int."""
    if value_type == "string":
        data = STRINGS.index(value_data)
        data_type = 0x03
    elif value_type == "int":
        data = value_data & 0xFFFFFFFF
        data_type = 0x10
    elif value_type == "ref":
        data = value_data
        data_type = 0x01
    else:
        raise ValueError(value_type)
    ns_field = 0xFFFFFFFF if ns is None else ns
    return (
        u32(ns_field)
        + u32(name_idx)
        + u32(0xFFFFFFFF if raw_idx is None else raw_idx)
        + u16(8) + u8(0) + u8(data_type) + u32(data)
    )


def start_element(name_idx, attrs):
    size = 16 + 20 + 20 * len(attrs)
    chunk = u16(0x0102) + u16(16) + u32(size) + u32(1) + u32(0xFFFFFFFF)
    chunk += u32(0xFFFFFFFF) + u32(name_idx)          # ns, name
    chunk += u16(20) + u16(20) + u16(len(attrs))       # attributeStart, attributeSize, attributeCount
    chunk += u16(0) + u16(0) + u16(0)                  # idIndex, classIndex, styleIndex
    chunk += b"".join(attrs)
    assert len(chunk) == size
    return chunk


def end_element(name_idx):
    return u16(0x0103) + u16(16) + u32(24) + u32(1) + u32(0xFFFFFFFF) + u32(0xFFFFFFFF) + u32(name_idx)


def build_axml():
    elements = []
    elements.append(start_element(0, [
        attribute(1, None, "string", "com.example.demo", 2),   # package (no namespace)
        attribute(3, NS_ANDROID, "int", 7, None),              # android:versionCode
        attribute(4, NS_ANDROID, "string", "1.0", 17),         # android:versionName
    ]))
    elements.append(start_element(20, [
        attribute(21, NS_ANDROID, "int", 21, None),            # minSdkVersion
        attribute(22, NS_ANDROID, "int", 28, None),            # targetSdkVersion
    ]))
    elements.append(end_element(20))
    elements.append(start_element(5, [
        attribute(6, NS_ANDROID, "string", "android.permission.INTERNET", 16),
    ]))
    elements.append(end_element(5))
    elements.append(start_element(7, [
        attribute(8, NS_ANDROID, "string", "Demo App", 23),    # label (direct string)
        attribute(9, NS_ANDROID, "ref", 0x7F010000, None),     # icon (resource reference)
    ]))
    elements.append(start_element(10, [
        attribute(6, NS_ANDROID, "string", "com.example.demo.MainActivity", 15),
    ]))
    elements.append(start_element(11, []))
    elements.append(start_element(12, [
        attribute(6, NS_ANDROID, "string", "android.intent.action.MAIN", 18),
    ]))
    elements.append(end_element(12))
    elements.append(start_element(13, [
        attribute(6, NS_ANDROID, "string", "android.intent.category.LAUNCHER", 19),
    ]))
    elements.append(end_element(13))
    elements.append(end_element(11))
    elements.append(end_element(10))
    elements.append(end_element(7))
    elements.append(end_element(0))

    body = string_pool(STRINGS) + b"".join(elements)
    return u16(0x0003) + u16(8) + u32(8 + len(body)) + body


# ---------------------------------------------------------------------------
# resources.arsc: package 0x7F, type "drawable" (id 1), key "ic_launcher"
# entry 0 -> string "res/drawable/ic_launcher.png", default config.
# ---------------------------------------------------------------------------

def build_arsc():
    value_pool = string_pool(["res/drawable/ic_launcher.png"])

    type_pool = string_pool(["drawable"])
    key_pool = string_pool(["ic_launcher"])

    config = bytearray(28)
    struct.pack_into("<I", config, 0, 28)   # configSize
    struct.pack_into("<H", config, 14, 0)   # density: default

    type_chunk = bytearray()
    type_chunk += u16(0x0201) + u16(48) + u32(0)          # size patched later
    type_chunk += u8(1) + u8(0) + u16(0)                  # id, flags, reserved
    type_chunk += u32(1)                                  # entryCount
    type_chunk += u32(52)                                 # entriesStart (48 header + 4 offset)
    type_chunk += bytes(config)                           # 28 bytes
    type_chunk += u32(0)                                  # dense offset table: entry 0 at 0
    type_chunk += u16(8) + u16(0) + u32(0)                # entry: size, flags, key
    type_chunk += u16(8) + u8(0) + u8(0x03) + u32(0)      # value: string, index 0
    struct.pack_into("<I", type_chunk, 4, len(type_chunk))
    assert len(type_chunk) == 68

    package = bytearray()
    package += u16(0x0200) + u16(288) + u32(0)            # size patched later
    package += u32(0x7F)                                  # package id
    name_field = "demo".encode("utf-16-le") + b"\x00" * (256 - 8)
    package += name_field
    package += u32(288)                                   # typeStrings offset
    package += u32(1)                                     # lastPublicType
    package += u32(288 + len(type_pool))                  # keyStrings offset
    package += u32(1)                                     # lastPublicKey
    package += b"\x00\x00\x00\x00"                        # header padding (284 -> 288)
    assert len(package) == 288
    package += type_pool
    package += key_pool
    package += type_chunk
    struct.pack_into("<I", package, 4, len(package))

    table = bytearray(u16(0x0002) + u16(12) + u32(0) + u32(1))
    table += value_pool
    table += bytes(package)
    struct.pack_into("<I", table, 4, len(table))
    return bytes(table)


# ---------------------------------------------------------------------------
# Minimal valid 8x8 grayscale PNG.
# ---------------------------------------------------------------------------

def build_png():
    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

    ihdr = struct.pack(">IIBBBBB", 8, 8, 8, 0, 0, 0, 0)
    raw = b"".join(b"\x00" + b"\xAA" * 8 for _ in range(8))
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b"")


# ---------------------------------------------------------------------------
# Verification: re-parse the generated AXML and ARSC chunks.
# ---------------------------------------------------------------------------

def verify_axml(data):
    ok = True
    type_, hs, size = struct.unpack("<HHI", data[:8])
    assert type_ == 0x0003 and hs == 8 and size == len(data), "AXML file header mismatch"
    cursor = 8
    # string pool
    ptype, phs, psize = struct.unpack("<HHI", data[cursor:cursor + 8])
    assert ptype == 0x0001 and phs == 28, "AXML pool header mismatch"
    count, styles, flags, sstart, sstyles = struct.unpack("<IIIII", data[cursor + 8:cursor + 28])
    assert flags & 0x100, "AXML pool must be UTF-8"
    offsets = [struct.unpack("<I", data[cursor + phs + 4 * i:cursor + phs + 4 * i + 4])[0] for i in range(count)]
    strings = []
    for off in offsets:
        p = cursor + sstart + off
        n1 = data[p]
        assert n1 < 0x80
        n2 = data[p + 1]
        assert n2 < 0x80
        raw = data[p + 2:p + 2 + n2]
        assert data[p + 2 + n2] == 0, "utf8 terminator missing"
        strings.append(raw.decode("utf-8"))
    for expected, actual in zip(STRINGS, strings):
        if expected != actual:
            print("VERIFY FAIL: string mismatch", expected, actual)
            ok = False
    print("VERIFY OK: AXML pool,", len(strings), "strings")
    cursor += psize
    depth = 0
    opened = []
    while cursor + 8 <= size:
        ctype, chs, csize = struct.unpack("<HHI", data[cursor:cursor + 8])
        if ctype == 0x0102:
            name_idx = struct.unpack("<I", data[cursor + 16 + 4:cursor + 16 + 8])[0]
            attr_count = struct.unpack("<H", data[cursor + 16 + 12:cursor + 16 + 14])[0]
            opened.append(strings[name_idx])
            depth += 1
            print("VERIFY: start", strings[name_idx], "attrs:", attr_count)
        elif ctype == 0x0103:
            name_idx = struct.unpack("<I", data[cursor + 20:cursor + 24])[0]
            top = opened.pop()
            if top != strings[name_idx]:
                print("VERIFY FAIL: end/start mismatch", top, strings[name_idx])
                ok = False
            depth -= 1
        cursor += csize
    if depth != 0 or opened:
        print("VERIFY FAIL: unbalanced elements")
        ok = False
    return ok


def verify_arsc(data):
    ok = True
    type_, hs, size, pkg_count = struct.unpack("<HHII", data[:12])
    assert type_ == 0x0002 and hs == 12 and size == len(data) and pkg_count == 1, "ARSC table header mismatch"
    cursor = 12
    ptype, phs, psize = struct.unpack("<HHI", data[cursor:cursor + 8])
    assert ptype == 0x0001, "ARSC value pool missing"
    cursor += psize
    pkg_type, pkg_hs, pkg_size, pkg_id = struct.unpack("<HHII", data[cursor:cursor + 12])
    assert pkg_type == 0x0200 and pkg_hs == 288 and pkg_id == 0x7F, "ARSC package header mismatch"
    type_strings_off, _lpt, key_strings_off, _lpk = struct.unpack("<IIII", data[cursor + 268:cursor + 284])
    for off in (type_strings_off, key_strings_off):
        ctype, chs, _ = struct.unpack("<HHI", data[cursor + off:cursor + off + 8])
        assert ctype == 0x0001, "ARSC inner pool missing at %d" % off
    # Walk the package inner chunks: two string pools, then the TYPE chunk.
    inner = cursor + pkg_hs
    type_chunk_pos = None
    while inner + 8 <= cursor + pkg_size:
        itype, ihs, isize = struct.unpack("<HHI", data[inner:inner + 8])
        if itype == 0x0201:
            type_chunk_pos = inner
            break
        assert itype == 0x0001, "unexpected inner chunk type 0x%x" % itype
        inner += isize
    assert type_chunk_pos is not None, "ARSC type chunk missing"
    ttype, ths, tsize = struct.unpack("<HHI", data[type_chunk_pos:type_chunk_pos + 8])
    tc = type_chunk_pos
    assert ttype == 0x0201, "ARSC type chunk missing after pools"
    tid = data[tc + 8]
    entry_count, entries_start = struct.unpack("<II", data[tc + 12:tc + 20])
    assert tid == 1 and entry_count == 1 and entries_start == ths + 4, "ARSC type fields mismatch"
    off0 = struct.unpack("<I", data[tc + ths:tc + ths + 4])[0]
    assert off0 == 0, "ARSC dense offset mismatch"
    entry_base = tc + entries_start
    key0 = struct.unpack("<I", data[entry_base + 4:entry_base + 8])[0]
    dtype = data[entry_base + 11]
    ddata = struct.unpack("<I", data[entry_base + 12:entry_base + 16])[0]
    assert key0 == 0 and dtype == 0x03 and ddata == 0, "ARSC entry value mismatch"
    print("VERIFY OK: ARSC package/type/entry")
    return ok


def main():
    os.makedirs(os.path.dirname(FIXTURE), exist_ok=True)
    png = build_png()
    with zipfile.ZipFile(FIXTURE, "w", zipfile.ZIP_STORED) as zf:
        zf.writestr("AndroidManifest.xml", build_axml())
        zf.writestr("resources.arsc", build_arsc())
        zf.writestr("res/drawable/ic_launcher.png", png)
        zf.writestr("assets/data.txt", b"hello")

    ok = True
    with zipfile.ZipFile(FIXTURE) as zf:
        axml = zf.read("AndroidManifest.xml")
        arsc = zf.read("resources.arsc")
        icon = zf.read("res/drawable/ic_launcher.png")
        print("sizes: axml=%d arsc=%d png=%d" % (len(axml), len(arsc), len(icon)))
        assert icon[:4] == b"\x89PNG"
        ok = verify_axml(axml) and ok
        ok = verify_arsc(arsc) and ok
    print("fixture written:", FIXTURE)
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
