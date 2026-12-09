// Windows on workspaces: tiling (dwindle and master layouts) by default, floating windows
// (dialogs, MOD+V, or a whole workspace in the floating layout), focus, and drawing.
//
// Each workspace is a full-screen desktop. Its windows are tiled over the output in
// output pixels. That "virtual screen" is also mapped onto the workspace's screen in the
// scene (a TV in the booth): when you fly
// to a workspace, the camera ends where the virtual screen exactly covers the output, and
// from then on the windows are drawn flat, in exact output pixels.
package wc

import "core:strings"

import "core:log"

import "core:fmt"
import "core:os"
import "wc:core"
import "core:math"
import "core:math/linalg"
import "core:slice"

// Does the tile float? Either on its own (MOD+V, dialogs) or because its workspace uses
// the floating layout.
tile_floats :: proc(s: ^Screen, t: ^Tile) -> bool {
	return t.floating || s.layout == .Floating
}

@(private = "file")
raise_clock: u64

@(private = "file")
sort_screen: ^Screen

// A window being moved or resized with the mouse.
Drag_Kind :: enum {
	None,
	Move,   // floating window follows the pointer
	Swap,   // tiled window follows the pointer; dropped on another tile, they swap
	Resize, // floating: its edges follow the pointer; tiled: the master split does
}

Drag :: struct {
	kind:        Drag_Kind,
	window:      Window,
	start_mouse: Vec2,
	start_rect:  [4]f32,
	start_ratio: f32,
	edges:       u32, // xdg resize edges: 1 top, 2 bottom, 4 left, 8 right
}

drag: Drag

// Which layer a tile is drawn (and picked) in: tiled < maximized < floating < fullscreen.
@(private)
tile_layer :: proc(s: ^Screen, t: ^Tile) -> int {
	if t.fullscreen do return 3
	if t.maximized do return 1
	if tile_floats(s, t) do return 2
	return 0
}

TILE_GAP_OUT :: 10 // round the tiling area, inside the bezel's opening (Hyprland's gaps_out: 10, 20 for one window)
TILE_GAP_IN  :: 12

// ---------------------------------------------------------------------------- windows

workspace_of :: proc(w: Window) -> (ws: ^Workspace, index: int) {
	for &wsp in scene.workspaces {
		for t, i in wsp.screen.tiles do if t.window == w do return &wsp, i
	}
	return nil, -1
}

ws_focused_window :: proc(ws: ^Workspace) -> Window {
	s := &ws.screen
	if len(s.tiles) == 0 do return {}
	return s.tiles[clamp(s.focused, 0, len(s.tiles) - 1)].window
}

ws_window_count :: proc(ws: ^Workspace) -> int {
	n := 0
	for t in ws.screen.tiles do if window_is_mapped(t.window) do n += 1
	return n
}

@(private = "file")
is_current :: proc(ws: ^Workspace) -> bool {
	return scene.current >= 0 && &scene.workspaces[scene.current] == ws
}

focus_tile :: proc(ws: ^Workspace, i: int, raise := true) {
	if len(ws.screen.tiles) == 0 do return
	ws.screen.focused = clamp(i, 0, len(ws.screen.tiles) - 1)
	if raise {
		raise_clock += 1
		ws.screen.tiles[ws.screen.focused].raised = raise_clock // to the top of its layer
	}
	if is_current(ws) do seat_focus_window(ws_focused_window(ws))
}

tile_add :: proc(ws: ^Workspace, w: Window, floating := false) {
	ws.screen.split_target = ws_focused_window(ws) // dwindle: the new window splits this one
	tile := Tile{window = w, fresh = true, floating = floating}
	if tile_floats(&ws.screen, &tile) {
		tile.float_rect = default_float_rect(w, ws)
		// No size of its own (min = max) to go by: the client picks one, like on a stacking
		// desktop, and the window is centred once it maps.
		h := window_hints(w)
		tile.natural = h.min_size == {} || h.min_size != h.max_size
	}
	append(&ws.screen.tiles, tile)
	focus_tile(ws, len(ws.screen.tiles) - 1)
	layout_tiles(&ws.screen, workspace_area(&ws.screen), tile_gap(&ws.screen))
	t := &ws.screen.tiles[len(ws.screen.tiles) - 1]
	t.configured = {} if t.natural else {i32(t.rect[2]), i32(t.rect[3])}
	t.sent_state = {t.fullscreen, tile_floats(&ws.screen, t)}
	window_set_state(w, t.sent_state[0], t.sent_state[1])
	window_configure(w, t.configured)
}

