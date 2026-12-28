#!/usr/bin/env python3
"""
Phase 1 recon for the target Beegram.ipa.

Verifies the untouched IPA hash/metadata/load commands/embedded binaries, proves
which ObjC symbols actually exist in the IPA, and emits the IPA-derived manifest
`recon/verified_symbols.json` consumed by `scripts/verify_symbols.py` on CI.

Usage:
  python scripts/recon_beegram.py [--ipa PATH] [--no-manifest] [--json-out PATH]
"""

from __future__ import annotations

import argparse
import hashlib
import json
import pathlib
import plistlib
import struct
import sys
import tempfile
import zipfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))

from macho_objc import MachOImage, LC_SYMTAB  # noqa: E402
import verify_symbols as vs  # noqa: E402

EXPECTED_APP = {
    "CFBundleIdentifier": "com.burbn.instagram",
    "CFBundleName": "Beegram",
    "CFBundleDisplayName": "Beegram",
    "CFBundleExecutable": "Instagram",
    "CFBundleShortVersionString": "458.0.0",
    "CFBundleVersion": "1131889781",
    "MinimumOSVersion": "16.0",
}
EXPECTED_UIDEVICE_FAMILY = {1, 2}

MEMBER_MAIN = "Payload/Instagram.app/Instagram"
MEMBER_INFO = "Payload/Instagram.app/Info.plist"
MEMBER_BEEGRAM = "Payload/Instagram.app/Beegram.dylib"
MEMBER_BEEGRAM_NSE = "Payload/Instagram.app/Frameworks/BeegramNSE.dylib"
MEMBER_FB = "Payload/Instagram.app/Frameworks/FBSharedFramework.framework/FBSharedFramework"
MEMBER_SUBSTRATE = "Payload/Instagram.app/Frameworks/CydiaSubstrate.framework/CydiaSubstrate"


