# Stremio on LG webOS 26 (2026 TVs)

Stremio is missing from the LG Content Store on 2026 sets, and the community port
installs but refuses to play anything: every stream dies on **"Video is not supported"**.

This repo has a script that builds a working IPK, plus notes on what actually breaks
and why. Tested on an OLED77B6ELC running webOS 26 (SDK 11.1.0, firmware 43.11.86).

## TL;DR

```bash
npm install -g @webos-tools/cli          # or: bun add -g @webos-tools/cli
./patch-stremio.sh
ares-install --device tv dist/io.strem.tv_1.0.3_all.ipk
ares-launch --device tv io.strem.tv
```

Device setup is below if you have not registered your TV with the CLI yet.

## What actually breaks

Two separate things go wrong, and you have to fix both. Neither is obvious from the
error message, because the app just reports "Video is not supported" either way.

**1. webOS 26 blocks direct video playback in sideloaded apps.**

Any `<video src="http://...">` fails immediately with `MEDIA_ELEMENT_ERROR: Format error`
(`MediaError.code = 4`). This has nothing to do with the codec. A plain H.264/AAC MP4 that
the same TV plays fine elsewhere fails the same way. What still works is MSE
(Media Source Extensions), which is how hls.js feeds a video element. So the platform
has not lost the ability to decode, it just refuses the direct-src path for apps
running under Dev Mode.

**2. The bundled Stremio server ships with its HLS engine switched off.**

`server.js` (streaming server 4.20.17) hardcodes `process.env.HLS_V2_DISABLED=1` near the
top. That kills the entire `/hlsv2/*` router, so every request to it returns HTTP 500
and the server log fills with `Error: Cannot parse path`. That flag is presumably fine on
platforms where direct playback works, since HLS is only the fallback there.

Put together: the fallback path is disabled, and the primary path is blocked by the OS.
Nothing can play.

## The fix

Playback changes applied by `patch-stremio.sh`:

| File | Change | Effect |
|---|---|---|
| `services/io.strem.tv.server/server.js` | drop the hardcoded `HLS_V2_DISABLED=1` | `/hlsv2/*` works again |
| `www/video.chunk.js`, `www/1477.chunk.js` | make the `canPlayStream()` probe always answer "no" | player always takes the HLS path |
| HLS media URL and streaming server proxy | fetch remote HTTP(S) hostnames through the local Node server | the bundled ffprobe and ffmpeg can read remote media |

The second patch matters because the probe is optimistic. It checks codec support and
concludes the TV can play the file directly, which is true in principle and useless in
practice, because the platform then blocks the playback. Forcing it to `false` sends
every stream through the HLS wrap, where the bundled ffmpeg remuxes it into fMP4
segments and hls.js plays them through MSE.

There is no re-encode in the common case. H.264 video is copied, so the cost is
container rewriting rather than transcoding. Audio does get re-encoded to AAC.

Remote URLs can fail before playback starts because the bundled ffprobe cannot resolve hostnames inside the service jail. For the local streaming server, the player passes these URLs through its loopback HTTP proxy. The Node service resolves the hostname and forwards range requests. Local torrent streams already use a numeric address.

## Setup from scratch

### 1. Dev Mode on the TV

Install **Developer Mode** from the LG Content Store, sign in with an LG developer
account, then turn on **Dev Mode Status** and **Key Server**. The app shows the TV's
IP address and a 6-character passphrase. Keep that screen open for the next step.

### 2. Register the TV

```bash
npm install -g @webos-tools/cli

ares-setup-device --add tv \
  --info "host=<TV-IP>" \
  --info "port=9922" \
  --info "username=prisoner"

ares-novacom --device tv --getkey     # enter the passphrase from the Dev Mode app
ares-device -i --device tv            # should print your model and firmware
```

### 3. Build and install

```bash
./patch-stremio.sh
ares-install --device tv dist/io.strem.tv_1.0.3_all.ipk
ares-launch --device tv io.strem.tv
```

