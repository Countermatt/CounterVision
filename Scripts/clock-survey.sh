#!/bin/zsh
# Clock survey: runs audio files through the analyser + rekordbox clock offline (RealTrackTests) and prints, per
# track, the tempo the clock settles on, how much of the time it is phase-locked to the kicks ("on audio"), kick-
# confirmed, and free / coasting / tempo-only (right speed, own phase until "tap to sync"), plus tempo jumps.
# The first 20 s of each track are skipped (intro / lock-in). Breakdowns count as "free" (coasting is expected there).
#
# Usage: Scripts/clock-survey.sh <audio file>...     (aiff / wav / mp3 / m4a; e.g. FLX4 master recordings)
# Env: VIS_PROFILE=listening (Listening rig settings; default = rekordbox / DJ), VIS_PRIOR=lo-hi (tracker prior),
#      VIS_CLOCK_RANGE=lo-hi (clock fold range) to compare settings.
# Builds the tests first (shared build folder). Close the app first if you also run GPU timing tests.
set -euo pipefail
cd "$(dirname "$0")/.."
(( $# )) || { echo "usage: Scripts/clock-survey.sh <audio file>..." >&2; exit 2; }
Scripts/test.sh --scratch-path .build-shared --filter RealTrackTests >/dev/null 2>&1 || { echo "build failed" >&2; exit 1; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
i=0
for f in "$@"; do
  i=$((i + 1))
  print -r -- "$f" > "$tmp/$i.name"
  VIS_TRACK_FILE="$f" VIS_TRACK_BPM=150 swift test --skip-build --scratch-path .build-shared --filter RealTrackTests 2>&1 \
    | grep -E "^ *[0-9]+\.[0-9] |^\[kicks\]" > "$tmp/$i.rows" || true
done
python3 -I - "$tmp" "$i" <<'EOF'
import sys, collections, os
tmp, n = sys.argv[1], int(sys.argv[2])
print(f"{'track':48s} {'clock BPM':>9s} {'on audio':>8s} {'kick-conf':>9s} {'free':>6s} {'jumps':>5s} {'kick drop med':>13s}")
for i in range(1, n + 1):
    name = os.path.basename(open(f"{tmp}/{i}.name").read().strip())
    data, drop = [], "-"
    for line in open(f"{tmp}/{i}.rows"):
        if line.startswith("[kicks]"):
            drop = line.rsplit("median drop", 1)[-1].strip(); continue
        r = line.split()
        try:
            b1 = r.index("|"); b2 = r.index("|", b1 + 1)
            data.append((float(r[0]), float(r[b2 + 1]), r[b2 + 2], r[6]))
        except (ValueError, IndexError):
            pass
    music = [d for d in data if d[0] >= 20]
    if not music:
        print(f"{name[:48]:48s} (no analysis rows: unreadable or too short)"); continue
    bpms = collections.Counter(round(d[1]) for d in music)
    main = bpms.most_common(1)[0][0]
    on = sum(1 for d in music if d[2] == "audio") / len(music)
    kc = sum(1 for d in music if d[3] == "K") / len(music)
    jumps = sum(1 for a, b in zip(music, music[1:]) if abs(b[1] / max(a[1], 1e-6) - 1) > 0.05)
    print(f"{name[:48]:48s} {main:9d} {on*100:7.0f}% {kc*100:8.0f}% {(1-on)*100:5.0f}% {jumps:5d} {drop:>13s}")
EOF
