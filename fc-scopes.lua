-- fc-scopes · mpv script. RGB parade, 32-band meter, timecode, packet pipe.
--
-- Install (one file):
--   mkdir -p ~/.config/mpv/scripts
--   ln -s /path/to/fc-scopes.lua ~/.config/mpv/scripts/fc-scopes.lua
--
-- Options (script-opts/fc-scopes.conf or --script-opts=fc-scopes-live=yes):
--   enable=yes|no     default yes
--   live=yes|no       treat the file as a live edge
--   parade_h=120      parade height in video pixels
--   wave_h=150        meter and timecode-box height
--   wave_w=256        meter width
--   data_h=80         strip under the picture
--
-- Keys (overridable in input.conf):
--   c  toggle record     1  10s     2  30s     3  60s     h  live hop
-- Chunks: ~/Movies/fc-watch-chunks/chunk-YYYYMMDD-HHMMSS.ts
--
-- The filter graph is installed by this script. Do not also pass
-- --lavfi-complex. scale2ref is not used: it deadlocks a live edge.
-- PTS is not reset: that rebases the timecode to 00:00:00.

local mp = require 'mp'
local options = require 'mp.options'
local assdraw = require 'mp.assdraw'

-- _G covers the fc-timecode.lua stub, which dofiles this file in one state.
-- A second mpv instance (autoload plus --script) gets its own state and a
-- numbered name (fc-scopes2). Only the primary names install the graph.
local script_name = mp.get_script_name()
local function primary_name(name)
    return name == 'fc-scopes' or name == 'fc_scopes'
        or name == 'fc-timecode' or name == 'fc_timecode'
end
if not primary_name(script_name) then
    mp.msg.info('fc-scopes skip duplicate ' .. tostring(script_name))
    return
end
if _G.fc_scopes_loaded then
    mp.msg.info('fc-scopes already loaded')
    return
end
_G.fc_scopes_loaded = true

local opts = {
    enable = true,
    live = false,
    parade_h = 120,
    wave_h = 150,
    wave_w = 256,
    data_h = 80,
    hop = true,
    hop_behind = 8,
}
options.read_options(opts, 'fc-scopes')

local ov = mp.create_osd_overlay('ass-events')
ov.z = 10

local chunk_dir = (os.getenv('HOME') or '/tmp') .. '/Movies/fc-watch-chunks'
local rec_file = nil
local rec_timer = nil
local rec_mode = 'idle'
local graph_for = nil
local applying = false
local cache_released = false

local function even(n)
    n = math.floor(n or 0)
    if n % 2 ~= 0 then n = n - 1 end
    if n < 16 then n = 16 end
    return n
end

local function has_audio()
    local tracks = mp.get_property_native('track-list') or {}
    for i = 1, #tracks do
        if tracks[i].type == 'audio' then
            return true
        end
    end
    local aid = mp.get_property('aid')
    return aid ~= nil and aid ~= 'no'
end

-- Picture width in, padded height out. No scale2ref, no setpts.
local function build_graph(vw)
    local out_w = even(vw)
    local scope_w = even(math.min(640, out_w))
    local parade_h = math.floor(opts.parade_h)
    local wave_h = math.floor(opts.wave_h)
    local wave_w = math.min(math.floor(opts.wave_w), out_w)
    local data_h = math.floor(opts.data_h)
    local scope_top = parade_h + wave_h
    local scope_pad = scope_top + data_h
    local audio = has_audio()
    local head = ''
    local tail = '[mid]format=yuv420p[vo]'
    if audio then
        head = string.format(
            '[aid1]asplit[ao][af];[af]showfreqs=s=32x%d:mode=bar:rate=30:fscale=log:ascale=sqrt:win_size=1024:cmode=combined:colors=0x66FFAA,scale=%d:%d:flags=neighbor[wave];',
            wave_h, wave_w, wave_h
        )
        tail = string.format(
            '[mid][wave]overlay=0:%d:format=auto:eof_action=pass:repeatlast=1:shortest=0[vo]',
            parade_h
        )
    end
    local vid = string.format(
        '[vid1]scale=%d:-2:flags=bilinear,split[vmain][vscope];[vscope]fps=12,scale=%d:-2:flags=bilinear,format=rgb24,waveform=f=color:d=parade:c=7:m=column:r=0:g=green:i=0.6[scope];[scope]scale=%d:%d:flags=bilinear[parade];[vmain]pad=iw:ih+%d:0:%d:black[base];[base][parade]overlay=0:0:format=auto:eof_action=pass:repeatlast=1:shortest=0[mid];',
        out_w, scope_w, out_w, parade_h, scope_pad, scope_top
    )
    return head .. vid .. tail
