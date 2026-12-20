# Native Claude Code feasibility

**GKTERM-066 · 2026-12-16 · Keep Claude Code on paired hosts.** Revisit when Anthropic provides an iOS runtime that can ship intact under its published conditions, or confirms a supported embedding arrangement for Terminal in writing.

## Distribution and authentication

Anthropic publishes conditions for running or preinstalling Claude Code in a product under its Commercial Terms, unless separately agreed. This route requires the binary as published, its built-in authentication methods, and credentials and billing belonging to the end user. Anthropic separately prohibits products using its services or Agent SDK from supplying their own Claude.ai login or intermediating consumer subscription credentials. Its documented SDK route uses a Claude Console API key or a supported cloud-provider credential. [Claude Code legal and compliance](https://code.claude.com/docs/en/legal-and-compliance)

Anthropic documents macOS, Linux and Windows/WSL for the CLI. The current published release is 2.1.348. Neither the setup documentation nor that release provides an official iOS/iPadOS embed target. The Python and TypeScript Agent SDKs document an agent integration with separate authentication and deployment requirements. They establish no signed in-process iOS runtime for Terminal. [CLI setup](https://code.claude.com/docs/en/setup) · [Claude Code 2.1.348](https://github.com/anthropics/claude-code/releases/tag/v2.1.348) · [Agent SDK overview](https://code.claude.com/docs/en/agent-sdk/overview)

## Runtime comparison

| Area | L Shell proof | GitKittie Terminal implication |
| --- | --- | --- |
| Runtime and provenance | At `e95055e4affc962b32b860704c4f551aaefce052`, L Shell documents Claude Code 2.1.112 loaded by a jitless Node 18.19.1 iOS build. Its MIT license covers the project code. Claude Code is fetched separately and remains under Anthropic's terms. | A historical JavaScript release running under third-party shims does not establish a supported distribution path for the current CLI. |
| Terminal and command execution | SwiftTerm and pipes feed the CLI. Shell operations rely on JavaScript shims and separate embedded components, including CPython, OpenSSL and an alternative Git implementation. The project lists multiple desktop toolchains as unavailable. | Native Codex and Claude have different runtime and tool adapters. A future adapter can share session lifecycle, screen I/O and capability types once credential, tool approval and workspace boundaries have been verified independently. |
| Credentials | The upstream proof describes CLI operation. Terminal has no verified iOS Claude account flow. | A future build must verify the published CLI's intact login or use the documented SDK key path, enforce per-account storage and user billing, and test sign-out and revoked credentials. |
| Size and maintenance | Native runtime and language support come from separate artifacts. No signed Terminal build includes them. | Compressed app delta, peak working set and update cost remain unmeasured. Changes in CLI or Node behavior would require requalifying the terminal, command, credential and approval shims. |

[L Shell source and README](https://github.com/ikunluo3-bit/l-shell-ios/tree/e95055e4affc962b32b860704c4f551aaefce052) · [L Shell MIT license](https://github.com/ikunluo3-bit/l-shell-ios/blob/e95055e4affc962b32b860704c4f551aaefce052/LICENSE)

**Device verification.** The distribution gate did not pass. This evaluation used public documentation, release metadata and the pinned L Shell source. It bundled no Claude software and produced no device prompt, edit, command, memory or size result. A future supported runtime would need a signed iPhone test with a disposable repository and authorized account before opening an implementation card. Apple review also remains a separate gate for bundled tools and background behavior. [App Review Guidelines 2.5.2 and 2.5.4](https://developer.apple.com/app-store/review/guidelines/#software-requirements)