// A floating window that chose its own size has mapped: centre it at that size (cascaded
// so new windows do not hide each other).
@(private = "file")
tile_place_natural :: proc(ws: ^Workspace, t: ^Tile) {
	size := window_size(t.window)
	if !t.natural || size.x <= 0 || size.y <= 0 do return
	t.natural = false
	area := workspace_area(&ws.screen)
	w, h := min(f32(size.x), area[2]), min(f32(size.y), area[3])
	off := cascade_offset(ws, t)
	t.float_rect = {math.round(area[0] + (area[2] - w) * 0.5 + off), math.round(area[1] + (area[3] - h) * 0.5 + off), w, h}
	t.rect = t.float_rect
	t.anim = t.rect
	t.configured = {i32(w), i32(h)}
}

// Each floating window already on the workspace pushes a new one 32 px down and right.
@(private = "file")
cascade_offset :: proc(ws: ^Workspace, self: ^Tile) -> f32 {
	n := 0
	for &o in ws.screen.tiles do if &o != self && tile_floats(&ws.screen, &o) && !o.natural do n += 1
	return f32(n % 8) * 32
}

tile_remove :: proc(w: Window) {
	ws, i := workspace_of(w)
	if ws == nil do return
	delete(ws.screen.tiles[i].last_items)
	texture_release(ws.screen.tiles[i].snap)
	texture_release(ws.screen.tiles[i].mix)
	ordered_remove(&ws.screen.tiles, i)
	if ws.screen.focused >= i do ws.screen.focused = max(ws.screen.focused - 1, 0)
	if is_current(ws) do seat_focus_window(ws_focused_window(ws))
}

// Focuses a window (click to focus).
tiling_focus_window :: proc(w: Window) {
	ws, i := workspace_of(w)
	if ws == nil do return
	focus_tile(ws, i)
}

// Focus follows the mouse (the default; WC_FOCUS=click turns it off): the window under
// the pointer becomes the active one. It is not raised (a floating window comes to the
// front on click), and nothing changes while a button is held, a menu is open, or a
// window or a drag-and-drop is being dragged.
// Should a new window float rather than tile? Dialogs (they name a parent window), windows
// of a fixed size (min = max: a GTK window that cannot be resized), and password and
// authentication prompts. GTK only sends the size hints (and often the parent) with its
// first frame, after the initial commit where the tile is made, so this is asked again
// when the window first maps.
window_wants_float :: proc(w: Window) -> bool {
	h := window_hints(w)
	return h.parent != {} || (h.min_size != {} && h.min_size == h.max_size) || window_is_prompt(w)
}

// The keyring's unlock prompt (gcr-prompter, which Electron apps such as VSCodium and T3
// Code trigger at startup when the keyring is locked), pinentry (GnuPG), polkit agents,
// ssh askpass. They float, centred, and keep the keyboard until they close.
window_is_prompt :: proc(w: Window) -> bool {
	id := strings.to_lower(window_app_id(w), context.temp_allocator)
	for p in ([]string{"gcr-prompter", "gcr4-prompter", "pinentry", "polkit", "askpass", "systemprompter"}) {
		if strings.contains(id, p) do return true
	}
	return false
}

tiling_hover_window :: proc(w: Window) {
	@(static) mode := -1
	if mode < 0 do mode = 0 if os.get_env("WC_FOCUS", context.temp_allocator) == "click" else 1
	if mode == 0 || drag.kind != .None || comp.drag != nil do return
	if len(comp.seat.buttons) > 0 || len(comp.seat.popup_grabs) > 0 do return
	ws, i := workspace_of(w)
	if ws == nil || !is_current(ws) || i == ws.screen.focused do return
	// a password prompt keeps the keyboard: the pointer resting on the app behind it must not
	// send the password there
	if f := ws.screen.focused; f >= 0 && f < len(ws.screen.tiles) && ws.screen.tiles[f].prompt do return
	focus_tile(ws, i, raise = false)
}

@(private)
current_ws :: proc() -> ^Workspace {
	return &scene.workspaces[scene.current] if scene.current >= 0 && scene.current < len(scene.workspaces) else nil
}

// MOD+J / MOD+K: next / previous window.
tiling_cycle :: proc(step: int) {
	ws := current_ws()
	if ws == nil || len(ws.screen.tiles) == 0 do return
	n := len(ws.screen.tiles)
	focus_tile(ws, ((ws.screen.focused + step) % n + n) % n)
}

