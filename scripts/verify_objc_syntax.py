#!/usr/bin/env python3
"""
Static verification suite for the standalone IGReelsJordanSub Objective-C modules.

Checks:
  1. All 10 expected .h/.m module pairs exist and are non-empty.
  2. Balanced braces {}, parentheses (), and brackets [] across Objective-C code
     (ignoring strings, char literals, and comments).
  3. ARC hygiene (zero manual retain/release/autorelease calls).
  4. Strict nullability annotations (NS_ASSUME_NONNULL_BEGIN/END) in every header.
  5. Only standard iOS system frameworks imported (Foundation, UIKit, AVFoundation,
     QuartzCore, CoreGraphics, os/lock.h) plus Apple's objc/runtime.h for the bridge.
  6. Zero TODO/FIXME/placeholder stubs, zero NSLog spam, zero private UIAlertAction KVC,
     zero `__block os_unfair_lock`, and zero hardcoded API keys.
  7. Every local #import "..." resolves to an existing header inside src/.
"""

from __future__ import annotations

import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
SRC_DIR = ROOT / "src"

EXPECTED_MODULES = [
    "IGRSUBConfig",
    "IGRSUBLogger",
    "IGRSUBQuotaPool",
    "IGRSUBMediaExtractor",
    "IGRSUBGeminiClient",
    "IGRSUBCaptionView",
    "IGRSUBSyncController",
    "IGRSUBSettingsViewController",
    "IGRSUBCoordinator",
    "IGRSUBBridge",
]

ALLOWED_SYS_IMPORTS = {
    "Foundation/Foundation.h",
    "UIKit/UIKit.h",
    "AVFoundation/AVFoundation.h", "CoreMedia/CoreMedia.h",
    "QuartzCore/QuartzCore.h",
    "CoreGraphics/CoreGraphics.h",
    "os/lock.h",
    "objc/runtime.h",
    "objc/message.h",
}

FORBIDDEN_PATTERNS = [
    (r"\bTODO\b|\bFIXME\b|\bXXX\b", "Leftover TODO/FIXME/XXX marker"),
    (r"\bNSLog\s*\(", "Direct NSLog call (use IGRSUBLogger)"),
    (r"\b(__block)\s+os_unfair_lock\b", "Unsafe __block os_unfair_lock (moves on Block_copy)"),
    (r"setValue\s*:\s*[^;]*forKey\s*:\s*@\"image\"", "Private UIAlertAction KVC key"),
    (r"AIza[0-9A-Za-z_\-]{20,}", "Possible hardcoded Google API key"),
    (r"AQ\.[0-9A-Za-z_\-]{20,}", "Possible hardcoded API token"),
    (r"\b(retain|release|autorelease)\b(?!\s*pool)", "Manual ref-count call incompatible with ARC"),
    (r"MSSH|MSHook|%hook|%orig|%ctor", "Third-party tweak hook syntax present"),
]


def strip_objc_comments_and_strings(text: str) -> str:
    """Replace comments and string/char literals with spaces while preserving newlines."""
    out: list[str] = []
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        nxt = text[i + 1] if i + 1 < n else ""
        if ch == "/" and nxt == "/":
            i += 2
            while i < n and text[i] != "\n":
                out.append(" ")
                i += 1
        elif ch == "/" and nxt == "*":
            out.append("  ")
            i += 2
            while i + 1 < n and not (text[i] == "*" and text[i + 1] == "/"):
                out.append("\n" if text[i] == "\n" else " ")
                i += 1
            if i + 1 < n:
                out.append("  ")
                i += 2
        elif ch == "@" and nxt == '"':
            out.append("  ")
            i += 2
            while i < n and text[i] != '"':
                if text[i] == "\\" and i + 1 < n:
                    out.append("  ")
                    i += 2
                else:
                    out.append("\n" if text[i] == "\n" else " ")
                    i += 1
            if i < n:
                out.append(" ")
                i += 1
        elif ch == '"':
            out.append(" ")
            i += 1
            while i < n and text[i] != '"':
                if text[i] == "\\" and i + 1 < n:
                    out.append("  ")
                    i += 2
                else:
                    out.append("\n" if text[i] == "\n" else " ")
                    i += 1
            if i < n:
                out.append(" ")
                i += 1
        elif ch == "'":
            out.append(" ")
            i += 1
            while i < n and text[i] != "'":
                if text[i] == "\\" and i + 1 < n:
                    out.append("  ")
                    i += 2
                else:
                    out.append(" ")
                    i += 1
            if i < n:
                out.append(" ")
                i += 1
        else:
            out.append(ch)
            i += 1
    return "".join(out)


