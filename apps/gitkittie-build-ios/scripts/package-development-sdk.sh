#!/bin/bash
set -euo pipefail

if [[ $# != 2 || "$1" != *.zip || ! -f "$2/arm_neon.h" || ! -f "$2/module.modulemap" ]]; then
    printf 'Usage: %s /absolute/output/DevelopmentToolchain.zip /path/to/Clang-21.1.6/include\n' "$0" >&2
    exit 2
fi
clang_headers=$(cd "$2" && pwd -P)
output_directory=$(cd "$(dirname "$1")" && pwd -P)
output="$output_directory/$(basename "$1")"
if [[ -e "$output" ]]; then
    printf 'The output file already exists: %s\n' "$output" >&2
    exit 1
fi

sdk=$(xcrun --sdk iphoneos --show-sdk-path)
sdk=$(cd "$sdk" && pwd -P)
swift_bin=$(xcrun --find swiftc)
resources="$(dirname "$swift_bin")/../lib/swift"
scratch=$(mktemp -d "$output_directory/.development-sdk.XXXXXX")
trap 'rm -rf "$scratch"' EXIT

toolchain="$scratch/DevelopmentToolchain"
mkdir -p "$toolchain/SwiftResources"
ditto "$sdk" "$toolchain/iPhoneOS.sdk"
for folder in iphoneos apinotes; do
    ditto "$resources/$folder" "$toolchain/SwiftResources/$folder"
done
mkdir -p "$toolchain/SwiftResources/clang/lib/darwin"
ditto "$clang_headers" "$toolchain/SwiftResources/clang/include"
ditto "$resources/clang/lib/darwin/libclang_rt.ios.a" "$toolchain/SwiftResources/clang/lib/darwin/libclang_rt.ios.a"

# Dereference the SDK's relative links in the archive so the phone can extract it
# with the archive library's default path and symlink protection enabled.
(
    cd "$scratch"
    /usr/bin/zip -qr DevelopmentToolchain.zip DevelopmentToolchain
)
/usr/bin/unzip -tq "$scratch/DevelopmentToolchain.zip"
mv -n "$scratch/DevelopmentToolchain.zip" "$output"
if [[ -e "$scratch/DevelopmentToolchain.zip" ]]; then
    printf 'The output file already exists: %s\n' "$output" >&2
    exit 1
fi
printf 'Packaged the local development SDK at %s\n' "$output"