// The tile nearest to the focused one in a direction (dx, dy), or -1.
@(private = "file")
neighbour :: proc(ws: ^Workspace, dir: [2]f32) -> int {
	s := &ws.screen
	if len(s.tiles) < 2 do return -1
	f := s.tiles[s.focused].rect
	fc := Vec2{f[0] + f[2] * 0.5, f[1] + f[3] * 0.5}
	best, best_d := -1, max(f32)
	for t, i in s.tiles {
		if i == s.focused do continue
		c := Vec2{t.rect[0] + t.rect[2] * 0.5, t.rect[1] + t.rect[3] * 0.5}
		d := c - fc
		along := d.x * dir.x + d.y * dir.y
		if along <= 1 do continue
		across := abs(d.x * dir.y - d.y * dir.x)
		score := along + across * 2
		if score < best_d do best, best_d = i, score
	}
	return best
}

// MOD+arrows / MOD+H J K L: focus in a direction.
tiling_focus_dir :: proc(dir: [2]f32) {
	ws := current_ws()
	if ws == nil do return
	if i := neighbour(ws, dir); i >= 0 do focus_tile(ws, i)
}

// MOD+SHIFT+arrows: swap the focused window with its neighbour in a direction.
tiling_swap_dir :: proc(dir: [2]f32) {
	ws := current_ws()
	if ws == nil do return
	i := neighbour(ws, dir)
	if i < 0 do return
	s := &ws.screen
	dwindle_swap(s, s.tiles[i].window, s.tiles[s.focused].window)
	s.tiles[i], s.tiles[s.focused] = s.tiles[s.focused], s.tiles[i]
	focus_tile(ws, i)
}

// MOD+SHIFT+Enter: the focused window becomes the master (first) window.
tiling_promote :: proc() {
	ws := current_ws()
	if ws == nil || ws.screen.focused == 0 do return
	s := &ws.screen
	t := s.tiles[s.focused]
	if first := dwindle_first(s); first != {} do dwindle_swap(s, t.window, first)
	ordered_remove(&s.tiles, s.focused)
	inject_at(&s.tiles, 0, t)
	focus_tile(ws, 0)
}

// MOD+Space: dwindle -> master -> floating -> dwindle.
tiling_toggle_layout :: proc() {
	ws := current_ws()
	if ws == nil do return
	next := Layout_Kind((int(ws.screen.layout) + 1) % len(Layout_Kind))
	workspace_set_layout(ws, next)
	script_toast(fmt.tprintf("Layout: %s", core.LAYOUT_NAMES[next]), false)
}

// Switching to the floating layout leaves every window where it is; switching back tiles
// them again (windows floated on their own stay floating).
workspace_set_layout :: proc(ws: ^Workspace, layout: Layout_Kind) {
	s := &ws.screen
	if layout == .Floating && s.layout != .Floating {
		for &t in s.tiles do if !t.floating && !t.fullscreen && !t.maximized do t.float_rect = t.rect
	}
	s.layout = layout
}

// MOD+[ / MOD+]: shrink / grow the master (first split).
tiling_resize :: proc(delta: f32) {
	ws := current_ws()
	if ws == nil do return
	ws.screen.ratio = clamp(ws.screen.ratio + delta, 0.2, 0.8)
}

// MOD+SHIFT+1..9: send the focused window to workspace n (0-based). It slides off its
// screen towards the TV it is going to, the camera makes its usual trip there, and the
// window slides onto the new screen from the other side as the camera arrives.
tiling_send_to :: proc(n: int) {
	ws := current_ws()
	if ws == nil || len(ws.screen.tiles) == 0 do return
	// read before workspace_create: appending may move scene.workspaces (and `ws`)
	w := ws_focused_window(ws)
	from := scene.current
	for n >= len(scene.workspaces) && workspace_create() >= 0 {}
	if n < 0 || n >= len(scene.workspaces) || n == from do return
	src := &scene.workspaces[from].screen
	dst := &scene.workspaces[n].screen
	// which way the other TV is, in the source desktop's terms (y down)
	d := dst.pos - src.pos
	dir := linalg.normalize0(Vec2{linalg.dot(d, src.right), -linalg.dot(d, src.up)})
	if dir == {} do dir = {1, 0}
	if _, ti := workspace_of(w); ti >= 0 {
		tile := &src.tiles[ti]
		ds := desk_size(src)
		g := Ghost{window = w, rect = tile.anim, size = tile.last_size, focus = tile.focus, slide = dir * (ds.x + ds.y), time = SEND_SLIDE_TIME}
		g.items = make([dynamic]Surface_Item)
		for it in tile.last_items {
			if texture_get(it.texture) == nil do continue
			texture_retain(it.texture)
			append(&g.items, it)
		}
		if len(g.items) > 0 do append(&src.ghosts, g)
		else do delete(g.items)
	}
	tile_remove(w)
	dd := desk_size(dst)
	if len(dst.tiles) > 0 do dst.split_target = dst.tiles[clamp(dst.focused, 0, len(dst.tiles) - 1)].window
	append(&dst.tiles, Tile{window = w, fresh = true, enter = -dir * (dd.x + dd.y)})
	dst.focused = len(dst.tiles) - 1
	scene_go_to(n)
	if scene.camera.flying do dst.tiles[dst.focused].hold = scene.camera.duration * 0.7
}

