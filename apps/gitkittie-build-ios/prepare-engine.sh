#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
engine=${1:?Pass the extracted libXToolCompilerEngine.dylib}
license=${2:?Pass the pinned upstream LICENSE.md}
expected=5a5d08891aa712661eb602296e4d64acb41b67c0bbccb12c2cd9d9ab186aabfa
echo "$expected  $engine" | shasum -c -a 256
framework=Frameworks/XToolCompilerEngine.framework
mkdir -p "$framework" Resources
install -m 0755 "$engine" "$framework/XToolCompilerEngine"
install -m 0644 "$license" Resources/XTool-LICENSE.txt
cat > "$framework/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>XToolCompilerEngine</string>
<key>CFBundleIdentifier</key><string>app.hakobs.gitkittie.build.engine</string>
<key>CFBundlePackageType</key><string>FMWK</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>0.1.0</string>
<key>MinimumOSVersion</key><string>16.0</string>
</dict></plist>
PLIST
