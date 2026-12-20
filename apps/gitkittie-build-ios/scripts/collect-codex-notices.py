#!/usr/bin/env python3
"""Collect source notices for the pinned, locally built iOS Codex framework.

The inventory covers target compilation depfiles, including conservatively retained
build dependencies. It does not certify license compliance or infer linked symbols.
"""
import argparse
import hashlib
import json
import re
import tomllib
import subprocess
from concurrent.futures import ThreadPoolExecutor
from urllib.parse import urlsplit
from pathlib import Path

NOTICE_PREFIXES = ("license", "licence", "copying", "notice", "unlicense")
SOURCE_SUFFIXES = {".rs", ".c", ".h", ".toml", ".py", ".cpp", ".js", ".ts"}


# Published crates without Cargo VCS metadata. These candidate revisions were
# located in the upstream manifest/source history and are verified against the
# published source and original manifest before collecting their notices.
SOURCE_MATCHES = {
    ("allocative", "0.3.6"): ("fc41670cf9cfebd86ba597925081577897112c51", "allocative"),
    ("display_container", "0.9.0"): ("13efb6d415c4729178dfccc36fa9c87491f0813d", "display_container"),
    ("fxhash", "0.2.1"): ("537570af68de22d2f4bbdd5bee5d6e07268e6f42", ""),
    ("lock_free_hashtable", "0.1.4"): ("48ae5c61c93c808e0831b27104d3bc7262f06bd4", "shed/lock_free_hashtable"),
    ("static_interner", "0.1.2"): ("bb9114292d98db0a2919d37d673bb27f930e6aa1", "shed/static_interner"),
    ("strong_hash", "0.1.0"): ("7ef58762149c23402d89f13af2cb293481ef950e", "gazebo/strong_hash"),
}


def verify_source_match(root: Path, repository: str, revision: str, package_path: str) -> int:
    parsed = urlsplit(repository)
    repo = parsed.path.strip("/").removesuffix(".git")
    if parsed.netloc != "github.com" or repo.count("/") != 1:
        return 0
    url = f"https://api.github.com/repos/{repo}/git/trees/{revision}?recursive=1"
    result = subprocess.run(["curl", "--fail", "--silent", "--show-error", "--location",
                             "--connect-timeout", "5", "--max-time", "30", url], capture_output=True)
    if result.returncode:
        return 0
    tree = json.loads(result.stdout)
    if tree.get("truncated"):
        return 0
    blobs = {entry["path"]: entry["sha"] for entry in tree["tree"] if entry["type"] == "blob"}
    paths = [*root.rglob("*.rs"), root / "Cargo.toml.orig"]
    for file in paths:
        if not file.is_file():
            return 0
        relative = file.relative_to(root).as_posix().removesuffix(".orig")
        source_path = f"{package_path}/{relative}".lstrip("/")
        data = file.read_bytes()
        blob_hash = hashlib.sha1(f"blob {len(data)}\0".encode() + data).hexdigest()
        if blobs.get(source_path) != blob_hash:
            return 0
    return len(paths)


def digest(path: Path) -> str:
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def crate_roots(depfiles: Path) -> set[Path]:
    roots = set()
    git_files = set()
    for depfile in depfiles.glob("*.d"):
        text = depfile.read_text()
        roots.update(Path(match) for match in re.findall(r"(/[^\s:]+/registry/src/[^/]+/[^/]+)/", text))
        git_files.update(re.findall(r"(/[^\s:]+/git/checkouts/[^/]+/[^/]+/[^\s:]+)", text))
    for filename in git_files:
        path = Path(filename)
        for parent in path.parents:
            if (parent / "Cargo.toml").is_file():
                package = tomllib.loads((parent / "Cargo.toml").read_text()).get("package")
                if package:
                    roots.add(parent)
                    break
    return roots


def notice_files(root: Path, package: dict) -> list[Path]:
    notices = {path for path in root.rglob("*") if path.is_file()
               and path.name.lower().startswith(NOTICE_PREFIXES)
               and path.suffix.lower() not in SOURCE_SUFFIXES}
    declared = package.get("license-file")
    if isinstance(declared, str) and (root / declared).is_file():
        notices.add(root / declared)
    return sorted(notices)