scene_handle_window_events :: proc() {
	for ev in comp.events {
		switch ev.kind {
		case .Created:
			// A window that unmapped and maps again redoes the initial commit, which sends
			// Created again: it keeps its tile.
			if ws, _ := workspace_of(ev.window); ws != nil do continue
			target := -1
			n, script_float := script_on_window_open(window_app_id(ev.window), window_title(ev.window))
			if n >= 1 {
				for n > len(scene.workspaces) && workspace_create() >= 0 {}
				if n <= len(scene.workspaces) do target = n - 1
			}
			if target < 0 && scene.current >= 0 do target = scene.current
			if target < 0 {
				for ws, i in scene.workspaces {
					if len(ws.screen.tiles) == 0 { target = i; break }
				}
			}
			if target < 0 do target = 0
			// dialogs (a parent) and fixed-size windows float, and whatever the script says
			h := window_hints(ev.window)
			float := window_wants_float(ev.window) || script_float
			log.debugf("window created: app_id %q title %q parent %v min %v max %v -> %s", window_app_id(ev.window), window_title(ev.window), h.parent != {}, h.min_size, h.max_size, "float" if float else "tile")
			tile_add(&scene.workspaces[target], ev.window, float)
			if target != scene.current do scene_go_to(target)
		case .Mapped:
			if ws, i := workspace_of(ev.window); ws != nil {
				t := &ws.screen.tiles[i]
				if !t.mapped {
					t.mapped = true
					t.prompt = window_is_prompt(ev.window)
					// its first frame: the hints GTK sends only now (fixed size, a parent) can
					// make it float, centred at the size it drew
					if !t.floating && window_wants_float(ev.window) {
						t.floating, t.natural = true, true
						t.float_rect = default_float_rect(ev.window, ws)
					}
					if t.prompt do focus_tile(ws, i) // on top, with the keyboard
				}
				tile_place_natural(ws, t)
			}
			if ws, i := workspace_of(ev.window); ws != nil && i == ws.screen.focused && is_current(ws) {
				seat_focus_window(ev.window)
			}
		case .Unmapped:
		case .Destroyed:
			if drag.window == ev.window do drag = {}
			tile_remove(ev.window)
		case .Title_Changed:
		case .Request_Fullscreen:
			if ws, i := workspace_of(ev.window); ws != nil do ws.screen.tiles[i].fullscreen = window_hints(ev.window).want_fullscreen
		case .Request_Maximize:
			// A window asks to be maximized. An app restoring the state it was closed in does
			// that on its own (Electron apps such as VSCodium and T3 Code reopen maximized, and
			// those that need the keyring do it only once you have typed its password), which on
			// a tiling desktop covers the other windows instead of taking a tile. So a request
			// counts only right after a click in that window: its maximize button, a
			// double-click on its title bar. MOD+Shift+F maximizes anything; leaving maximized
			// is always allowed.
			if ws, i := workspace_of(ev.window); ws != nil {
				t := &ws.screen.tiles[i]
				want := window_hints(ev.window).want_maximized
				clicked := comp.seat.press_window == ev.window && time_ns() - comp.seat.press_ns < 1_500_000_000
				if want && !clicked {
					log.debugf("ignoring %q's maximize request (not right after a click in it)", window_app_id(ev.window))
				} else {
					t.maximized = want
				}
			}
		case .Request_Move:
			if len(comp.seat.buttons) > 0 do tiling_begin_drag(ev.window, false)
		case .Request_Activate:
			if ws, i := workspace_of(ev.window); ws != nil {
				for &w, wi in scene.workspaces {
					if &w == ws && wi != scene.current do scene_go_to(wi)
				}
				focus_tile(ws, i)
			}
		case .Request_Resize:
			if len(comp.seat.buttons) > 0 do tiling_begin_drag(ev.window, true, window_hints(ev.window).resize_edges)
		}
	}
	clear(&comp.events)
}

