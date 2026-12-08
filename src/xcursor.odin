// Cursor images from the user's XCursor theme, for the VT backend (no host to draw one).
//
// An XCursor file (e.g. /usr/share/icons/Adwaita/cursors/left_ptr) holds the same cursor
// at several sizes: a header ("Xcur"), a table of contents of (type, nominal size,
// offset), and image chunks: width, height, hotspot, then premultiplied ARGB pixels, which
// is our texture format (B8G8R8A8 in memory) already. Themes inherit from others through
// "Inherits=" in their index.theme. Names differ between themes (the CSS names "pointer",
// "text" or the old X11 ones "hand2", "xterm"), so each shape lists both.
package wc

import "core:fmt"
import "core:log"
import "core:math"
import "core:os"
import "core:strconv"
import "core:strings"
import sdl "vendor:sdl3"

Cursor_Image :: struct {
	texture: Texture_Handle,
	size:    [2]f32,
	hot:     [2]f32,
	loaded:  bool,
}

@(private = "file")
cursor_cache: [sdl.SystemCursor]Cursor_Image

@(private = "file")
CURSOR_NAMES := [sdl.SystemCursor][]string {
	.DEFAULT     = {"default", "left_ptr", "arrow"},
	.TEXT        = {"text", "xterm", "ibeam"},
	.WAIT        = {"wait", "watch"},
	.CROSSHAIR   = {"crosshair", "cross"},
	.PROGRESS    = {"progress", "left_ptr_watch", "wait", "watch"},
	.NWSE_RESIZE = {"nwse-resize", "bottom_right_corner", "size_fdiag"},
	.NESW_RESIZE = {"nesw-resize", "bottom_left_corner", "size_bdiag"},
	.EW_RESIZE   = {"ew-resize", "sb_h_double_arrow", "col-resize"},
	.NS_RESIZE   = {"ns-resize", "sb_v_double_arrow", "row-resize"},
	.MOVE        = {"move", "fleur", "all-scroll", "grabbing"},
	.NOT_ALLOWED = {"not-allowed", "crossed_circle", "forbidden"},
	.POINTER     = {"pointer", "hand2", "hand1", "pointing_hand"},
	.NW_RESIZE   = {"nw-resize", "top_left_corner"},
	.N_RESIZE    = {"n-resize", "top_side"},
	.NE_RESIZE   = {"ne-resize", "top_right_corner"},
	.E_RESIZE    = {"e-resize", "right_side"},
	.SE_RESIZE   = {"se-resize", "bottom_right_corner"},
	.S_RESIZE    = {"s-resize", "bottom_side"},
	.SW_RESIZE   = {"sw-resize", "bottom_left_corner"},
	.W_RESIZE    = {"w-resize", "left_side"},
}

// The image for a shape (loaded the first time), falling back to the arrow, and to a
// drawn arrow if no theme has one.
xcursor_get :: proc(shape: sdl.SystemCursor) -> ^Cursor_Image {
	c := &cursor_cache[shape]
	if c.loaded do return c
	c.loaded = true
	size := 24
	if v, ok := strconv.parse_int(os.get_env("XCURSOR_SIZE", context.temp_allocator)); ok && v > 0 do size = v
	size = int(math.round(f32(size) * ui_scale()))
	theme := os.get_env("XCURSOR_THEME", context.temp_allocator)
	if theme == "" do theme = "default"
	for name in CURSOR_NAMES[shape] {
		data := theme_file(theme, name, 0)
		if data == nil && theme != "Adwaita" do data = theme_file("Adwaita", name, 0)
		if data != nil && parse(c, data, size) do return c
	}
	if shape != .DEFAULT {
		c^ = xcursor_get(.DEFAULT)^
		return c
	}
	log.warn("no XCursor theme found: drawing a plain arrow")
	drawn_arrow(c)
	return c

	// the chunk nearest the wanted size, as a texture
	parse :: proc(c: ^Cursor_Image, d: []u8, want: int) -> bool {
		u32_at :: proc(d: []u8, off: int) -> u32 {
			return u32((^u32le)(&d[off])^) if off + 4 <= len(d) else 0
		}
		if len(d) < 16 || string(d[:4]) != "Xcur" do return false
		header := int(u32_at(d, 4))
		ntoc := int(u32_at(d, 12))
		best_pos, best_diff := -1, max(int)
		for i in 0 ..< ntoc {
			e := header + i * 12
			if u32_at(d, e) != 0xfffd0002 do continue // an image
			diff := abs(int(u32_at(d, e + 4)) - want)
			if diff < best_diff do best_pos, best_diff = int(u32_at(d, e + 8)), diff
		}
		if best_pos < 0 do return false
		w, h := u32_at(d, best_pos + 16), u32_at(d, best_pos + 20)
		hx, hy := u32_at(d, best_pos + 24), u32_at(d, best_pos + 28)
		px := best_pos + int(u32_at(d, best_pos))
		if w == 0 || h == 0 || w > 512 || h > 512 || px + int(w * h * 4) > len(d) do return false
		c.texture = texture_create(w, h, opaque = false)
		texture_upload(c.texture, &d[px], int(w * 4), w, h)
		c.size = {f32(w), f32(h)}
		c.hot = {f32(hx), f32(hy)}
		return true
	}
}

