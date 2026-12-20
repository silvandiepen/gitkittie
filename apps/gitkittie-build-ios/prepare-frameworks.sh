#!/bin/bash
# Stage the device slices from the immutable Codex and Dash build inputs.
set -euo pipefail
proof_dir=$(cd "$(dirname "$0")" && pwd -P)
checkout=${1:?Pass the pinned a-Shell checkout}
mode=${2:-source}
cache=${3:-}
checkout=$(cd "$checkout" && pwd -P)
revision=deb8ab856bed3a4d26fc7461de40718b631582cb
if [[ $(git -C "$checkout" rev-parse HEAD) != "$revision" ]] ||
   [[ -n $(git -C "$checkout" status --porcelain --untracked-files=no) ]]; then
  echo "Expected an unmodified a-Shell checkout at $revision" >&2
  exit 1
fi

stage_parent=${cache:-${TMPDIR:-/tmp}}
mkdir -p "$stage_parent"
stage_parent=$(cd "$stage_parent" && pwd -P)
stage=$(mktemp -d "$stage_parent/native-codex-proof.XXXXXX")
trap 'rm -rf "$stage"' EXIT
cache=${cache:+$stage_parent}
cache=${cache:-$stage}

fetch() {
  local name=$1 checksum=$2 url=$3
  if [[ ! -f "$cache/$name" ]]; then
    curl -fLsS --retry 2 --connect-timeout 15 --max-time 300 "$url" -o "$cache/$name.part" || return
    echo "$checksum  $cache/$name.part" | shasum -c -a 256 || return
    mv "$cache/$name.part" "$cache/$name" || return
  fi
  echo "$checksum  $cache/$name" | shasum -c -a 256
}

case "$mode" in
  source)
    codex_build="$checkout/.build/native/codex"
    codex="$codex_build/command/device/codex.framework"
    ios_system="$codex_build/sdk/device/ios_system.framework"
    ios_license="$codex_build/ios-system/LICENSE"
    for framework in "$codex" "$ios_system"; do
      if [[ ! -d "$framework" ]]; then
        echo "Missing $framework. Build the device slice using ci/native-frameworks.sh codex device." >&2
        exit 1
      fi
    done
    ;;
  ci)
    # The producing commit has the identical codex subtree and ios_system link pin.
    fetch codex-ci.zip f8870c5069d188db89c6682c2dd2332bfc47036982f2c4ca55b007138af8c3db \
      https://nightly.link/holzschu/a-shell/actions/artifacts/16092919720.zip
    unzip -q "$cache/codex-ci.zip" -d "$stage"
    (cd "$stage" && shasum -c -a 256 codex-device.sha256)
    tar -xzf "$stage/codex-device.tar.gz" -C "$stage"
    codex="$stage/device/codex.framework"
    fetch ios-system-ci.zip bac0689c792901cbf410899162c06ab22a950b032adfb5f94b5c3ab6a661e883 \
      https://github.com/demrom/ios_system/releases/download/ios-system-preview-2c560334ecca/ios_system.xcframework.zip
    unzip -q "$cache/ios-system-ci.zip" 'ios_system.xcframework/ios-arm64/ios_system.framework/*' -d "$stage"
    ios_system="$stage/ios_system.xcframework/ios-arm64/ios_system.framework"
    ios_license="$stage/ios_system-LICENSE.txt"
    curl -fLsS --retry 2 --connect-timeout 15 --max-time 120 \
      https://raw.githubusercontent.com/demrom/ios_system/2c560334ecca/LICENSE -o "$ios_license"
    ;;
  shell)
    # Refresh the shell tools without replacing the existing Codex runtime.
    ;;
  *)
    echo "Expected device-slice mode 'source', 'ci', or 'shell'" >&2
    exit 2
    ;;
esac

fetch dash-artifact.zip 0254d6362af64379411e9ec6a8d43cf4b5645b5f465a864640e9486cb993098c \
  https://nightly.link/demrom/dash_iOS/actions/artifacts/12512731116.zip
mkdir -p "$proof_dir/Frameworks" "$proof_dir/Resources"
for name in dash dashA dashB dashC dashD dashE; do
  unzip -p "$cache/dash-artifact.zip" "products/$name.xcframework.zip" >"$stage/$name.zip"
  unzip -q "$stage/$name.zip" "$name.xcframework/ios-arm64/*" -d "$stage"
  ditto "$stage/$name.xcframework/ios-arm64/$name.framework" "$proof_dir/Frameworks/$name.framework"
done

