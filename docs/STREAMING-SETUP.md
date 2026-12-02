# RTMP + HLS setup on this Windows Server

This document records the repository analysis, the changes made, how the server
consumes bandwidth, and how to operate it. It contains **no stream keys**.

---

## 1. Server-side bandwidth policy (the primary constraint)

The server is configured so that **it never sends stream data anywhere except to
viewers who are actively watching**, and never pulls a second copy from outside.

| Rule | How it is enforced |
| --- | --- |
| OBS stream received once | One RTMP TCP connection on 1935; nothing re-connects to OBS |
| No relaying / mirroring / forwarding | `server/relays.js` has a hard kill switch: relaying only runs with `RESTREAM_RELAYS=on`. Default is **off**, so no relay process is ever spawned, and any running job is stopped. |
| No extra destinations | None added; existing destination entries are inert while relaying is off |
| No uploads to external services | No code path left that opens an outbound stream connection (only the disabled relay + `aparat_push.py`, which is only reachable from the relay) |
| No recordings | HLS is the only output, `delete_segments` + directory removal on stop, no MP4 muxing enabled |
| No transcoding | `-c copy` for HLS and relays (relays off), original OBS bitstream untouched |
| No playback data without viewers | HLS muxer is **on demand**: started by the first playlist/segment request, stopped after `HLS_IDLE_MS` (default 20 s) with no requests. Publishing alone produces **zero** playback output. |
| No idle outbound traffic | Verified: with a live publisher and no viewers, `node`/`ffmpeg` hold no non-loopback established connections |
| No cloud/CDN/proxy | Everything is local; hls.js is vendored in `public/assets/vendor/` so the player makes no third-party request |
| Local processing only | ffmpeg reads `rtmp://127.0.0.1:1935` (loopback) and writes local files |

### Measured traffic model (at a 2.5 Mbit/s OBS bitrate ≈ 11.25 GB/hour)

| Situation | Inbound | Outbound (egress) | Disk writes |
| --- | --- | --- | --- |
| OBS publishing, **no viewers** | 1× bitrate (OBS → server) | **0** | **0** |
| 1 browser (HLS) viewer | 1× bitrate | 1× bitrate to that viewer | ~1× bitrate (rolling window, deleted) |
| 1 VLC (RTMP) viewer | 1× bitrate | 1× bitrate to that viewer | 0 |
| *Before this change* — with Aparat enabled | 1× bitrate | **+1× bitrate to Aparat CDN, always** | 0 |
| *Before this change* — HLS absent | — | — | — |

The internal HLS muxer pulls the stream back over `127.0.0.1` while a viewer is
active. That copy never leaves the machine (no switch, no NIC egress) but it does
cost one local remux process and the segment writes shown above. When nobody is
watching it does not exist at all.

## 2. Repository analysis (important correction)

The repository `github.com/mhbanaei/rtmp-nginx` **does not contain nginx**. There is
no `nginx.conf`, no RTMP module and no HLS configuration. It is "Restream 42": a
Node.js panel with an embedded RTMP server.

| Item | Reality |
| --- | --- |
| Web panel | Express app, `server/index.js`, port **9998** |
| RTMP server | `node-media-server` **2.7.4** (pure Node, not nginx-rtmp), port **1935** |
| Publish auth | `server/ingest.js` → `prePublish`, key → `data/db.json`, account must be `approved` |
| Relays | `server/relays.js` spawns one ffmpeg per destination (now disabled) |
| HLS before this work | not implemented |
| Playback before this work | `prePlay` rejected **every** non-loopback player, so VLC/browser playback was impossible by design |

Machine state before any change: no `nginx.exe`, no nginx service/task/install
directory, nothing listening on 1935 or 9998, port 80 owned by PID 4 (IIS), 1935
inbound allowed by firewall, no 8080 rule, and `v42.ir` resolving to this host
(`185.165.30.181`).

**Decision:** playback and HLS were implemented inside the existing stack instead of
installing nginx, which would have duplicated port 1935 and bypassed per-key auth.

## 3. Files changed / added

| File | Change |
| --- | --- |
| `server/relays.js` | `RELAYS_ENABLED` kill switch (`RESTREAM_RELAYS=on` to allow); `syncUser`/`launch`/`shouldKeep` refuse to run otherwise |
| `server/hls.js` | **new** — on-demand ffmpeg remux muxer (`-c copy`), 2 s segments, 6-segment window, `delete_segments`, crash-restart, idle stop, stale-dir sweeper |
| `server/hls-http.js` | **new** — HLS/player service on 8080: lazy `ensure()`, empty live playlist while warming up, key-scoped segments, status API, optional viewer password |
| `server/index.js` | Wires HLS lifecycle, playback authorization, HLS service startup, `relaysEnabled` in `/api/health`, clean shutdown |
| `server/ingest.js` | `prePlay` uses an `authorizePlay` policy instead of rejecting all remote readers |
| `public/watch.html`, `public/js/watch.js` | **new** — responsive player (hls.js + native HLS), live/offline status, retry, password prompt, starts as soon as the publisher is live |
| `public/assets/vendor/hls.min.js` | **new** — vendored hls.js 1.5.17 (no CDN) |
| `scripts/*.ps1` | **new** — status, RTMP test, HLS test, safe restart, logs |
| `.gitignore` | `media/` |
| `backups/<timestamp>/` | original `index.js`, `ingest.js`, `.gitignore`, original-state note |

OBS publish URL, app and stream key were not touched.

## 4. URLs