def sha256_file(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def symtab_undefined_names(img: MachOImage) -> set[str]:
    """Return undefined symbol names from LC_SYMTAB (N_TYPE == N_UNDF == 0)."""
    names: set[str] = set()
    for i in range(img.symtab_count):
        off = img.symtab_offset + i * 16
        if off + 16 > len(img.buf):
            break
        strx, ntype, _nsect, _ndesc, _nval = struct.unpack_from("<IBBHQ", img.buf, off)
        if (ntype & 0x0E) != 0:  # keep N_UNDF (undefined) symbols of any ext bit
            continue
        so = img.strtab_offset + strx
        end = img.buf.find(b"\x00", so)
        if end > so:
            names.add(bytes(img.buf[so:end]).decode("utf-8", "replace"))
    return names


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Recon Beegram.ipa and emit verified symbol manifest")
    parser.add_argument("--ipa", type=pathlib.Path, default=None)
    parser.add_argument("--no-manifest", action="store_true")
    parser.add_argument("--json-out", type=pathlib.Path, default=None)
    args = parser.parse_args(argv)

    ipa_path = args.ipa or vs.find_default_ipa()
    if ipa_path is None or not ipa_path.is_file():
        print("FAIL: Beegram.ipa not found (pass --ipa)")
        return 1

    errors: list[str] = []
    report: dict = {"ipa": {}, "app": {}, "binaries": {}, "load_commands": {}, "symbols": {}}

    # ---------------------------------------------------------------- IPA hash
    size = ipa_path.stat().st_size
    digest = sha256_file(ipa_path)
    report["ipa"] = {
        "file": ipa_path.name,
        "path": str(ipa_path),
        "size": size,
        "sha256": digest,
        "sha256_matches_pinned": digest == vs.EXPECTED_IPA_SHA256 and size == vs.EXPECTED_IPA_SIZE,
    }
    if not report["ipa"]["sha256_matches_pinned"]:
        errors.append(f"IPA hash/size mismatch: {digest} ({size} bytes)")

    with zipfile.ZipFile(ipa_path) as zf:
        names = set(zf.namelist())
        for required in (MEMBER_MAIN, MEMBER_INFO, MEMBER_BEEGRAM, MEMBER_BEEGRAM_NSE, MEMBER_FB):
            if required not in names:
                errors.append(f"required IPA member missing: {required}")

        info = plistlib.loads(zf.read(MEMBER_INFO)) if MEMBER_INFO in names else {}
        app_info = {k: str(info.get(k, "")) for k in EXPECTED_APP}
        report["app"] = dict(app_info)
        report["app"]["UIDeviceFamily"] = list(info.get("UIDeviceFamily", []))
        for key, expected in EXPECTED_APP.items():
            if app_info.get(key) != expected:
                errors.append(f"Info.plist {key}: expected {expected!r}, got {app_info.get(key)!r}")
        if set(info.get("UIDeviceFamily", [])) != EXPECTED_UIDEVICE_FAMILY:
            errors.append(f"Info.plist UIDeviceFamily unexpected: {info.get('UIDeviceFamily')}")

        frameworks = sorted(
            n.split("/")[3] for n in names
            if n.startswith("Payload/Instagram.app/Frameworks/") and len(n.split("/")) > 4 and n.split("/")[3]
        )
        frameworks = sorted(set(frameworks))
        report["frameworks"] = frameworks
        report["binaries"] = {
            "main": MEMBER_MAIN,
            "beegram_dylib": MEMBER_BEEGRAM,
            "beegram_nse_dylib": MEMBER_BEEGRAM_NSE,
            "fb_shared_framework": MEMBER_FB,
            "cydia_substrate_present": MEMBER_SUBSTRATE in names,
            "standalone_app_core_framework_present": any(
                n.startswith("Payload/Instagram.app/InstagramAppCoreFramework") for n in names
            ),
        }
        if not report["binaries"]["cydia_substrate_present"]:
            errors.append("CydiaSubstrate.framework/CydiaSubstrate missing (expected existing Beegram runtime)")
        if report["binaries"]["standalone_app_core_framework_present"]:
            errors.append("Unexpected standalone InstagramAppCoreFramework binary at app root")

        # Extract binaries needed for Mach-O inspection.
        with tempfile.TemporaryDirectory(prefix="igrsub_recon_") as td:
            work = pathlib.Path(td)
            extracted: dict[str, pathlib.Path] = {}
            for key, member in (
                ("main", MEMBER_MAIN),
                ("beegram", MEMBER_BEEGRAM),
                ("beegram_nse", MEMBER_BEEGRAM_NSE),
                ("fb", MEMBER_FB),
                ("substrate", MEMBER_SUBSTRATE),
            ):
                if member not in names:
                    continue
                out_path = work / key
                with zf.open(member) as src, out_path.open("wb") as dst:
                    while True:
                        chunk = src.read(1024 * 1024)
                        if not chunk:
                            break
                        dst.write(chunk)
                extracted[key] = out_path

            report["binaries"]["sizes"] = {k: p.stat().st_size for k, p in extracted.items()}

            # Load-command inspection (no ObjC parsing needed).
            lc_imgs: dict[str, MachOImage] = {}
            for key in ("main", "beegram", "beegram_nse", "fb"):
                if key in extracted:
                    lc_imgs[key] = MachOImage(str(extracted[key]), load_objc=False)
            try:
                main_img = lc_imgs.get("main")
                if main_img is not None:
                    main_dylibs = [d for d in main_img.dylibs if d.kind != "LC_ID_DYLIB"]
                    main_info = {
                        "filetype": main_img.filetype,
                        "cputype": main_img.cputype,
                        "size": main_img.size,
                        "dylib_count": len(main_dylibs),
                        "last_dylib": main_dylibs[-1].name if main_dylibs else "",
                        "beegram_dylib_linked": any(d.name == "@executable_path/Beegram.dylib" for d in main_dylibs),
                        "rpaths": list(main_img.rpaths),
                    }
                    report["load_commands"]["main"] = main_info
                    if main_info["last_dylib"] != "@executable_path/Beegram.dylib":
                        errors.append(f"main last LC_LOAD_DYLIB unexpected: {main_info['last_dylib']!r}")
                    if "@executable_path/Frameworks" not in main_info["rpaths"]:
                        errors.append("main rpath @executable_path/Frameworks missing")
                    if main_info["size"] != extracted["main"].stat().st_size:
                        errors.append("main binary size inconsistent")
                bee_img = lc_imgs.get("beegram")
                if bee_img is not None:
                    bee_names = [d.name for d in bee_img.dylibs]
                    bee_undef = symtab_undefined_names(bee_img)
                    bee_info = {
                        "id": next((d.name for d in bee_img.dylibs if d.kind == "LC_ID_DYLIB"), ""),
                        "dylibs": bee_names,
                        "rpaths": list(bee_img.rpaths),
                        "links_cydia_substrate": any("CydiaSubstrate" in n for n in bee_names),
                        "uses_MSHookMessageEx": "_MSHookMessageEx" in bee_undef,
                        "undefined_symbol_count": len(bee_undef),
                    }
                    report["load_commands"]["beegram"] = bee_info
                    if not bee_info["links_cydia_substrate"]:
                        errors.append("Beegram.dylib does not link CydiaSubstrate as expected")
                    if not bee_info["uses_MSHookMessageEx"]:
                        errors.append("Beegram.dylib does not import _MSHookMessageEx as expected")
                fb_img = lc_imgs.get("fb")
                if fb_img is not None:
                    report["load_commands"]["fb_shared_framework"] = {
                        "id": next((d.name for d in fb_img.dylibs if d.kind == "LC_ID_DYLIB"), ""),
                        "size": fb_img.size,
                    }
            finally:
                for img in lc_imgs.values():
                    img.close()

            # ObjC symbol verification against filtered class metadata.
            objc_imgs: dict[str, MachOImage] = {}
            for image_name, key in (
                ("Instagram", "main"),
                ("FBSharedFramework", "fb"),
                ("Beegram", "beegram"),
                ("BeegramNSE", "beegram_nse"),
            ):
                if key not in extracted:
                    continue
                objc_imgs[image_name] = MachOImage(
                    str(extracted[key]), class_filter=vs.required_class_filter(image_name)
                )
            try:
                actual = vs.collect_actual(objc_imgs)
                literals = vs.extract_bridge_literals()
                sym_errors, stats = vs.verify_actual(actual, literals)
                errors.extend(sym_errors)
                report["symbols"] = {
                    "stats": stats,
                    "verified": {
                        image: {
                            cls: {
                                "instance_methods": rec.get("instance", {}),
                                "class_methods": rec.get("class", {}),
                                "ivars": rec.get("ivars", {}),
                            }
                            for cls, rec in classes.items()
                        }
                        for image, classes in actual.items()
                    },
                    "bridge_literals": literals,
                }
                if not args.no_manifest:
                    manifest_path = vs.DEFAULT_MANIFEST
                    manifest_path.parent.mkdir(parents=True, exist_ok=True)
                    manifest = vs.build_manifest(
                        actual,
                        report["ipa"],
                        report["app"],
                    )
                    manifest["frameworks"] = report["frameworks"]
                    manifest["load_commands"] = report["load_commands"]
                    manifest_path.write_text(
                        json.dumps(manifest, indent=2, ensure_ascii=False, sort_keys=True) + "\n",
                        encoding="utf-8",
                    )
                    report["manifest_written"] = str(manifest_path.relative_to(ROOT))
            finally:
                for img in objc_imgs.values():
                    img.close()

    # -------------------------------------------------------------------- output
    print("=== Beegram.ipa Recon ===")
    print(f"IPA: {report['ipa']['file']} size={report['ipa']['size']} sha256={report['ipa']['sha256']}")
    print(f"App: {report['app']['CFBundleDisplayName']} ({report['app']['CFBundleName']}) "
          f"{report['app']['CFBundleIdentifier']} v{report['app']['CFBundleShortVersionString']} "
          f"build {report['app']['CFBundleVersion']} minOS {report['app']['MinimumOSVersion']} "
          f"devices {report['app']['UIDeviceFamily']}")
    print(f"Frameworks: {', '.join(report.get('frameworks', []))}")
    print("Binaries: " + json.dumps(report.get("binaries", {}), ensure_ascii=False))
    print("Load commands: " + json.dumps(report.get("load_commands", {}), ensure_ascii=False))
    sym_stats = report.get("symbols", {}).get("stats", {})
    print("Symbols: " + json.dumps(sym_stats, ensure_ascii=False))
    if "manifest_written" in report:
        print(f"Manifest written: {report['manifest_written']}")
    if args.json_out:
        args.json_out.write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
        print(f"JSON report written: {args.json_out}")

    if errors:
        print(f"RECON FAILED ({len(errors)} error(s)):")
        for err in errors:
            print(f"  - {err}")
        return 1
    print("RECON PASS: IPA metadata, load commands, and 100% of bridge symbols verified (0 missing, 0 guessed).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