def check_balanced(code: str, path: pathlib.Path) -> list[str]:
    pairs = {"{": "}", "(": ")", "[": "]"}
    closing = set(pairs.values())
    stack: list[tuple[str, int]] = []
    errors: list[str] = []
    line = 1
    for ch in code:
        if ch == "\n":
            line += 1
        elif ch in pairs:
            stack.append((pairs[ch], line))
        elif ch in closing:
            if not stack:
                errors.append(f"{path.name}:{line}: unmatched closing '{ch}'")
                break
            expected, open_line = stack.pop()
            if ch != expected:
                errors.append(
                    f"{path.name}:{line}: expected '{expected}' (opened line {open_line}), got '{ch}'"
                )
                break
    if stack and not errors:
        expected, open_line = stack[-1]
        errors.append(f"{path.name}:{open_line}: unclosed delimiter (expected '{expected}')")
    return errors


def main() -> int:
    errors: list[str] = []

    for mod in EXPECTED_MODULES:
        for ext in (".h", ".m"):
            p = SRC_DIR / f"{mod}{ext}"
            if not p.is_file() or p.stat().st_size == 0:
                errors.append(f"Missing or empty module file: {p.relative_to(ROOT)}")

    actual_files = sorted(SRC_DIR.glob("*.[hm]"))
    expected_set = {f"{m}{e}" for m in EXPECTED_MODULES for e in (".h", ".m")}
    extras = [p.name for p in actual_files if p.name not in expected_set]
    if extras:
        errors.append(f"Unexpected extra source files: {extras}")

    for path in actual_files:
        raw = path.read_text(encoding="utf-8")
        code = strip_objc_comments_and_strings(raw)

        errors.extend(check_balanced(code, path))

        if path.suffix == ".h":
            if "NS_ASSUME_NONNULL_BEGIN" not in raw or "NS_ASSUME_NONNULL_END" not in raw:
                errors.append(f"{path.name}: missing NS_ASSUME_NONNULL_BEGIN/END")

        for match in re.finditer(r'#import\s+<([^>]+)>', raw):
            hdr = match.group(1)
            if hdr not in ALLOWED_SYS_IMPORTS:
                errors.append(f"{path.name}: disallowed system import <{hdr}>")

        for match in re.finditer(r'#import\s+"([^"]+)"', raw):
            hdr = match.group(1)
            if not (SRC_DIR / hdr).is_file():
                errors.append(f"{path.name}: broken local import \"{hdr}\"")

        # Check forbidden patterns against stripped code for code-level rules, raw for secrets/TODOs.
        for pattern, desc in FORBIDDEN_PATTERNS:
            target = raw if ("TODO" in desc or "key" in desc.lower() or "token" in desc.lower() or "hook" in desc.lower()) else code
            if pattern == r"\b(retain|release|autorelease)\b(?!\s*pool)":
                # Exclude legitimate method/property/string occurrences like UIControlEvent...
                for m in re.finditer(r"\[\s*[^\]]+\b(retain|release|autorelease)\s*\]", code):
                    errors.append(f"{path.name}: {desc}: {m.group(0)}")
                continue
            if re.search(pattern, target):
                errors.append(f"{path.name}: {desc}")

    # Also verify no hardcoded keys leaked into preview or benchmark scripts.
    for extra in (ROOT / "preview" / "ui_preview.html", ROOT / "tests" / "benchmark_gemini.py"):
        if extra.is_file():
            content = extra.read_text(encoding="utf-8")
            for pattern, desc in FORBIDDEN_PATTERNS:
                if "key" in desc.lower() or "token" in desc.lower():
                    if re.search(pattern, content):
                        errors.append(f"{extra.name}: {desc}")

    # Check @implementation/@interface pairs match @end counts
    for path in actual_files:
        code = strip_objc_comments_and_strings(path.read_text(encoding="utf-8"))
        opens = len(re.findall(r"@(interface|implementation|protocol)\b(?!\s+[A-Za-z0-9_]+\s*;)", code))
        ends = len(re.findall(r"@end\b", code))
        # Handle forward `@class` (not counted above) and `@protocol Foo, Bar;`
        proto_fwd = len(re.findall(r"@protocol\s+[A-Za-z0-9_,\s]+;", code))
        if opens - proto_fwd != ends:
            errors.append(f"{path.name}: @interface/@implementation/@protocol ({opens - proto_fwd}) != @end ({ends})")

    if errors:
        print("STATIC VERIFICATION FAILED:")
        for err in errors:
            print(f"  - {err}")
        return 1

    print(f"PASS: Verified {len(actual_files)} Objective-C files ({len(EXPECTED_MODULES)} module pairs).")
    print("  - Balanced delimiters & @interface/@implementation/@end: OK")
    print("  - Strict nullability headers: OK")
    print("  - System frameworks only (Foundation, UIKit, AVFoundation, QuartzCore, CoreGraphics, os/lock.h, objc/runtime.h): OK")
    print("  - ARC hygiene, zero TODO/NSLog/private KVC/hardcoded keys: OK")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
