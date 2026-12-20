#!/bin/bash
set -euo pipefail

if [[ $# != 2 ]]; then
    printf 'Usage: %s /path/to/extracted-swift.org-toolchain/usr /path/to/IndependentSwiftResources\n' "$0" >&2
    exit 2
fi
toolchain="$1"
output="$2"
module="$toolchain/lib/swift/embedded/Swift.swiftmodule/arm64-apple-ios.swiftmodule"
expected_sha=80aaa9ab1f6262f41f50f4a60d77aa036880b65124e7b35790cea7c2795fe65a
actual_sha=$(shasum -a 256 "$module" | cut -d ' ' -f1)
if [[ "$actual_sha" != "$expected_sha" ]]; then
    printf 'Expected the verified Swift.org 6.3.2 iOS Embedded Swift module.\n' >&2
    exit 1
fi
mkdir -p "$output/embedded/Swift.swiftmodule"
cp "$module" "$output/embedded/Swift.swiftmodule/"
cp -R "$toolchain/lib/swift/shims" "$output/"
cp "$toolchain/share/swift/LICENSE.txt" "$output/LICENSE-Swift.txt"
