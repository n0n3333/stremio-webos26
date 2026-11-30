#!/usr/bin/env bash
#
# Builds a Stremio IPK that actually plays video on LG webOS 26 (2026 TVs).
#
# Downloads the kieranbrown/stremio-webos release, applies the playback patches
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

# For HLS media fetched through /proxy, preserve the raw path and query and
# use Node's default certificate verification and redirect handling. The
# existing proxy reconstructs paths from decoded route parameters and uses
# a permissive HTTPS agent. Leave existing proxy clients on their own path.
proxy_call = "handleFetchWithRedirects(dest,req,headers,httpsAgent,opts,cfgOpts).then"
strict_fetch = r"""(opts.webosMedia === "1"
    ? fetch(dest.protocol + "//" + dest.host + req.originalUrl.replace(/^.*?\/proxy\/[^/]+/, ""), {
        method: req.method,
        headers: makeHeaders(new Headers(req.headers), proxyReqHeaders)
    })
    : handleFetchWithRedirects(dest,req,headers,httpsAgent,opts,cfgOpts)).then"""
if src.count(proxy_call) != 1:
    sys.exit("ERROR: expected one media proxy fetch")
src = src.replace(proxy_call, strict_fetch)

# Absolute cross-origin entries in a proxied HLS playlist get new proxy options.
new_opts = "return currentHeaders.forEach("
if src.count(new_opts) != 1:
    sys.exit("ERROR: expected one playlist proxy options builder")
src = src.replace(new_opts, 'if (querystring.parse(virtualRootArray[virtualRootArray.length-1]).webosMedia === "1") newOpts.webosMedia = "1";' + new_opts)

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

# ffprobe/ffmpeg cannot resolve remote hosts in the TV service jail. The
# bundled Node server can. Only wrap named HTTP(S) hosts for the local server.
media_param = re.compile(r'\["mediaURL",\s*r\]')
proxied_media = r"""["mediaURL", (function (raw, server) {
    var source, backend;
    try {
        source = new URL(raw);
        backend = new URL(server, window.location.href);
    } catch (error) {
        return raw;
    }
    var local = /^(localhost|127(?:\.\d+){3}|\[::1\])$/i;
    if (!local.test(backend.hostname) || !/^https?:$/.test(source.protocol) ||
        local.test(source.hostname) || source.hostname === backend.hostname ||
        /^\d+\.\d+\.\d+\.\d+$/.test(source.hostname) || source.hostname.charAt(0) === "[") {
        return raw;
    }
    return "http://127.0.0.1:11470/proxy/webosMedia=1&d=" +
        encodeURIComponent(source.origin) + source.pathname + source.search;
})(r, n.streamingServerURL)]"""

for name in ("video.chunk.js", "1477.chunk.js"):
    path = f"{svc}/www/{name}"
    with open(path, encoding="utf-8") as fh:
        src = fh.read()

    hits = len(call.findall(src))
    if hits != 1:
        sys.exit(f"ERROR: {name}: expected exactly 1 canPlayStream call, found {hits}")
    src = call.sub("Promise.resolve(!1)", src)

    if len(media_param.findall(src)) != 1:
        sys.exit(f"ERROR: {name}: expected exactly one HLS mediaURL argument")
    src = media_param.sub(lambda _: proxied_media, src)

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