// ---------------------------------------------------------------------------- picking

// The window under output pixel `mouse` on the docked workspace, and the pixel on it.
// Only the docked workspace takes pointer input; from afar a click flies you there.
scene_pick_window :: proc(ray: Ray) -> (w: Window, px: [2]f64, t: f32, ok: bool) {
	_ = ray
	ws := current_ws()
	if ws == nil || !camera_settled() || ws.screen.power < 0.5 do return {}, {}, 0, false
	m := desk_mouse()
	s := &ws.screen
	if grab, grabbed := seat_grab_window(); grabbed {
		for &tile in s.tiles {
			if tile.window == grab {
				o := tile_origin(&tile)
				return grab, {f64(m.x - o.x), f64(m.y - o.y)}, 0, true
			}
		}
		return {}, {}, 0, false
	}
	order := draw_order(s)
	for k := len(order) - 1; k >= 0; k -= 1 {
		tile := &s.tiles[order[k]]
		if !window_is_mapped(tile.window) do continue
		o := tile_origin(tile)
		p := [2]f64{f64(m.x - o.x), f64(m.y - o.y)}
		items := make([dynamic]Surface_Item, context.temp_allocator)
		window_items(tile.window, &items)
		for it in items {
			if p.x >= f64(it.rect.x) && p.y >= f64(it.rect.y) && p.x < f64(it.rect.x + it.rect.z) && p.y < f64(it.rect.y + it.rect.w) {
				return tile.window, p, 0, true
			}
		}
	}
	return {}, {}, 0, false
}

@(private)
tile_origin :: proc(t: ^Tile) -> Vec2 {
	return {math.round(t.anim[0]), math.round(t.anim[1])}
}

// Tiles in drawing order: by layer (tiled, maximized, floating, fullscreen), and within
// a layer by when each was last focused, so a clicked window comes to the front (and the
// focused one's popups land on top).
@(private)
draw_order :: proc(s: ^Screen) -> []int {
	order := make([dynamic]int, len(s.tiles), context.temp_allocator)
	for i in 0 ..< len(s.tiles) do order[i] = i
	sort_screen = s // Odin procedures do not capture: the comparison reads it from here
	slice.stable_sort_by(order[:], proc(a, b: int) -> bool {
		s := sort_screen
		la, lb := tile_layer(s, &s.tiles[a]), tile_layer(s, &s.tiles[b])
		if la != lb do return la < lb
		return s.tiles[a].raised < s.tiles[b].raised
	})
	return order[:]
}

// True when the docked workspace shows a fullscreen window (the bar hides).
workspace_fullscreen :: proc(ws: ^Workspace) -> bool {
	for t in ws.screen.tiles do if t.fullscreen && window_is_mapped(t.window) do return true
	return false
}

// ---------------------------------------------------------------------------- states

@(private = "file")
focused_tile :: proc() -> ^Tile {
	ws := current_ws()
	if ws == nil || len(ws.screen.tiles) == 0 do return nil
	return &ws.screen.tiles[clamp(ws.screen.focused, 0, len(ws.screen.tiles) - 1)]
}

// A floating window's default spot: centred (cascaded), its own preferred size if it has one.
@(private = "file")
default_float_rect :: proc(w: Window, ws: ^Workspace) -> [4]f32 {
	area := workspace_area(&ws.screen)
	h := window_hints(w)
	size := Vec2{area[2] * 0.6, area[3] * 0.6}
	if cur := window_size(w); cur.x > 0 && cur.y > 0 do size = {f32(cur.x), f32(cur.y)}
	if h.min_size.x > 0 do size.x = max(size.x, f32(h.min_size.x))
	if h.min_size.y > 0 do size.y = max(size.y, f32(h.min_size.y))
	if h.max_size.x > 0 do size.x = min(size.x, f32(h.max_size.x))
	if h.max_size.y > 0 do size.y = min(size.y, f32(h.max_size.y))
	off := cascade_offset(ws, nil)
	return {math.round(area[0] + (area[2] - size.x) * 0.5 + off), math.round(area[1] + (area[3] - size.y) * 0.5 + off), size.x, size.y}
}

