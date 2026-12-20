#!/usr/bin/env bash
# Build the pinned ios_system text command framework in a fresh scratch directory.
set -euo pipefail
if [[ $# != 2 ]]; then
  echo "Usage: $0 PINNED_IOS_SYSTEM_TARBALL NEW_OUTPUT_DIRECTORY" >&2
  exit 2
fi
archive=$1
out=$2
expected=a7b8881369549973ae46bd362702b92980abafdbd2537befa3c339b94029d38b
app_dir=$(cd "$(dirname "$0")/.." && pwd)
printf '%s  %s\n' "$expected" "$archive" | shasum -a 256 -c -
mkdir "$out"
mkdir "$out/source" "$out/products"
tar -xzf "$archive" --strip-components=1 -C "$out/source"
patch -d "$out/source" -p1 < "$app_dir/experiments/ios-system-text-runtime.patch"
xcodebuild -project "$out/source/ios_system.xcodeproj" -target ios_system -target text -configuration Release -sdk iphoneos \
  -jobs 3 ARCHS=arm64 ONLY_ACTIVE_ARCH=NO IPHONEOS_DEPLOYMENT_TARGET=15.0 \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CONFIGURATION_BUILD_DIR="$out/products" build
xcrun nm -u "$out/products/text.framework/text" > "$out/text-imports.txt"
if grep -Eq '_(f?statfs|f?statvfs)(\$|$)' "$out/text-imports.txt"; then
  echo "Unexpected disk-information API remains in text.framework" >&2
  exit 1
fi
