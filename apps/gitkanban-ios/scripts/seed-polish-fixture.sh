#!/bin/sh
# Seed a local-folder entry with several boards on a booted simulator that already has the app
# installed: for looking at the lanes view (swipe a task to the next lane, created and updated
# dates), the task detail, the home list (long counts, favourites) and the view switch bar.
# It replaces the app's added boards in the App Group (as seed-select-fixture.sh does).
# UITests/LaneSwipeUITests needs it.
#
# - Pets: a small board (To do, In Progress, In Review, Testing, Done) with dated cards, one with a
#   long title and a long description.
# - A review request on Pets ("Icons, round 1": two files waiting) to look at the Acknowledge button.
# - Arvik, Auno, Amesh, Brandam: boards with enough tasks for long counts on the home list.
#   Arvik's In Progress / Testing / Done counts are the ones that overflowed a one-line row.
# - `--favorite <Board>` marks that board as a favourite in the seeded list (repeatable).
#
#   scripts/seed-polish-fixture.sh <simulator-udid> [--favorite Auno] ...   # seed, prints the fixture folder
#   scripts/seed-polish-fixture.sh <simulator-udid> --clean                 # remove it again
set -eu
SIM="$1"; shift
GROUP=$(xcrun simctl get_app_container "$SIM" app.hakobs.gitkanban groups | cut -f2)
FIX="$GROUP/polish-fixture"
PREFS="$GROUP/Library/Preferences/group.app.hakobs.gitkanban.plist"
rm -rf "$FIX" "$PREFS"
[ "${1:-}" = "--clean" ] && exit 0
FAVORITES=""
while [ $# -gt 0 ]; do
  case "$1" in --favorite) FAVORITES="$FAVORITES,$2"; shift 2;; *) echo "unknown $1" >&2; exit 2;; esac
done
mkdir -p "$(dirname "$PREFS")"

python3 - "$FIX" "$PREFS" "$FAVORITES" <<'PY'
import json, os, plistlib, sys
from datetime import datetime, timedelta, timezone
fix, prefs, favorites = sys.argv[1], sys.argv[2], {f for f in sys.argv[3].split(",") if f}
LANES = [("todo", "To do", "1. To do"), ("in-progress", "In Progress", "2. In Progress"),
         ("in-review", "In Review", "3. In Review"), ("testing", "Testing", "4. Testing"), ("done", "Done", "5. Done")]
now = datetime.now(timezone.utc)
def iso(days, hours=0):
    return (now - timedelta(days=days, hours=hours)).strftime("%Y-%m-%dT%H:%M:%SZ")

os.makedirs(f"{fix}/Tasks", exist_ok=True)
with open(f"{fix}/Tasks/README.md", "w") as f:
    f.write("---\nconfig: board\nlanes:\n" + "".join(
        f"  - {{ id: {i}, name: {n}, folder: \"{d}\", status: {i}{', terminal: true' if i == 'done' else ''} }}\n" for i, n, d in LANES)
        + "users:\n  - { id: sil, name: Sil, kind: human }\n  - { id: claude, name: Claude, kind: agent }\n---\n")

def board(name, prefix, counts, special=None):
    root = f"{fix}/Tasks/{name}"
    for _, _, d in LANES: os.makedirs(f"{root}/{d}", exist_ok=True)
    with open(f"{root}/README.md", "w") as f: f.write(f"---\nconfig: project\nproject: {name}\nlanes: []\n---\n")
    n = 0
    for (lane, _, folder), count in zip(LANES, counts):
        for k in range(count):
            n += 1
            cid = f"{prefix}-{n:03d}"
            title = f"{name} task {n}"
            body = f"# {title}\n\nA short description of task {n}.\n"
            created, updated = iso(30 + n % 40), iso(n % 6, n % 5)
            if special and n == special:
                title = "Make the share sheet remember the last board you picked, and keep it across launches"
                body = f"# {title}\n\n" + "".join(f"Paragraph {p}: the description is long so the sticky header has something to stay above while this scrolls.\n\n" for p in range(1, 26))
                created, updated = iso(12), iso(0, 2)
            with open(f"{root}/{folder}/{cid}.md", "w") as f:
                f.write(f"---\nid: {cid}\ntitle: \"{title}\"\nproject: {name}\nstatus: {lane}\npriority: P{n % 4}\nassignee: {'claude' if n % 3 else 'sil'}\n"
                        f"created_at: {created}\nupdated_at: {updated}\n---\n\n{body}\n## Activity log\n\n- {created} — `sil` created the task.\n")
    return {"folder": f"Tasks/{name}", "name": name, "laneCount": 5, "memberCount": 2, "hasBacklog": False,
            **({"favorite": True} if name in favorites else {})}

def png(path, rgb):
    import struct, zlib
    size = 64
    raw = b"".join(b"\x00" + bytes(rgb) * size for _ in range(size))
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xffffffff)
    with open(path, "wb") as handle:
        handle.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0))
                     + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))

review = f"{fix}/Tasks/Pets/review/PETS-1-icons"
os.makedirs(review, exist_ok=True)
png(f"{review}/icon-a.png", (240, 160, 60)); png(f"{review}/icon-b.png", (70, 160, 230))
with open(f"{review}/review.md", "w") as f:
    f.write("---\nconfig: review\nid: PETS-1-icons\ncard: PETS-1\ntitle: Icons, round 1\nrequested_by: claude\n"
            f"requested_at: {iso(0, 3)}\nitems:\n"
            "  - { id: icon-a, file: icon-a.png, note: Warm variant, status: pending, comments: [] }\n"
            "  - { id: icon-b, file: icon-b.png, note: Cool variant, status: pending, comments: [] }\n---\n")

boards = [board("Amesh", "AME", [13, 23, 2, 0, 28]), board("Arvik", "ARV", [136, 32, 85, 41, 204]),
          board("Auno", "AUN", [31, 28, 75, 6, 41]), board("Brandam", "BRA", [15, 10, 5, 0, 2]),
          board("Pets", "PETS", [4, 3, 2, 1, 2], special=2)]
repo = {"namespace": "folder", "name": "Polish fixture", "branch": "", "isPrivate": True, "boards": boards,
        "kind": {"localFolder": {"path": fix}}}
with open(prefs, "wb") as handle:
    plistlib.dump({"gitkanban.addedReposV2": json.dumps([repo]).encode(), "gitkanban.storageMigratedToGroup": True}, handle)
PY
echo "$FIX"
