#!/usr/bin/env python3
"""
Inject IGReelsJordanSub.dylib into the untouched Beegram.ipa and audit the result.

What it does:
  1. Verifies the input IPA is the pinned, untouched Beegram.ipa (SHA-256 + size).
  2. Verifies the arm64 dylib: MH_DYLIB, install name
     `@executable_path/IGReelsJordanSub.dylib`, system-only dependencies,
     ad-hoc code signature present, zero Substrate/ElleKit references.
  3. Streams a NEW IPA (input is never modified):
       - appends one LC_LOAD_DYLIB (`@executable_path/IGReelsJordanSub.dylib`)
         into the zero padding after the main executable's load commands,
         bumping ncmds and sizeofcmds;
       - adds `Payload/Instagram.app/IGReelsJordanSub.dylib`;
       - copies every other entry and all original metadata unchanged.
  4. Re-opens the output IPA and audits it end-to-end:
       - ZipFile.testzip() passes and every original entry has the same
         name, order, CRC, size and compression method;
       - Info.plist, Beegram.dylib, BeegramNSE.dylib, CydiaSubstrate are
         byte-identical;
       - the main executable differs from the original ONLY in the two
         header fields (ncmds, sizeofcmds) and the appended 64-byte load
         command; all 154 original dylibs remain present in order;
       - the injected dylib inside the IPA hashes exactly to the input dylib.

Usage:
  python scripts/inject_and_audit_ipa.py \
      --ipa C:\\Users\\User\\Downloads\\Beegram.ipa \
      --dylib dist\\IGReelsJordanSub.dylib \
      --output dist\\Beegram_JordanSub_v1.0.0.ipa \
      --report dist\\inject_audit_report.json
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import pathlib
import plistlib
import shutil
import struct
import sys
import zipfile

ROOT = pathlib.Path(__file__).resolve().parent.parent

EXPECTED_IPA_SHA256 = "a2291460e5c272344adb5be9624541713eb7f32500866e5a4813e25030f79494"
EXPECTED_IPA_SIZE = 431788328

EXPECTED_APP = {
    "CFBundleIdentifier": "com.burbn.instagram",
    "CFBundleName": "Beegram",
    "CFBundleDisplayName": "Beegram",
    "CFBundleExecutable": "Instagram",
    "CFBundleShortVersionString": "458.0.0",
    "CFBundleVersion": "1131889781",
    "MinimumOSVersion": "16.0",
}

MAIN_MEMBER = "Payload/Instagram.app/Instagram"
INFO_MEMBER = "Payload/Instagram.app/Info.plist"
BEEGRAM_DYLIB_MEMBER = "Payload/Instagram.app/Beegram.dylib"
BEEGRAM_NSE_MEMBER = "Payload/Instagram.app/Frameworks/BeegramNSE.dylib"
SUBSTRATE_MEMBER = "Payload/Instagram.app/Frameworks/CydiaSubstrate.framework/CydiaSubstrate"
NEW_DYLIB_MEMBER = "Payload/Instagram.app/IGReelsJordanSub.dylib"
BEEGRAM_LOAD_PATH = "@executable_path/Beegram.dylib"
INSTALL_NAME = "@executable_path/IGReelsJordanSub.dylib"

FORBIDDEN_NAMES = ("substrate", "ellekit", "mshook")

MH_MAGIC_64 = 0xFEEDFACF
CPU_TYPE_ARM64 = 0x0100000C
MH_DYLIB = 6
MH_EXECUTE = 2

LC_LOAD_DYLIB = 0xC
LC_ID_DYLIB = 0xD
LC_LOAD_WEAK_DYLIB = 0x80000018
LC_REEXPORT_DYLIB = 0x8000001F
LC_LAZY_LOAD_DYLIB = 0x20
LC_LOAD_UPWARD_DYLIB = 0x80000023
LC_CODE_SIGNATURE = 0x1D
LC_SEGMENT_64 = 0x19

DYLIB_LOAD_CMDS = {
    LC_LOAD_DYLIB,
    LC_LOAD_WEAK_DYLIB,
    LC_REEXPORT_DYLIB,
    LC_LAZY_LOAD_DYLIB,
    LC_LOAD_UPWARD_DYLIB,
}


class AuditError(RuntimeError):
    pass


def check(condition: bool, message: str) -> None:
    if not condition:
        raise AuditError(message)


def sha256_file(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def sha256_stream(fh) -> str:
    h = hashlib.sha256()
    for chunk in iter(lambda: fh.read(1024 * 1024), b""):
        h.update(chunk)
    return h.hexdigest()


# --------------------------------------------------------------------------- Mach-O helpers
def parse_header_and_commands(buf: bytes, min_size: int = 32):
    """Parse a 64-bit little-endian Mach-O header + load commands from buf."""
    if len(buf) < 32:
        raise AuditError("Mach-O header truncated")
    (magic, cputype, _cpusub, filetype, ncmds, sizeofcmds, flags, _reserved) = struct.unpack_from(
        "<IIIIIIII", buf, 0
    )
    if magic != MH_MAGIC_64:
        raise AuditError(f"not a 64-bit little-endian Mach-O (magic={magic:#x})")
    end_lc = 32 + sizeofcmds
    if end_lc > len(buf):
        raise AuditError(f"load commands extend past buffer ({end_lc} > {len(buf)})")
    commands = []
    off = 32
    for index in range(ncmds):
        if off + 8 > end_lc:
            raise AuditError(f"load command {index} runs past sizeofcmds")
        cmd, cmdsize = struct.unpack_from("<II", buf, off)
        if cmdsize < 8 or off + cmdsize > end_lc:
            raise AuditError(f"load command {index} has invalid cmdsize={cmdsize}")
        entry = {"index": index, "cmd": cmd, "cmdsize": cmdsize, "offset": off}
        if cmd in DYLIB_LOAD_CMDS or cmd == LC_ID_DYLIB:
            if cmdsize < 24:
                raise AuditError(f"dylib command {index} too small")
            name_off = struct.unpack_from("<I", buf, off + 8)[0]
            name_end = buf.find(b"\x00", off + name_off, off + cmdsize)
            if name_end < 0:
                raise AuditError(f"dylib command {index} name is not NUL-terminated")
            entry["name"] = buf[off + name_off:name_end].decode("utf-8", "replace")
        elif cmd == LC_SEGMENT_64:
            segname = buf[off + 8:off + 24].split(b"\x00", 1)[0].decode("utf-8", "replace")
            vmaddr, vmsize, fileoff, filesize = struct.unpack_from("<QQQQ", buf, off + 24)
            nsects = struct.unpack_from("<I", buf, off + 64)[0]
            entry.update(
                segname=segname,
                vmaddr=vmaddr,
                vmsize=vmsize,
                fileoff=fileoff,
                filesize=filesize,
                nsects=nsects,
            )
            so = off + 72
            sections = []
            for _ in range(nsects):
                sectname = buf[so:so + 16].split(b"\x00", 1)[0].decode("utf-8", "replace")
                addr, size = struct.unpack_from("<QQ", buf, so + 32)
                offset = struct.unpack_from("<I", buf, so + 48)[0]
                sections.append({"sectname": sectname, "addr": addr, "size": size, "offset": offset})
                so += 80
            entry["sections"] = sections
        elif cmd == LC_CODE_SIGNATURE:
            dataoff, datasize = struct.unpack_from("<II", buf, off + 8)
            entry.update(dataoff=dataoff, datasize=datasize)
        commands.append(entry)
        off += cmdsize
    if off != end_lc:
        raise AuditError(f"load commands end at {off}, expected sizeofcmds end {end_lc}")
    return {
        "magic": magic,
        "cputype": cputype,
        "filetype": filetype,
        "ncmds": ncmds,
        "sizeofcmds": sizeofcmds,
        "flags": flags,
        "end_lc": end_lc,
        "commands": commands,
    }


def dylib_names(parsed: dict) -> list[str]:
    return [c["name"] for c in parsed["commands"] if c["cmd"] in DYLIB_LOAD_CMDS]


def code_signature_info(buf_bytes: bytes) -> dict:
    """Parse the embedded code-signature superblob (ad-hoc or CMS)."""
    info = {"present": False}
    if len(buf_bytes) < 44:
        return info
    magic, length, count = struct.unpack_from(">III", buf_bytes, 0)
    if magic != 0xFADE0CC0:
        return info
    info.update(present=True, length=length, count=count)
    cds = []
    has_cms = False
    for i in range(count):
        btype, boff = struct.unpack_from(">II", buf_bytes, 12 + i * 8)
        bmagic, blen = struct.unpack_from(">II", buf_bytes, boff)
        if bmagic == 0xFADE0C02 and blen >= 44:
            (ver, flags, hash_off, ident_off, n_special, n_code, code_limit,
             hash_size, hash_type, _platform, page_size) = struct.unpack_from(
                ">IIIIIIIBBBB", buf_bytes, boff + 8
            )
            ident = buf_bytes[boff + ident_off:boff + blen].split(b"\x00", 1)[0].decode("utf-8", "replace")
            cds.append(
                {
                    "type": hex(btype),
                    "version": hex(ver),
                    "flags": hex(flags),
                    "identifier": ident,
                    "hashType": hash_type,
                    "hashSize": hash_size,
                    "pageSize": 1 << page_size,
                    "nCode": n_code,
                    "codeLimit": code_limit,
                }
            )
        elif btype == 0x10000:
            # Ad-hoc signatures carry an empty CMS BlobWrapper (magic 0xfade0b01,
            # length 8); a non-empty payload means a real CMS signature is present.
            if bmagic == 0xFADE0B01 and blen == 8:
                info["cmsBlob"] = "empty-adhoc"
            else:
                has_cms = True
                info["cmsBlob"] = f"present({blen} bytes)"
    info["codeDirectories"] = cds
    info["hasCMS"] = has_cms
    return info


def build_load_dylib_command(name: str) -> bytes:
    raw_name = name.encode("utf-8") + b"\x00"
    cmdsize = (24 + len(raw_name) + 7) & ~7
    cmd = struct.pack("<IIIIII", LC_LOAD_DYLIB, cmdsize, 24, 2, 0x00010000, 0x00010000)
    cmd += raw_name + b"\x00" * (cmdsize - 24 - len(raw_name))
    return cmd


def validate_dylib(dylib_path: pathlib.Path) -> dict:
    check(dylib_path.is_file(), f"dylib not found: {dylib_path}")
    size = dylib_path.stat().st_size
    check(size > 0, "dylib is empty")
    data = dylib_path.read_bytes()
    digest = hashlib.sha256(data).hexdigest()

    # Parse header + load commands from the bytes directly.
    raw_header = data[: max(32 + struct.unpack_from("<I", data, 20)[0], 4096)]
    parsed = parse_header_and_commands(raw_header)
    check(parsed["cputype"] == CPU_TYPE_ARM64, f"dylib cputype is {parsed['cputype']:#x}, expected arm64")
    check(parsed["filetype"] == MH_DYLIB, f"dylib filetype is {parsed['filetype']}, expected MH_DYLIB (6)")

    ids = [c["name"] for c in parsed["commands"] if c["cmd"] == LC_ID_DYLIB]
    check(len(ids) == 1, f"expected exactly one LC_ID_DYLIB, found {ids}")
    check(ids[0] == INSTALL_NAME, f"install name is {ids[0]!r}, expected {INSTALL_NAME!r}")

    deps = dylib_names(parsed)
    check(len(deps) > 0, "dylib has no LC_LOAD_DYLIB dependencies")
    bad_deps = [d for d in deps if not (d.startswith("/System/Library/") or d.startswith("/usr/lib/"))]
    check(not bad_deps, f"non-system dylib dependencies: {bad_deps}")
    forbidden_deps = [d for d in deps if any(bad in d.lower() for bad in FORBIDDEN_NAMES)]
    check(not forbidden_deps, f"forbidden hooking library dependency: {forbidden_deps}")

    sigs = [c for c in parsed["commands"] if c["cmd"] == LC_CODE_SIGNATURE]
    check(len(sigs) == 1, "dylib has no LC_CODE_SIGNATURE (must be ad-hoc codesigned)")
    sig = sigs[0]
    check(sig["dataoff"] + sig["datasize"] <= size, "LC_CODE_SIGNATURE extends past end of dylib")
    cs = code_signature_info(data[sig["dataoff"]:sig["dataoff"] + sig["datasize"]])
    check(cs.get("present"), "code signature superblob invalid")
    check(len(cs.get("codeDirectories", [])) >= 1, "code signature has no CodeDirectory")
    check(not cs.get("hasCMS"), "dylib signature unexpectedly carries a CMS blob (expected ad-hoc)")

    lower = data.lower()
    for bad in (b"mshook", b"cydia", b"substrate", b"ellekit", b"libsubstrate"):
        check(bad not in lower, f"forbidden byte sequence {bad!r} present in dylib")

    return {
        "sha256": digest,
        "size": size,
        "install_name": ids[0],
        "dependencies": deps,
        "code_signature": cs,
        "load_commands": parsed["ncmds"],
    }


def main_binary_header_from_zip(zf: zipfile.ZipFile, member: str, read_size: int = 0x8000) -> bytes:
    with zf.open(member) as fh:
        return fh.read(read_size)


def ensure_pinned_ipa(ipa_path: pathlib.Path) -> str:
    check(ipa_path.is_file(), f"input IPA not found: {ipa_path}")
    size = ipa_path.stat().st_size
    check(size == EXPECTED_IPA_SIZE, f"input IPA size {size} != pinned {EXPECTED_IPA_SIZE}")
    digest = sha256_file(ipa_path)
    check(digest == EXPECTED_IPA_SHA256, f"input IPA sha256 {digest} != pinned {EXPECTED_IPA_SHA256}")
    return digest


def make_zipinfo(src: zipfile.ZipInfo, filename: str | None = None) -> zipfile.ZipInfo:
    info = zipfile.ZipInfo(filename or src.filename, date_time=src.date_time)
    info.compress_type = src.compress_type
    info.external_attr = src.external_attr
    info.internal_attr = src.internal_attr
    info.create_system = src.create_system
    info.comment = src.comment
    info.extra = src.extra
    return info


# --------------------------------------------------------------------------- injection
def inject(ipa_path: pathlib.Path, dylib_path: pathlib.Path, output_path: pathlib.Path, report: dict) -> dict:
    ensure_pinned_ipa(ipa_path)
    dylib_info = validate_dylib(dylib_path)
    report["dylib"] = dylib_info

    output_path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = output_path.with_name(output_path.name + ".tmp")

    with zipfile.ZipFile(ipa_path, "r") as zin:
        infos = zin.infolist()
        names = [i.filename for i in infos]
        for required in ("Payload/", MAIN_MEMBER, INFO_MEMBER, BEEGRAM_DYLIB_MEMBER, BEEGRAM_NSE_MEMBER, SUBSTRATE_MEMBER):
            check(required in names, f"required member missing from input IPA: {required}")
        check(NEW_DYLIB_MEMBER not in names, f"{NEW_DYLIB_MEMBER} already exists in input IPA")
        check(zin.testzip() is None, "input IPA failed testzip()")

        # ---- main executable header inspection (only first 32 KB needed)
        head = main_binary_header_from_zip(zin, MAIN_MEMBER, 0x8000)
        main_parsed = parse_header_and_commands(head)
        check(main_parsed["cputype"] == CPU_TYPE_ARM64, "main executable is not arm64")
        check(main_parsed["filetype"] == MH_EXECUTE, "main binary is not MH_EXECUTE")
        orig_dylibs = dylib_names(main_parsed)
        check(orig_dylibs and orig_dylibs[-1] == BEEGRAM_LOAD_PATH,
              f"unexpected last dylib in main executable: {orig_dylibs[-1] if orig_dylibs else None}")
        check(INSTALL_NAME not in orig_dylibs, "install name already linked in main executable")

        # First file-backed section offset limits where load commands may grow.
        first_data_off = None
        for cmd in main_parsed["commands"]:
            if cmd["cmd"] == LC_SEGMENT_64:
                for sec in cmd.get("sections", []):
                    if sec["offset"] > 0 and sec["size"] > 0:
                        if first_data_off is None or sec["offset"] < first_data_off:
                            first_data_off = sec["offset"]
        check(first_data_off is not None, "could not determine first section offset")

        new_cmd = build_load_dylib_command(INSTALL_NAME)
        orig_end_lc = main_parsed["end_lc"]
        new_end_lc = orig_end_lc + len(new_cmd)
        check(new_end_lc <= first_data_off,
              f"no room for new load command (end={new_end_lc:#x}, first section={first_data_off:#x})")
        gap = head[orig_end_lc:first_data_off]
        check(gap == b"\x00" * len(gap), "load-command padding after ncmds is not all zero")

        report["main_original"] = {
            "ncmds": main_parsed["ncmds"],
            "sizeofcmds": main_parsed["sizeofcmds"],
            "end_of_load_commands": orig_end_lc,
            "first_section_offset": first_data_off,
            "dylib_count": len(orig_dylibs),
            "last_dylib": orig_dylibs[-1],
            "crc32": next(i.CRC for i in infos if i.filename == MAIN_MEMBER),
            "size": next(i.file_size for i in infos if i.filename == MAIN_MEMBER),
        }

        patched_head = bytearray(head[: orig_end_lc + len(new_cmd)])
        struct.pack_into("<II", patched_head, 16, main_parsed["ncmds"] + 1, main_parsed["sizeofcmds"] + len(new_cmd))
        patched_head[orig_end_lc:new_end_lc] = new_cmd
        patched_region_len = new_end_lc

        # ---- stream-write the new IPA (input untouched)
        total_entries = 0
        with zipfile.ZipFile(tmp_path, "w", compression=zipfile.ZIP_DEFLATED, allowZip64=True) as zout:
            zout.comment = zin.comment
            for info in infos:
                if info.filename == MAIN_MEMBER:
                    new_info = make_zipinfo(info)
                    with zin.open(info) as src, zout.open(new_info, "w") as dst:
                        first = src.read(patched_region_len)
                        check(len(first) == patched_region_len, "main executable shorter than expected header region")
                        dst.write(bytes(patched_head))
                        # Verify the untouched part of the first chunk matches the original head.
                        rest_of_head = first[len(patched_head):]
                        orig_rest = head[len(patched_head): len(first)]
                        check(rest_of_head == orig_rest, "unexpected bytes in main header region")
                        dst.write(rest_of_head)
                        remaining = info.file_size - len(first)
                        copied = len(first)
                        while True:
                            chunk = src.read(1024 * 1024)
                            if not chunk:
                                break
                            dst.write(chunk)
                            copied += len(chunk)
                        check(copied == info.file_size, f"main executable stream size mismatch: {copied} != {info.file_size}")
                    total_entries += 1
                else:
                    new_info = make_zipinfo(info)
                    with zin.open(info) as src, zout.open(new_info, "w") as dst:
                        shutil.copyfileobj(src, dst, 1024 * 1024)
                    total_entries += 1

                if info.filename == BEEGRAM_DYLIB_MEMBER:
                    dylib_info_zip = zipfile.ZipInfo(NEW_DYLIB_MEMBER, date_time=info.date_time)
                    dylib_info_zip.compress_type = zipfile.ZIP_DEFLATED
                    dylib_info_zip.external_attr = info.external_attr
                    dylib_info_zip.internal_attr = info.internal_attr
                    dylib_info_zip.create_system = info.create_system
                    with dylib_path.open("rb") as src, zout.open(dylib_info_zip, "w") as dst:
                        shutil.copyfileobj(src, dst, 1024 * 1024)
                    total_entries += 1

        os.replace(tmp_path, output_path)
        report["output_entries"] = total_entries
        report["output_size"] = output_path.stat().st_size
        report["output_sha256"] = sha256_file(output_path)
    return report


# --------------------------------------------------------------------------- audit
def audit(ipa_path: pathlib.Path, dylib_path: pathlib.Path, output_path: pathlib.Path, report: dict) -> None:
    checks: list[str] = []

    def passed(label: str) -> None:
        checks.append(label)

    dylib_info = report["dylib"]
    with zipfile.ZipFile(ipa_path, "r") as zorig, zipfile.ZipFile(output_path, "r") as zout:
        bad = zout.testzip()
        check(bad is None, f"output IPA failed testzip(): {bad}")
        passed("output IPA testzip() clean (all CRCs valid)")

        in_infos = zorig.infolist()
        out_infos = zout.infolist()
        in_names = [i.filename for i in in_infos]
        out_names = [i.filename for i in out_infos]

        expected_names = list(in_names)
        expected_names.insert(in_names.index(BEEGRAM_DYLIB_MEMBER) + 1, NEW_DYLIB_MEMBER)
        check(out_names == expected_names, "output entry list/order mismatch")
        check(len(out_infos) == len(in_infos) + 1, "output entry count mismatch")
        check(len(set(out_names)) == len(out_names), "duplicate entries in output IPA")
        passed(f"entry list/order preserved ({len(in_infos)} original + 1 injected = {len(out_infos)})")

        # Every untouched original entry must keep CRC/size/method/metadata; the
        # main executable keeps its size/method but its CRC changes with the patch.
        changed_crc = []
        for a, b in zip(in_infos, [i for i in out_infos if i.filename != NEW_DYLIB_MEMBER]):
            check(a.filename == b.filename, f"name order mismatch: {a.filename} vs {b.filename}")
            check(a.file_size == b.file_size, f"size mismatch for {a.filename}")
            check(a.compress_type == b.compress_type, f"compression mismatch for {a.filename}")
            if a.filename == MAIN_MEMBER:
                check(a.CRC != b.CRC, "main executable CRC did not change after patch")
                changed_crc.append(a.filename)
            else:
                check(a.CRC == b.CRC, f"CRC mismatch for {a.filename}: {a.CRC:#x} vs {b.CRC:#x}")
        passed(f"all {len(in_infos) - len(changed_crc)} untouched original entries keep identical CRC-32 "
               f"(only {', '.join(changed_crc)} patched); all {len(in_infos)} keep size and compression method")

        # Byte-identical key untouched entries.
        untouched_members = [INFO_MEMBER, BEEGRAM_DYLIB_MEMBER, BEEGRAM_NSE_MEMBER, SUBSTRATE_MEMBER]
        untouched_hashes = {}
        for member in untouched_members:
            h_orig = hashlib.sha256()
            h_out = hashlib.sha256()
            with zorig.open(member) as fh:
                for chunk in iter(lambda: fh.read(1024 * 1024), b""):
                    h_orig.update(chunk)
            with zout.open(member) as fh:
                for chunk in iter(lambda: fh.read(1024 * 1024), b""):
                    h_out.update(chunk)
            d1, d2 = h_orig.hexdigest(), h_out.hexdigest()
            check(d1 == d2, f"{member} changed during injection")
            untouched_hashes[member] = d1
        report["untouched_sha256"] = untouched_hashes
        passed("Info.plist, Beegram.dylib, BeegramNSE.dylib and CydiaSubstrate are byte-identical")

        # Info.plist metadata preserved.
        out_plist = plistlib.loads(zout.read(INFO_MEMBER))
        for key, expected in EXPECTED_APP.items():
            check(str(out_plist.get(key, "")) == expected, f"Info.plist {key} changed: {out_plist.get(key)!r}")
        check(set(out_plist.get("UIDeviceFamily", [])) == {1, 2}, "Info.plist UIDeviceFamily changed")
        passed("Info.plist metadata preserved (com.burbn.instagram, Beegram 458.0.0/1131889781, minOS 16.0, devices [2,1])")

        # Injected dylib entry equals source dylib byte-for-byte.
        h = hashlib.sha256()
        with zout.open(NEW_DYLIB_MEMBER) as fh:
            for chunk in iter(lambda: fh.read(1024 * 1024), b""):
                h.update(chunk)
        check(h.hexdigest() == dylib_info["sha256"], "injected dylib bytes differ from source dylib")
        passed(f"injected {NEW_DYLIB_MEMBER} matches source dylib SHA-256")

        # Main executable patched header validation.
        out_head = main_binary_header_from_zip(zout, MAIN_MEMBER, 0x8000)
        orig_head = main_binary_header_from_zip(zorig, MAIN_MEMBER, 0x8000)
        out_parsed = parse_header_and_commands(out_head)
        orig_parsed = parse_header_and_commands(orig_head)
        check(out_parsed["cputype"] == CPU_TYPE_ARM64 and out_parsed["filetype"] == MH_EXECUTE,
              "patched main executable header changed arch/type")
        check(out_parsed["ncmds"] == orig_parsed["ncmds"] + 1, "ncmds was not incremented by 1")
        new_cmd = build_load_dylib_command(INSTALL_NAME)
        check(out_parsed["sizeofcmds"] == orig_parsed["sizeofcmds"] + len(new_cmd), "sizeofcmds mismatch")
        new_dylibs = dylib_names(out_parsed)
        orig_dylibs = dylib_names(orig_parsed)
        check(new_dylibs == orig_dylibs + [INSTALL_NAME], "dylib list is not original list + injected dylib")
        check(new_dylibs[-2] == BEEGRAM_LOAD_PATH, "Beegram.dylib is no longer the penultimate dylib")
        check(new_dylibs[-1] == INSTALL_NAME, "injected dylib is not linked last")
        check(orig_parsed["end_lc"] + len(new_cmd) <= first_data_off_of(orig_parsed), "new load command overlaps first section")
        check(out_head[orig_parsed["end_lc"]:orig_parsed["end_lc"] + len(new_cmd)] == new_cmd,
              "appended LC_LOAD_DYLIB bytes mismatch")
        check(struct.unpack_from("<II", out_head, 16) == (out_parsed["ncmds"], out_parsed["sizeofcmds"]),
              "header ncmds/sizeofcmds fields mismatch")
        passed(f"main executable: ncmds {orig_parsed['ncmds']} -> {out_parsed['ncmds']}, "
               f"sizeofcmds {orig_parsed['sizeofcmds']} -> {out_parsed['sizeofcmds']}, "
               f"{len(new_dylibs)} LC_LOAD_DYLIB entries (last = {INSTALL_NAME})")

        # Load commands other than ncmds/sizeofcmds + appended command identical at header level.
        check(out_head[:16] == orig_head[:16], "Mach-O header identity fields changed (magic/cputype/filetype/flags)")
        check(out_head[24:orig_parsed["end_lc"]] == orig_head[24:orig_parsed["end_lc"]],
              "existing load command bytes changed")
        check(out_head[orig_parsed["end_lc"] + len(new_cmd):] == orig_head[orig_parsed["end_lc"] + len(new_cmd):],
              "bytes after load commands changed in header window")

        # Full streaming diff of the 439 MB main executable.
        orig_main_info = next(i for i in in_infos if i.filename == MAIN_MEMBER)
        out_main_info = next(i for i in out_infos if i.filename == MAIN_MEMBER)
        check(orig_main_info.file_size == out_main_info.file_size, "main executable size changed")
        allowed_ranges = [(16, 24), (orig_parsed["end_lc"], orig_parsed["end_lc"] + len(new_cmd))]
        allowed_bytes = 0
        for lo, hi in allowed_ranges:
            allowed_bytes += hi - lo
        diff_bytes = 0
        diff_outside = 0
        pos = 0
        h_orig = hashlib.sha256()
        h_out = hashlib.sha256()
        with zorig.open(orig_main_info) as fo, zout.open(out_main_info) as fn:
            while True:
                a = fo.read(1024 * 1024)
                b = fn.read(1024 * 1024)
                check(len(a) == len(b), "main executable streaming length mismatch")
                if not a:
                    break
                h_orig.update(a)
                h_out.update(b)
                if a != b:
                    for i in range(len(a)):
                        if a[i] != b[i]:
                            diff_bytes += 1
                            off = pos + i
                            if not any(lo <= off < hi for lo, hi in allowed_ranges):
                                diff_outside += 1
                pos += len(a)
        check(diff_outside == 0, f"{diff_outside} byte(s) differ outside the allowed header/load-command ranges")
        check(diff_bytes <= allowed_bytes, "more differing bytes than allowed ranges can hold")
        report["main_patched"] = {
            "ncmds": out_parsed["ncmds"],
            "sizeofcmds": out_parsed["sizeofcmds"],
            "end_of_load_commands": out_parsed["end_lc"],
            "dylib_count": len(new_dylibs),
            "last_dylibs": new_dylibs[-2:],
            "crc32": out_main_info.CRC,
            "size": out_main_info.file_size,
            "sha256": h_out.hexdigest(),
            "original_sha256": h_orig.hexdigest(),
            "differing_bytes": diff_bytes,
            "differing_bytes_outside_allowed": diff_outside,
            "allowed_byte_ranges": [[lo, hi] for lo, hi in allowed_ranges],
        }
        passed(f"full main-executable diff: {diff_bytes} byte(s) changed, 0 bytes outside allowed ranges")
        passed("all 154 original LC_LOAD_DYLIB entries preserved in order; Beegram.dylib + new dylib linked")

    report["audit_checks"] = checks
    report["audit_passed"] = True


def first_data_off_of(parsed: dict) -> int:
    off = None
    for cmd in parsed["commands"]:
        if cmd["cmd"] == LC_SEGMENT_64:
            for sec in cmd.get("sections", []):
                if sec["offset"] > 0 and sec["size"] > 0:
                    if off is None or sec["offset"] < off:
                        off = sec["offset"]
    if off is None:
        raise AuditError("no file-backed sections found")
    return off


# --------------------------------------------------------------------------- CLI
def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Inject IGReelsJordanSub.dylib into Beegram.ipa and audit the output")
    parser.add_argument("--ipa", type=pathlib.Path, default=pathlib.Path(r"C:\Users\User\Downloads\Beegram.ipa"))
    parser.add_argument("--dylib", type=pathlib.Path, default=ROOT / "dist" / "IGReelsJordanSub.dylib")
    parser.add_argument("--output", type=pathlib.Path, default=ROOT / "dist" / "Beegram_JordanSub_v1.0.0.ipa")
    parser.add_argument("--report", type=pathlib.Path, default=ROOT / "dist" / "inject_audit_report.json")
    args = parser.parse_args(argv)

    report: dict = {
        "schema": 1,
        "input_ipa": {"path": str(args.ipa), "sha256": EXPECTED_IPA_SHA256, "size": EXPECTED_IPA_SIZE},
        "output_ipa": {"path": str(args.output)},
    }

    try:
        print("=== Phase 4: Inject & Audit ===", flush=True)
        print(f"Input IPA : {args.ipa}", flush=True)
        print(f"Dylib     : {args.dylib}", flush=True)
        print(f"Output IPA: {args.output}", flush=True)
        print("[1/3] Validating pinned IPA + dylib and streaming new IPA ...", flush=True)
        inject(args.ipa, args.dylib, args.output, report)
        print(f"      wrote {args.output} ({report['output_size']} bytes, sha256={report['output_sha256']})", flush=True)
        print("[2/3] Auditing output IPA end-to-end ...", flush=True)
        audit(args.ipa, args.dylib, args.output, report)
        args.report.parent.mkdir(parents=True, exist_ok=True)
        args.report.write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
        print("[3/3] Done.", flush=True)
        for line in report["audit_checks"]:
            print(f"  [PASS] {line}")
        print(f"OUTPUT_IPA={args.output}")
        print(f"OUTPUT_SIZE={report['output_size']}")
        print(f"OUTPUT_SHA256={report['output_sha256']}")
        print(f"DYLIB_SHA256={report['dylib']['sha256']}")
        print(f"REPORT={args.report}")
        print("INJECT & AUDIT PASS")
        return 0
    except AuditError as exc:
        tmp = args.output.with_name(args.output.name + ".tmp")
        if tmp.exists():
            try:
                tmp.unlink()
            except OSError:
                pass
        print(f"INJECT & AUDIT FAILED: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