end

-- Decoder width when it exists. demux-w is only the early hint so the
-- graph is installed in on_preloaded, before the VO compiles an unscoped frame.
local function video_width()
    local dec = mp.get_property_number('video-dec-params/w')
    if dec and dec >= 16 then return dec, 'dec' end
    local tracks = mp.get_property_native('track-list') or {}
    for i = 1, #tracks do
        local t = tracks[i]
        if t.type == 'video' then
            local w = tonumber(t['demux-w'] or t['codec-w'] or 0) or 0
            if w >= 16 then return w, 'demux' end
        end
    end
    local vw = mp.get_property_number('video-params/w')
        or mp.get_property_number('width')
    if vw and vw >= 16 then return vw, 'params' end
    return nil, nil
end

local function apply_graph()
    if applying or not opts.enable then return end
    local vw, src = video_width()
    if not vw then return end
    local graph = build_graph(vw)
    if mp.get_property('lavfi-complex') == graph then
        graph_for = vw
        return
    end
    applying = true
    graph_for = vw
    local ok, err = pcall(mp.set_property, 'lavfi-complex', graph)
    applying = false
    if not ok then
        graph_for = nil
        mp.msg.error('fc-scopes lavfi-complex failed: ' .. tostring(err))
        return
    end
    mp.msg.info(string.format(
        'fc-scopes on %dx? parade %d wave %d data %d (%s)',
        even(vw), opts.parade_h, opts.wave_h, opts.data_h, src
    ))
end

local function ensure_chunk_dir()
    mp.command_native({
        name = 'subprocess',
        args = { 'mkdir', '-p', chunk_dir },
        playback_only = false,
    })
end

local function stop_chunk()
    if rec_timer then
        rec_timer:kill()
        rec_timer = nil
    end
    if rec_file then
        mp.set_property('stream-record', '')
        mp.msg.info('chunk closed ' .. rec_file)
        rec_file = nil
    end
    rec_mode = 'idle'
end

local function start_chunk(seconds)
    ensure_chunk_dir()
    stop_chunk()
    -- The recorder picks the muxer from the extension. .bin is refused.
    local name = string.format('%s/chunk-%s.ts', chunk_dir, os.date('%Y%m%d-%H%M%S'))
    local ok = pcall(mp.set_property, 'stream-record', name)
    if not ok then
        mp.msg.warn('stream-record failed')
        return
    end
    rec_file = name
    rec_mode = seconds and string.format('%ds', seconds) or 'rec'
    mp.msg.info('chunk open ' .. name)
    if seconds then
        rec_timer = mp.add_timeout(seconds, stop_chunk)
    end
end

local function toggle_chunk()
    if rec_file then
        stop_chunk()
    else
        start_chunk(nil)
    end
end

local last_pos = nil
local last_wall = nil
local last_state = nil
local live_anchor_pos = nil
local live_anchor_wall = nil
local live_ok = true
local good_run = 0
local bad_run = 0
local locked = false
local hop_at = 0
local hop_msg = ''
local hop_msg_until = 0
local hopped_file = false
local stall_pos = nil
local stall_wall = nil

local function at_live_edge()
    if opts.live then return true end
    local dur = mp.get_property_number('duration')
    if dur == nil then return true end
    local rem = mp.get_property_number('time-remaining')
    if rem ~= nil and rem >= 0 and rem < 4 then return true end
    return false
