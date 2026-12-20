#!/usr/bin/env python3
"""Inventory required-reason API references in a built app or archive.

This identifies direct imports and selected Objective-C selector references. It
cannot establish a permitted reason, attribute arguments, or dynamic behavior.
The review still needs source and runtime evidence for each reported category.
"""
import argparse
import json
import plistlib
import re
import subprocess
from pathlib import Path


CATEGORY_PREFIX = "NSPrivacyAccessedAPICategory"
CATEGORIES = {
    "FileTimestamp": {
        "c": {"stat", "fstat", "lstat", "fstatat", "getattrlist", "getattrlistbulk", "fgetattrlist", "getattrlistat"},
        "symbols": {"NSFileCreationDate", "NSFileModificationDate", "NSURLCreationDateKey", "NSURLContentModificationDateKey"},
        "selectors": {"creationDate", "modificationDate", "fileModificationDate"},
        "swift": ("URLResourceKey.creationDateKey", "URLResourceKey.contentModificationDateKey",
                  "FileAttributeKey.creationDate", "FileAttributeKey.modificationDate"),
    },
    "SystemBootTime": {
        "c": {"mach_absolute_time"}, "symbols": set(), "selectors": {"systemUptime"},
        "swift": ("ProcessInfo.systemUptime",),
    },
    "DiskSpace": {
        "c": {"statfs", "statvfs", "fstatfs", "fstatvfs", "getattrlist", "fgetattrlist", "getattrlistat"},
        "symbols": {"NSURLVolumeAvailableCapacityKey", "NSURLVolumeAvailableCapacityForImportantUsageKey",
                    "NSURLVolumeAvailableCapacityForOpportunisticUsageKey", "NSURLVolumeTotalCapacityKey",
                    "NSFileSystemFreeSize", "NSFileSystemSize"},
        "selectors": set(),
        "swift": ("URLResourceKey.volumeAvailableCapacityKey", "URLResourceKey.volumeAvailableCapacityForImportantUsageKey",
                  "URLResourceKey.volumeAvailableCapacityForOpportunisticUsageKey", "URLResourceKey.volumeTotalCapacityKey",
                  "FileAttributeKey.systemFreeSize", "FileAttributeKey.systemSize"),
    },
    "ActiveKeyboards": {
        "c": set(), "symbols": set(), "selectors": {"activeInputModes"}, "swift": ("UITextInputMode.activeInputModes",),
    },
    "UserDefaults": {
        "c": set(), "symbols": {"OBJC_CLASS_$_NSUserDefaults", "OBJC_METACLASS_$_NSUserDefaults"},
        "selectors": set(), "swift": ("Foundation.UserDefaults", "__C.NSUserDefaults"),
    },
}
MACHO_MAGIC = {b"\xcf\xfa\xed\xfe", b"\xfe\xed\xfa\xcf", b"\xce\xfa\xed\xfe", b"\xfe\xed\xfa\xce", b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca", b"\xca\xfe\xba\xbf", b"\xbf\xba\xfe\xca"}


def is_macho(path: Path) -> bool:
    if path.is_symlink() or not path.is_file():
        return False
    with path.open("rb") as stream:
        return stream.read(4) in MACHO_MAGIC


def manifest_for(binary: Path, app: Path) -> tuple[str, dict[str, list[str]]]:
    # A framework or extension owns its own executable's privacy declarations.
    owner = next((parent for parent in binary.parents if parent == app or parent.suffix in {".framework", ".appex", ".app", ".bundle"}), app)
    manifest = owner / "PrivacyInfo.xcprivacy"
    if not manifest.is_file():
        return str(manifest.relative_to(app)), {}
    data = plistlib.loads(manifest.read_bytes())
    declarations = {}
    for entry in data.get("NSPrivacyAccessedAPITypes", []):
        name = entry["NSPrivacyAccessedAPIType"]
        declarations.setdefault(name, []).extend(entry.get("NSPrivacyAccessedAPITypeReasons", []))
    return str(manifest.relative_to(app)), {name: sorted(set(reasons)) for name, reasons in declarations.items()}


def scan_binary(binary: Path, app: Path) -> dict:
    imports = subprocess.run(["xcrun", "nm", "-uj", str(binary)], text=True, capture_output=True, check=True).stdout.splitlines()
    swift_imports = [name for name in imports if name.startswith("_$s") or name.startswith("_$S")]
    demangled = subprocess.run(["xcrun", "swift-demangle", "--compact"], input="\n".join(swift_imports), text=True, capture_output=True, check=True).stdout.splitlines() if swift_imports else []
    selector_output = subprocess.run(["xcrun", "otool", "-v", "-s", "__TEXT", "__objc_methname", str(binary)], text=True, capture_output=True, check=True).stdout
    selectors = {match.group(1) for line in selector_output.splitlines() if (match := re.fullmatch(r"[0-9a-fA-F]+\s+([A-Za-z][A-Za-z0-9:]*)", line))}
    manifest, declared = manifest_for(binary, app)
    findings = {}
    for category, patterns in CATEGORIES.items():
        direct = set()
        for symbol in imports:
            name = symbol.removeprefix("_")
            if name.split("$", 1)[0] in patterns["c"] or name in patterns["symbols"]:
                direct.add(symbol)
        direct.update(name for name in demangled if any(fragment in name for fragment in patterns["swift"]))
        candidates = sorted(selectors & patterns["selectors"])
        if direct or candidates:
            findings[CATEGORY_PREFIX + category] = {"imports": sorted(direct), "selectorCandidates": candidates}
    missing = sorted(category for category in findings if not declared.get(category))
    return {"binary": str(binary.relative_to(app)), "manifest": manifest, "manifestExists": (app / manifest).is_file(),
            "declared": declared, "references": findings, "missingDeclarations": missing}


def audit(path: Path) -> dict:
    if path.suffix == ".xcarchive":
        apps = list((path / "Products/Applications").glob("*.app"))
        if len(apps) != 1:
            raise ValueError(f"Expected exactly one application in {path}")
        path = apps[0]
    info = plistlib.loads((path / "Info.plist").read_bytes())
    candidates = {path / info["CFBundleExecutable"]}
    for plist in path.rglob("Info.plist"):
        if plist.is_symlink():
            continue
        data = plistlib.loads(plist.read_bytes())
        if executable := data.get("CFBundleExecutable"):
            candidates.add(plist.parent / executable)
    candidates.update(path.rglob("*.dylib"))
    # Embedded command executables can be resources without their own Info.plist.
    candidates.update(file for file in path.rglob("*") if file.is_file() and not file.is_symlink() and file.stat().st_mode & 0o111)
    records = [scan_binary(binary, path) for binary in sorted(candidates) if is_macho(binary)]
    return {"bundleIdentifier": info.get("CFBundleIdentifier"), "build": info.get("CFBundleVersion"),
            "binaryCount": len(records), "binaries": records,
            "source": "https://developer.apple.com/documentation/bundleresources/app-privacy-configuration/nsprivacyaccessedapitypes/nsprivacyaccessedapitype"}


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("path", type=Path, help="Signed app or Xcode archive")
    parser.add_argument("--strict", action="store_true", help="Fail on a category reference lacking an adjacent declaration")
    args = parser.parse_args()
    report = audit(args.path.resolve())
    print(json.dumps(report, indent=2))
    if args.strict and any(record["missingDeclarations"] for record in report["binaries"]):
        raise SystemExit(1)


if __name__ == "__main__":
    main()
