#!/usr/bin/env bash
# Build the pinned ios_system shell utilities in a fresh scratch directory.
set -euo pipefail
if [[ $# != 3 ]]; then
  echo "Usage: $0 PINNED_IOS_SYSTEM_TARBALL PINNED_WASM3_TARBALL NEW_OUTPUT_DIRECTORY" >&2
  exit 2
fi
archive=$1
wasm3_archive=$2
out=$3
expected=a7b8881369549973ae46bd362702b92980abafdbd2537befa3c339b94029d38b
wasm3_expected=d10f8ab177f4968d05fe180f8968e83e231e7e3cb476308b26c53c3e27ec5eca
app_dir=$(cd "$(dirname "$0")/.." && pwd)
printf '%s  %s\n' "$expected" "$archive" | shasum -a 256 -c -
printf '%s  %s\n' "$wasm3_expected" "$wasm3_archive" | shasum -a 256 -c -
mkdir "$out" "$out/source" "$out/products"
tar -xzf "$archive" --strip-components=1 -C "$out/source"
mkdir -p "$out/source/wasm3"
tar -xzf "$wasm3_archive" --strip-components=1 -C "$out/source/wasm3"
patch -d "$out/source" -p1 < "$app_dir/experiments/ios-system-shell-runtime.patch"
xcodebuild -project "$out/source/ios_system.xcodeproj" -target ios_system -target shell -configuration Release -sdk iphoneos \
  -jobs 3 ARCHS=arm64 ONLY_ACTIVE_ARCH=NO IPHONEOS_DEPLOYMENT_TARGET=15.0 \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CONFIGURATION_BUILD_DIR="$out/products" build
xcrun nm -u "$out/products/shell.framework/shell" > "$out/shell-imports.txt"
if grep -Eq '_(f?statfs|f?statvfs)(\$|$)' "$out/shell-imports.txt"; then
  echo "Unexpected statfs or statvfs import remains in shell.framework" >&2
  exit 1
fi
