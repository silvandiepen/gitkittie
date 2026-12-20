#!/bin/bash
set -euo pipefail

if [[ $# != 1 || ! -d "$1" ]]; then
    printf 'Usage: %s /path/to/IndependentSwiftResources\n' "$0" >&2
    exit 2
fi
root=$(cd "$1" && pwd -P)
script_directory=$(cd "$(dirname "$0")" && pwd -P)
framework="$root/Runtime/GitKittieNativeRuntime.framework"
sdk=$(xcrun --sdk iphoneos --show-sdk-path)
mkdir -p "$framework"
# Only our own runtime source is compiled. Apple SDK headers and modules are
# development inputs on this Mac and are never copied into the result.
xcrun --sdk iphoneos swiftc -target arm64-apple-ios18.0 -sdk "$sdk" \
    -parse-as-library -emit-library -module-name GitKittieNativeRuntime \
    -Xlinker -install_name -Xlinker @rpath/GitKittieNativeRuntime.framework/GitKittieNativeRuntime \
    "$script_directory/NativeRuntime.swift" "$script_directory/NativeProject.swift" "$script_directory/NativeChecklist.swift" -o "$framework/GitKittieNativeRuntime"
cp "$script_directory/NativeRuntime-Info.plist" "$framework/Info.plist"
cp "$script_directory/NativeRuntime-PrivacyInfo.xcprivacy" "$framework/PrivacyInfo.xcprivacy"
printf 'Built the native SwiftUI bridge at %s\n' "$framework"
