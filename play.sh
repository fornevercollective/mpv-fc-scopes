#!/usr/bin/env bash
# Open a file or URL in mpv with fc-scopes. No other player.
# YouTube cookies: YTDLP_COOKIES_FROM_BROWSER=safari ./play.sh 'URL'
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
URL="${1:?usage: play.sh URL-or-file}"

# YouTube media hosts refuse ffmpeg. The suite proxy resolves a direct
# feed and opens mpv on 127.0.0.1, which is the same path as fcs watch.
case "$URL" in
  *youtube.com*|*youtu.be*)
    _grok="${FC_MEDIA_DIR:-$HOME/Projects/grok-build}"
    if [[ -f "$_grok/scripts/launch-watch.sh" ]]; then
      exec bash "$_grok/scripts/launch-watch.sh" popout "$URL"
    fi
    ;;
esac

# X broadcasts and media tabs need a logged-in browser. Safari is the
# same default the watch pop-out uses when no cookie env is set.
case "$URL" in
  *x.com/*|*twitter.com/*)
    if [[ -z "${YTDLP_COOKIES:-}" && -z "${YTDLP_COOKIES_FROM_BROWSER:-}" ]]; then
      export YTDLP_COOKIES_FROM_BROWSER=safari
    fi
    ;;
esac

LIVE=0
case "$URL" in
  *x.com/i/broadcasts/*|*twitter.com/i/broadcasts/*)
    # These open as a long DVR. Treat them as live without waiting on a probe
    # so the scope script can hop to the edge.
    LIVE=1
    ;;
  *youtube.com*|*youtu.be*|*x.com/*|*twitter.com/*|*/live*|ytsearch*)
    if command -v yt-dlp >/dev/null 2>&1; then
      status="$(yt-dlp --no-warnings --no-playlist --socket-timeout 15 --print live_status "$URL" 2>/dev/null || true)"
      case "$status" in
        is_live|is_upcoming) LIVE=1 ;;
      esac
    fi
    ;;
esac

args=(
  --force-window=immediate
  --script="$HERE/fc-scopes.lua"
  --ytdl-format='b[height<=720]/best[height<=720]/b/best'
)
if [[ -n "${YTDLP_COOKIES:-}" ]]; then
  args+=(--ytdl-raw-options="cookies=${YTDLP_COOKIES}")
elif [[ -n "${YTDLP_COOKIES_FROM_BROWSER:-}" ]]; then
  args+=(--ytdl-raw-options="cookies-from-browser=${YTDLP_COOKIES_FROM_BROWSER}")
fi
if [[ "$LIVE" -eq 1 ]]; then
  echo "live: cache-pause off"
  args+=(
    --script-opts=fc-scopes-live=yes
    --keep-open=yes
    --cache-pause=no
    --cache-pause-initial=no
    --demuxer-readahead-secs=4
    --cache-secs=15
    --demuxer-lavf-o-add=http_persistent=0
  )
fi

# The default YouTube web client hands mpv HLS segments that return 403
# at the live edge. ffmpeg then skips them and the picture pauses.
# android_vr still has the formats. The plain android client often does not.
case "$URL" in
  *youtube.com*|*youtu.be*)
    args+=(--ytdl-raw-options-add='extractor-args=youtube:player_client=android_vr')
    ;;
esac

exec mpv "${args[@]}" "$URL"
