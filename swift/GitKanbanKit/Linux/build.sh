#!/bin/bash
# Build the Linux `tasks` (a single binary with the Swift runtime inside) in Docker.
#
#   swift/GitKanbanKit/Linux/build.sh <git-pont checkout> [output]
#
# git-pont needs git-pont-linux.patch (FoundationNetworking, swift-crypto, a file-backed
# credential store) until that lands in git-pont itself. The build works on a copy, so
# neither checkout is changed. Runs with 3 GB of memory at most, so it can run on a
# small server next to other work.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
swift_dir="$(cd "$here/../.." && pwd)"
pont="${1:?usage: build.sh <git-pont checkout> [output]}"
out="${2:-$PWD/tasks}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
rsync -a --exclude .build "$swift_dir/GitKanbanKit" "$swift_dir/GitKittieKit" "$work/"
rsync -a --exclude .build --exclude .git --exclude node_modules "$pont/" "$work/git-pont/"
(cd "$work/git-pont" && patch -p1 --forward < "$here/git-pont-linux.patch")
for manifest in "$work/GitKanbanKit/Package.swift" "$work/GitKittieKit/Package.swift"; do
  sed -i.bak 's#.package(url: "https://github.com/silvandiepen/git-pont.git", branch: "master")#.package(name: "git-pont", path: "../git-pont")#' "$manifest"
  rm -f "$manifest.bak" "$(dirname "$manifest")/Package.resolved"
done
docker build -q -t tasks-linux-swift "$here" >/dev/null
docker run --rm --memory=3g --memory-swap=3g -v "$work:/src" -v tasks-linux-build:/build -w /src/GitKanbanKit tasks-linux-swift \
  bash -c 'swift build --scratch-path /build/kanban -c release --static-swift-stdlib -j 2 --product tasks && cp /build/kanban/release/tasks /src/tasks'
cp "$work/tasks" "$out"
echo "Built $out"