@(private = "file")
icon_dirs :: proc() -> []string {
	if p := os.get_env("XCURSOR_PATH", context.temp_allocator); p != "" {
		return strings.split(p, ":", context.temp_allocator)
	}
	home := os.get_env("HOME", context.temp_allocator)
	dirs := make([]string, 4, context.temp_allocator)
	dirs[0] = fmt.tprintf("%s/.local/share/icons", home)
	dirs[1] = fmt.tprintf("%s/.icons", home)
	dirs[2] = "/usr/share/icons"
	dirs[3] = "/usr/share/pixmaps"
	return dirs
}

// <dir>/<theme>/cursors/<name>, else the same in the themes it inherits from.
@(private = "file")
theme_file :: proc(theme, name: string, depth: int) -> []u8 {
	if depth > 6 do return nil
	dirs := icon_dirs()
	for dir in dirs {
		if data, err := os.read_entire_file_from_path(fmt.tprintf("%s/%s/cursors/%s", dir, theme, name), context.temp_allocator); err == nil {
			return data
		}
	}
	for dir in dirs {
		index, err := os.read_entire_file_from_path(fmt.tprintf("%s/%s/index.theme", dir, theme), context.temp_allocator)
		if err != nil do continue
		for line in strings.split_lines(string(index), context.temp_allocator) {
			if !strings.has_prefix(line, "Inherits") do continue
			eq := strings.index_byte(line, '=')
			if eq < 0 do continue
			for parent in strings.split(line[eq + 1:], ",", context.temp_allocator) {
				p := strings.trim_space(parent)
				if p == "" || p == theme do continue
				if data := theme_file(p, name, depth + 1); data != nil do return data
			}
		}
	}
	return nil
}

// A classic arrow, white with a black outline, for systems without any cursor theme.
@(private = "file")
drawn_arrow :: proc(c: ^Cursor_Image) {
	ART := [?]string {
		"X           ",
		"XX          ",
		"X.X         ",
		"X..X        ",
		"X...X       ",
		"X....X      ",
		"X.....X     ",
		"X......X    ",
		"X.......X   ",
		"X........X  ",
		"X.....XXXXX ",
		"X..X..X     ",
		"X.X X..X    ",
		"XX  X..X    ",
		"X    X..X   ",
		"     X..X   ",
		"      XX    ",
	}
	S :: 2
	w, h := u32(len(ART[0]) * S), u32(len(ART) * S)
	pixels := make([]u32, w * h, context.temp_allocator)
	for row, y in ART {
		for ch, x in row {
			v: u32 = 0xff000000 if ch == 'X' else 0xffffffff if ch == '.' else 0
			for dy in 0 ..< S do for dx in 0 ..< S do pixels[u32(y * S + dy) * w + u32(x * S + dx)] = v
		}
	}
	c.texture = texture_create(w, h, opaque = false)
	texture_upload(c.texture, raw_data(pixels), int(w * 4), w, h)
	c.size = {f32(w), f32(h)}
	c.hot = {1, 1}
}
