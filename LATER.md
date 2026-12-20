# Later · player workflow

Not the current scopes script. The picture in `README.md` stays as it is.
This is the list to pick up when the player itself is replaced.

The suite already separates three jobs. Keep that split.

- Lua draws scopes and the clock. It does not fetch media.
- Python resolves a page and serves a local file with chapters attached.
- The shell starts one mpv against that file.

A later player can be C++26, Rust, Python, or Lua. It has to play the same set.

## Formats

- Progressive MP4, video and audio in one file.
- Split DASH, picture and audio as two ranged files, then one timeline.
- HLS live and VOD, including a playlist that 403s the next segment.
- A live DVR that opens at the start and must sit a few seconds behind the head.
- A long recording whose chapter marks are not inside the media bytes.
- X broadcasts and a plain file on disk.

## What still breaks

- Signed hosts refuse a default demuxer user-agent and an open-ended range.
- A seek far into a long file can 403 even when the start of the file plays.
- One filter graph that both draws meters and feeds the speakers will stall a 60 fps picture.
- Software decode of that picture pegs the machine. Hardware decode has to copy frames out before a CPU filter can run.
- An external audio file can end while the picture continues, and the window goes with it.
- A second copy of the scopes script loads when install points at the old tree.
- Chapter lists that omit an end time, or that arrive only from the page and not the file, never reach the player unless something writes them beside the file.

## What to build

- One media clock. Live edges hold a cushion. Recordings follow the file. Chapters are marks on that clock, including ones the container dropped.
- A range client that sends a closed range, a browser user-agent, and a small chunk, and that can reopen a dead playlist without seeking into an empty cache.
- A demux that accepts muxed files and split audio without a second player URL.
- Scopes as a consumer of decoded audio and video, not as the owner of the speakers.
- The same control surface from C++26, Rust, Python, and Lua: open, pause, seek, chapter, live hop, and a dry-playlist reopen.
- A clean clone of this repo plays a local file with `play.sh`. YouTube keeps going through the suite feed when that feed is installed.
