#!/usr/bin/env python3
"""Verify a signed GitKittie Build development fixture on a real iPhone."""
import argparse
from datetime import datetime
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import zipfile
from uuid import UUID


BUNDLE_ID = "app.hakobs.gitkittie.build"
CHECKS = [
    ("--build-sample", "build-result.txt", ("Built Sample.app on this iPhone.",)),
    ("--check-project-workflow", "project-workflow-result.txt", ("Saved and restored isolated projects",)),
    ("--check-signing-runtime", "signing-runtime-result.txt", ("Signed the sample executable",)),
    ("--check-install-route", "install-route-result.txt", ("reached this iPhone’s developer pairing service",)),
    ("--check-account-connections", "account-connections-result.txt", (
        "Apple developer sign-in endpoint answered over verified TLS.",
        "GitHub developer authorization returned a device code.",
    )),
]


INDEPENDENT_CHECKS = {
    "--check-independent-swift-build": ("independent-swift-build-result.txt", ("Compiled and linked Embedded Swift", "No Apple SDK archive was used.")),
    "--check-independent-swiftui-build": ("independent-swiftui-build-result.txt", ("Compiled and linked Embedded Swift with our precompiled native SwiftUI library", "No Apple SDK archive was used.")),
    "--check-independent-form": ("independent-form-result.txt", ("Installed independent starter returned passing project tests", "Native form validates number, switch and choice values")),
    "--check-independent-form-rebuild": ("independent-form-result.txt", ("Installed independent starter returned passing project tests", "Native form validates number, switch and choice values")),
    "--check-independent-form-replacement": ("independent-form-replacement-result.txt", ("Installed independent starter returned passing project tests", "Native form validates number, switch and choice values")),
    "--check-independent-form-replacement-rebuild": ("independent-form-replacement-result.txt", ("Installed independent starter returned passing project tests", "Native form validates number, switch and choice values")),
    "--check-independent-notebook": ("independent-notebook-result.txt", ("Installed independent starter returned passing project tests", "Native runtime reloads saved text")),
    "--check-independent-checklist": ("independent-checklist-result.txt", ("Installed independent starter returned passing project tests", "Native runtime reloads checklist order and completion")),
    "--check-independent-checklist-codex": ("independent-checklist-result.txt", ("Installed independent starter returned passing project tests", "Native runtime reloads checklist order and completion")),
    "--check-independent-checklist-saved": ("independent-checklist-result.txt", ("Installed independent starter returned passing project tests", "Native runtime reloads checklist order and completion")),
    "--check-independent-local-checkpoint": ("independent-local-checkpoint-result.txt", ("Compiled a restored independent project checkpoint", "preserved local edits")),
    "--check-independent-git-backup": ("independent-git-backup-result.txt", ("verified remote Swift files, docs and tickets",)),
    "--check-independent-git-revision-build": ("independent-git-revision-build-result.txt", ("Compiled and packaged the earlier GitPont revision", "local source edits survived")),
}