# Build the pinned utility sources with the reviewed local runtime fixes.
ios_source=ios-system-f187d273.tar.gz
wasm_source=wasm3-0e791b31.tar.gz
fetch "$ios_source" a7b8881369549973ae46bd362702b92980abafdbd2537befa3c339b94029d38b \
  https://codeload.github.com/holzschu/ios_system/tar.gz/f187d27373865977db4705b38d3a35eec13415ec
fetch "$wasm_source" d10f8ab177f4968d05fe180f8968e83e231e7e3cb476308b26c53c3e27ec5eca \
  https://codeload.github.com/wasm3/wasm3/tar.gz/0e791b31dd4335cc8928bec6a74a9c39edcdefad
"$proof_dir/scripts/build-files-runtime.sh" "$cache/$ios_source" "$stage/files"
"$proof_dir/scripts/build-text-runtime.sh" "$cache/$ios_source" "$stage/text"
"$proof_dir/scripts/build-shell-runtime.sh" "$cache/$ios_source" "$cache/$wasm_source" "$stage/shell"
for name in files text shell; do
  source="$stage/$name/source"
  objects="$source/build/ios_system.build/Release-iphoneos/$name.build/Objects-normal/arm64"
  python3 "$proof_dir/scripts/collect-text-runtime-notices.py" "$source" "$objects" \
    "$stage/ios-system-$name-NOTICES.txt" --framework "$name"
done
for name in files text shell; do
  ditto "$stage/$name/products/$name.framework" "$proof_dir/Frameworks/$name.framework"
  install -m 0644 "$stage/ios-system-$name-NOTICES.txt" "$proof_dir/Resources/ios-system-$name-NOTICES.txt"
done
utility_base=https://github.com/demrom/ios_system/releases/download/ios-system-preview-2c560334ecca
fetch awk.zip d797f840ca1f749273a4dc966b99c1b822c3dc9b513e43d75f7e062dd1fd5d7d "$utility_base/awk.xcframework.zip"
rg_checksum=63ec9a3b07afd7df114d3e4873078c69c2575b29628fca6c9f8fca23c32a7395
if ! fetch rg-artifact.zip "$rg_checksum" https://nightly.link/demrom/a-shell/actions/artifacts/12521225640.zip; then
  # Use the same immutable GitHub artifact if the public mirror is unavailable.
  gh api repos/demrom/a-shell/actions/artifacts/12521225640/zip >"$cache/rg-artifact.zip.part"
  echo "$rg_checksum  $cache/rg-artifact.zip.part" | shasum -c -a 256
  mv "$cache/rg-artifact.zip.part" "$cache/rg-artifact.zip"
fi
unzip -p "$cache/rg-artifact.zip" rg.xcframework.zip >"$cache/rg.zip"
for name in awk rg; do
  unzip -q "$cache/$name.zip" "$name.xcframework/ios-arm64/*" -d "$stage"
  ditto "$stage/$name.xcframework/ios-arm64/$name.framework" "$proof_dir/Frameworks/$name.framework"
done
# Dash searches PATH before ios_system dispatches registered commands to the
# actual signed frameworks. Match a-Shell's resource-directory convention.
mkdir -p "$proof_dir/Resources/bin"
python3 - "$proof_dir" <<'PY'
import pathlib
import plistlib
import sys

root = pathlib.Path(sys.argv[1])
commands = plistlib.loads((root / "Sources/commandDictionary.plist").read_bytes())
directory = root / "Resources/bin"
for command in commands:
    entry = directory / command
    entry.touch()
    entry.chmod(0o755)
PY
if [[ "$mode" == shell ]]; then
  exit 0
fi

for framework in "$codex" "$ios_system"; do
  ditto "$framework" "$proof_dir/Frameworks/${framework##*/}"
done
install -m 0644 "$checkout/cacert.pem" "$proof_dir/Resources/cacert.pem"
cp "$checkout/LICENSE" "$proof_dir/Resources/a-Shell-LICENSE.txt"
cp "$codex/LICENSE" "$proof_dir/Resources/Codex-LICENSE.txt"
cp "$ios_license" "$proof_dir/Resources/ios_system-LICENSE.txt"
curl -fLsS --retry 2 --connect-timeout 15 --max-time 120 \
  https://raw.githubusercontent.com/demrom/dash_iOS/7e2f2618154eaef97b7fa929b46dd289b1a4b3d9/COPYING \
  -o "$proof_dir/Resources/Dash-COPYING.txt"
shasum -a 256 "$proof_dir"/Frameworks/{codex.framework/codex,ios_system.framework/ios_system,dash.framework/dash}
