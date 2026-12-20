# Embedded BariStore experiment

This development probe runs the upstream signing engine inside the GitKittie Build process. It opens the sample IPA compiled by the iPhone, creates a temporary test certificate, and signs the Mach-O with BariStore. Its output is a test executable with no Apple provisioning profile.

Use BariStore commit `1cb302ccb4d6194695523a477a1b9ef7f71203b3` and the Python 3.13 device artifacts `cpython-python-ios` and `cpython-python-mini` pinned by the a-Shell build manifest at commit `deb8ab856bed3a4d26fc7461de40718b631582cb`. Verify the archive checksums before staging the files. Preserve BariStore's license and third-party notices when bundling its code.

Under the development app's ignored `Frameworks` directory, stage the device slice of `Python.framework` and the three extension frameworks `Python-_cffi_backend`, `Python-cryptography.hazmat.bindings._openssl`, and `Python-cryptography.hazmat.bindings._padding`. Bundle the Python standard library, `cryptography`, `cffi`, `pycparser`, and the framework import markers from the device archives under `SigningRuntime/lib/python3.13`. Keep `SigningRuntime` as a folder resource. Put the upstream `baristore` package and `gitkittie_signing_probe.py` at the root of that resource.

Generate the development signing variant with `xcodegen generate --spec project.signing.yml`. It includes the bridging header, Python runtime and packet tunnel with their development signing settings. Once the device has built the sample IPA, call `SigningRuntimeProbe.check` with its local URL. The probe writes the test-signed Mach-O alongside the IPA and returns a short result for the device receipt.

On December 16, 2026, the signed development fixture built the sample IPA and ran this probe inside GitKittie Build on an iPhone 14 Pro with iOS 27.3. The a-Shell Python port needed thread-local standard streams, an explicit program argument, and the app bundle path in `APPDIR` to resolve the signed extension frameworks. Once configured, BariStore 1.4.4 added a Mach-O code signature under the temporary identity `PROBEONLY`. An independent OpenSSL check verified the CMS signature against the CodeDirectory. The certificate was created on the phone for that run and was never used to provision or install an app.

The development fixture includes same-iPhone pairing and a Personal Team signing and installation path. Pairing uses iOS Settings and requires user confirmation there. The app can show a pairing code through a local notification while Settings is open. The sign-and-install action uses the saved developer session and keeps the selected team's installed bundle identifier for updates. It cancels if a certificate revocation or App ID reuse would be required. Personal Team provisioning, app installation, update, and renewal remain acceptance checks on a physical iPhone.

[BariStore source](https://github.com/barismd/BariStore/tree/1cb302ccb4d6194695523a477a1b9ef7f71203b3) · [a-Shell artifact pins](https://github.com/holzschu/a-shell/blob/deb8ab856bed3a4d26fc7461de40718b631582cb/xcfs/frameworks.json)

## Local device connection

The development fixture includes a packet tunnel extension built from the code in `DeviceTunnel`. The extension uses code from **LocalDevVPN by the SideStore Team**. The license is included beside the provider source. [LocalDevVPN source](https://github.com/jkcoxson/LocalDevVPN/tree/7b4ebe74c42ec05a02f91b44c62c42b1cfd9240d)

The host and extension use the `packet-tunnel-provider` Network Extension entitlement. The extension's bundle identifier is the host's identifier with `.device-tunnel` appended. Its principal class is `PacketTunnelProvider`. The host saves a configuration for this provider after system consent. The only included route is the device peer at `10.7.0.1/32`. The test closes the connection after checking whether BariStore can exchange packets with the phone's developer pairing service.

On December 17, 2026, the signed fixture reused the saved VPN configuration on the iPhone 14 Pro. The route probe returned its local test packets and reached the phone's developer pairing service. The Python loader caches the pointer returned by `getenv("APPDIR")`, so the host keeps that environment value stable across probe runs instead of clearing it after each invocation. [Pinned Python loader](https://github.com/demrom/cpython/blob/7da3f37148cbd272df89f06bbb2bb73a7e4152ad/Python/dynload_shlib.c)

## Account setup

The fixture includes `AppleSigningSection` for developer sign-in and team selection. It uses BariStore's existing Apple authorization and code-delivery flow. The UI accepts secrets on the phone and passes them in memory to the embedded runtime. The resulting developer session is stored in the app's Keychain. Service identity metadata stays in the app's protected support directory and is excluded from backup. The GitHub connection uses GitPont and its own Keychain item.

In the fixture, run `scripts/device-smoke.py` from the app directory with the signed app, device ID, and a scratch output directory. It verifies the local compiler, test signature, device connection and access to the Apple and GitHub sign-in endpoints. Real sign-in, Personal Team provisioning, and installation require a separate interactive device test.

Stage the bundled `gitkittie_apple_account.py`, `gitkittie_signing_probe.py`, and `gitkittie_device_setup.py` in the `SigningRuntime` folder. The signing variant compiles the pairing UI from the repository. This path signs the generated IPA through BariStore and requests installation through the saved development pairing. When installed, GitKittie Build asks iOS to open the generated app through its registered project URL scheme.


In a SwiftUI project, **Build & Run on This iPhone** checks for the SDK, Apple developer account, and saved pairing before starting the build. A Personal Team satisfies the account check. Pairing first starts foreground Bonjour discovery so iOS can request Local Network access. Keep GitKittie Build open until it tells you to switch to Settings. Then open **Settings → Privacy & Security → Developer Mode** and look under **Other Devices** for **Pair with GitKittie Build**. Discovery has a bounded wait, and an expired iOS background task asks the user to begin a new attempt.

The host reads the current interface addresses and subnet masks with `getifaddrs` and supplies them to BariStore's existing discovery code. The bundled signing runtime does not have a-Shell's `ifconfig` command.

On December 17, 2026, the Xcode 27.3 development build completed same-iPhone pairing on the iPhone 14 Pro. The user confirmed the pairing in iOS Settings, and the development harness verified that GitKittie Build saved its pairing record. This check covered pairing only.

Pairing discovery uses Wi-Fi and Local Network permission. Starting the app's local packet tunnel is deferred until installation, because another VPN may already be active during project work. Installing a test app may replace the active VPN on iOS.
