# fc-scopes

mpv script. An RGB parade, one spectrogram with 32 bands, three dB panels, a direction disc, a timecode, and a packet pipe. One Lua file.

```
[ RGB parade ]
[ spectrogram, 32 bands on the right edge ]
[ 5dB | 10dB | 20dB | timecode | disc ]
[ picture ]
[ bitrate, buffer, drops ]
[ c toggle · 1 10s · 2 30s · 3 60s ]
```

![Scopes on a 1280×720 picture. Amber bands, level-colored dB panels, bearing points on the disc.](snapshot.jpg)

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

`play.sh` treats an `x.com/i/broadcasts` or `twitter.com/i/broadcasts` URL as live without a probe. Other YouTube and X URLs turn cache-pause off when yt-dlp reports `is_live` or `is_upcoming`. A live open sets `fc-scopes-live=yes`, a 15 second cache, and `http_persistent=0`. A YouTube URL uses the android player client so the last HLS segments stay readable. An X URL uses Safari cookies when no cookie variable is set. A public file needs no cookies:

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
| `h` | hop toward the live edge and re-lock |
| `r` | restart the feed and report chapters passed |
| `g` | toggle the depth contrail on the picture |

Rebind in `~/.config/mpv/input.conf`:

```
c script-binding fc-scopes/chunk-toggle
1 script-binding fc-scopes/chunk-10
2 script-binding fc-scopes/chunk-30
3 script-binding fc-scopes/chunk-60
h script-binding fc-scopes/live-hop
r script-binding fc-scopes/feed-restart
g script-binding fc-scopes/depth-toggle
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
depth=no
```

`g` lays a red/cyan motion contrail on the picture. Still pixels stay the sharp frame. `depth=yes` starts with it on. The scope rows are unchanged.

`h` seeks toward the live edge and the lock starts over. On a known DVR end it stops 5 seconds short. If the playhead is already within 6 seconds it stays put. Auto-hop runs once when the playhead is more than 30 seconds behind that end (`hop_behind` still defaults to 8 and only raises that floor). The hop does not shrink the cache. A stall restarts the feed instead of seeking. `r` restarts it immediately. `hop=no` leaves only the keys.

The data strip shows `ch passed/total`. That count is the chapter list ffmpeg's demuxer exposes. A chapter has passed when its start is at or behind the playhead. Restarting the feed logs `feed restart chapters passed N/M` for the feed being closed, then logs the new feed's count once the clock is moving.

Three rows sit above the picture: the RGB parade, one spectrogram, and the timecode row. That is the plate for a file. The main spectrogram is a Hamming window from 150 Hz to 16 kHz. The 5/10/20 windows are unchanged. The spectrogram is the same height as the dB spectrograms. Thirty-two bands lie on it, frequency running up the frame the way it does in those panels, so a tone lines up. The bands are amber so they stay distinct from the mint spectrogram. Each band reaches left from the right edge, which is where the new sound enters. To the left of the timecode, 5 dB, 10 dB, and 20 dB each show a tighter spectrogram of the program, lifted 22 dB. The hue follows the level and the windows stay put: 5 dB runs white to red, 10 dB gold to orange, 20 dB green to cyan. The windows are 10 dB, 20 dB, and 40 dB, topped at −22, −16, and −6 dBFS so a quiet hearing is in frame (the 5 dB panel uses the narrowest window this ffmpeg allows). An ungated line sits on the bottom of each. Those run at 12 fps. The snowflake to the right of the timecode is one flattened disc of concentric rings. It is not a tower. The rings are not lifted into a stack. The combined point starts at the origin. A centered hearing stays there. A one-sided hearing travels left, right, far up, or near down. Each bearing that is actually sounding also draws its own point. A quiet bearing draws nothing. A delayed echo walks one lobe around the rings and the near-side dots. The far side slides with the heading, and that heading is drawn again across the bottom. The near side stays dotted. The flake path is lifted 20 dB so a quiet program still moves the field. `wave_h` is the side of the snowflake and the height of the timecode row.

`live=yes` (what `play.sh` sets on a live URL) draws one mint spectrogram and leaves the clock row to the OSD. The parade, the three dB spectra, the 32-band plane, and the disc filter stay off so the clock can keep up. The OSD still draws the timecode, the 5/10/20 labels, the disc outline, and the data strip. The same 150 Hz–16 kHz Hamming window is on that spectrogram. The light plate is only when `live=yes`. A file already near a live edge still hops on its own. Put `osc=no` in `~/.config/mpv/mpv.conf` if the on-screen controller covers the data strip.

A footer reads `/tmp/fc-scribe.json` once a second and draws four seats: en, fr, es, ja. `acoust-scribe.sh` writes that file. It transcribes with whisper.cpp and translates with a local Qwen 2.5 7B. The seats stay empty until the file exists.

The script sets `lavfi-complex` itself. It does not use `scale2ref` (that freezes a live edge) and it does not reset PTS (that rebases the timecode to zero).
