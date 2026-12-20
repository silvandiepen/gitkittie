#!/bin/bash
set -euo pipefail
if [[ $# != 1 ]]; then
    printf 'Usage: %s /path/to/extracted-swift.org-toolchain/usr\n' "$0" >&2
    exit 2
fi
script_directory=$(cd "$(dirname "$0")" && pwd -P)
app_directory=$(cd "$script_directory/../.." && pwd -P)
staging=$(mktemp -d)
trap 'rm -rf "$staging"' EXIT
"$script_directory/prepare-open-swift-resources.sh" "$1" "$staging"
"$script_directory/prepare-runtime.sh" "$staging"
mkdir -p "$app_directory/Resources/IndependentSwiftResources" "$app_directory/Frameworks/GitKittieNativeRuntime.framework"
cp -R "$staging/embedded" "$staging/shims" "$staging/LICENSE-Swift.txt" "$app_directory/Resources/IndependentSwiftResources/"
cp -R "$staging/Runtime/GitKittieNativeRuntime.framework/." "$app_directory/Frameworks/GitKittieNativeRuntime.framework/"
