#!/bin/sh
set -eu

if [ "$#" -ne 1 ]; then
    printf '%s\n' 'Usage: host/build_macos_helper.sh /path/to/python' >&2
    exit 2
fi

python=$1
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
tmux=$(command -v tmux)
# Record the app's marketing version and build number, from project.yml, in the helper.
"$python" "$root/host/host_version.py" --write >/dev/null
build=$(mktemp -d "${TMPDIR:-/tmp}/gkt-host-build.XXXXXX")
trap 'rm -rf "$build"' EXIT HUP INT TERM
for terminal in xterm-256color tmux-256color screen screen-256color; do
    /usr/bin/infocmp -x "$terminal" >> "$build/terminfo.src"
done
mkdir "$build/terminfo"
/usr/bin/tic -x -o "$build/terminfo" "$build/terminfo.src"
"$python" -m PyInstaller --noconfirm --clean --onedir --name terminal-host \
    --workpath "$build/work" --distpath "$build/dist" --specpath "$build" \
    --add-data "$build/terminfo:terminfo" \
    --add-data "$root/host/version.json:." \
    --add-binary "$tmux:bin" "$root/host/desktop_host.py"
ditto "$build/dist/terminal-host" "$root/HostRuntime"