def upstream_notices(repository: str, revision: str, package_path: str) -> list[tuple[str, bytes, str]]:
    parsed = urlsplit(repository)
    parts = parsed.path.strip("/").split("/")
    if parsed.netloc != "github.com" or len(parts) < 2 or not re.fullmatch(r"[a-f0-9]{40}", revision):
        return []
    owner, repo = parts[:2]
    repo = repo.removesuffix(".git")
    results = []
    names = ("LICENSE", "LICENSE-MIT", "LICENSE-APACHE", "LICENSE-ZLIB", "COPYING", "NOTICE",
                 "LICENSE.md", "LICENSE.txt", "LICENSE-MIT.txt", "LICENSE-APACHE.txt",
                 "LICENSES/Apache-2.0.txt", "LICENSES/MIT.txt")
    paths = list(names)
    if package_path:
        paths.extend(f"{package_path}/{name}" for name in names)
    for name in paths:
        url = f"https://raw.githubusercontent.com/{owner}/{repo}/{revision}/{name}"
        result = subprocess.run(["curl", "--fail", "--silent", "--show-error", "--location",
                                 "--connect-timeout", "5", "--max-time", "15", "--max-filesize", "2000000", url],
                                capture_output=True)
        if result.returncode == 0 and result.stdout:
            results.append((name, result.stdout, url))
    return results


def source_declarations(root: Path) -> list[tuple[str, bytes]]:
    """Collect quoted source declarations for packages missing a full notice."""
    result = []
    manifest = root / "Cargo.toml.orig"
    if not manifest.exists():
        manifest = root / "Cargo.toml"
    text = manifest.read_text()
    package = re.search(r"(?ms)^\[package\]\s*\n(.*?)(?=^\[|\Z)", text)
    if package:
        lines = [line for line in package.group(1).splitlines(keepends=True)
                 if re.match(r"^\s*(?:name|version|authors|license|repository)\s*=", line)]
        if lines:
            result.append((manifest.name + " (package declaration)", ("[package]\n" + "".join(lines)).encode()))
    readme = root / "README.md"
    if readme.exists():
        text = readme.read_text()
        section = re.search(r"(?ms)^#{1,6}\s+License[^\n]*\n.*?(?=^#{1,6}\s|\Z)", text)
        line = re.search(r"(?im)^License:\s*[^\n]+", text)
        if section or line:
            result.append(("README.md (license declaration)", (section or line).group(0).encode()))
    for path in sorted(root.rglob("*.rs")):
        header = []
        with path.open(encoding="utf-8") as stream:
            for line in stream:
                if not line.startswith("//") or line.startswith(("//!", "///")):
                    break
                header.append(line)
        text = "".join(header)
        if "Copyright" in text and "Licensed under" in text:
            result.append((path.relative_to(root).as_posix() + " (copyright and license declaration)", text.encode()))
            break
    return result