def run(*args, **kwargs):
    subprocess.run(args, check=True, **kwargs)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device", required=True, help="Paired iPhone identifier")
    parser.add_argument("--app", type=Path, help="Install this signed .app before testing")
    parser.add_argument("--output", type=Path, required=True, help="Directory for a new receipt folder")
    parser.add_argument("--build-only", action="store_true", help="Check the baseline app without BariStore")
    parser.add_argument("--codex-allowance", action="store_true", help="Check allowance using the device's existing Codex sign-in")
    parser.add_argument("--codex-draft", action="store_true", help="Run the idea planner with the existing Codex sign-in")
    parser.add_argument("--only", choices=[check[0] for check in CHECKS] + ["--check-codex-allowance", "--check-codex-draft", "--build-swift-starter", "--check-shell-runtime", "--verify-codex-workspace", "--check-source-generation",
                                                                 "--check-release-package", "--check-personal-install", "--check-personal-rebuild", "--check-personal-renewal", "--check-personal-feedback-rebuild", "--check-personal-runtime", "--check-ideation-design", "--check-visual-feedback", "--check-installed-visual-feedback", "--check-git-read", "--check-git-backup", "--check-git-revision-build", "--check-checklist-starter", "--check-checklist-runtime"] + list(INDEPENDENT_CHECKS),
                        help="Run just one check after installing or while diagnosing a failure")
    parser.add_argument("--checkpoint-verification-id", type=UUID, help="Isolated onboarding verification project to restore")
    parser.add_argument("--approve-private-git-write", action="store_true", help="Explicitly authorize two checkpoints in the existing private acceptance repository")
    args = parser.parse_args()
    if args.only == "--check-independent-local-checkpoint" and args.checkpoint_verification_id is None:
        parser.error("--check-independent-local-checkpoint requires --checkpoint-verification-id")
    if args.only == "--check-independent-git-backup" and not args.approve_private_git_write:
        parser.error("--check-independent-git-backup requires --approve-private-git-write")
    args.output.mkdir(parents=True, exist_ok=True)
    output = Path(tempfile.mkdtemp(prefix="device-smoke.", dir=args.output))
    print(f"Receipts in {output}", flush=True)

    def device_command(group, action, *options, timeout="15"):
        run("xcrun", "devicectl", "device", group, action, "--device", args.device,
            "--timeout", timeout, *options, stdout=subprocess.DEVNULL)

    def documents():
        listing = output / "files.json"
        device_command("info", "files", "--domain-type", "appDataContainer",
                       "--domain-identifier", BUNDLE_ID, "--subdirectory", "Documents", "--no-recurse",
                       "--quiet", "--json-output", str(listing), timeout="30")
        entries = json.loads(listing.read_text())["result"]["files"]
        return {entry["relativePath"]: entry["metadata"]["lastModDate"] for entry in entries}

    def copy(name, destination=None):
        destination = destination or output / name
        device_command("copy", "from", "--domain-type", "appDataContainer",
                       "--domain-identifier", BUNDLE_ID, "--source", "Documents/" + name,
                       "--destination", str(destination))
        return destination

    if args.app:
        run("codesign", "--verify", "--deep", "--strict", str(args.app))
        device_command("install", "app", str(args.app), timeout="180")

    checks = CHECKS[:2] if args.build_only else list(CHECKS)
    if args.codex_allowance or args.only == "--check-codex-allowance":
        checks.append(("--check-codex-allowance", "codex-allowance-result.txt",
                       ("Codex returned account allowance windows.",)))
    if args.codex_draft or args.only == "--check-codex-draft":
        checks.append(("--check-codex-draft", "codex-draft-result.txt",
                       ("Codex returned a structured idea brief and follow-up tickets",)))
    if args.only == "--build-swift-starter":
        checks.append(("--build-swift-starter", "swift-build-result.txt",
                       ("Built the SwiftUI starter on this iPhone.",)))
    if args.only == "--check-shell-runtime":
        checks.append(("--check-shell-runtime", "shell-runtime-result.txt",
                       ("Eight successive Dash calls read and wrote files using the bundled native utilities.",
                        "Word, line and byte counts, tail output, and live file follow passed.",
                        "Two live follows cancelled and the next tail command succeeded.",
                        "Find filesystem type, mount flags and symlink tests passed.")))
    if args.only == "--verify-codex-workspace":
        checks.append(("--verify-codex-workspace", "codex-workspace-result.txt",
                       ("Model turn passed. Workspace edit passed. Shell command passed.",)))
    if args.only == "--check-source-generation":
        checks.append(("--check-source-generation", "codex-source-build-result.txt",
                       ("Codex generated Swift source, recovered an empty starter, and compiled it on this iPhone.",)))
    if args.only == "--check-release-package":
        checks.append(("--check-release-package", "release-package-result.txt",
                       ("Exported and checked the App Store review ZIP",)))
    if args.only == "--check-ideation-design":
        checks.append(("--check-ideation-design", "ideation-design-result.txt",
                       ("Two real Codex idea conversation turns, structured appearance proposal, and rendered 1024-pixel app icon passed",)))
    if args.only == "--check-git-backup":
        checks.append(("--check-git-backup", "git-backup-result.txt", ("verified remote Swift files, docs and tickets",)))
    if args.only in ("--check-checklist-starter", "--check-checklist-runtime"):
        checks.append((args.only, "checklist-starter-result.txt", ("Installed checklist starter returned six passing project tests", "Reloaded checklist preserves order and completion")))
    if args.only == "--check-git-revision-build":
        checks.append((args.only, "git-revision-build-result.txt", ("Compiled and packaged the earlier GitPont revision", "local source edits survived")))
    if args.only == "--check-git-read":
        checks.append(("--check-git-read", "git-read-result.txt", ("GitPont authenticated and listed",)))
    if args.only == "--check-visual-feedback":
        checks.append(("--check-visual-feedback", "visual-feedback-result.txt",
                       ("Codex read the actual attached image and returned a ticket containing its unique visual marker",)))
    if args.only == "--check-installed-visual-feedback":
        checks.append((args.only, "installed-visual-feedback-result.txt", ("the saved feedback and follow-up ticket survived reload",)))
    if args.only == "--check-personal-install":
        checks.append(("--check-personal-install", "personal-install-result.txt",
                       ("Installed app returned passing project tests", "Acceptance note saved")))
    if args.only == "--check-personal-runtime":
        # Runtime checks reuse the installed fixture, whose receipt depends on its last build.
        with tempfile.TemporaryDirectory(prefix="acceptance-fixture.") as directory:
            fixture_path = Path(directory) / "fixture.json"
            device_command("copy", "from", "--domain-type", "appDataContainer",
                           "--domain-identifier", BUNDLE_ID,
                           "--source", "Library/Application Support/AcceptanceFixture.json",
                           "--destination", str(fixture_path))
            attempt = json.loads(fixture_path.read_text())["attempt"]
        receipt, persistence_check = {
            "first": ("personal-install-result.txt", "Acceptance note saved"),
            "rebuild": ("personal-rebuild-result.txt", "Acceptance note survived rebuild"),
            "feedback": ("personal-feedback-rebuild-result.txt", "Acceptance note survived feedback rebuild"),
        }[attempt]
        checks.append(("--check-personal-runtime", receipt,
                       ("Installed app returned passing project tests", persistence_check)))
    if args.only == "--check-personal-feedback-rebuild":
        checks.append((args.only, "personal-feedback-rebuild-result.txt", ("Installed app returned passing project tests", "Acceptance note survived feedback rebuild")))
    if args.only in ("--check-personal-rebuild", "--check-personal-renewal"):
        checks.append((args.only, "personal-rebuild-result.txt",
                       ("Installed app returned passing project tests", "Acceptance note survived rebuild")))
    if args.only in INDEPENDENT_CHECKS:
        receipt, expected = INDEPENDENT_CHECKS[args.only]
        checks.append((args.only, receipt, expected))
    if args.only:
        checks = [check for check in checks if check[0] == args.only]
        if not checks:
            parser.error("--only cannot select a signing check with --build-only")
    launched_check = False
    try:
        for argument, receipt, expected in checks:
            previous = documents().get(receipt)
            print(f"Checking {argument}", flush=True)
            launch_argument = argument + "=" + str(args.checkpoint_verification_id) if argument == "--check-independent-local-checkpoint" else argument
            device_command("process", "launch", "--terminate-existing", BUNDLE_ID, launch_argument)
            launched_check = True
            deadline = time.monotonic() + (720 if argument in INDEPENDENT_CHECKS else 720 if argument in ("--check-personal-install", "--check-personal-rebuild", "--check-personal-renewal", "--check-personal-feedback-rebuild", "--check-personal-runtime", "--check-checklist-starter", "--check-checklist-runtime") else 480 if argument in ("--check-source-generation", "--check-ideation-design", "--check-visual-feedback", "--check-installed-visual-feedback", "--check-git-backup", "--check-git-revision-build") else 480 if argument == "--build-swift-starter" else 200 if argument == "--check-codex-draft" else 120 if argument == "--verify-codex-workspace" else 90 if argument == "--check-account-connections" else 45)
            while time.monotonic() < deadline:
                try:
                    current = documents().get(receipt)
                except subprocess.CalledProcessError:
                    if argument not in INDEPENDENT_CHECKS and argument not in ("--build-swift-starter", "--check-source-generation", "--verify-codex-workspace", "--check-personal-install", "--check-personal-rebuild", "--check-personal-renewal", "--check-personal-feedback-rebuild"):
                        raise
                    # A cold Swift module build can outlast the wireless developer service.
                    # Leave the app running while reconnecting to read its receipt.
                    time.sleep(5)
                    continue
                if current is not None and current != previous:
                    if argument == "--verify-codex-workspace":
                        progress = copy(receipt, output / "codex-workspace-progress.txt").read_text()
                        if not progress.startswith(("Codex exit ", "Codex did not finish", "Could not prepare")):
                            time.sleep(2)
                            continue
                    break
                time.sleep(2)
            else:
                if argument in INDEPENDENT_CHECKS or argument in ("--build-swift-starter", "--check-source-generation", "--verify-codex-workspace", "--check-personal-install", "--check-personal-rebuild", "--check-personal-renewal", "--check-personal-feedback-rebuild"):
                    launched_check = False
                    raise RuntimeError(f"No fresh {receipt} yet. The device process was left running for further observation.")
                raise RuntimeError(f"No fresh {receipt}. Check for an iOS permission prompt.")
            result = copy(receipt).read_text()
            if any(line not in result for line in expected):
                if argument == "--build-swift-starter":
                    listing = documents()
                    for log in ("swift-compile.log", "swift-link.log"):
                        if log in listing:
                            copy(log)
                if argument in ("--check-ideation-design", "--check-visual-feedback", "--check-installed-visual-feedback"):
                    listing = documents()
                    for log in ("codex-draft-progress.txt", "codex-draft-result.txt", "icon-draft-error.txt"):
                        if log in listing:
                            copy(log)
                raise RuntimeError(f"{argument} failed. Read {output / receipt}.")
            print(datetime.fromisoformat(current.replace("Z", "+00:00")).isoformat(), result.strip())
        if args.only == "--check-personal-renewal":
            stage = copy("personal-renewal-stage.txt").read_text()
            if "same bundle identity and signing team" not in stage:
                raise RuntimeError("No successful renewal identity receipt.")
        if args.only == "--check-ideation-design":
            copy("ideation-design-icon.png")
        if args.only in ("--build-swift-starter", "--check-git-revision-build", "--check-checklist-starter"):
            archive_name = {"--build-swift-starter": "Starter.ipa", "--check-git-revision-build": "GitRevision.ipa", "--check-checklist-starter": "Checklist.ipa"}[args.only]
            with zipfile.ZipFile(copy(archive_name)) as archive:
                if archive.testzip() is not None or not {"Payload/Starter.app/Info.plist", "Payload/Starter.app/Starter"}.issubset(archive.namelist()):
                    raise RuntimeError("The SwiftUI starter IPA is incomplete or invalid.")
        if args.only in INDEPENDENT_CHECKS:
            independent_archives = {
                "--check-independent-swift-build": "IndependentSwiftProof/Sample.ipa",
                "--check-independent-swiftui-build": "IndependentSwiftUIProof/Sample.ipa",
                "--check-independent-form": "IndependentForm.ipa",
                "--check-independent-form-rebuild": "IndependentForm.ipa",
                "--check-independent-form-replacement": "IndependentFormReplacement.ipa",
                "--check-independent-form-replacement-rebuild": "IndependentFormReplacement.ipa",
                "--check-independent-notebook": "IndependentNotebook.ipa",
                "--check-independent-checklist": "IndependentChecklist.ipa",
                "--check-independent-checklist-codex": "IndependentChecklist.ipa",
                "--check-independent-checklist-saved": "IndependentChecklist.ipa",
                "--check-independent-local-checkpoint": "IndependentLocalCheckpoint.ipa",
                "--check-independent-git-revision-build": "IndependentGitRevision.ipa",
            }
            if args.only in independent_archives:
                name = independent_archives[args.only]
                with zipfile.ZipFile(copy(name, output / Path(name).name)) as archive:
                    executable = "Sample" if name.endswith("/Sample.ipa") else "Starter"
                    required = {f"Payload/{executable}.app/Info.plist", f"Payload/{executable}.app/{executable}"}
                    if args.only != "--check-independent-swift-build":
                        required.add(f"Payload/{executable}.app/Frameworks/GitKittieNativeRuntime.framework/GitKittieNativeRuntime")
                    if archive.testzip() is not None or not required.issubset(archive.namelist()):
                        raise RuntimeError("The independent project IPA is incomplete or invalid.")
        if args.only in (None, "--build-sample"):
            with zipfile.ZipFile(copy("Sample.ipa")) as archive:
                if archive.testzip() is not None or not {"Payload/Sample.app/Info.plist", "Payload/Sample.app/Sample"}.issubset(archive.namelist()):
                    raise RuntimeError("The sample IPA is incomplete or invalid.")
    finally:
        if launched_check:
            check_failed = sys.exc_info()[0] is not None
            try:
                device_command("process", "launch", "--terminate-existing", BUNDLE_ID)
            except subprocess.CalledProcessError:
                if not check_failed:
                    raise
                print("The device connection also failed while reopening the app.", file=sys.stderr)


if __name__ == "__main__":
    main()
