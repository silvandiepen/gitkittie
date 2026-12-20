#!/usr/bin/env python3
"""Collect copyright notices from source dependencies of rebuilt ios_system frameworks."""
import argparse
import re
from pathlib import Path


def collect(source: Path, dependencies: Path, output: Path, framework: str = "text") -> None:
    paths = set()
    for depfile in dependencies.glob("*.d"):
        for name in re.findall(re.escape(str(source)) + r"/([^\s\\]+)", depfile.read_text()):
            if not name.startswith("build/") and Path(name).suffix in {".c", ".m", ".h", ".cc", ".cpp", ".mm", ".swift"}:
                if (source / name).is_file():
                    paths.add(name)
    if not paths:
        raise SystemExit(f"No {framework} framework source dependencies found")
    notices = {}
    without_header = []
    for name in sorted(paths):
        text = (source / name).read_text(encoding="utf-8")
        header = re.match(r"(?s)\s*(?:(?:/\*.*?\*/|//[^\n]*\n)\s*)+", text)
        blocks = re.findall(r"(?s)/\*.*?\*/|(?:^//[^\n]*\n)+", header.group() if header else "", re.M)
        selected = [block.strip() for block in blocks if re.search(r"copyright|license|redistribution|permission is hereby granted|public domain", block, re.I)]
        if not selected:
            without_header.append(name)
        for block in selected:
            notices.setdefault(block, []).append(name)
    result = [f"ios_system {framework} command framework — source notices", "Pinned source revision: f187d27373865977db4705b38d3a35eec13415ec", "The root ios_system license is bundled separately. The following copyright and license notices are preserved from source dependencies of the built framework."]
    if framework == "shell":
        result.extend(["", "Pinned wasm3 submodule revision: 0e791b31dd4335cc8928bec6a74a9c39edcdefad", (source / "wasm3/LICENSE").read_text(encoding="utf-8")])
    for notice, files in notices.items():
        result.extend(["", "Source files: " + ", ".join(files), notice])
    result.extend(["", "Source files without a separate leading copyright or license declaration in this scan:", *without_header])
    output.write_text("\n".join(result) + "\n", encoding="utf-8")
    print(f"{len(paths)} source dependencies, {len(notices)} distinct notice blocks, {len(without_header)} without a separate leading declaration")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("dependencies", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--framework", choices=["text", "shell", "files"], default="text")
    args = parser.parse_args()
    collect(args.source.resolve(), args.dependencies, args.output, args.framework)
