# GitKittie Build

Standalone iPhone and iPad app for local coding and app builds. Follow the [repository instructions](../../AGENTS.md). Use XcodeGen for project changes. Keep the Codex and compiler inputs pinned and verify the resulting development fixture on a device before describing a capability as ready.

GitKittie Build owns its workspace and account container. Git provider integrations use GitPont. The in-app preview renders the supported sample from workspace data. Signed generated apps use Apple’s development installation workflow.

## Native iOS workflow

Use [the release goal](docs/Goal.md) to scope features and acceptance. Reuse shared GitKittie UI and GitPont. Apply the team's native Apple platform conventions and use [SwiftUI Pro](https://github.com/twostraws/SwiftUI-Agent-Skill) for SwiftUI reviews. Build with XcodeGen, `devssd`, and the repository build-slot workflow. Use the physical-device smoke harness at `scripts/device-smoke.py` to verify generated IPAs, the embedded signing engine, the device connection, and account-service reachability. Enter real Apple Account passwords and two-factor codes only in the on-device UI.
