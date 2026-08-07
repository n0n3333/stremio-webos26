#!/usr/bin/env bash
#
# Builds a Stremio IPK that actually plays video on LG webOS 26 (2026 TVs).
#
# Downloads the kieranbrown/stremio-webos release, applies two patches
# (see README.md for why), and repacks it into a new IPK.
#
# Requires: curl, ar (binutils), tar, python3, ares-package (@webos-tools/cli)
#
set -euo pipefail

VERSION="${STREMIO_VERSION:-1.0.3}"
IPK_NAME="io.strem.tv_${VERSION}_all.ipk"
URL="https://github.com/kieranbrown/stremio-webos/releases/download/v${VERSION}/${IPK_NAME}"
WORK="$(pwd)/build"
OUT="$(pwd)/dist"

for cmd in curl ar tar python3 ares-package; do
    command -v "$cmd" >/dev/null 2>&1 || { echo "ERROR: '$cmd' not found in PATH"; exit 1; }
done

rm -rf "$WORK" "$OUT"
mkdir -p "$WORK" "$OUT"

echo "==> Downloading $IPK_NAME"
curl -fsSL -o "$WORK/$IPK_NAME" "$URL"

echo "==> Unpacking"
cd "$WORK"
ar x "$IPK_NAME"
tar xzf data.tar.gz

SVC="usr/palm/services/io.strem.tv.server"
[ -f "$SVC/server.js" ] || { echo "ERROR: $SVC/server.js missing - unexpected IPK layout"; exit 1; }

echo "==> Patching"
python3 - "$SVC" <<'PYEOF'
import re
import sys

svc = sys.argv[1]

# Patch 1 - re-enable the HLSv2 engine.
#
# The TV build of the Stremio streaming server hardcodes HLS_V2_DISABLED=1, which
# kills the whole /hlsv2/* router (every request 500s). Drop that one assignment
# and leave the identical one inside the UNITY_ENV guard alone.
path = f"{svc}/server.js"
with open(path, encoding="utf-8", errors="surrogateescape") as fh:
    src = fh.read()

old = "process.env.HLS_V2_DISABLED=1,process.env.UNITY_ENV"
if src.count(old) != 1:
    sys.exit(f"ERROR: expected exactly 1 HLS_V2_DISABLED assignment, found {src.count(old)}")
src = src.replace(old, "process.env.UNITY_ENV")

with open(path, "w", encoding="utf-8", errors="surrogateescape") as fh:
    fh.write(src)
print("  server.js       - HLSv2 engine enabled")

# Patch 2 - always take the HLS path.
#
# The player asks canPlayStream() whether it can play the source directly. On
# webOS 26 that probe says yes, but the actual <video src=...> playback is
# blocked by the platform, so every stream dies with MEDIA_ELEMENT_ERROR.
# Forcing the answer to false routes everything through the HLS wrap, which
# plays via hls.js/MSE - the one path webOS 26 does allow.
call = re.compile(r"t\.canPlayStream\(\{\s*url:\s*r\s*\},\s*f\)")

for name in ("video.chunk.js", "1477.chunk.js"):
    path = f"{svc}/www/{name}"
    with open(path, encoding="utf-8") as fh:
        src = fh.read()

    hits = len(call.findall(src))
    if hits != 1:
        sys.exit(f"ERROR: {name}: expected exactly 1 canPlayStream call, found {hits}")
    src = call.sub("Promise.resolve(!1)", src)

    with open(path, "w", encoding="utf-8") as fh:
        fh.write(src)
    print(f"  {name:15s} - forced through HLS")
PYEOF

echo "==> Repacking"
cd "$WORK/usr/palm"
ares-package applications/io.strem.tv services/io.strem.tv.server --no-minify --outdir "$OUT" >/dev/null

echo
echo "Done: $OUT/$IPK_NAME"
echo "Install with: ares-install --device tv $OUT/$IPK_NAME"