| Purpose | URL |
| --- | --- |
| OBS publish (unchanged) | `rtmp://v42.ir:1935/live` + existing key |
| VLC / RTMP | `rtmp://v42.ir:1935/live/<STREAM_KEY>` |
| HLS playlist | `http://v42.ir:8080/hls/<STREAM_KEY>.m3u8` |
| Browser player | `http://v42.ir:8080/?key=<STREAM_KEY>` |

Firewall rule **“Restream 42 HLS (TCP 8080)”** (inbound TCP 8080, all profiles) was added.

## 5. Latency / performance

- 2 s segments, 6-segment window, 3-segment live edge → roughly **4–6 s** latency.
- No transcoding; CPU cost is one remux process **only while someone watches**.
- Disk usage is bounded to the last ~8 segments (~4 MB per stream at 2.5 Mbit/s)
  and the directory is deleted when the muxer stops.
- `gop_cache` remains enabled for fast RTMP joining.

## 6. Security

- Publishing requires a key belonging to an **approved** account (unchanged).
- Remote playback requires a valid approved key; unknown keys are rejected before
  any media flows.
- Optional `VIEWER_PASSWORD`: browser player asks for it (HMAC cookie), HLS returns
  401 without it, RTMP needs `?pass=<password>`.
- Segments exist only under `/hls/<key>/seg_NNNNNN.ts`; there is no keyless route.
- CSP/X-Frame-Options/Referrer-Policy/nosniff on panel and player; player is `noindex`.
- No key appears in HTML, JS, logs or these documents (logs show a 10-char prefix).
- Panel and HLS are plain HTTP; add a TLS reverse proxy if needed.

## 7. Configuration

| Env var | Default | Meaning |
| --- | --- | --- |
| `PORT` | 9998 | panel |
| `RTMP_PORT` | 1935 | ingest |
| `HLS_PORT` | 8080 | HLS + player |
| `HLS_IDLE_MS` | 20000 | stop muxing after this long without a viewer |
| `HLS_SEGMENT_SECONDS` | 2 | segment length |
| `HLS_PLAYLIST_SIZE` | 6 | segments kept in the playlist |
| `VIEWER_PASSWORD` | unset | optional viewer password |
| `RESTREAM_RELAYS` | **off** | external relaying; must be exactly `on` to enable |

## 8. PowerShell management

```powershell
scripts\Get-StreamStatus.ps1
scripts\Test-RtmpConnectivity.ps1 -Play -Username 042
scripts\Test-HlsPlayback.ps1 -Username 042 -Decode
scripts\Restart-StreamServer.ps1 [-IfDown] [-Force]
scripts\Show-StreamLogs.ps1 -Tail 120 -Filter 'hls|reject'
scripts\Show-StreamLogs.ps1 -Follow
```

`Restart-StreamServer.ps1` is the `nginx -s reload` equivalent (a Node process
cannot reload config): it refuses to stop a non-node listener, clears orphaned
relays, clears `NODE_OPTIONS`, forwards streaming env vars, starts the server fully
detached, waits for `/api/health`, and writes `data/server.pid`.

Note: `Test-HlsPlayback.ps1` requests the playlist, which **starts** the on-demand
muxer — that is the intended "viewer" trigger.

## 9. Verification performed

| Check | Result |
|---|---|
| Publishing with no viewers → no playback work | passed — `muxers:0`, `relays:0`, 1 ffmpeg (publisher only), media dir empty |
| No outbound connections while publishing, zero viewers | passed — node/ffmpeg hold only loopback sockets |
| Relaying disabled | passed — `relaysEnabled:false`, `relays:0` despite an enabled Aparat destination |
| First viewer request starts the muxer | passed — empty live playlist first, 200 with segments ~1 s later |
| Viewer stops → muxer stops, files deleted | passed — `muxers:0` after 20 s, ffmpeg count back to publisher only, media dir empty |
| Browser playback (Chromium, hls.js, on-demand) | passed — `readyState 4`, 1280×720, time advancing |
| RTMP playback (loopback and via public IP) | passed — h264 + aac |
| Invalid key rejected | passed |
| Viewer password (HLS + RTMP `?pass=`) | passed — 401/401/200 |
| Multiple viewers | passed — 3 HLS + 2 RTMP simultaneously |
| Viewer disconnect does not disturb publishing | passed |
| Restarts preserve configuration | passed |

## 10. Limitations / manual tests

1. **Real OBS** was not available; publishing was simulated with ffmpeg using the
   same URL/app/key. Confirm OBS connects and `[ingest] <user> is publishing` appears.
2. **VLC** is not installed here; the server-side play path was verified with
   ffprobe over loopback and the public IP. Open the RTMP URL in VLC to confirm the client.
3. **External clients** were not tested from another machine — verify 1935 and 8080
   reachability from the internet.
4. The panel still lists user destinations; while `RESTREAM_RELAYS` is off they are
   inert. Enabling the switch would restore the old bandwidth cost immediately.
5. HLS adds ~4–6 s latency by design.
6. No TLS on 8080.

## Publishable copy (RTC)

`scripts/Export-Rtc.ps1` (or `npm run release`) rebuilds `RTC/`: a copy of the
source, assets, scripts and this document only. `data/db.json`, logs, `media/`,
`backups/`, `node_modules/` and tool state are never copied, and the script
aborts if any live stream key is found in the result, so the folder can be
committed and pushed without leaking credentials. `RTC/` is ignored by this
repository and keeps its own `.git`, so publishing it is `git add -A`, `commit`
and `push` inside `RTC/`. Re-run the export after every change.