def collect(args: argparse.Namespace) -> None:
    framework_hash = digest(args.framework)
    if framework_hash != digest(args.source_framework):
        raise SystemExit("The staged framework and the local source build differ.")
    roots = crate_roots(args.depfiles)
    if not roots:
        raise SystemExit("No Rust crate sources found in the device compilation depfiles.")
    args.output.mkdir(parents=True, exist_ok=True)
    texts = args.output / "texts"
    texts.mkdir(exist_ok=True)
    components = []
    component_roots = {}
    for root in sorted(roots):
        package = tomllib.loads((root / "Cargo.toml").read_text())["package"]
        name = package.get("name")
        version = package.get("version")
        if not isinstance(name, str) or not isinstance(version, str):
            # Git workspace members may inherit their version and other metadata.
            for parent in root.parents:
                manifest = parent / "Cargo.toml"
                if manifest.is_file():
                    workspace = tomllib.loads(manifest.read_text()).get("workspace", {}).get("package", {})
                    if workspace:
                        package = {key: workspace.get(key) if isinstance(value, dict) and value.get("workspace") else value
                                   for key, value in package.items()}
                        break
            version = package.get("version")
        if not isinstance(name, str) or not isinstance(version, str):
            raise SystemExit(f"Unresolved package identity: {root.name}")
        component_roots[(name, version)] = root
        files = []
        for path in notice_files(root, package):
            data = path.read_bytes()
            key = hashlib.sha256(data).hexdigest()
            (texts / f"{key}.txt").write_bytes(data)
            files.append({"name": path.relative_to(root).as_posix() if path.is_relative_to(root) else path.name,
                          "path": f"texts/{key}.txt"})
        if not files:
            # Some published crates embed their complete MIT notice in the source header.
            for path in sorted(root.rglob("*.rs")):
                header = []
                with path.open(encoding="utf-8") as stream:
                    for line in stream:
                        if not line.startswith("//") or line.startswith(("//!", "///")):
                            break
                        header.append(line)
                data = "".join(header)
                if ("Copyright" in data and "Permission is hereby granted" in data
                        and "THE SOFTWARE IS PROVIDED" in data
                        and "THE SOFTWARE." in data.split("THE SOFTWARE IS PROVIDED", 1)[1]):
                    contents = data.encode()
                    key = hashlib.sha256(contents).hexdigest()
                    (texts / f"{key}.txt").write_bytes(contents)
                    files.append({"name": path.relative_to(root).as_posix() + " (source notice)",
                                  "path": f"texts/{key}.txt"})
                    break
        vcs = root / ".cargo_vcs_info.json"
        vcs_info = json.loads(vcs.read_text()) if vcs.exists() else {}
        revision = vcs_info.get("git", {}).get("sha1")
        package_path = vcs_info.get("path_in_vcs", "")
        matched_source_files = 0
        if args.fetch_upstream and not revision and not files and package.get("repository"):
            candidate = SOURCE_MATCHES.get((name, version))
            if candidate:
                candidate_revision, candidate_path = candidate
                matched_source_files = verify_source_match(root, package["repository"], candidate_revision, candidate_path)
                if matched_source_files:
                    revision, package_path = candidate_revision, candidate_path
        if "/git/checkouts/" in str(root):
            git_root = Path(subprocess.check_output(["git", "-C", str(root), "rev-parse", "--show-toplevel"], text=True).strip())
            revision = subprocess.check_output(["git", "-C", str(root), "rev-parse", "HEAD"], text=True).strip()
            if not files:
                for path in sorted(git_root.iterdir()):
                    if path.is_file() and path.name.lower().startswith(NOTICE_PREFIXES):
                        data = path.read_bytes()
                        key = hashlib.sha256(data).hexdigest()
                        (texts / f"{key}.txt").write_bytes(data)
                        files.append({"name": path.name, "path": f"texts/{key}.txt"})
        source = f"https://crates.io/crates/{name}/{version}" if "/registry/src/" in str(root) else package.get("repository")
        components.append({"name": name, "version": version, "license": package.get("license"),
                           "source": source, "repository": package.get("repository"),
                           "revision": revision, "packagePath": package_path, "matchedSourceFiles": matched_source_files, "notices": files})
    if args.fetch_upstream:
        missing = [component for component in components if not component["notices"]
                   and component["repository"] and component["revision"]]
        pairs = sorted({(component["repository"], component["revision"], component["packagePath"]) for component in missing})
        with ThreadPoolExecutor(max_workers=6) as pool:
            found = dict(zip(pairs, pool.map(lambda pair: upstream_notices(*pair), pairs)))
        for component in missing:
            for name, data, url in found[(component["repository"], component["revision"], component["packagePath"])]:
                key = hashlib.sha256(data).hexdigest()
                (texts / f"{key}.txt").write_bytes(data)
                component["notices"].append({"name": name, "path": f"texts/{key}.txt", "source": url})
    for component in components:
        if component["notices"]:
            continue
        root = component_roots[(component["name"], component["version"])]
        declarations = []
        for name, data in source_declarations(root):
            key = hashlib.sha256(data).hexdigest()
            (texts / f"{key}.txt").write_bytes(data)
            declarations.append({"name": name, "path": f"texts/{key}.txt"})
        component["sourceDeclarations"] = declarations
    components.sort(key=lambda x: (x["name"].lower(), x["version"]))
    used = {notice["path"] for component in components for notice in component["notices"]}
    declaration_paths = {notice["path"] for component in components for notice in component.get("sourceDeclarations", [])}
    retained = used | declaration_paths
    # Only remove content-addressed text outputs produced by this collector.
    for path in texts.glob("*.txt"):
        if re.fullmatch(r"[a-f0-9]{64}\.txt", path.name) and f"texts/{path.name}" not in retained:
            path.unlink()
    report = {"frameworkSHA256": framework_hash, "components": components}
    (args.output / "index.json").write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n")
    missing = [component for component in components if not component["notices"]]
    print(f"{len(components)} source components, {len(used)} distinct notice texts, {len(missing)} without packaged notice text; {len(declaration_paths)} source declarations")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--framework", required=True, type=Path)
    parser.add_argument("--source-framework", required=True, type=Path)
    parser.add_argument("--depfiles", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--fetch-upstream", action="store_true", help="Retrieve missing notice texts from exact upstream git revisions.")
    collect(parser.parse_args())