// MOD+F: fullscreen; MOD+SHIFT+F: maximize; MOD+V: float / tile.
tiling_toggle_fullscreen :: proc() {
	if t := focused_tile(); t != nil do t.fullscreen = !t.fullscreen
}

tiling_toggle_maximize :: proc() {
	if t := focused_tile(); t != nil do t.maximized = !t.maximized
}

tiling_toggle_floating :: proc() {
	ws := current_ws()
	t := focused_tile()
	if t == nil do return
	if ws.screen.layout == .Floating {
		script_toast("Floating layout: MOD+Space to tile again", false)
		return
	}
	t.floating = !t.floating
	if t.floating do t.float_rect = default_float_rect(t.window, ws)
}

// ---------------------------------------------------------------------------- mouse drags

// Starts moving or resizing the window under the pointer (MOD+drag), or the one a client
// asked to move/resize. Returns false if there is nothing to drag.
tiling_begin_drag :: proc(w: Window, resize: bool, edges: u32 = 0) -> bool {
	ws, i := workspace_of(w)
	if ws == nil || !is_current(ws) || !camera_settled() do return false
	t := &ws.screen.tiles[i]
	if t.fullscreen do return false
	focus_tile(ws, i)
	m := desk_mouse()
	d := Drag{window = w, start_mouse = m, start_rect = t.rect, start_ratio = ws.screen.ratio, edges = edges}
	floats := tile_floats(&ws.screen, t)
	switch {
	case resize: d.kind = .Resize
	case floats: d.kind = .Move
	case:        d.kind = .Swap
	}
	if d.kind == .Resize && floats && d.edges == 0 {
		// MOD+right drag: grab the nearest corner
		cx, cy := t.rect[0] + t.rect[2] * 0.5, t.rect[1] + t.rect[3] * 0.5
		d.edges = (8 if m.x > cx else 4) | (2 if m.y > cy else 1)
	}
	drag = d
	return true
}

tiling_drag_motion :: proc() {
	if drag.kind == .None do return
	ws, i := workspace_of(drag.window)
	if ws == nil {
		drag = {}
		return
	}
	t := &ws.screen.tiles[i]
	delta := desk_mouse() - drag.start_mouse
	r := drag.start_rect
	switch drag.kind {
	case .None:
	case .Move:
		t.float_rect = {math.round(r[0] + delta.x), math.round(r[1] + delta.y), r[2], r[3]}
	case .Swap:
		t.drag_offset = delta
	case .Resize:
		if !tile_floats(&ws.screen, t) {
			area := workspace_area(&ws.screen)
			ws.screen.ratio = clamp(drag.start_ratio + delta.x / max(area[2], 1), 0.2, 0.8)
			return
		}
		MIN :: 120
		x0, y0, x1, y1 := r[0], r[1], r[0] + r[2], r[1] + r[3]
		if drag.edges & 4 != 0 do x0 = min(r[0] + delta.x, x1 - MIN)
		if drag.edges & 8 != 0 do x1 = max(r[0] + r[2] + delta.x, x0 + MIN)
		if drag.edges & 1 != 0 do y0 = min(r[1] + delta.y, y1 - MIN)
		if drag.edges & 2 != 0 do y1 = max(r[1] + r[3] + delta.y, y0 + MIN)
		t.float_rect = {math.round(x0), math.round(y0), math.round(x1 - x0), math.round(y1 - y0)}
	}
}

tiling_end_drag :: proc() {
	if drag.kind == .Swap {
		// dropped onto another tiled window: swap them
		if ws, i := workspace_of(drag.window); ws != nil {
			s := &ws.screen
			s.tiles[i].drag_offset = {}
			m := desk_mouse()
			for &o, j in s.tiles {
				if j == i || tile_layer(s, &o) != 0 do continue
				if m.x >= o.rect[0] && m.y >= o.rect[1] && m.x < o.rect[0] + o.rect[2] && m.y < o.rect[1] + o.rect[3] {
					s.tiles[i].anim, o.anim = o.anim, s.tiles[i].anim
					dwindle_swap(s, s.tiles[i].window, o.window)
					s.tiles[i], s.tiles[j] = s.tiles[j], s.tiles[i]
					focus_tile(ws, j)
					break
				}
			}
		}
	}
	drag = {}
}

tiling_dragging :: proc() -> bool { return drag.kind != .None }

