-- Saturn Screenshot Tool logic (snap.plm):
-- Captures the active Output before drawing, manages annotation marks and
-- undo/redo history, renders finished PNGs with ImageMagick for Copy, Save,
-- and drag-out, and runs OCR / auto-redaction with tesseract.

local shot_w = 0       -- captured image width in pixels (may exceed scene width on HiDPI)
local dir: string? = nil
local font_path: string? = nil

---------------------------------------------------------------------------
-- Load Saturn's active Skin & Appearance overrides from settings.json
---------------------------------------------------------------------------

local SKINS = { liquid = true, frosted = true, classic = true }
local DEFAULT_ACCENT = {
	dark = { liquid = { 0.612, 0.769, 1.0 }, frosted = { 0.725, 0.831, 1.0 }, classic = { 0.478, 0.635, 0.969 } },
	light = { liquid = { 0.231, 0.482, 0.898 }, frosted = { 0.204, 0.439, 0.847 }, classic = { 0.184, 0.412, 0.800 } },
}

do
	local saved = sys.ask("files.read", "settings.json", "json")
	if type(saved) == "table" then
		if SKINS[saved.skin] then fact.skin = saved.skin end
		if type(saved.light_mode) == "boolean" then fact.light_mode = saved.light_mode end
		if type(saved.use_custom_accent) == "boolean" then fact.use_custom_accent = saved.use_custom_accent end
		if type(saved.accent_r) == "number" then fact.accent_r = saved.accent_r end
		if type(saved.accent_g) == "number" then fact.accent_g = saved.accent_g end
		if type(saved.accent_b) == "number" then fact.accent_b = saved.accent_b end
		if type(saved.use_custom_tint) == "boolean" then fact.use_custom_tint = saved.use_custom_tint end
		if type(saved.tint_r) == "number" then fact.tint_r = saved.tint_r end
		if type(saved.tint_g) == "number" then fact.tint_g = saved.tint_g end
		if type(saved.tint_b) == "number" then fact.tint_b = saved.tint_b end
		if type(saved.tint_intensity) == "number" then fact.tint_intensity = saved.tint_intensity end
		if type(saved.corner_override) == "number" then fact.corner_override = saved.corner_override end
	end

	local r, g, b
	if fact.use_custom_accent then
		r, g, b = fact.accent_r, fact.accent_g, fact.accent_b
	else
		local mode = fact.light_mode and "light" or "dark"
		local def = DEFAULT_ACCENT[mode][fact.skin] or DEFAULT_ACCENT.dark.liquid
		r, g, b = def[1], def[2], def[3]
	end
	local luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
	fact.accent_dark_text = luma > 0.54
end

---------------------------------------------------------------------------
-- Helpers & lifecycle
---------------------------------------------------------------------------

local function view()
	local v = tonumber(fact.vs) or 1
	if v <= 0 then v = 1 end
	local k = (shot_w > 0 and fact.scrw > 0) and shot_w / (fact.scrw * v) or 1
	return k, (fact.sx - (tonumber(fact.vx) or 0)) * k, (fact.sy - (tonumber(fact.vy) or 0)) * k
end

local function trim(s: string?): string
	return (s or ""):gsub("%s+$", "")
end

local function say_quit()
	if dir then
		run("sh", { "-c", 'rm -rf -- "$1/shot.png" "$1/out.png" "$1/drag" "$1/drag-next.png"', "sh", dir }, function()
			run("pleamar", { "--say", "saturn-snap", "quit" }, function() end)
		end)
		return
	end
	run("pleamar", { "--say", "saturn-snap", "quit" }, function() end)
end

local function fail(msg: string)
	run("notify-send", { "-a", "Saturn", "Screenshot failed", msg }, function() say_quit() end)
end

-- Internal toast above the toolbar (notifications appear behind the overlay)
local toast_gen = 0
local function toast(msg: string, ms: number?)
	toast_gen = toast_gen + 1
	local g = toast_gen
	text.toast = msg
	fact.toast_on = true
	if ms then
		after(ms, function()
			if g == toast_gen then
				fact.toast_on = false
			end
		end)
	end