end

local function fmt_tc(pos, fps)
    pos = pos or 0
    if pos < 0 then pos = 0 end
    local rate = math.floor((fps or 30) + 0.5)
    if rate < 1 then rate = 30 end
    if rate > 120 then rate = 120 end
    local frames = math.floor(pos * rate + 1e-4)
    local ff = frames % rate
    local whole = math.floor(frames / rate)
    local s = whole % 60
    local m = math.floor(whole / 60) % 60
    local h = math.floor(whole / 3600)
    return string.format('%02d:%02d:%02d:%02d', h, m, s, ff)
end

local function zulu()
    return os.date('!%H:%M:%S') .. 'Z'
end

local function rate(n)
    if not n or n <= 0 then return '-' end
    if n >= 1000000 then
        return string.format('%.1fM', n / 1000000)
    end
    return string.format('%dk', math.floor(n / 1000 + 0.5))
end

local function input_bps()
    local cache = mp.get_property_native('demuxer-cache-state') or {}
    local raw = cache['raw-input-rate']
    if raw and raw > 0 then
        return raw * 8
    end
    return nil
end

local function text_fs(text, max_w, want, floor_fs)
    local fs = want
    local n = math.max(#text, 1)
    if n * fs * 0.60 > max_w then
        fs = math.floor(max_w / (n * 0.60))
    end
    if fs < floor_fs then fs = floor_fs end
    if fs > want then fs = want end
    return fs
end

local function frame_rect(osd_w, osd_h)
    local dim = mp.get_property_native('osd-dimensions') or {}
    local ml = dim.ml or 0
    local mt = dim.mt or 0
    local mr = dim.mr or 0
    local mb = dim.mb or 0
    local fw = osd_w - ml - mr
    local fh = osd_h - mt - mb
    if fw < 16 then
        ml, fw = 0, osd_w
    end
    if fh < 16 then
        mt, fh = 0, osd_h
    end
    return ml, mt, fw, fh
end

local function stream_line(fps, fw)
    local vp = mp.get_property_native('video-params') or {}
    local vw = vp.w or mp.get_property_number('width') or 0
    local vh = vp.h or mp.get_property_number('height') or 0
    local fmt = mp.get_property('video-format') or '-'
    local vf = mp.get_property_number('estimated-vf-fps') or fps or 0
    local vb = mp.get_property_number('video-bitrate') or 0
    local ab = mp.get_property_number('audio-bitrate') or 0
    local buf = mp.get_property_number('demuxer-cache-duration')
    local drop = (mp.get_property_number('frame-drop-count') or 0)
        + (mp.get_property_number('decoder-frame-drop-count') or 0)
    local res = (vw > 0 and vh > 0) and string.format('%dx%d', vw, vh) or '-x-'
    local buf_s = (buf and buf >= 0) and string.format('buf %.1fs', buf) or 'buf -'
    local inn = rate(input_bps())
    if fw < 900 then
        return string.format('%s  %.0ffps  in %s  %s  drop %d',
            res, vf, inn, buf_s, drop)
    end
    return string.format('%s  %.2ffps  %s  in %s  v%s  a%s  %s  drop %d',
        res, vf, fmt, inn, rate(vb), rate(ab), buf_s, drop)
end

local function reset_lock()
    last_pos = nil
    last_wall = nil
    live_anchor_pos = nil
    live_anchor_wall = nil
    live_ok = true
    good_run = 0
    bad_run = 0
    locked = false
    last_state = nil
    stall_pos = nil
    stall_wall = nil
end

-- Jump to the newest media we have. A known DVR end wins. Otherwise the
-- demuxer cache head. If nothing is ahead, reopen the URL so HLS starts
-- at the producer's live edge again. cache-pause stays off.
local function hop_live(why)
    local now = mp.get_time()
    if why ~= 'key' and why ~= 'eof' and (now - hop_at) < 8 then return end
    if why ~= 'key' and mp.get_property_bool('pause') then return end
    local pos = mp.get_property_number('time-pos')
    local dur = mp.get_property_number('duration')
    local rem = mp.get_property_number('time-remaining')
    local buf = mp.get_property_number('demuxer-cache-duration') or 0
    local cache_time = mp.get_property_number('demuxer-cache-time')
    hop_at = now
    hopped_file = true
    reset_lock()
    pcall(mp.set_property_bool, 'cache-pause', false)
    pcall(mp.set_property_bool, 'cache-pause-initial', false)
    pcall(mp.set_property_number, 'cache-secs', 6)
    pcall(mp.set_property_number, 'demuxer-readahead-secs', 3)

    local function note(text)
        hop_msg = text
        hop_msg_until = now + 2.5
        mp.msg.info('live hop ' .. text)
    end

    if dur and dur > 1 and rem and rem > 1.5 then
        mp.commandv('seek', string.format('%.3f', math.max(0, dur - 0.4)), 'absolute+keyframes')
        note(string.format('dvr +%.0fs', rem))
        return
    end
    if cache_time and pos and (cache_time - pos) > 0.8 then
        mp.commandv('seek', string.format('%.3f', cache_time - 0.25), 'absolute+keyframes')
        note(string.format('edge +%.1fs', cache_time - pos))
        return
    end
    if buf > 0.8 then
        mp.commandv('seek', string.format('%.3f', math.max(0.3, buf - 0.25)), 'relative+keyframes')
        note(string.format('edge +%.1fs', buf))
        return
    end
    local path = mp.get_property('path')
    if path and path ~= '' then
        if rec_file then stop_chunk() end
        mp.commandv('loadfile', path, 'replace')
        note('reload')
        return
    end
    note('no edge')
end

local function maybe_auto_hop(pos, paused, caching)
    if not opts.hop then return end
    if paused or pos == nil then return end
    local now = mp.get_time()
    if caching then
        stall_pos, stall_wall = nil, nil
        return
    end
    local dur = mp.get_property_number('duration')
    local rem = mp.get_property_number('time-remaining')
    local buf = mp.get_property_number('demuxer-cache-duration') or 0
    -- A live DVR often opens at the start. That is not the edge, so the
    -- hop has to run before at_live_edge() becomes true.
    local behind = dur and rem and rem > (opts.hop_behind or 8)
    local liveish = opts.live or at_live_edge()
    if not liveish then return end
    if not hopped_file and pos > 0.4 and (behind or buf >= 5) then
        hop_live(behind and 'behind' or 'open')
        return
    end
    if stall_pos == nil or math.abs(pos - stall_pos) >= 0.15 then
        stall_pos, stall_wall = pos, now
        return
    end
    if stall_wall and (now - stall_wall) >= 2.5 then
        stall_pos, stall_wall = pos, now
        hop_live('stall')
    end
end

local function unstick()
    if cache_released then return end
    if mp.get_property_bool('pause') then return end
    if not (opts.live or at_live_edge()) then return end
    mp.set_property_bool('cache-pause', false)
    mp.set_property_bool('cache-pause-initial', false)
    pcall(mp.set_property_number, 'demuxer-readahead-secs', 4)
    pcall(mp.set_property_number, 'cache-secs', 15)
    cache_released = true
    mp.msg.info('cache-pause off (live edge)')
end

local eof_reloads = 0

-- At the live head a dry buffer must wait for the next segment.
-- cache-pause off is what quit the hop with End of file.
local function hold_edge()
    if not opts.live then return end
    pcall(mp.set_property, 'keep-open', 'yes')
    local rem = mp.get_property_number('time-remaining')
    local dur = mp.get_property_number('duration')
    if dur and rem and rem < 4 then
        pcall(mp.set_property_bool, 'cache-pause', true)
        pcall(mp.set_property_number, 'cache-pause-wait', 0.4)
    end
end

local function update()
    if not opts.enable then
        ov.data = ''
        ov:update()
        return
    end
    local w = mp.get_property_number('osd-width') or 0
    local h = mp.get_property_number('osd-height') or 0
    if w < 16 or h < 16 then
        return
    end

    local pos = mp.get_property_number('time-pos')
    local dur = mp.get_property_number('duration')
    local fps = mp.get_property_number('container-fps')
        or mp.get_property_number('estimated-vf-fps')
        or 30
    unstick()
    hold_edge()
    local paused = mp.get_property_bool('pause')
    local caching_now = mp.get_property_bool('paused-for-cache')
    maybe_auto_hop(pos, paused, caching_now)
    local caching = mp.get_property_bool('paused-for-cache')
    local av = mp.get_property_number('avsync')
    local wall = mp.get_time()

    local state
    if paused or pos == nil then
        state = 'HOLD'
        locked = false
        good_run = 0
        bad_run = 0
    elseif caching then
        state = 'SYNC'
        good_run = 0
        bad_run = bad_run + 1
        if bad_run >= 2 then locked = false end
    else
        local live = at_live_edge()
        local candidate = true
        if live then
            if live_anchor_wall == nil then
                live_anchor_pos = pos
                live_anchor_wall = wall
                live_ok = true
            elseif wall - live_anchor_wall >= 0.45 then
                live_ok = (pos - live_anchor_pos) >= 0.20
                live_anchor_pos = pos
                live_anchor_wall = wall
            end
            candidate = live_ok
        else
            live_anchor_pos = nil
            live_anchor_wall = nil
            if last_pos ~= nil and last_wall ~= nil then
                local dwall = wall - last_wall
                if dwall > 0.02 then
                    local err = math.abs((pos - last_pos) - dwall)
                    if err >= 0.08 then candidate = false end
                end
            end
            if av ~= nil and math.abs(av) >= 0.040 then
                candidate = false
            end
        end
        if candidate then
            good_run = good_run + 1
            bad_run = 0
            if good_run >= 3 then locked = true end
        else
            bad_run = bad_run + 1
            good_run = 0
            if bad_run >= 2 then locked = false end
        end
        state = locked and 'LOCK' or 'SYNC'
    end
    last_pos = pos
    last_wall = wall

    local ml, mt, fw, fh = frame_rect(w, h)
    local vp = mp.get_property_native('video-params') or {}
    local vw = vp.w or fw
    local scale = (vw > 16) and (fw / vw) or 1
    if scale < 0.25 then scale = 0.25 end
    if scale > 4 then scale = 4 end
    local parade_h = math.floor(opts.parade_h * scale)
    local wave_h = math.floor((opts.parade_h + opts.wave_h) * scale) - parade_h
    local wave_w = math.floor(opts.wave_w * scale)
    local data_h = math.floor(opts.data_h * scale)
    local live = at_live_edge()
    local tc = fmt_tc(pos or 0, fps)
    local span = ''
    if not live and dur and dur > 0 and fw >= 1600 then
        span = ' / ' .. fmt_tc(dur, fps)
    end
    local digits = tc .. span
    local stats = stream_line(fps, fw)
    if state ~= last_state then
        mp.msg.info('top-lock ' .. digits .. '  |  ' .. state .. '  ' .. stats)
        last_state = state
    end

    local box_y = mt + parade_h
    local box_h = wave_h
    local text_x = ml + wave_w
    local text_w = math.max(80, fw - wave_w - math.floor(16 * scale))
    local clock_fs = text_fs(digits, text_w, math.max(28, box_h - math.floor(8 * scale)), 22)
    local digit_y = box_y + box_h - clock_fs - math.floor(4 * scale)

    local color = '&HFFFFFF&'
    if state == 'LOCK' then color = '&H66FFAA&' end
    if state == 'HOLD' then color = '&HBBBBBB&' end

    local pipe = 'idle'
    if rec_file then
        pipe = rec_mode .. '  ' .. rec_file:match('([^/]+)$')
    end
    local home = os.getenv('HOME') or ''
    local shown_dir = chunk_dir
    if home ~= '' and chunk_dir:sub(1, #home) == home then
        shown_dir = '~' .. chunk_dir:sub(#home + 1)
    end
    local feed = string.format('%s  %s  %s', state, zulu(), stats)
    local keys = string.format(
        'PIPE  [c] toggle   [1] 10s   [2] 30s   [3] 60s   [h] hop   %s   %s',
        pipe, shown_dir
    )
    if mp.get_time() < hop_msg_until and hop_msg ~= '' then
        keys = 'HOP ' .. hop_msg .. '   ' .. keys
    end

    local data_y = mt + fh - data_h
    local data_fs = text_fs(keys, math.max(80, fw - math.floor(24 * scale)), math.max(16, math.floor(data_h * 0.34)), 13)

    local ass = assdraw.ass_new()
    local band_w = wave_w / 32
    for i = 1, 31 do
        local x = math.floor(i * band_w)
        ass:new_event()
        ass:an(7)
        ass:pos(ml + x, box_y)
        ass:append(string.format(
            '{\\bord0\\shad0\\1c&H3A3A3A&\\1a&H20&\\p1}m 0 0 l 1 0 l 1 %d l 0 %d{\\p0}',
            box_h, box_h
        ))
    end
    ass:new_event()
    ass:an(7)
    ass:pos(text_x, box_y)
    ass:append('{\\bord0\\shad0\\1c&H000000&\\1a&H00&}')
    ass:draw_start()
    ass:rect_cw(0, 0, fw - wave_w, box_h)
    ass:draw_stop()
    ass:new_event()
    ass:an(7)
    ass:pos(text_x + math.floor(12 * scale), digit_y)
    ass:append(string.format(
        '{\\bord0\\shad0\\fnMenlo\\b1\\fs%d\\1c%s}%s',
        clock_fs, color, digits
    ))
    ass:new_event()
    ass:an(7)
    ass:pos(ml, data_y)
    ass:append('{\\bord0\\shad0\\1c&H000000&\\1a&H00&}')
    ass:draw_start()
    ass:rect_cw(0, 0, fw, data_h)
    ass:draw_stop()
    ass:new_event()
    ass:an(7)
    ass:pos(ml + math.floor(12 * scale), data_y + math.floor(6 * scale))
    ass:append(string.format(
        '{\\bord0\\shad0\\fnMenlo\\fs%d\\1c&HFFFFFF&}%s',
        data_fs, feed
    ))
    ass:new_event()
    ass:an(7)
    ass:pos(ml + math.floor(12 * scale), data_y + data_fs + math.floor(10 * scale))
    ass:append(string.format(
        '{\\bord0\\shad0\\fnMenlo\\fs%d\\1c&H66FFAA&}%s',
        data_fs, keys
    ))

    ov.res_x = w
    ov.res_y = h
    ov.data = ass.text
    ov:update()
end

if not opts.enable then
    mp.msg.info('fc-scopes disabled')
    return
end

mp.add_periodic_timer(0.05, update)
mp.observe_property('pause', 'bool', function()
    update()
end)
mp.observe_property('video-dec-params/w', 'number', apply_graph)
mp.observe_property('track-list', 'native', apply_graph)
mp.register_event('seek', update)
mp.register_event('playback-restart', update)
mp.register_event('file-loaded', function()
    hopped_file = false
    reset_lock()
    ensure_chunk_dir()
    apply_graph()
end)
mp.add_hook('on_preloaded', 50, apply_graph)
mp.add_key_binding('c', 'chunk-toggle', toggle_chunk)
mp.add_key_binding('1', 'chunk-10', function() start_chunk(10) end)
mp.add_key_binding('2', 'chunk-30', function() start_chunk(30) end)
mp.add_key_binding('3', 'chunk-60', function() start_chunk(60) end)
mp.add_key_binding('h', 'live-hop', function() hop_live('key') end)
mp.observe_property('eof-reached', 'bool', function(_, val)
    if not val or not opts.live or not opts.hop then return end
    if eof_reloads >= 2 then
        pcall(mp.set_property, 'keep-open', 'yes')
        mp.msg.info('live hop hold at end')
        return
    end
    eof_reloads = eof_reloads + 1
    hop_live('eof')
end)
update()
