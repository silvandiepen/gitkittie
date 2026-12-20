#!/usr/bin/env bash
# Rebuild the pinned embedded Codex command against the platform SQLite library.
set -euo pipefail
if [[ $# != 3 ]]; then
  echo "Usage: $0 PINNED_ASHELL_CHECKOUT EXISTING_CODEX_BUILD_CACHE NEW_OUTPUT_DIRECTORY" >&2
  exit 2
fi
checkout=$(cd "$1" && pwd -P)
cache=$(cd "$2" && pwd -P)
output=$3
app_dir=$(cd "$(dirname "$0")/.." && pwd)
revision=deb8ab856bed3a4d26fc7461de40718b631582cb
if [[ $(git -C "$checkout" rev-parse HEAD) != "$revision" ]] ||
   [[ -n $(git -C "$checkout" status --porcelain --untracked-files=no) ]]; then
  echo "Expected an unmodified a-Shell checkout at $revision" >&2
  exit 1
fi
mkdir "$output"
output=$(cd "$output" && pwd -P)
cp -R "$checkout/codex" "$output/codex"
cp "$app_dir/experiments/codex-ios-disk-diagnostic.patch" "$output/codex/doctor-ios.patch"
python3 - "$output/codex/build.sh" <<'PY'
import pathlib, sys
path = pathlib.Path(sys.argv[1])
text = path.read_text()
for old, new in (
    ('for name in lock stderr login-logging; do', 'for name in lock stderr login-logging doctor-ios; do'),
    ('free_kb=$(df -k /System/Volumes/Data', 'free_kb=$(df -k "$CARGO_TARGET_DIR"'),
    ('-lobjc -lc++ -lz -liconv -Wl,-dead_strip', '-lobjc -lc++ -lz -liconv -lsqlite3 -Wl,-dead_strip'),
):
    if text.count(old) != 1:
        raise SystemExit(f"Pinned build script changed: {old}")
    text = text.replace(old, new)
path.write_text(text)
PY
# The pinned build script prepares the original source overlay in this cache.
# Save its preceding framework before its normal build entry point replaces it.
if [[ -d "$cache/device/codex.framework" ]]; then
  ditto "$cache/device/codex.framework" "$output/original-codex.framework"
fi
mkdir "$output/tmp" "$output/pkgconfig"
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
cat > "$output/pkgconfig/sqlite3.pc" <<PC
prefix=$SDK/usr
libdir=\${prefix}/lib
includedir=\${prefix}/include
Name: SQLite
Description: iOS system SQLite
Version: 3.54.0
Libs: -L\${libdir} -lsqlite3
Cflags: -I\${includedir}
PC
export TMPDIR="$output/tmp"
export CODEX_BUILD_CACHE="$cache"
export CARGO_TARGET_DIR="$cache/target"
export LIBSQLITE3_SYS_USE_PKG_CONFIG=1
export PKG_CONFIG_PATH_aarch64_apple_ios="$output/pkgconfig"
export PKG_CONFIG_ALLOW_CROSS_aarch64_apple_ios=1
export CARGO_NET_OFFLINE=true
"$output/codex/build.sh" framework "$checkout/.build/native/codex/sdk/device" device
ditto "$cache/device/codex.framework" "$output/codex.framework"
xcrun nm -u "$output/codex.framework/codex" > "$output/codex-imports.txt"
xcrun otool -L "$output/codex.framework/codex" > "$output/codex-libraries.txt"
if grep -Eq '_(f?statfs|f?statvfs)(\$|$)' "$output/codex-imports.txt"; then
  echo "Disk-capacity API references remain; inspect the linked binary before staging it." >&2
  exit 1
fi
if ! grep -q '/usr/lib/libsqlite3' "$output/codex-libraries.txt"; then
  echo "The runtime must link iOS system SQLite." >&2
  exit 1
fi