end

---------------------------------------------------------------------------
-- Screen capture (focused Output via SNAP_OUTPUT or saturnctl outputs)
---------------------------------------------------------------------------

local function capture()
	-- Wait until SNAP_NOT_BEFORE (ms) if set so the Toolbar finishes collapsing,
	-- resolve the target Output via SNAP_OUTPUT or `saturnctl outputs`, and take
	-- a fast uncompressed PNG (`grim -l 0`) before drawing anything.
	local script = [[
d="${SNAP_DIR:-${XDG_RUNTIME_DIR:-/tmp}/saturn-snap}"
mkdir -p -m 700 "$d"
if [ -n "${SNAP_NOT_BEFORE-}" ]; then
    now=$(date +%s%3N)
    w=$((SNAP_NOT_BEFORE - now))
    if [ "$w" -gt 0 ] && [ "$w" -lt 5000 ]; then
        sleep "$(printf "%d.%03d" $((w / 1000)) $((w % 1000)))"
    fi
fi
o="${SNAP_OUTPUT-}"
if [ -z "$o" ] && command -v saturnctl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
    o=$(saturnctl outputs 2>/dev/null | jq -r '.[] | select(.is_focused) | .name' 2>/dev/null | head -n 1 || true)
fi
rect="0 0 1 1"
if [ -n "${SNAP_FILE-}" ]; then
    mw=16; mh=9
    if [ -n "$o" ] && command -v saturnctl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
        s=$(saturnctl outputs 2>/dev/null | jq -r --arg o "$o" '.[] | select(.name == $o) | "\(.width) \(.height)"' 2>/dev/null | head -n 1 || true)
        [ -n "$s" ] && { set -- $s; mw=$1; mh=$2; }
    fi
    set -- $(magick identify -format "%w %h" "$SNAP_FILE[0]" 2>/dev/null || echo "0 0")
    iw=${1:-0}; ih=${2:-0}
    [ "$iw" -gt 0 ] && [ "$ih" -gt 0 ] || exit 1
    set -- $(echo "$iw $ih $mw $mh" | LC_ALL=C awk '{ cw=$1; ch=$2; if ($1 * $4 < $2 * $3) cw=int($2 * $3 / $4 + 0.5); else ch=int($1 * $4 / $3 + 0.5); printf "%d %d %.5f %.5f %.5f %.5f", cw, ch, (cw - $1) / 2 / cw, (ch - $2) / 2 / ch, $1 / cw, $2 / ch }')
    cw=$1; ch=$2; rect="$3 $4 $5 $6"
    magick "$SNAP_FILE[0]" -auto-orient -background none -gravity center -extent "${cw}x${ch}" -define png:compression-level=0 "$d/shot.png" || exit 1
elif [ -z "${SNAP_NO_CAPTURE-}" ]; then
    if [ -n "$o" ]; then
        grim -l 0 -o "$o" "$d/shot.png" || exit 1
    else
        grim -l 0 "$d/shot.png" || exit 1
    fi
fi
[ -f "$d/shot.png" ] || exit 1
echo "$d"
od -An -tu1 -j16 -N4 "$d/shot.png" | awk '{ print $1 * 16777216 + $2 * 65536 + $3 * 256 + $4 }'
echo "${SNAP_FULL:-0}"
echo "$rect"
if [ -f "fonts/Geist-SemiBold.otf" ]; then
    readlink -f "fonts/Geist-SemiBold.otf" 2>/dev/null || echo "fonts/Geist-SemiBold.otf"
else
    echo ""
fi
if [ -n "${SNAP_WINDOWS-}" ]; then
    printf '%s\n' "$SNAP_WINDOWS" | tr ';' '\n'
fi
true
]]
	run("sh", { "-c", script }, function(out, code)
		local d, w, whole, rx, ry, rw, rh, fp, rest = (out or ""):match("^(.-)\n(%d+)\n(%d)\n([%d%.]+) ([%d%.]+) ([%d%.]+) ([%d%.]+)\n([^\n]*)\n?(.*)$")
		if code ~= 0 or not d then
			fail("The screen could not be captured.")
			return
		end
		fact.fo_x, fact.fo_y, fact.fo_w, fact.fo_h = tonumber(rx) or 0, tonumber(ry) or 0, tonumber(rw) or 1, tonumber(rh) or 1
		if fp and fp ~= "" then font_path = trim(fp) end
		local wins = {}
		for x, y, ww, hh in (rest or ""):gmatch("(%-?%d+) (%-?%d+) (%d+) (%d+)") do
			if #wins < 32 then
				wins[#wins + 1] = { x = tonumber(x), y = tonumber(y), w = tonumber(ww), h = tonumber(hh) }
			end
		end
		model.wins = whole == "1" and {} or wins
		dir = d
		shot_w = tonumber(w) or 0
		text.shot_path = d .. "/shot.png?1"
		if whole == "1" then
			fact.full = 1
		else
			fact.phase = 1
		end
	end)
end

---------------------------------------------------------------------------
-- Annotation marks & undo/redo history
---------------------------------------------------------------------------

local PEN = 2
local ARROW, RECT, ELLIPSE, TEXT, MARKER, REDACT, HIGHLIGHT = 3, 4, 5, 6, 7, 8, 9
local WIDTH = {
	[PEN] = { 3, 5, 9 },
	[ARROW] = { 3, 5, 9 },
	[RECT] = { 3, 5, 9 },
	[ELLIPSE] = { 3, 5, 9 },
	[HIGHLIGHT] = { 14, 22, 32 },
	[TEXT] = { 18, 26, 38 },
	[MARKER] = { 12, 16, 22 },
	[REDACT] = { 0, 0, 0 },
}
local MAX_MARKS, MAX_SEGS = 128, 1024

local marks: { any } = {}
local undo: { any } = {}
local redo: { any } = {}
local stroke: any = nil
local text_at: any = nil

local function width_for(k: number): number
	return WIDTH[k][math.floor(tonumber(fact.sz) or 1) + 1] or WIDTH[k][2]
end

local function copy_mark(m: any): any
	local c: any = {}
	for key, v in pairs(m) do c[key] = v end
	if m.pts then c.pts = table.move(m.pts, 1, #m.pts, 1, {}) end
	return c
end

local function copy_all(list: { any }): { any }
	local out = {}
	for i, m in ipairs(list) do out[i] = copy_mark(m) end
	return out
end

local function bounds(m: any): (number, number, number, number)
	if m.pts then
		local x0, y0, x1, y1 = math.huge, math.huge, -math.huge, -math.huge
		for i = 1, #m.pts, 2 do
			x0, x1 = math.min(x0, m.pts[i]), math.max(x1, m.pts[i])
			y0, y1 = math.min(y0, m.pts[i + 1]), math.max(y1, m.pts[i + 1])
		end
		local h = m.w / 2
		return x0 - h, y0 - h, x1 + h, y1 + h
	elseif m.k == MARKER then
		return m.x0 - m.w, m.y0 - m.w, m.x0 + m.w, m.y0 + m.w
	elseif m.k == TEXT then
		return m.x0, m.y0 - m.w * 0.6, m.x0 + #m.s * m.w * 0.58, m.y0 + m.w * 0.6
	end
	local h = m.w / 2
	return math.min(m.x0, m.x1) - h, math.min(m.y0, m.y1) - h, math.max(m.x0, m.x1) + h, math.max(m.y0, m.y1) + h
end

local drag_soon: () -> ()

local function show()
	local rows, segs = {}, {}
	for i, m in ipairs(marks) do
		local bx0, by0, bx1, by1 = bounds(m)
		rows[i] = {
			k = m.k, x0 = m.x0 or 0, y0 = m.y0 or 0, x1 = m.x1 or 0, y1 = m.y1 or 0,
			c = m.c, w = m.w, n = m.n or 0, s = m.s or "",
			bx0 = bx0, by0 = by0, bx1 = bx1, by1 = by1,
		}
		if m.pts then
			local p = m.pts
			if #p == 2 then
				if #segs < MAX_SEGS then
					segs[#segs + 1] = {
						x0 = p[1], y0 = p[2], x1 = p[1] + 0.01, y1 = p[2],
						c = m.c, w = m.w, hl = m.k == HIGHLIGHT and 1 or 0, m = i - 1,
					}
				end
			end
			for j = 3, #p, 2 do
				if #segs >= MAX_SEGS then break end
				segs[#segs + 1] = {
					x0 = p[j - 2], y0 = p[j - 1], x1 = p[j], y1 = p[j + 1],
					c = m.c, w = m.w, hl = m.k == HIGHLIGHT and 1 or 0, m = i - 1,
				}
			end
		end
	end
	model.marks = rows
	model.segs = segs
	fact.can_undo = #undo > 0
	fact.can_redo = #redo > 0
	if drag_soon then drag_soon() end
end

local function change(fn: () -> ())
	undo[#undo + 1] = copy_all(marks)
	if #undo > 100 then table.remove(undo, 1) end
	redo = {}
	fn()
	show()
end

local function add(m: any)
	if #marks >= MAX_MARKS then return end
	change(function() marks[#marks + 1] = m end)
end

on("do_undo", function()
	if #undo == 0 then return end
	redo[#redo + 1] = copy_all(marks)
	marks = table.remove(undo)
	fact.selm = -1
	show()
end)

on("do_redo", function()
	if #redo == 0 then return end
	undo[#undo + 1] = copy_all(marks)
	marks = table.remove(redo)
	fact.selm = -1
	show()
end)

on("pen_down", function()
	if #marks >= MAX_MARKS then return end
	local k = fact.tool == HIGHLIGHT and HIGHLIGHT or PEN
	stroke = { k = k, c = fact.col, w = width_for(k), pts = { fact.px, fact.py } }
	undo[#undo + 1] = copy_all(marks)
	redo = {}
	marks[#marks + 1] = stroke
	show()
end)

on("pen_pt", function()
	if not stroke then return end
	local p = stroke.pts
	local dx, dy = fact.px - p[#p - 1], fact.py - p[#p]
	if dx * dx + dy * dy < 9 then return end
	local n = 0
	for _, m in ipairs(marks) do
		if m.pts then n = n + math.max(1, #m.pts / 2 - 1) end
	end
	if n >= MAX_SEGS then
		toast("Stroke limit reached — undo a stroke or export", 2800)
		stroke = nil
		return
	end
	p[#p + 1] = fact.px
	p[#p + 1] = fact.py
	show()
end)

on("pen_up", function() stroke = nil end)

on("shape_add", function()
	local k = fact.tool
	local x0, y0, x1, y1 = fact.ax, fact.ay, fact.qx, fact.qy
	if math.abs(x1 - x0) >= 4 or math.abs(y1 - y0) >= 4 then
		if k == REDACT then
			x0, x1 = math.min(x0, x1), math.max(x0, x1)
			y0, y1 = math.min(y0, y1), math.max(y0, y1)
		end
		add({ k = k, c = fact.col, w = width_for(k), x0 = x0, y0 = y0, x1 = x1, y1 = y1 })
	end
	fact.dragging = 0
end)

on("marker_add", function()
	local n = 0
	for _, m in ipairs(marks) do
		if m.k == MARKER then n = math.max(n, m.n) end
	end
	add({ k = MARKER, c = fact.col, w = width_for(MARKER), x0 = fact.px, y0 = fact.py, n = n + 1 })
end)

local function commit_text()
	if text_at and fact.typing == 1 then
		local s = trim(text.tq)
		if s ~= "" then
			add({ k = TEXT, c = text_at.c, w = text_at.w, x0 = text_at.x, y0 = text_at.y, s = s })
		end
	end
	text_at = nil
	text.tq = ""
	fact.typing = 0
end

on("txt_at", function()
	commit_text()
	text_at = { x = fact.px, y = fact.py, c = fact.col, w = width_for(TEXT) }
	fact.tx, fact.ty_ = fact.px, fact.py
	fact.typing = 1
end)
on("txt_commit", commit_text)

local function near_segment(px: number, py: number, ax: number, ay: number, bx: number, by: number, r: number): boolean
	local dx, dy = bx - ax, by - ay
	local t = 0
	local l = dx * dx + dy * dy
	if l > 0 then t = math.max(0, math.min(1, ((px - ax) * dx + (py - ay) * dy) / l)) end
	local ex, ey = ax + t * dx - px, ay + t * dy - py
	return ex * ex + ey * ey <= r * r
end

local function mark_at(px: number, py: number, pad: number): number?
	for i = #marks, 1, -1 do
		local m = marks[i]
		local x0, y0, x1, y1 = bounds(m)
		if px >= x0 - pad and px <= x1 + pad and py >= y0 - pad and py <= y1 + pad then
			local hit = true
			if m.pts and #m.pts >= 4 then
				hit = false
				for j = 3, #m.pts, 2 do
					if near_segment(px, py, m.pts[j - 2], m.pts[j - 1], m.pts[j], m.pts[j + 1], m.w / 2 + pad) then
						hit = true
						break
					end
				end
			end
			if hit then return i end
		end
	end
	return nil
end

on("sel_at", function()
	local i = mark_at(fact.px, fact.py, 6)
	fact.selm = i and i - 1 or -1
end)

local before_erase: { any }? = nil
local erased = false

local function erase_here()
	if not before_erase then return end
	local i = mark_at(fact.px, fact.py, 10)
	while i do
		table.remove(marks, i)
		erased = true
		i = mark_at(fact.px, fact.py, 10)
	end
	if erased then
		fact.selm = -1
		show()
	end
end

on("erase_down", function()
	before_erase, erased = copy_all(marks), false
	erase_here()
end)
on("erase_pt", erase_here)
on("erase_up", function()
	if before_erase and erased then
		undo[#undo + 1] = before_erase
		if #undo > 100 then table.remove(undo, 1) end
		redo = {}
		show()
	end
	before_erase, erased = nil, false
end)

on("sel_move", function()
	local i = (tonumber(fact.selm) or -1) + 1
	local dx, dy = fact.mvx, fact.mvy
	if marks[i] and (dx ~= 0 or dy ~= 0) then
		change(function()
			local m = marks[i]
			if m.pts then
				for j = 1, #m.pts, 2 do
					m.pts[j], m.pts[j + 1] = m.pts[j] + dx, m.pts[j + 1] + dy
				end
			else
				m.x0, m.y0 = m.x0 + dx, m.y0 + dy
				if m.x1 then m.x1, m.y1 = m.x1 + dx, m.y1 + dy end
			end
		end)
	end
	fact.mvx, fact.mvy = 0, 0
end)

on("mk_del", function()
	local i = (tonumber(fact.selm) or -1) + 1
	if not marks[i] then return end
	change(function() table.remove(marks, i) end)
	fact.selm = -1
end)

---------------------------------------------------------------------------
-- Export via ImageMagick (Copy, Save, Drag-out)
---------------------------------------------------------------------------

local COLOURS = {
	"#ff5c5c", "#ff9f45", "#ffd93d", "#5fd068", "#3fa9ff",
	"#5b5bf0", "#b66cff", "#ffffff", "#000000",
}
local HL_ALPHA = "6B" -- 42% opacity

local function export(out_path: string, then_fn: () -> (), keep_typing: boolean?)
	if not dir then return end
	if not keep_typing then commit_text() end
	local k, cx, cy = view()
	local ox, oy = fact.sx, fact.sy
	local cw = math.max(1, math.floor(fact.sw * k + 0.5))
	local ch = math.max(1, math.floor(fact.sh * k + 0.5))
	local function X(x: number): number return (x - ox) * k end
	local function Y(y: number): number return (y - oy) * k end
	local function colour(c: number): string return COLOURS[c + 1] or "#ffffff" end
	local function f(v: number): string return string.format("%.1f", v) end

	local a = {
		dir .. "/shot.png",
		"-crop", string.format("%dx%d+%d+%d", cw, ch, math.floor(cx + 0.5), math.floor(cy + 0.5)),
		"+repage", "-gravity", "NorthWest",
	}
	local function push(...)
		for _, v in ipairs({ ... }) do a[#a + 1] = v end
	end
	local function polyline(m: any, col: string)
		local pts = {}
		for j = 1, #m.pts, 2 do
			pts[#pts + 1] = f(X(m.pts[j])) .. "," .. f(Y(m.pts[j + 1]))
		end
		if #pts == 1 then pts[2] = pts[1] end
		push(
			"-fill", "none", "-stroke", col, "-strokewidth", f(m.w * k),
			"-draw", "stroke-linecap round stroke-linejoin round polyline " .. table.concat(pts, " ")
		)
	end

	-- 1. Redactions
	for _, m in ipairs(marks) do
		if m.k == REDACT then
			push(
				"-fill", "#000000", "-stroke", "none",
				"-draw", string.format("rectangle %s,%s %s,%s", f(X(m.x0)), f(Y(m.y0)), f(X(m.x1)), f(Y(m.y1)))
			)
		end
	end
	-- 2. Highlighter
	for _, m in ipairs(marks) do
		if m.k == HIGHLIGHT then polyline(m, colour(m.c) .. HL_ALPHA) end
	end
	-- 3. Rectangles, ellipses, arrows
	for _, m in ipairs(marks) do
		local col, w = colour(m.c), m.w * k
		if m.k == RECT then
			push(
				"-fill", "none", "-stroke", col, "-strokewidth", f(w),
				"-draw", string.format(
					"roundrectangle %s,%s %s,%s 3,3",
					f(X(math.min(m.x0, m.x1))), f(Y(math.min(m.y0, m.y1))),
					f(X(math.max(m.x0, m.x1))), f(Y(math.max(m.y0, m.y1)))
				)
			)
		elseif m.k == ELLIPSE then
			push(
				"-fill", "none", "-stroke", col, "-strokewidth", f(w),
				"-draw", string.format(
					"ellipse %s,%s %s,%s 0,360",
					f(X((m.x0 + m.x1) / 2)), f(Y((m.y0 + m.y1) / 2)),
					f(math.abs(m.x1 - m.x0) / 2 * k), f(math.abs(m.y1 - m.y0) / 2 * k)
				)
			)
		elseif m.k == ARROW then
			local aa = math.atan2(m.y1 - m.y0, m.x1 - m.x0)
			local al = 8 + 3.2 * m.w
			local c, s = math.cos(aa), math.sin(aa)
			local ex, ey = m.x1 - c * al * 0.7, m.y1 - s * al * 0.7
			local lx, ly = m.x1 - c * al + s * al * 0.55, m.y1 - s * al - c * al * 0.55
			local rx, ry = m.x1 - c * al - s * al * 0.55, m.y1 - s * al + c * al * 0.55
			push(
				"-fill", "none", "-stroke", col, "-strokewidth", f(w),
				"-draw", string.format("stroke-linecap round line %s,%s %s,%s", f(X(m.x0)), f(Y(m.y0)), f(X(ex)), f(Y(ey))),
				"-fill", col, "-stroke", "none",
				"-draw", string.format("polygon %s,%s %s,%s %s,%s", f(X(m.x1)), f(Y(m.y1)), f(X(lx)), f(Y(ly)), f(X(rx)), f(Y(ry)))
			)
		end
	end
	-- 4. Pen strokes
	for _, m in ipairs(marks) do
		if m.k == PEN then polyline(m, colour(m.c)) end
	end
	-- 5. Marker circles
	for _, m in ipairs(marks) do
		if m.k == MARKER then
			push(
				"-fill", colour(m.c), "-stroke", "none",
				"-draw", string.format("circle %s,%s %s,%s", f(X(m.x0)), f(Y(m.y0)), f(X(m.x0) + m.w * k), f(Y(m.y0)))
			)
		end
	end
	-- 6. Marker numbers & text labels
	local function esc(s: string): string
		return (s:gsub("%%", "%%%%"):gsub("^@", "\\@"))
	end
	if font_path and font_path ~= "" then
		push("-font", font_path, "-stroke", "none")
	else
		push("-family", "Geist", "-style", "Normal", "-weight", "600", "-stroke", "none")
	end
	for _, m in ipairs(marks) do
		if m.k == MARKER then
			push(
				"-gravity", "Center", "-fill", (m.c == 8 and "#ffffff" or "#10161a"),
				"-pointsize", f(m.w / 16 * 18 * k),
				"-annotate", string.format("%+d%+d", math.floor(X(m.x0) - cw / 2 + 0.5), math.floor(Y(m.y0) - ch / 2 + 0.5)),
				tostring(m.n)
			)
		elseif m.k == TEXT then
			push(
				"-gravity", "West", "-fill", colour(m.c),
				"-pointsize", f(m.w * k),
				"-annotate", string.format("%+d%+d", math.floor(X(m.x0) + 0.5), math.floor(Y(m.y0) - ch / 2 + 0.5)),
				esc(m.s)
			)
		end
	end
	push(out_path)
	run("magick", a, function(_, code)
		if code ~= 0 then
			if not keep_typing then fail("The picture could not be cut out.") end
			return
		end
		then_fn()
	end, { output = false })
end

local function finish(script: string, message: string)
	if not dir then return end
	local d = dir
	export(d .. "/out.png", function()
		run("sh", { "-c", 'd="$1"; ' .. script, "sh", d }, function(_, code)
			if code ~= 0 then
				fail("The picture could not be kept.")
				return
			end
			run("notify-send", { "-a", "Saturn", message }, function() say_quit() end)
		end, { output = false })
	end)
end

on("do_copy", function()
	finish('wl-copy --type image/png < "$d/out.png"', "Screenshot copied")
end)

on("do_save", function()
	finish(
		'f="$HOME/Pictures/Screenshots/screenshot_$(date +%F_%H-%M-%S).png"; mkdir -p "${f%/*}"; '
			.. 'cp "$d/out.png" "$f" && { wl-copy --type image/png < "$f"; true; }',
		"Screenshot saved and copied"
	)
end)

on("do_quit", say_quit)

---------------------------------------------------------------------------
-- Dragging the finished screenshot out into another app
---------------------------------------------------------------------------

local drag_gen = 0
drag_soon = function()
	drag_gen = drag_gen + 1
	local g = drag_gen
	fact.drag_ready = false
	after(350, function()
		if g ~= drag_gen or not dir or fact.phase ~= 2 or fact.sw < 2 or fact.sh < 2 then return end
		local d = dir
		local tmp = d .. "/drag-next.png"
		export(tmp, function()
			if g ~= drag_gen then return end
			local name = d .. "/drag/screenshot_" .. os.date("%Y-%m-%d_%H-%M-%S") .. ".png"
			run("sh", { "-c", 'mkdir -p "${2%/*}" && rm -f "${2%/*}"/*.png && mv "$1" "$2"', "sh", tmp, name }, function(_, code)
				if code ~= 0 or g ~= drag_gen then return end
				text.drag_path = name
				fact.drag_ready = true
			end)
		end, true)
	end)
end

for _, f in ipairs({ "sx", "sy", "sw", "sh", "phase" }) do
	on("fact:" .. f, drag_soon)
end

on("do_dropped", function()
	fact.phase = 0
	after(15000, say_quit)
end)

---------------------------------------------------------------------------
-- OCR copy text & auto-redact private info (tesseract)
---------------------------------------------------------------------------

local function read_text(how: string, fn: (string?, number) -> ())
	if not dir then
		fact.busy = 0
		return
	end
	local k, cx, cy = view()
	local geo = string.format(
		"%dx%d+%d+%d",
		math.max(1, math.floor(fact.sw * k + 0.5)),
		math.max(1, math.floor(fact.sh * k + 0.5)),
		math.floor(cx + 0.5),
		math.floor(cy + 0.5)
	)
	toast("Reading text…")
	run("sh", {
		"-c",
		'magick "$1" -crop "$2" +repage -colorspace Gray -resize 200% png:- | tesseract stdin stdout $3 2>/dev/null',
		"sh", dir .. "/shot.png", geo, how,
	}, function(out, code)
		fact.busy = 0
		fact.toast_on = false
		fn(code == 0 and out or nil, k)
	end)
end

on("do_ocr_copy", function()
	if not dir then fact.busy = 0 return end
	read_text("", function(out)
		if out == nil then
			toast("Could not read text (is tesseract installed?)", 3200)
			return
		end
		local s = trim((out or ""):gsub("\n\n+", "\n\n"))
		if s == "" then
			toast("No text found in selection", 2600)
			return
		end
		run("sh", { "-c", 'printf "%s" "$1" | wl-copy', "sh", s }, function()
			local first = s:gsub("%s+", " ")
			if #first > 80 then first = first:sub(1, 77) .. "..." end
			run("notify-send", { "-a", "Saturn", "Text copied", first }, function() say_quit() end)
		end, { output = false })
	end)
end)

local function private_word(w: string): boolean
	if w:find("[%w._%%+%-]+@[%w.%-]+%.%a%a+") then return true end
	local lw = w:lower()
	if lw:find("^https?://") or lw:find("^www%.") or lw:find("[%w%-]+%.%a%a+/") then return true end
	if w:find("%d+%.%d+%.%d+%.%d+") then return true end
	local _, digits = w:gsub("%d", "")
	return digits >= 6
end

on("do_hide", function()
	if not dir then fact.busy = 0 return end
	read_text("tsv", function(out, k)
		if out == nil then
			toast("Could not read text (is tesseract installed?)", 3200)
			return
		end
		local lines, order = {}, {}
		for row in (out or ""):gmatch("[^\n]+") do
			local c = {}
			for v in (row .. "\t"):gmatch("([^\t]*)\t") do c[#c + 1] = v end
			if c[1] == "5" and c[12] and trim(c[12]) ~= "" then
				local key = c[3] .. "." .. c[4] .. "." .. c[5]
				if not lines[key] then lines[key] = {}; order[#order + 1] = key end
				local t = lines[key]
				t[#t + 1] = { s = trim(c[12]), x = tonumber(c[7]), y = tonumber(c[8]), w = tonumber(c[9]), h = tonumber(c[10]) }
			end
		end
		local boxes = {}
		for _, key in ipairs(order) do
			local ws = lines[key]
			local hit = {}
			for i, w in ipairs(ws) do hit[i] = private_word(w.s) end
			local i = 1
			while i <= #ws do
				if ws[i].s:find("^[%d%(%)%+%-%.]+$") then
					local j, digits = i, 0
					while j <= #ws and ws[j].s:find("^[%d%(%)%+%-%.]+$") do
						local _, n = ws[j].s:gsub("%d", "")
						digits = digits + n
						j = j + 1
					end
					if digits >= 7 then
						for m = i, j - 1 do hit[m] = true end
					end
					i = math.max(j, i + 1)
				else
					i = i + 1
				end
			end
			local cur: any = nil
			for n, w in ipairs(ws) do
				if hit[n] then
					if cur then
						cur.x1 = w.x + w.w
						cur.y0 = math.min(cur.y0, w.y)
						cur.y1 = math.max(cur.y1, w.y + w.h)
					else
						cur = { x0 = w.x, y0 = w.y, x1 = w.x + w.w, y1 = w.y + w.h }
					end
				elseif cur then
					boxes[#boxes + 1] = cur
					cur = nil
				end
			end
			if cur then boxes[#boxes + 1] = cur end
		end
		if #boxes == 0 then
			toast("Nothing private found: no addresses, links or long numbers", 3200)
			return
		end
		local s = 1 / (2 * k)
		toast(string.format("Redacted %d %s  ·  Ctrl+Z to undo", #boxes, #boxes == 1 and "item" or "items"), 3200)
		change(function()
			for _, b in ipairs(boxes) do
				if #marks >= MAX_MARKS then break end
				marks[#marks + 1] = {
					k = REDACT, c = 0, w = 0,
					x0 = fact.sx + b.x0 * s - 4, y0 = fact.sy + b.y0 * s - 4,
					x1 = fact.sx + b.x1 * s + 4, y1 = fact.sy + b.y1 * s + 4,
				}
			end
		end)
	end)
end)

show()
capture()