The script pulls `io.strem.tv_1.0.3_all.ipk` from the
[kieranbrown/stremio-webos releases](https://github.com/kieranbrown/stremio-webos/releases),
patches it, and repacks it with `ares-package`. Override the version with
`STREMIO_VERSION=1.0.4 ./patch-stremio.sh` when a newer one shows up. The patches are
guarded by match counts, so if upstream restructures the code the script fails loudly
instead of producing a broken package.

### 4. Check it worked

```bash
curl http://<TV-IP>:11470/settings          # streaming server should answer with JSON
```

Then play something. Startup on a torrent takes a while before the picture appears,
since the file has to buffer and the HLS segments have to be prepared first. That is
normal, and it is much quicker on later plays and seeks.

## Keeping Dev Mode alive

Dev Mode expires 1000 hours after activation, and when it does **the TV deletes every
sideloaded app**. Two undocumented endpoints on LG's server handle this:

```
https://developer.lge.com/secure/ResetDevModeSession.dev?sessionToken=<TOKEN>
https://developer.lge.com/secure/CheckDevModeSession.dev?sessionToken=<TOKEN>
```

`Reset` puts the counter back to 1000 hours, `Check` reports what is left as `HHH:MM:SS`
in the `errorMsg` field. Both answer with `{"result":"success","errorCode":"200",...}`.

Grab your token once:

```bash
ares-novacom --device tv --run "cat /var/luna/preferences/devmode_enabled"
```

It is 64 hex characters. Save it somewhere only you can read:

```bash
mkdir -p ~/.config/webos
echo "<TOKEN>" > ~/.config/webos/devmode_token
chmod 600 ~/.config/webos/devmode_token
```

### Option A: cron

```cron
0 4 * * * /path/to/devmode-keepalive.sh >> /var/log/devmode.log 2>&1
```

Daily is overkill for a 1000-hour timer, but it means a couple of weeks of downtime
still cannot catch you out. Weekly is plenty if you prefer. The one thing worth
avoiding is a schedule that only runs on a machine you sometimes leave off for a month.

### Option B: Homey (or any home automation hub)

The endpoint is a plain GET, so anything that can make an HTTP request works, and a hub
has the advantage of being on all the time. In Homey:

1. New Flow, trigger **Every day at 04:00** (or a weekly one)
2. Action **Logic → Make an HTTP request**
3. Method `GET`, URL `https://developer.lge.com/secure/ResetDevModeSession.dev?sessionToken=<TOKEN>`

Nothing else needed, the response can be ignored. Home Assistant, a NAS, or a router
with cron all do the job equally well. The token is a secret, so treat that flow the
same way you would treat one holding an API key.

## Known limitations

**Surround audio is downmixed to stereo.** The player advertises
`maxAudioChannels=2`, so a DDP 5.1 track comes out as 2-channel AAC.

**4K is demanding.** Remuxing runs on the CPU, and on a set with limited RAM a 4K stream
can stutter or get the app killed for memory. 1080p has been solid. If you have the
choice of stream, that is the knob to turn first.

**If the app dies mid-playback, power cycle the TV properly.** ffmpeg can survive the
app that spawned it and keep burning CPU indefinitely, which then makes everything else
on the TV crawl, including the next launch of Stremio. The remote's power button only
suspends webOS, so the leftover process survives it. Pull the plug for 30 seconds, or
check with `ares-novacom --device tv --run "uptime"` whether the TV really rebooted.

## Credits

The port itself is [kieranbrown/stremio-webos](https://github.com/kieranbrown/stremio-webos),
which is what you should star. This repo only carries the webOS 26 patches and a script
to apply them. Related upstream reports:
[stremio-bugs#2573](https://github.com/Stremio/stremio-bugs/issues/2573),
[stremio-webos#4](https://github.com/kieranbrown/stremio-webos/issues/4).

Unaffiliated with Stremio or LG.
