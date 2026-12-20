-- fc-scopes · mpv script. Three rows above the picture: RGB parade,
-- one spectrogram with the 32 bands on it, then the timecode row.
--
-- Install (one file):
--   mkdir -p ~/.config/mpv/scripts
--   ln -s /path/to/fc-scopes.lua ~/.config/mpv/scripts/fc-scopes.lua
--
-- Options (script-opts/fc-scopes.conf or --script-opts=fc-scopes-live=yes):
--   enable=yes|no     default yes
--   live=yes|no       treat the file as a live edge
--   parade_h=120      parade height in video pixels
--   wave_h=150        timecode row and snowflake side
--   wave_w=256        kept so older configs still load
--   data_h=80         strip under the picture
--
-- Keys (overridable in input.conf):
--   c  toggle record     1  10s     2  30s     3  60s
--   h  live hop          r  restart the feed
--   g  depth contrail    red/cyan motion trail on the picture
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
    depth = false,
}
options.read_options(opts, 'fc-scopes')
if os.getenv('FC_SCOPES_DEPTH') == '1' then
    opts.depth = true
end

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

-- Waves field on the sphere flake, to the right of the timecode.
-- One flattened disc of concentric rings. Not a tower of bars, and
-- the rings are not lifted into a stack. The combined point starts at
-- the origin and travels along the heading. Each bearing that is
-- actually sounding also gets its own point: left, right, far up,
-- near down, and the two low sides. A quiet bearing draws nothing.
-- A delayed echo walks one lobe around the rings.
-- Drawn small, then scaled. No second spectrum: that stalled the live edge.
local function flake_graph(side)
    local S = math.floor(side)
    local G = math.min(S, 64)
    local C = math.floor(G / 2)
    local travel = math.max(14, math.floor(G * 0.30 + 0.5))
    local dot_r = 2.6
    local bottom = C + math.floor(G * 0.30)
    local function plane()
        -- The lobe is computed once per pixel. Quiet stays 0, so silence does not crawl.
        return table.concat({
            string.format('st(0\\,atan2(Y-%d\\,X-%d))', C, C),
            'st(1\\,sin(ld(0)))',
            'st(2\\,clip((0.22-ld(1))/1.22\\,0\\,1))',
            -- Exclusive balance. Even energy on both sides sits at 0.
            string.format(
                'st(7\\,clip(((lum(1\\,1)+lum(2\\,1))-(lum(4\\,1)+lum(5\\,1)))/(lum(1\\,1)+lum(2\\,1)+lum(4\\,1)+lum(5\\,1)+1)\\,-1\\,1)*%d)',
                travel),
            -- Mid on both channels. A full mix has it. A pure low or high tone does not.
            'st(3\\,lum(6\\,1))',
            string.format(
                'st(8\\,clip((lum(3\\,1)-lum(0\\,1))/(lum(3\\,1)+lum(0\\,1)+1)*clip((16-ld(3))/16\\,0\\,1)\\,-1\\,1)*%d)',
                travel),
            string.format('st(4\\,floor((hypot(X-%d\\,(Y-%d)/0.82)-5)/3))', C, C),
            'st(5\\,lum(clip(floor(clip(ld(4)\\,0\\,9)*6)\\,0\\,63)\\,0))',
            'st(3\\,clip((ld(5)-22)/70\\,0\\,1))',
            -- In-plane only. Far side follows the heading.
            'st(6\\,X-ld(7)*ld(2)*0.45-(ld(5)-90)*ld(2)*0.02-ld(7)*ld(3)*0.22)',
            string.format(
                'st(9\\,hypot(ld(6)-(%d+ld(7)*0.16)\\,(Y-(%d-ld(8)*0.16))/0.82))',
                C, C),
            'st(4\\,floor((ld(9)-5)/3+0.5))',
            -- One lobe. T is multiplied by the level, so silence is frozen.
            'st(3\\,ld(3)*clip(cos(ld(0)-T*ld(3)*2.4)\\,0\\,1))',
            -- Combined heading, then one point per bearing. No new registers.
            (function()
                local function sat(gate, x, y)
                    return string.format(
                        'if(gt(%s\\,48)*lt(hypot(X-(%s)\\,Y-(%s))\\,1.7)\\,255\\,',
                        gate, x, y)
                end
                local t = travel
                local pts = {
                    sat('lum(5\\,1)', string.format('%d-lum(5\\,1)*%d/255', C, t), tostring(C)),
                    sat('lum(1\\,1)', string.format('%d+lum(1\\,1)*%d/255', C, t), tostring(C)),
                    sat('lum(3\\,1)', tostring(C), string.format('%d-lum(3\\,1)*%d/255', C, t)),
                    sat('lum(0\\,1)', tostring(C), string.format('%d+lum(0\\,1)*%d/255', C, t)),
                    sat('lum(4\\,1)',
                        string.format('%d-lum(4\\,1)*%d/360', C, t),
                        string.format('%d-lum(4\\,1)*%d/360', C, t)),
                    sat('lum(2\\,1)',
                        string.format('%d+lum(2\\,1)*%d/360', C, t),
                        string.format('%d-lum(2\\,1)*%d/360', C, t)),
                }
                return table.concat(pts)
                    .. string.format(
                        'if(lt(hypot(X-(%d+ld(7))\\,Y-(%d-ld(8)))\\,%.2f)\\,255\\,'
                        .. 'if(lt(abs(Y-%d)\\,1.15)*lt(abs(X-(%d+ld(7)*0.5))\\,abs(ld(7))*0.5+1.5)\\,220\\,'
                        .. 'if(gte(ld(4)\\,0)*lt(ld(4)\\,9)'
                        .. '*lt(abs(ld(9)-(5+ld(4)*3)-ld(3)*5)\\,0.95)'
                        .. '*if(gt(ld(1)\\,0.08)\\,lt(abs(sin(ld(0)*10+ld(4)*1.1+T*ld(3)*2.2))\\,0.48+ld(3))\\,1)'
                        .. '\\,140+ld(3)*90\\,0)))',
                        C, C, dot_r, bottom, C)
                    .. string.rep(')', #pts)
            end)(),
        }, '\\;')
    end
    local function cols(src, x, tag)
        return string.format(
            "[%s]crop=8:6:%d:8,scale=8:1:flags=area,lut=y='if(gt(val\\,42)\\,255\\,0)'[%s];",
            src, x, tag)
    end
    -- scale=1:1 misses a bin sitting on the first column. Average the eight explicitly.
    local avg = "geq=lum='(p(0\\,0)+p(1\\,0)+p(2\\,0)+p(3\\,0)+p(4\\,0)+p(5\\,0)+p(6\\,0)+p(7\\,0))/8',crop=1:1:0:0"
    local function only(a, b, out)
        return string.format(
            '[%s]negate[n%s];[%s][n%s]blend=all_mode=multiply,%s[%s];',
            b, out, a, out, avg, out)
    end
    return table.concat({
        '[aid1]asplit[ao][af];',
        '[af]aformat=channel_layouts=stereo,asplit[aFlake][aBars];',
        -- The bars keep the real level. The flake is lifted so a quiet hearing still counts a source.
        '[aFlake]volume=20dB,asplit=3[aL][aR][aSpec];',
        '[aL]pan=mono|c0=c0,showfreqs=s=32x16:mode=bar:rate=12:fscale=log:ascale=sqrt:win_size=1024:cmode=combined:colors=0xFFFFFF,format=gray[gL];',
        '[aR]pan=mono|c0=c1,showfreqs=s=32x16:mode=bar:rate=12:fscale=log:ascale=sqrt:win_size=1024:cmode=combined:colors=0xFFFFFF,format=gray[gR];',
        -- One spectrum. The lobe is drawn from this row, so there is no second FFT and no echo delay in the graph.
        '[aSpec]showfreqs=s=64x16:mode=bar:rate=12:fscale=log:ascale=sqrt:win_size=128:cmode=combined:colors=0xFFFFFF,format=gray[gSpec];',
        '[gL]split=3[lLo][lMid][lHi];',
        '[gR]split=3[rLo][rMid][rHi];',
        cols('lLo', 0, 'lLoB'),
        cols('lMid', 8, 'lMidB'),
        cols('lHi', 16, 'lHiB'),
        cols('rLo', 0, 'rLoB'),
        cols('rMid', 8, 'rMidB'),
        cols('rHi', 16, 'rHiB'),
        '[lLoB]split=3[lLo1][lLo2][lLo3];',
        '[rLoB]split=3[rLo1][rLo2][rLo3];',
        '[lMidB]split=3[lMid1][lMid2][lMid3];',
        '[rMidB]split=3[rMid1][rMid2][rMid3];',
        '[lHiB]split=3[lHi1][lHi2][lHi3];',
        '[rHiB]split=3[rHi1][rHi2][rHi3];',
        only('lLo1', 'rLo1', 'cSL'),
        only('rLo2', 'lLo2', 'cSR'),
        only('lMid1', 'rMid1', 'mL'),
        only('rMid2', 'lMid2', 'mR'),
        only('lHi1', 'rHi1', 'hL'),
        only('rHi2', 'lHi2', 'hR'),
        '[lLo3][rLo3]blend=all_mode=darken,' .. avg .. '[cFar];',
        '[lHi3][rHi3]blend=all_mode=darken,' .. avg .. '[cNear];',
        '[lMid3][rMid3]blend=all_mode=darken,' .. avg .. '[cMid];',
        "[mL][hL]blend=all_mode=addition,lut=y='clip(val\\,0\\,255)'[cL];",
        "[mR][hR]blend=all_mode=addition,lut=y='clip(val\\,0\\,255)'[cR];",
        '[cNear][cR][cSR][cFar][cSL][cL][cMid]hstack=inputs=7,',
        string.format('pad=%d:%d:0:1:black[counted];', G, G),
        string.format(
            '[gSpec]crop=64:6:0:8,scale=64:1:flags=area,lut=y=\'clip(val\\,0\\,255)\',pad=%d:1:0:0[brow];',
            G),
        '[counted][brow]overlay=0:0:format=auto:eof_action=pass:repeatlast=1:shortest=0,format=gray[canvas];',
        -- 255 is the dot. 168 is a ring. Both paint white, the dot brighter.
        string.format(
            "[canvas]geq=lum='%s',format=rgb24,lutrgb="
            .. "r='if(gte(val\\,250)\\,255\\,if(gt(val\\,20)\\,clip(val+40\\,0\\,220)\\,0))':"
            .. "g='if(gte(val\\,250)\\,255\\,if(gt(val\\,20)\\,clip(val+40\\,0\\,220)\\,0))':"
            .. "b='if(gte(val\\,250)\\,255\\,if(gt(val\\,20)\\,clip(val+40\\,0\\,220)\\,0))'[raw];",
            plane()),
        string.format('[raw]scale=%d:%d:flags=bilinear[flake];', S, S),
    })
end

-- Three rows above the picture. The middle row is one spectrogram.
-- 32 bands lie on it, frequency vertical, the same axis as the dB
-- panels, so a tone sits at the same height in both. New sound enters
-- on the right and the band for that frequency reaches left from there.
-- The dB windows themselves are not retuned.
local HZ_BANDS = 32
local HZ_WIN = 4096
local DB_N = 3
local DB_LINE = 16

local function acoust_px(wave_h)
    local h = math.floor(wave_h) - DB_LINE
    if h < 64 then h = 64 end
    return even(h)
end

-- showfreqs log column → fraction of Nyquist. Matches get_sx() in ffmpeg.
local function band_frac(col)
    local nb = HZ_WIN / 2
    local base = HZ_BANDS - (col + 0.5)
    if base < 1e-4 then base = 1e-4 end
    local t = math.log(base) / math.log(HZ_BANDS)
    local fbin = (nb - 1) * (1 - t)
    return fbin / nb
end

-- Image row from the top. showspectrum writes bin 0 at the bottom.
local function band_center_y(col, h)
    local target = band_frac(col) * h
    local span = math.log(24000 / 20) / math.log(2)
    local best, bestd = 0, 1e9
    for yy = 0, h - 1 do
        local pos = (20 * math.exp(yy * span / h * math.log(2)) + 20) * h / 24000
        local d = math.abs(pos - target)
        if d < bestd then
            best, bestd = yy, d
        end
    end
    return h - 1 - best
end

-- geq expression: display row Y → showfreqs column. Commas already escaped.
local function band_col_expr(h)
    local center = {}
    for col = 0, HZ_BANDS - 1 do
        center[col] = band_center_y(col, h)
    end
    local expr = '0'
    for col = 1, HZ_BANDS - 1 do
        local cut = math.floor((center[col] + center[col - 1]) / 2) + 1
        expr = string.format('if(lt(Y\\,%d)\\,%d\\,%s)', cut, col, expr)
    end
    return expr
end

local function db_panel_w(out_w, flake)
    local room = out_w - flake - 200
    if room < DB_N * 48 then
        room = math.max(DB_N * 32, out_w - flake - 48)
    end
    local w = math.floor(math.min(112, room / DB_N))
    return even(w)
end

local function bars_graph(bw, out_w, wave_h, flake)
    local pw = db_panel_w(out_w, flake)
    local spec_h = acoust_px(wave_h)
    local function cell(name, db, rgb, rr, gg, bb)
        local hex = string.format('%06X', rgb)
        -- A hearing sits well below full scale. A window topped at 0 dBFS
        -- left the 5 dB and 10 dB panels black. These limits put the same
        -- lifted program in a 10, 20, and 40 dB slice. The line is ungated:
        -- the old gate muted it whenever the spectrogram was visible.
        local gain = db <= 5 and 5 or (db <= 10 and 3 or 2)
        local drange = db <= 5 and 10 or (db <= 10 and 20 or 40)
        local limit = db <= 5 and -22 or (db <= 10 and -16 or -6)
        return string.format(
            '[%s]asplit[s%s][w%s];'
            .. '[s%s]volume=22dB,showspectrum=s=%dx%d:mode=combined:color=intensity:saturation=0:scale=log:fscale=log:slide=scroll:fps=12:legend=0:drange=%d:limit=%d:gain=%d,format=rgb24,'
            .. 'lutrgb=r=\'%s\':g=\'%s\':b=\'%s\',format=yuv420p[sp%s];'
            .. '[w%s]showwaves=s=%dx%d:mode=cline:rate=12:scale=sqrt:colors=0x%s,format=yuv420p[lw%s];'
            .. '[sp%s][lw%s]vstack=inputs=2[db%s];',
            name, name, name,
            name, pw, spec_h, drange, limit, gain, rr, gg, bb, name,
            name, pw, DB_LINE, hex, name,
            name, name, name)
    end
    local ah = acoust_px(wave_h)
    local bar_w = even(math.min(out_w, math.max(160, math.floor(out_w * 0.36))))
    local col = band_col_expr(ah)
    local function paint(ch, val)
        return string.format(
            'if(gt(X\\,%d-g((%s)\\,0)*%d/255-1)\\,%d\\,0)',
            bar_w, col, bar_w, val)
    end
    return '[aBars]asplit=5[a5][a10][a20][aHz][aDet];'
        -- Same windows. The hue moves with level: 5 dB white to red,
        -- 10 dB gold to orange, 20 dB green to cyan.
        .. cell('a5', 5, 0xFFFFFF,
            'clip(val\\,0\\,255)',
            'clip(val*(255-val)/255\\,0\\,255)',
            'clip(val*(255-val)/255\\,0\\,255)')
        .. cell('a10', 10, 0xD6FF4A,
            'clip(val\\,0\\,255)',
            'clip(val*(255-val/2)/255\\,0\\,255)',
            'clip(val*(255-val)/500\\,0\\,255)')
        .. cell('a20', 20, 0x66FFAA,
            'clip(val*(255-val)/380\\,0\\,255)',
            'clip(val*230/255\\,0\\,255)',
            'clip(val\\,0\\,255)')
        .. string.format(
            -- 150 Hz to 16 kHz, Hamming window. A signature whistle and a
            -- speech formant both live in that band, and a click stays a
            -- vertical strike. The 5/10/20 dB windows above are not retuned.
            '[aDet]volume=16dB,showspectrum=s=%dx%d:mode=combined:color=intensity:saturation=0:scale=log:fscale=log:slide=scroll:fps=12:win_func=hamming:start=150:stop=16000:legend=0:drange=90:limit=-8:gain=3,format=rgb24,'
            .. 'lutrgb=r=\'val*40/255\':g=\'val*180/255\':b=\'val*110/255\',scale=%d:%d:flags=bilinear,format=yuv420p[spec];',
            bw, ah, out_w, ah)
        .. string.format(
            '[aHz]volume=14dB,showfreqs=s=%dx96:mode=bar:rate=12:fscale=log:ascale=log:win_size=%d:cmode=combined:colors=0xFFFFFF,format=gray,scale=%d:1:flags=area,'
            .. 'pad=%d:%d:0:0:black,format=rgba,'
            .. 'geq=r=\'%s\':g=\'%s\':b=\'%s\':a=\'%s\'[hz];',
            HZ_BANDS, HZ_WIN, HZ_BANDS,
            bar_w, ah,
            paint(0, 255), paint(0, 168), paint(0, 32), paint(0, 210))
        .. string.format(
            '[spec][hz]overlay=%d:0:format=auto:eof_action=pass:repeatlast=1:shortest=0[acoust];',
            out_w - bar_w)
        .. '[dba5][dba10][dba20]hstack=inputs=3[dbs];'
end

-- Fitted height for scale=dw:dh. Even, so the depth ghost matches the picture.
local function fitted_h(sw, sh, dw)
    sw = math.floor(sw or 0)
    sh = math.floor(sh or 0)
    if sw < 16 or sh < 16 then return nil end
    local h = math.floor(sh * dw / sw + 0.5)
    if h % 2 ~= 0 then h = h - 1 end
    if h < 16 then return nil end
    return h
end

-- Motion contrail on the picture only. Low-res R vs G+B (parade anaglyph)
-- of the frame against a 2-frame mix, held by lagfun, added in RGB.
-- A still pixel adds 0, so the sharp color stays. Returns a chain that
-- consumes [vmain] and produces [vpic], or nil when the size is unknown.
local function depth_chain(out_w, out_h)
    -- 12 fps side branch, same overlay timing as the parade. A full-rate
    -- blend on the picture stalled the live edge.
    local dw = even(math.min(160, out_w))
    return string.format(
        '[vmain]split[vsharp][vmot];'
        .. '[vmot]fps=12,scale=%d:-2:flags=neighbor,format=rgb24,split[vnow][vpre];'
        .. '[vpre]tblend=all_mode=average[vavg];'
        .. '[vnow][vavg]blend=all_mode=grainextract,split[geR][geC];'
        .. "[geR]lutrgb=r='clip((val-148)*4\\,0\\,180)':g=0:b=0[red];"
        .. "[geC]lutrgb=r=0:g='clip((108-val)*4\\,0\\,180)':b='clip((108-val)*4\\,0\\,180)'[cyan];"
        .. '[red][cyan]blend=all_mode=addition,lagfun=decay=0.80,split[fcolor][fluma];'
        .. "[fluma]format=gray,lut=c0='min(val*2\\,120)'[alpha];"
        .. '[fcolor]format=rgb24[fc];'
        .. '[fc][alpha]alphamerge,scale=%d:%d:flags=bilinear[dghost];'
        .. '[vsharp][dghost]overlay=0:0:format=auto:eof_action=pass:repeatlast=1:shortest=0[vpic];',
        dw, out_w, out_h)
end

-- One spectrogram. The parade, the three dB spectra, the 32-band
-- plane, and the disc geq drop frames on a live edge and the clock
-- falls behind. The clock row stays, drawn by the OSD.
local function live_acoust(out_w, wave_h)
    local ah = acoust_px(wave_h)
    return string.format(
        '[aid1]asplit[ao][af];'
        .. '[af]aformat=channel_layouts=stereo,volume=16dB,'
        .. 'showspectrum=s=%dx%d:mode=combined:color=intensity:saturation=0:'
        .. 'scale=log:fscale=log:slide=scroll:fps=12:win_func=hamming:'
        .. 'start=150:stop=16000:legend=0:drange=90:limit=-8:gain=3,'
        .. 'format=rgb24,lutrgb='
        .. 'r=\'val*40/255\':g=\'val*180/255\':b=\'val*110/255\','
        .. 'scale=%d:%d:flags=bilinear,format=yuv420p[acoust];',
        out_w, ah, out_w, ah)
end

-- Picture width in, padded height out. No scale2ref, no setpts.
local function build_graph(vw, vh)
    local out_w = even(vw)
    local scope_w = even(math.min(640, out_w))
    local parade_h = math.floor(opts.parade_h)
    local wave_h = math.floor(opts.wave_h)
    local flake = math.min(wave_h, out_w)
    local data_h = math.floor(opts.data_h)
    local audio = has_audio()
    local line_px = audio and acoust_px(wave_h) or 0
    local scope_top = line_px + parade_h + wave_h
    local scope_pad = scope_top + data_h
    local head = ''
    local tail = '[mid]format=yuv420p[vo]'
    if audio and opts.live then
        local top = line_px + wave_h
        local pad = top + data_h
        return live_acoust(out_w, wave_h) .. string.format(
            '[vid1]scale=%d:-2:flags=bilinear,pad=iw:ih+%d:0:%d:black[base];'
            .. '[base][acoust]overlay=0:0:format=auto:eof_action=pass:repeatlast=1:shortest=0[vo]',
            out_w, pad, top)
    end
    if audio then
        head = flake_graph(flake) .. bars_graph(scope_w, out_w, wave_h, flake)
        tail = string.format(
            '[mid][acoust]overlay=0:%d:format=auto:eof_action=pass:repeatlast=1:shortest=0[m1];'
            .. '[m1][dbs]overlay=0:%d:format=auto:eof_action=pass:repeatlast=1:shortest=0[m2];'
            .. '[m2][flake]overlay=%d:%d:format=auto:eof_action=pass:repeatlast=1:shortest=0[vo]',
            parade_h, parade_h + line_px,
            out_w - flake, parade_h + line_px
        )
    end
    local out_h = opts.depth and fitted_h(vw, vh, out_w) or nil
    local depth = (out_h and depth_chain(out_w, out_h)) or ''
    local pic = depth == '' and '[vmain]' or '[vpic]'
    local scale = out_h and string.format('scale=%d:%d', out_w, out_h)
        or string.format('scale=%d:-2', out_w)
    local vid = string.format(
        '[vid1]%s:flags=bilinear,split[vmain][vscope];[vscope]fps=12,scale=%d:-2:flags=bilinear,format=rgb24,waveform=f=color:d=parade:c=7:m=column:r=0:g=green:i=0.6[scope];[scope]scale=%d:%d:flags=bilinear[parade];%s%spad=iw:ih+%d:0:%d:black[base];[base][parade]overlay=0:0:format=auto:eof_action=pass:repeatlast=1:shortest=0[mid];',
        scale, scope_w, out_w, parade_h, depth, pic, scope_pad, scope_top
    )
    return head .. vid .. tail
end

-- Decoder width when it exists. demux-w is only the early hint so the
-- graph is installed in on_preloaded, before the VO compiles an unscoped frame.
local function video_size()
    local function pair(w, h, src)
        w = tonumber(w) or 0
        h = tonumber(h) or 0
        if w < 16 then return nil, nil, nil end
        if h < 16 then h = nil end
        return w, h, src
    end
    local dw = mp.get_property_number('video-dec-params/w')
    local dh = mp.get_property_number('video-dec-params/h')
    if dw and dw >= 16 then return pair(dw, dh, 'dec') end
    local tracks = mp.get_property_native('track-list') or {}
    for i = 1, #tracks do
        local t = tracks[i]
        if t.type == 'video' then
            local w = tonumber(t['demux-w'] or t['codec-w'] or 0) or 0
            local h = tonumber(t['demux-h'] or t['codec-h'] or 0) or 0
            if w >= 16 then return pair(w, h, 'demux') end
        end
    end
    local vw = mp.get_property_number('video-params/w')
        or mp.get_property_number('width')
    local vh = mp.get_property_number('video-params/h')
        or mp.get_property_number('height')
    if vw and vw >= 16 then return pair(vw, vh, 'params') end
    return nil, nil, nil
end

local function apply_graph()
    if applying or not opts.enable then return end
    local vw, vh, src = video_size()
    if not vw then return end
    local graph = build_graph(vw, vh)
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
    local fw = even(vw)
    local fl = math.min(math.floor(opts.wave_h), fw)
    local dbw = has_audio() and (db_panel_w(fw, fl) * DB_N) or 0
    local depth = 'off'
    if opts.depth then
        depth = fitted_h(vw, vh, fw) and 'on' or 'wait'
    end
    mp.msg.info(string.format(
        'fc-scopes on %dx? acoust %d bands %d db %d parade %d wave %d data %d depth %s (%s)',
        fw, has_audio() and acoust_px(opts.wave_h) or 0, has_audio() and HZ_BANDS or 0,
        dbw, opts.parade_h, opts.wave_h, opts.data_h, depth, src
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
local dry_since = nil
local chapter_cache_n = -1
local chapter_cache = {}
local chapters_notified = -1
local chapter_flash = ''
local chapter_flash_until = 0
local feed_restarts = 0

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
    dry_since = nil
end

-- Chapters are the ones lavf/ffmpeg put on the feed (mpv chapter-list).
-- "Passed" is how many of those starts the playhead has reached.
local function chapter_state(pos)
    local nprop = mp.get_property_number('chapters') or 0
    if nprop ~= chapter_cache_n then
        chapter_cache = mp.get_property_native('chapter-list') or {}
        chapter_cache_n = nprop
    end
    local list = chapter_cache
    local total = #list
    if total == 0 then
        total = nprop
    end
    pos = pos or mp.get_property_number('time-pos') or 0
    local passed, title = 0, nil
    if #list > 0 then
        for i = 1, #list do
            local t = tonumber(list[i].time) or 0
            if t <= pos + 0.05 then
                passed = i
                title = list[i].title
            end
        end
    else
        local idx = mp.get_property_number('chapter')
        if idx and idx >= 0 then
            passed = idx + 1
        end
    end
    return passed, total, title
end

local function note_chapters(pos)
    local passed, total, title = chapter_state(pos)
    local fresh = chapters_notified < 0
    if fresh and (pos == nil or pos < 0.3) then
        return passed, total
    end
    if fresh or passed > chapters_notified then
        local msg = string.format('chapters passed %d/%d', passed, total)
        if (not fresh) and title and title ~= '' then
            msg = msg .. '  ' .. title
        end
        mp.msg.info(msg)
        chapter_flash = msg
        chapter_flash_until = mp.get_time() + 4
        chapters_notified = passed
    end
    return passed, total
end

-- Reopen the same URL. A stalled live edge does not grow by seeking.
local function restart_feed(why)
    local now = mp.get_time()
    if why ~= 'key' and (now - hop_at) < 8 then return end
    if why ~= 'key' and feed_restarts >= 3 then
        mp.msg.info('feed restart hold')
        return
    end
    local path = mp.get_property('path')
    if not path or path == '' then return end
    local pos = mp.get_property_number('time-pos')
    local passed, total = chapter_state(pos)
    hop_at = now
    feed_restarts = feed_restarts + 1
    if rec_file then stop_chunk() end
    hop_msg = string.format('restart ch %d/%d', passed, total)
    hop_msg_until = now + 4
    mp.msg.info(string.format('feed restart chapters passed %d/%d', passed, total))
    hopped_file = false
    chapter_cache_n = -1
    chapters_notified = -1
    reset_lock()
    mp.commandv('loadfile', path, 'replace')
end

-- Jump toward the newest media, but stop short of the head. Seeking to
-- the last fraction of a second empties the cache, and a live playlist
-- then pauses on every segment. The cache size is left alone.
local function hop_live(why)
    local now = mp.get_time()
    if why ~= 'key' and why ~= 'eof' and (now - hop_at) < 8 then return end
    if why ~= 'key' and mp.get_property_bool('pause') then return end
    local pos = mp.get_property_number('time-pos')
    local dur = mp.get_property_number('duration')
    local rem = mp.get_property_number('time-remaining')
    local buf = mp.get_property_number('demuxer-cache-duration') or 0
    local cache_time = mp.get_property_number('demuxer-cache-time')
    local cushion = 12
    hop_at = now
    hopped_file = true
    reset_lock()

    local function note(text)
        hop_msg = text
        hop_msg_until = now + 2.5
        mp.msg.info('live hop ' .. text)
    end

    if dur and dur > 1 and rem and rem > cushion + 1 then
        mp.commandv('seek', string.format('%.3f', math.max(0, dur - cushion)), 'absolute+keyframes')
        note(string.format('dvr +%.0fs', rem))
        return
    end
    if dur and rem and rem <= cushion + 1 then
        pcall(mp.set_property_bool, 'cache-pause', true)
        pcall(mp.set_property_number, 'cache-pause-wait', 1.5)
        note('edge')
        return
    end
    if cache_time and pos and (cache_time - pos) > cushion + 0.5 then
        mp.commandv('seek', string.format('%.3f', cache_time - cushion), 'absolute+keyframes')
        note(string.format('edge +%.1fs', cache_time - pos))
        return
    end
    if buf > cushion + 0.5 then
        mp.commandv('seek', string.format('%.3f', math.max(0.3, buf - cushion)), 'relative+keyframes')
        note(string.format('edge +%.1fs', buf))
        return
    end
    local path = mp.get_property('path')
    if path and path ~= '' then
        local passed, total = chapter_state(pos)
        if rec_file then stop_chunk() end
        mp.commandv('loadfile', path, 'replace')
        note(string.format('reload ch %d/%d', passed, total))
        mp.msg.info(string.format('feed restart chapters passed %d/%d', passed, total))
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
        -- A live playlist that 403s the next segment sits on Buffering
        -- with an empty cache. Reopen it. A recording is a file, and a
        -- slow start there is not a dead segment.
        if opts.live then
            local cache = mp.get_property_number('demuxer-cache-duration') or 0
            if cache < 0.4 then
                if not dry_since then
                    dry_since = now
                elseif (now - dry_since) >= 4 then
                    dry_since = nil
                    restart_feed('dry')
                end
            else
                dry_since = nil
            end
        end
        return
    end
    dry_since = nil
    local dur = mp.get_property_number('duration')
    local rem = mp.get_property_number('time-remaining')
    -- A live DVR often opens at the start. That is not the edge, so the
    -- hop has to run before at_live_edge() becomes true.
    -- Already within half a minute, with the stream's own buffer, is the
    -- stable edge. Hopping the rest of the way runs the cache dry.
    local behind = dur and rem and rem > math.max(30, opts.hop_behind or 8)
    local liveish = opts.live or at_live_edge()
    if not liveish then return end
    -- A full cache is not a reason to seek. That seek dumped a live edge
    -- that was already within hop_behind. Only a late DVR seeks.
    if not hopped_file and pos > 0.4 and behind then
        hop_live('behind')
        return
    end
    if stall_pos == nil or math.abs(pos - stall_pos) >= 0.15 then
        stall_pos, stall_wall = pos, now
        if feed_restarts > 0 and (now - hop_at) > 20 then
            feed_restarts = 0
        end
        return
    end
    if stall_wall and (now - stall_wall) >= 2.5 then
        stall_pos, stall_wall = pos, now
        restart_feed('stall')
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
    if dur and rem and rem < 20 then
        pcall(mp.set_property_bool, 'cache-pause', true)
        pcall(mp.set_property_number, 'cache-pause-wait', 3)
    end
end

-- acoust-scribe.sh writes this. Four doom-style seats, refreshed once a second.
local scribe_cache = nil
local scribe_at = 0
local function scribe_seats()
    local now = mp.get_time()
    if scribe_cache and (now - scribe_at) < 1 then
        return scribe_cache
    end
    scribe_at = now
    local f = io.open('/tmp/fc-scribe.json', 'r')
    if not f then
        scribe_cache = nil
        return nil
    end
    local body = f:read('*a') or ''
    f:close()
    local out = {}
    for lang, text in body:gmatch('"(%w+)"%s*:%s*"([^"]*)"') do
        text = text:gsub('\\n', ' '):gsub('\\"', '"'):gsub('\\\\', '\\')
        if text ~= '' then out[lang] = text end
    end
    if not out.en then
        scribe_cache = nil
        return nil
    end
    scribe_cache = out
    return out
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
    local parade_h = opts.live and 0 or math.floor(opts.parade_h * scale)
    local wave_h = opts.live and math.floor(opts.wave_h * scale)
        or (math.floor((opts.parade_h + opts.wave_h) * scale) - parade_h)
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

    local acoust_h = math.floor((has_audio() and acoust_px(opts.wave_h) or 0) * scale)
    local box_y = mt + acoust_h + parade_h
    local box_h = wave_h
    local flake = box_h
    local src_w = even(vw)
    local db_one = 0
    if has_audio() then
        db_one = math.floor(db_panel_w(src_w, math.min(math.floor(opts.wave_h), src_w)) * scale)
    end
    local db_block = db_one * DB_N
    local text_x = ml + db_block
    local text_w = math.max(80, fw - flake - db_block - math.floor(16 * scale))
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
    local ch_passed, ch_total = note_chapters(pos)
    local feed = string.format('%s  %s  ch %d/%d  %s', state, zulu(), ch_passed, ch_total, stats)
    local keys = string.format(
        'PIPE  [c] toggle   [1] 10s   [2] 30s   [3] 60s   [h] hop   [g] %s   %s   %s',
        opts.depth and 'DEPTH' or 'depth', pipe, shown_dir
    )
    if mp.get_time() < hop_msg_until and hop_msg ~= '' then
        keys = 'HOP ' .. hop_msg .. '   ' .. keys
    end
    if mp.get_time() < chapter_flash_until and chapter_flash ~= '' then
        keys = chapter_flash .. '   ' .. keys
    end

    local data_y = mt + fh - data_h
    local data_fs = text_fs(keys, math.max(80, fw - math.floor(24 * scale)), math.max(16, math.floor(data_h * 0.34)), 13)

    local ass = assdraw.ass_new()
    if acoust_h > 8 then
        ass:new_event()
        ass:an(1)
        ass:pos(ml + math.floor(8 * scale), mt + parade_h + acoust_h - math.floor(4 * scale))
        ass:append(string.format(
            '{\\bord0\\shad0\\fnMenlo\\fs%d\\1c&H97DC3D&}Hz',
            math.max(12, math.min(18, math.floor(acoust_h * 0.16)))
        ))
    end
    if db_one > 8 then
        local db_names = { '5dB', '10dB', '20dB' }
        local db_cols = { '&HFFFFFF&', '&H4AFFD6&', '&HAAFF66&' }
        local fs = math.max(11, math.floor(math.min(db_one, box_h) * 0.16))
        for i = 0, DB_N - 1 do
            ass:new_event()
            ass:an(7)
            ass:pos(ml + db_one * i + math.floor(6 * scale), box_y + math.floor(4 * scale))
            ass:append(string.format(
                '{\\bord0\\shad0\\fnMenlo\\fs%d\\1c%s}%s',
                fs, db_cols[i + 1], db_names[i + 1]
            ))
        end
    end
    local fx = ml + fw - flake
    local cx = flake / 2
    local cy = flake / 2
    local rad = flake * 0.42
    local function flake_pt(i, t)
        local a = -math.pi / 2 + (i % 6) * math.pi / 3
        return cx + math.cos(a) * rad * t, cy + math.sin(a) * rad * t
    end
    -- Clock plate first, and only as wide as the digits, so it cannot
    -- cover the flake. The rings are a stroke: a filled hex hides the arms.
    ass:new_event()
    ass:an(7)
    ass:pos(text_x, box_y)
    ass:append('{\\bord0\\shad0\\1c&H000000&\\1a&H00&}')
    ass:draw_start()
    ass:rect_cw(0, 0, math.max(1, fw - flake - db_block), box_h)
    ass:draw_stop()
    ass:new_event()
    ass:an(7)
    ass:pos(fx, box_y)
    ass:append('{\\bord1\\shad0\\1a&HFF&\\3c&H8A8A8A&\\3a&H00&\\p1}')
    -- Concentric hex only. Spokes from the center read as a Y and cover the halo.
    for _, t in ipairs({ 0.28, 0.52, 0.76, 1 }) do
        for i = 0, 6 do
            local x, y = flake_pt(i, t)
            local op = (i == 0) and 'm' or 'l'
            ass:append(string.format('%s %d %d ', op, math.floor(x), math.floor(y)))
        end
    end
    ass:append('{\\p0}')
    local flake_names = { 'NEAR', 'R', 'SR', 'FAR', 'SL', 'L' }
    local flake_fs = math.max(11, math.floor(flake * 0.085))
    for i = 0, 5 do
        local x, y = flake_pt(i, 0.84)
        ass:new_event()
        ass:an(5)
        ass:pos(fx + math.floor(x), box_y + math.floor(y))
        ass:append(string.format(
            '{\\bord0\\shad0\\fnMenlo\\fs%d\\1c&H8A8A8A&}%s',
            flake_fs, flake_names[i + 1]
        ))
    end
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
    -- Four seats, same order as the elffin doom footer: source plus three
    -- local translations. Written by acoust-scribe.sh. Empty until it runs.
    local seat = scribe_seats()
    if seat then
        local langs = { 'en', 'fr', 'es', 'ja' }
        local col = math.floor(fw / 4)
        local fs = math.max(13, math.min(18, math.floor(16 * scale)))
        for i = 1, 4 do
            local lang = langs[i]
            local text = seat[lang] or ''
            if #text > 42 then text = text:sub(1, 41) .. '…' end
            ass:new_event()
            ass:an(1)
            ass:pos(ml + col * (i - 1) + math.floor(8 * scale), data_y - math.floor(4 * scale))
            ass:append(string.format(
                '{\\bord1\\shad0\\fnMenlo\\fs%d\\3c&H000000&\\1c&HFFFFFF&}[%s] %s',
                fs, lang, text
            ))
        end
    end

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
mp.observe_property('video-dec-params/h', 'number', apply_graph)
mp.observe_property('track-list', 'native', apply_graph)
mp.register_event('seek', update)
mp.register_event('playback-restart', update)
mp.register_event('file-loaded', function()
    hopped_file = false
    chapter_cache_n = -1
    chapters_notified = -1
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
mp.add_key_binding('r', 'feed-restart', function() restart_feed('key') end)
mp.add_key_binding('g', 'depth-toggle', function()
    opts.depth = not opts.depth
    apply_graph()
    mp.osd_message(opts.depth and 'depth on' or 'depth off', 1)
    mp.msg.info(opts.depth and 'depth on' or 'depth off')
    update()
end)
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
