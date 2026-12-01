# fc-scopes

mpv script. RGB parade, a 32-band meter, a timecode box, and a packet pipe. One Lua file.

```
[ RGB parade ]
[ 32-band meter | timecode ]     bottoms aligned
[ picture ]
[ bitrate, buffer, drops ]
[ c toggle · 1 10s · 2 30s · 3 60s ]
```

The timecode follows the picture (`time-pos`). **LOCK** means it is keeping time, **SYNC** means it is catching up, **HOLD** means paused. The Zulu clock is wall time.

Chunks of the received feed are MPEG-TS files at `~/Movies/fc-watch-chunks/chunk-YYYYMMDD-HHMMSS.ts`.

## Install

```bash
git clone https://github.com/fornevercollective/mpv-fc-scopes.git
cd mpv-fc-scopes
bash install.sh
mpv your-file.mp4
```

Or the one file, with no clone:

```bash
mkdir -p ~/.config/mpv/scripts
curl -fsSL -o ~/.config/mpv/scripts/fc-scopes.lua \
  https://raw.githubusercontent.com/fornevercollective/mpv-fc-scopes/main/fc-scopes.lua
```

Needs mpv, and an ffmpeg build that has the `waveform` and `showfreqs` filters. `drawtext` is not required. Keep the filename `fc-scopes.lua`. Do not also pass `--script` for this file after install, and do not pass `--lavfi-complex`. The script builds the filter graph.

YouTube and other sites go through mpv's own yt-dlp hook:

```bash
YTDLP_COOKIES_FROM_BROWSER=safari ./play.sh 'https://www.youtube.com/watch?v=VIDEO'
```

`play.sh` turns cache-pause off when yt-dlp reports `is_live` or `is_upcoming`. An `x.com` or `twitter.com` URL is probed the same way, and uses Safari cookies when no cookie variable is set. A public file needs no cookies:

```bash
./play.sh your-file.mp4
```

## Keys

| Key | Action |
|-----|--------|
| `c` | toggle record |
| `1` | record 10 seconds |
| `2` | record 30 seconds |
| `3` | record 60 seconds |
| `h` | hop to the live edge and re-lock |

Rebind in `~/.config/mpv/input.conf`:

```
c script-binding fc-scopes/chunk-toggle
1 script-binding fc-scopes/chunk-10
2 script-binding fc-scopes/chunk-30
3 script-binding fc-scopes/chunk-60
h script-binding fc-scopes/live-hop
```

## Options

`~/.config/mpv/script-opts/fc-scopes.conf`

```
enable=yes
live=no
parade_h=120
wave_h=150
wave_w=256
data_h=80
hop=yes
hop_behind=8
```

`h` seeks to the live edge (the DVR end, or the demuxer cache head) and the lock starts over. On a live file the script also hops once when the buffer is past 5 seconds, and again if the picture stalls. `hop=no` leaves only the key. `hop_behind` is how many seconds behind a known DVR end counts as late.

`live=yes` treats the file as a live edge. The script also detects a live edge on its own. Put `osc=no` in `~/.config/mpv/mpv.conf` if the on-screen controller covers the data strip.

The script sets `lavfi-complex` itself. It does not use `scale2ref` (that freezes a live edge) and it does not reset PTS (that rebases the timecode to zero).
