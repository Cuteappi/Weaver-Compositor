// Windows on workspaces: tiling (dwindle and master layouts) by default, floating windows
// (dialogs, MOD+V, or a whole workspace in the floating layout), focus, and drawing.
//
// Each workspace is a full-screen desktop. Its windows are tiled over the output in
// output pixels. That "virtual screen" is also mapped onto the workspace's screen in the
// scene (a TV in the booth): when you fly
// to a workspace, the camera ends where the virtual screen exactly covers the output, and
// from then on the windows are drawn flat, in exact output pixels.
package wc

import "core:fmt"
import "core:log"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:slice"

Layout_Kind :: enum {
	Dwindle, // each new window splits the last one, alternating with the free space's shape
	Master,  // one big window on the left, the rest stacked on the right
	Floating, // nothing is tiled: every window floats where you put it (MOD+drag)
}

LAYOUT_NAMES := [Layout_Kind]string{.Dwindle = "dwindle", .Master = "master", .Floating = "floating"}

Tile :: struct {
	window:     Window,
	rect:       [4]f32, // target rect in output pixels (x, y, w, h)
	anim:       [4]f32, // where it is drawn (slides towards rect)
	configured: [2]i32, // last size sent to the client
	fresh:      bool,   // just added: snap instead of sliding
	appear:     f32,    // 0..1 through the open animation
	focus:      f32,    // animated focus (border glow)
	last_items: [dynamic]Surface_Item, // what was drawn last frame (the close animation's picture)
	last_size:  [2]i32,
	// window states
	floating:   bool,
	maximized:  bool,  // covers the tiling area, above the tiles
	fullscreen: bool,  // covers the whole output, bar included
	float_rect: [4]f32,
	drag_offset: Vec2, // follows the pointer while being dragged onto another tile
	sent_state: [2]bool, // fullscreen, floating as last told to the client
	raised:     u64,     // when it was last focused: floating windows stack by it
	hold:       f32,     // seconds still to wait before it slides in (sent from another workspace)
	enter:      Vec2,    // where it slides in from: an offset off the screen's edge (px)
	natural:    bool,    // floating at the size the client picks: placed once it maps
}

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
@(private = "file")
tile_layer :: proc(s: ^Screen, t: ^Tile) -> int {
	if t.fullscreen do return 3
	if t.maximized do return 1
	if tile_floats(s, t) do return 2
	return 0
}

TILE_GAP_OUT :: 10 // round the tiling area, inside the bezel's opening (Hyprland's gaps_out: 10, 20 for one window)
TILE_GAP_IN  :: 12

// ---------------------------------------------------------------------------- geometry

// Every workspace is a desktop of its own size, in "desktop pixels". It is mapped onto the
// workspace's screen in the scene: the TV's glass. Docked, the camera faces the screen so that the desktop lands on a rectangle of
// output pixels, the picture, exactly; the windows are then drawn flat into the tube image,
// one texel per desktop pixel, and the CRT pass shows it there (shaders/crt.slang).
//
// In the booth the docked camera stands back far enough to keep a strip of the TV's real
// frame in view above and below the glass: its bulbs, clock, display and knobs (booth.odin
// draw_monitor) are how you see and change the workspace's state. The desktop is the
// glass, so it has the tube's own shape. On a CRT workspace one desktop pixel can be a
// block of `dot` x `dot` output pixels, so the phosphor stripes and scanlines show the
// way they did on a real set.

// The UI scale (1 at 1080p).
ui_scale :: proc() -> f32 {
	return clamp(f32(scene.output.y) / 1080, 0.85, 1.6)
}

// Output pixels per desktop pixel: 1, or the CRT's pixel size.
screen_dot :: proc(s: ^Screen) -> f32 {
	return f32(clamp(s.dot, 1, MAX_DOT)) if s.effect == .CRT else 1
}

// World size of a workspace's screen (the TV's glass).
screen_size :: proc(s: ^Screen) -> Vec2 {
	return {s.height * s.aspect, s.height}
}

// The docked camera: how far it stands from the phosphor's apex, and where it aims,
// sideways and up from the glass's centre (m). It frames the TV's control bar on the left,
// the strip of bulbs on top and the glass, as big as they fit the output; the chin below
// stays out of view. The frame stands a little proud of the glass, nearer the camera, so
// it is measured at its own depth. The aim is snapped to whole output pixels, so the
// picture's centre still lands on the pixel grid.
dock_frame :: proc(s: ^Screen) -> (dist: f32, aim: Vec2) {
	g := screen_size(s)
	W, H := max(f32(scene.output.x), 1), max(f32(scene.output.y), 1)
	t := math.tan(f32(FOV_Y) * 0.5)
	left, right, top, bottom := tv_dock_frame(g.x, g.y)
	half := Vec2{(left + right) * 0.5, (top + bottom) * 0.5}
	aim = {(right - left) * 0.5, (top - bottom) * 0.5}
	d_face := max(half.y / t, half.x / (t * W / H))
	dist = d_face + TV_FACE_Z - screen_z(s)
	// and the bezel's whole opening must be on the output (the picture runs on under the
	// bezel, so that part may be cut off)
	op := (g + tv_lip(g.y) * 1.2) * 0.5
	front := f32(0.010) - screen_z(s)
	dist = max(dist, (op.x + abs(aim.x)) / (t * W / H) * 1.002 + front, (op.y + abs(aim.y)) / t * 1.002 + front)
	mpp := 2 * t * dist / H
	aim = {math.round(aim.x / mpp), math.round(aim.y / mpp)} * mpp
	return
}

// Metres per output pixel on the screen at the docked pose (at the phosphor's apex).
@(private = "file")
dock_mpp :: proc(s: ^Screen) -> f32 {
	dist, _ := dock_frame(s)
	return 2 * math.tan(f32(FOV_Y) * 0.5) * dist / max(f32(scene.output.y), 1)
}

// A workspace's desktop size (desktop pixels).
desk_size :: proc(s: ^Screen) -> Vec2 {
	d := screen_dot(s)
	// the phosphor: the glass and a little more, tucked under the bezel's lip, so the
	// picture fills every bit of glass you can see
	g := phosphor_size(s) / dock_mpp(s)
	return {math.floor(g.x / d), math.floor(g.y / d)}
}

// Where the docked desktop's picture sits on the output (output pixels: x, y, w, h):
// desk_size * dot, centred where the docked camera sees the glass's centre (it aims a
// little left and up of it, see dock_frame). Exact at the centre; the curved glass's
// edges fall a little inside it.
picture_rect :: proc(s: ^Screen) -> [4]f32 {
	d := screen_dot(s)
	ds := desk_size(s)
	w, h := ds.x * d, ds.y * d
	_, aim := dock_frame(s)
	mpp := dock_mpp(s)
	cx := f32(scene.output.x) * 0.5 - math.round(aim.x / mpp)
	cy := f32(scene.output.y) * 0.5 + math.round(aim.y / mpp)
	return {math.floor(cx - w * 0.5), math.floor(cy - h * 0.5), w, h}
}

// The radius of the picture's rounded corners (output pixels): the glass's own corners
// (booth.slang monitor_fx rounds the glass by the same fraction of its height).
picture_corner :: proc(s: ^Screen) -> f32 {
	return picture_rect(s)[3] * screen_corner(s)
}

GLASS_CORNER :: 0.045

// Output pixel -> desktop pixel on a workspace: the camera's ray through the pixel, onto
// the curved screen. The picture is painted on that surface, so its curve is the glass's
// own, seen in perspective, and a click lands on the pixel drawn under it.
desk_point :: proc(s: ^Screen, p: Vec2) -> Vec2 {
	uv, _ := screen_uv(s, camera_ray(p.x, p.y))
	return uv * desk_size(s)
}

// Is output pixel p on a workspace's screen?
on_picture :: proc(s: ^Screen, p: Vec2) -> bool {
	ray := camera_ray(p.x, p.y)
	if _, ok := screen_uv(s, ray); !ok do return false
	// the phosphor runs on under the bezel (phosphor_scale), so a hit on it is only the
	// picture if the ray got through the opening: past its front edge, 1 cm in front of
	// the screen's plane (booth.odin build_monitor), and not onto the frame round it
	o := ray.origin - s.pos
	dz := linalg.dot(ray.dir, s.normal)
	if abs(dz) < 1e-6 do return false
	t := (0.010 - linalg.dot(o, s.normal)) / dz
	x := linalg.dot(o, s.right) + linalg.dot(ray.dir, s.right) * t
	y := linalg.dot(o, s.up) + linalg.dot(ray.dir, s.up) * t
	half := opening_size(s) * 0.5
	return abs(x) <= half.x && abs(y) <= half.y
}

// The pointer in desktop pixels on the current workspace (output pixels in the overview).
desk_mouse :: proc() -> Vec2 {
	if ws := current_ws(); ws != nil do return desk_point(&ws.screen, input.mouse)
	return input.mouse
}

tile_gap :: proc(s: ^Screen) -> f32 {
	return math.max(math.round(TILE_GAP_IN * ui_scale() / screen_dot(s)), 2)
}

// The tiling area of a workspace (desktop pixels): inside a gap, minus the space
// layer-shell bars reserve (exclusive zones, in output pixels at the
// output's edges, so only the part reaching into the picture counts).
workspace_area :: proc(s: ^Screen) -> [4]f32 {
	d := screen_dot(s)
	ds := desk_size(s)
	r := picture_rect(s)
	W, H := f32(scene.output.x), f32(scene.output.y)
	inset := [4]f32{r[1], W - r[0] - r[2], H - r[1] - r[3], r[0]} // top, right, bottom, left
	// what of the picture the bezel covers, seen from the docked camera: windows (and their
	// borders) stay inside the opening
	cover := bezel_cover(s) * d // (desktop pixels; ex below divides by d)
	// keep windows clear of the tube's rounded corners: a corner of radius r cuts about
	// 0.3 r into the diagonal
	go := math.max(math.round(max(TILE_GAP_OUT * ui_scale(), picture_corner(s) * 0.15) / d), 3)
	ex: [4]f32
	for k in 0 ..< 4 {
		bar := f32(comp.exclusive[k]) - max(inset[k], 0) if comp.exclusive[k] > 0 else 0 // a layer-shell bar reaching into the picture
		ex[k] = (max(bar, 0) + cover[k]) / d
	}
	top := go + ex[0]
	// huge exclusive zones (a hostile or confused layer client) still leave a sliver
	w := max(ds.x - 2 * go - ex[1] - ex[3], 1)
	h := max(ds.y - top - go - ex[2], 1)
	return {go + ex[3], top, w, h}
}

// Where text drawn into a screen's picture can go (desktop pixels: x, y, w, h): what the
// bezel leaves visible from the docked camera (visible_area), less a margin that also keeps
// clear of the tube's rounded corners. Fixed fractions of the desktop put text half under the
// frame: the picture runs on under the bezel's lip.
screen_text_area :: proc(s: ^Screen) -> [4]f32 {
	va := visible_area(s)
	D := desk_size(s)
	m := max(D.y * 0.035, picture_corner(s) * 0.35 / max(screen_dot(s), 1e-3))
	return {va[0] + m, va[1] + m, max(va[2] - 2 * m, 1), max(va[3] - 2 * m, 1)}
}

// The part of a workspace's desktop you can see through the bezel (desktop pixels): a
// fullscreen window fills exactly this, so none of it is hidden behind the frame.
visible_area :: proc(s: ^Screen) -> [4]f32 {
	d := screen_dot(s)
	ds := desk_size(s)
	_ = d
	c := bezel_cover(s) // the part the bezel hides
	l, t := math.ceil(c[3]), math.ceil(c[0])
	return {l, t, max(ds.x - l - math.ceil(c[1]), 1), max(ds.y - t - math.ceil(c[2]), 1)}
}

// The bezel's opening as the docked camera sees it, in output pixels (x, y, w, h): the
// front edge of the TV's opening (booth.odin build_monitor: lip * 0.6 out from the glass,
// at the face's depth), projected. Inside it the picture is visible; outside, behind the
// bezel.
dock_debug :: proc(s: ^Screen) {
	log.infof("dock: picture %v opening %v area %v desk %v dot %v phosphor_scale %v", picture_rect(s), opening_rect(s), workspace_area(s), desk_size(s), screen_dot(s), phosphor_scale(s))
}

opening_rect :: proc(s: ^Screen) -> [4]f32 {
	g := screen_size(s)
	lip := tv_lip(g.y)
	dist, aim := dock_frame(s)
	W, H := f32(scene.output.x), f32(scene.output.y)
	f := H * 0.5 / math.tan(f32(FOV_Y) * 0.5)
	depth := dist - (0.010 - screen_z(s)) // the opening's edge is 1 cm in front of the screen plane
	_ = lip
	op := opening_size(s) * 0.5
	hx, hy := op.x, op.y
	x0 := W * 0.5 + (-hx - aim.x) * f / depth
	x1 := W * 0.5 + (hx - aim.x) * f / depth
	y0 := H * 0.5 - (hy - aim.y) * f / depth
	y1 := H * 0.5 - (-hy - aim.y) * f / depth
	return {x0, y0, x1 - x0, y1 - y0}
}

// Camera distance from the screen at the docked pose.
dock_distance :: proc(s: ^Screen) -> f32 {
	dist, _ := dock_frame(s)
	return dist
}

// Metres per desktop pixel on the screen.
screen_scale :: proc(s: ^Screen) -> f32 {
	return dock_mpp(s) * screen_dot(s)
}

// Half extents (m) of the desktop on the screen (what is visible when docked).
screen_view_half :: proc(s: ^Screen) -> Vec2 {
	return desk_size(s) * screen_scale(s) * 0.5
}

@(private = "file")
split :: proc(r: [4]f32, ratio: f32, vertical: bool, gap: f32) -> (a, b: [4]f32) {
	// Never below one pixel: deep dwindle stacks or a tiny area must not reach clients as
	// zero ("pick your own size") or negative sizes.
	if vertical { // side by side
		w := max((r[2] - gap) * ratio, 1)
		return {r[0], r[1], w, r[3]}, {r[0] + w + gap, r[1], max(r[2] - w - gap, 1), r[3]}
	}
	h := max((r[3] - gap) * ratio, 1)
	return {r[0], r[1], r[2], h}, {r[0], r[1] + h + gap, r[2], max(r[3] - h - gap, 1)}
}

// Places a workspace's tiles in `area`.
layout_tiles :: proc(s: ^Screen, area: [4]f32, gap: f32) {
	// floating, maximized and fullscreen windows sit outside the layout
	tiled := make([dynamic]int, context.temp_allocator)
	for &t, i in s.tiles {
		switch {
		case t.fullscreen: t.rect = visible_area(s) // the whole picture you can see, edge to edge
		case t.maximized:  t.rect = area
		case tile_floats(s, &t): t.rect = t.float_rect
		case:              append(&tiled, i)
		}
	}
	n := len(tiled)
	if n == 0 do return
	switch s.layout {
	case .Floating: // every tile floated above
	case .Dwindle:
		r := area
		for i in 0 ..< n {
			if i == n - 1 {
				s.tiles[tiled[i]].rect = r
				break
			}
			a, b := split(r, s.ratio if i == 0 else 0.5, r[2] >= r[3], gap)
			s.tiles[tiled[i]].rect = a
			r = b
		}
	case .Master:
		if n == 1 {
			s.tiles[tiled[0]].rect = area
			return
		}
		// the master on the left, the others stacked in a column on the right
		m, stack := split(area, s.ratio, true, gap)
		s.tiles[tiled[0]].rect = m
		k := n - 1
		for i in 0 ..< k {
			h := max((stack[3] - gap * f32(k - 1)) / f32(k), 1)
			s.tiles[tiled[1 + i]].rect = {stack[0], stack[1] + f32(i) * (h + gap), stack[2], h}
		}
	}
}

// Lays out every workspace, tells clients their new sizes, and slides tiles into place.
tiling_update :: proc(dt: f32) {
	for &ws in scene.workspaces {
		s := &ws.screen
		layout_tiles(s, workspace_area(s), tile_gap(s))
		for &t in s.tiles {
			size := [2]i32{max(i32(t.rect[2]), 1), max(i32(t.rect[3]), 1)}
			if t.natural do size = {} // the client picks its size (placed when it maps)
			state := [2]bool{t.fullscreen, tile_floats(s, &t)}
			if (size != t.configured || state != t.sent_state) && window_alive(t.window) {
				window_set_state(t.window, state[0], state[1])
				window_configure(t.window, size)
				t.configured = size
				t.sent_state = state
			}
			if t.enter != {} {
				// arriving from another workspace: wait off the screen's edge, then slide in
				// (no grow animation: it is already open)
				t.fresh = false
				if t.hold > 0 {
					t.hold -= dt
					t.anim = {t.rect[0] + t.enter.x, t.rect[1] + t.enter.y, t.rect[2], t.rect[3]}
				} else {
					t.enter = {}
					t.appear = 1
				}
			} else if t.fresh {
				t.anim = t.rect
				t.fresh = false
			} else if drag.kind != .None && drag.window == t.window {
				// held by the pointer: no easing
				t.anim = {t.rect[0] + t.drag_offset.x, t.rect[1] + t.drag_offset.y, t.rect[2], t.rect[3]}
			} else {
				for k in 0 ..< 4 do t.anim[k] = damp(t.anim[k], t.rect[k], 16, dt)
			}
			if t.enter != {} {
				t.appear = 0 // hidden until it slides in
			} else if t.appear < 1 || !window_is_mapped(t.window) {
				t.appear = min(t.appear + dt / OPEN_TIME, 1) if window_is_mapped(t.window) else 0
			}
		}
		for &t, i in s.tiles do t.focus = damp(t.focus, 1 if i == s.focused else 0, 14, dt)
		ghosts_update(s, dt)
	}
}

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
tiling_hover_window :: proc(w: Window) {
	@(static) mode := -1
	if mode < 0 do mode = 0 if os.get_env("WC_FOCUS", context.temp_allocator) == "click" else 1
	if mode == 0 || drag.kind != .None || comp.drag != nil do return
	if len(comp.seat.buttons) > 0 || len(comp.seat.popup_grabs) > 0 do return
	ws, i := workspace_of(w)
	if ws == nil || !is_current(ws) || i == ws.screen.focused do return
	focus_tile(ws, i, raise = false)
}

@(private = "file")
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
	s.tiles[i], s.tiles[s.focused] = s.tiles[s.focused], s.tiles[i]
	focus_tile(ws, i)
}

// MOD+SHIFT+Enter: the focused window becomes the master (first) window.
tiling_promote :: proc() {
	ws := current_ws()
	if ws == nil || ws.screen.focused == 0 do return
	s := &ws.screen
	t := s.tiles[s.focused]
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
	script_toast(fmt.tprintf("Layout: %s", LAYOUT_NAMES[next]), false)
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
			float := h.parent != {} || (h.min_size != {} && h.min_size == h.max_size) || script_float
			tile_add(&scene.workspaces[target], ev.window, float)
			if target != scene.current do scene_go_to(target)
		case .Mapped:
			if ws, i := workspace_of(ev.window); ws != nil do tile_place_natural(ws, &ws.screen.tiles[i])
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
			if ws, i := workspace_of(ev.window); ws != nil do ws.screen.tiles[i].maximized = window_hints(ev.window).want_maximized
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

@(private = "file")
tile_origin :: proc(t: ^Tile) -> Vec2 {
	return {math.round(t.anim[0]), math.round(t.anim[1])}
}

// Tiles in drawing order: by layer (tiled, maximized, floating, fullscreen), and within
// a layer by when each was last focused, so a clicked window comes to the front (and the
// focused one's popups land on top).
@(private = "file")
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

// ---------------------------------------------------------------------------- drawing

// Unit quad -> output pixel rect, in clip space.
pixel_quad :: proc(x, y, w, h: f32) -> Mat4 {
	return target_quad({f32(scene.output.x), f32(scene.output.y)}, x, y, w, h)
}

// Unit quad -> pixel rect of a target `size` pixels big (the output, or the docked tube
// image, whose pixels are desktop pixels), in clip space.
target_quad :: proc(size: Vec2, x, y, w, h: f32) -> Mat4 {
	W, H := size.x, size.y
	return Mat4 {
		w / W * 2, 0, 0, (x + w * 0.5) / W * 2 - 1,
		0, -h / H * 2, 0, (y + h * 0.5) / H * 2 - 1,
		0, 0, 1, 0,
		0, 0, 0, 1,
	}
}

// ---------------------------------------------------------------------------- open / close

WINDOW_RADIUS :: 18 // rounded window corners (px); must match window_mask in mesh.frag
FRAME_MARGIN  :: 26 // room around a window for its border glow and shadow (px)
OPEN_TIME     :: 0.26
CLOSE_TIME    :: 0.22

// A closed window's last picture, kept (textures retained) while it animates out.
Ghost :: struct {
	window: Window,
	items:  [dynamic]Surface_Item,
	rect:   [4]f32, // its tile when it closed
	size:   [2]i32,
	focus:  f32,
	t:      f32, // 0..1 through the close animation
	slide:  Vec2, // sent to another workspace: it slides this far (px) instead of shrinking
	time:   f32,  // the animation's length (0: CLOSE_TIME)
}

SEND_SLIDE_TIME :: 0.32 // a window sent to another workspace sliding off its screen (s)

// Called by the compositor just before a window's surface or toplevel is destroyed (while
// its textures still exist): keep its picture so it can shrink and fade away.
scene_window_closing :: proc(w: Window) {
	ws, i := workspace_of(w)
	if ws == nil do return
	s := &ws.screen
	for g in s.ghosts do if g.window == w do return
	tile := &s.tiles[i]
	// Clients often unmap (attach no buffer) before destroying, so use what was on screen
	// last frame rather than asking the surface tree, which may already be empty.
	g := Ghost{window = w, rect = tile.anim, size = tile.last_size, focus = tile.focus}
	g.items = make([dynamic]Surface_Item)
	for it in tile.last_items {
		if texture_get(it.texture) == nil do continue
		texture_retain(it.texture)
		append(&g.items, it)
	}
	clear(&tile.last_items)
	if len(g.items) == 0 {
		delete(g.items)
		return
	}
	append(&s.ghosts, g)
}

@(private = "file")
ghosts_update :: proc(s: ^Screen, dt: f32) {
	for i := len(s.ghosts) - 1; i >= 0; i -= 1 {
		g := &s.ghosts[i]
		g.t += dt / (g.time if g.time > 0 else CLOSE_TIME)
		if g.t >= 1 {
			for it in g.items do texture_release(it.texture)
			delete(g.items)
			ordered_remove(&s.ghosts, i)
		}
	}
}

tiling_shutdown :: proc() {
	for &ws in scene.workspaces {
		for g in ws.screen.ghosts {
			for it in g.items do texture_release(it.texture)
			delete(g.items)
		}
		delete(ws.screen.ghosts)
		for t in ws.screen.tiles do delete(t.last_items)
		delete(ws.screen.tiles)
		delete(ws.screen.draws)
		texture_release(ws.screen.tube)
		mesh_destroy(&ws.screen.surface)
	}
}

ease_out_cubic :: proc(x: f32) -> f32 {
	t := clamp(x, 0, 1) - 1
	return t * t * t + 1
}

// ---------------------------------------------------------------------------- drawing

// How a window (or its ghost) is placed this frame: its rect scaled about its centre.
@(private = "file")
Placement :: struct {
	origin:  Vec2,  // window origin in output pixels
	scale:   f32,
	opacity: f32,
	exact:   bool,  // settled: pixel-exact, nearest sampling
}

@(private = "file")
Window_Pass :: struct {
	out: ^[dynamic]Draw, // the screen texture's draw list
	s:   ^Screen,
}

// Desktop-pixel rect -> the screen texture's clip space.
@(private = "file")
place_rect :: proc(p: ^Window_Pass, x, y, w, h: f32) -> Mat4 {
	return target_quad(desk_size(p.s), x, y, w, h)
}

// The rounded neon frame behind a window: gradient border, glow when focused, shadow.
@(private = "file")
draw_frame :: proc(p: ^Window_Pass, pl: Placement, size: [2]i32, focus: f32) {
	m := f32(FRAME_MARGIN)
	w, h := f32(size.x) * pl.scale, f32(size.y) * pl.scale
	cx := pl.origin.x + f32(size.x) * 0.5
	cy := pl.origin.y + f32(size.y) * 0.5
	x, y := cx - w * 0.5, cy - h * 0.5
	accent := srgb(UI_ACCENT)
	append(p.out, Draw {
		mesh = &scene.quad, model = place_rect(p, x - m, y - m, w + 2 * m, h + 2 * m), clip_space = true,
		color = {accent.r, accent.g, accent.b, 1}, uv_rect = {w, h, m, WINDOW_RADIUS * pl.scale},
		effect = .Window_Frame, opacity = pl.opacity, extra = {0.55, focus, 2},
	})
}

// Does workspace `wi`'s screen texture have to be redrawn this frame? Not if the screen is
// out of view (docked, eight of the nine). The one docked on or flown to, every frame; the
// others, small in the overview, at 30 frames a second, which is plenty at that size. And
// always at least once, so a screen has a picture when it comes into view.
@(private = "file")
tube_needed :: proc(ws: ^Workspace, wi: int, planes: ^[6]Vec4, now: u64) -> bool {
	s := &ws.screen
	if s.tube_ns == 0 || texture_get(s.tube) == nil do return true
	if s.surface_dims.x > 0 {
		d := screen_surface_draw(ws, wi)
		if !draw_visible(&d, planes) do return false
	}
	if wi == scene.current do return true
	return now - s.tube_ns >= 33_000_000
}

@(private = "file")
draw_items :: proc(p: ^Window_Pass, pl: Placement, items: []Surface_Item, size: [2]i32) {
	for it in items {
		if it.surface == nil do continue
		it.surface.on_screen_seq = scene.build_seq
		if !p.s.tube_skip do it.surface.shown_seq = scene.build_seq
	}
	cx := pl.origin.x + f32(size.x) * 0.5
	cy := pl.origin.y + f32(size.y) * 0.5
	// the screen mesh is the tube: a CRT workspace's windows go in flat
	effect := Effect.Screen
	for it in items {
		x := cx + (pl.origin.x + it.rect.x - cx) * pl.scale
		y := cy + (pl.origin.y + it.rect.y - cy) * pl.scale
		round := it.layer == 0 // popups keep their own shape
		append(p.out, Draw {
			mesh = &scene.quad, model = place_rect(p, x, y, it.rect.z * pl.scale, it.rect.w * pl.scale), clip_space = true,
			uv_rect = it.uv, texture = it.texture, effect = effect,
			color = {it.rect.x, it.rect.y, it.rect.z, it.rect.w},
			sampler = .Nearest if pl.exact && effect == .Screen else .Linear,
			opacity = pl.opacity, extra = {1, f32(size.x) if round else 0, f32(size.y)},
		})
	}
}

// Every workspace's desktop, drawn into its screen texture (Screen.draws), one texel per
// desktop pixel: its wallpaper (booth), the layer-shell backgrounds (on the docked one),
// its windows, and the docked TV's on-screen display. The scene shows each texture on its
// workspace's screen mesh. New windows grow and fade in; closed ones leave a ghost that
// shrinks and fades out.
scene_build_windows :: proc() {
	docked := docked_workspace()
	scene.build_seq += 1
	view, proj := camera_view_proj()
	planes := frustum_planes(proj * view)
	now := time_ns()
	for &ws, wi in scene.workspaces {
		s := &ws.screen
		s.tube_skip = !tube_needed(&ws, wi, &planes, now)
		if !s.tube_skip do s.tube_ns = now
		clear(&s.draws)
		booth_paint_screen(&ws, wi, &s.draws)
		if wi == docked do draw_layers(&s.draws, .Background, .Bottom, s) // wallpapers, docks behind windows
		defer if wi == docked do osd_draw(&s.draws, s)
		if (len(s.tiles) == 0 && len(s.ghosts) == 0) || s.power < 0.02 do continue
		p := Window_Pass{out = &s.draws, s = s}
		for g in s.ghosts {
			k := 1 - ease_out_cubic(g.t)
			pl := Placement{origin = {g.rect[0], g.rect[1]}, scale = 0.9 + 0.1 * k, opacity = k}
			if g.slide != {} {
				// sliding off the screen's edge, speeding up as it goes
				e := g.t * g.t * g.t
				pl = Placement{origin = {g.rect[0] + g.slide.x * e, g.rect[1] + g.slide.y * e}, scale = 1, opacity = 1 - max(g.t - 0.7, 0) / 0.3}
			}
			draw_frame(&p, pl, g.size, g.focus)
			draw_items(&p, pl, g.items[:], g.size)
		}
		// Per layer, all frames first, then all windows: a border's glow and shadow may only
		// show in the gaps, never on top of a neighbouring window of the same layer.
		order := draw_order(s)
		placements := make([]Placement, len(s.tiles), context.temp_allocator)
		sizes := make([][2]i32, len(s.tiles), context.temp_allocator)
		for ti in order {
			tile := &s.tiles[ti]
			if !window_is_mapped(tile.window) do continue
			size := window_size(tile.window)
			if size.x <= 0 || size.y <= 0 do continue
			e := ease_out_cubic(tile.appear)
			settled_tile := tile.appear >= 1 && abs(tile.anim[0] - tile.rect[0]) < 0.5 && abs(tile.anim[1] - tile.rect[1]) < 0.5
			pl := Placement {
				origin  = tile_origin(tile) if settled_tile else Vec2{tile.anim[0], tile.anim[1]},
				scale   = 0.9 + 0.1 * e,
				opacity = e,
				exact   = settled_tile,
			}
			if pl.exact do pl.scale = 1
			placements[ti], sizes[ti] = pl, size
		}
		for layer in 0 ..< 4 {
			for ti in order {
				tile := &s.tiles[ti]
				if sizes[ti] == {} || tile_layer(s, tile) != layer || tile.fullscreen do continue
				draw_frame(&p, placements[ti], sizes[ti], tile.focus)
			}
			for ti in order {
				tile := &s.tiles[ti]
				if sizes[ti] == {} || tile_layer(s, tile) != layer do continue
				items := make([dynamic]Surface_Item, context.temp_allocator)
				window_items(tile.window, &items)
				clear(&tile.last_items)
				append(&tile.last_items, ..items[:])
				tile.last_size = sizes[ti]
				draw_items(&p, placements[ti], items[:], sizes[ti])
			}
		}
	}
}

// ---------------------------------------------------------------------------- screens

// A CRT's picture is on its phosphor, inside the tube, behind a thick curved faceplate of
// glass: the screen mesh is the phosphor, a centimetre behind the glass (booth.odin
// draws the glass in front of it), curved like it.
SCREEN_EDGE_Z :: 0.006 // the picture where the opening's edge crosses it, at the middle of each side: 4 mm behind the opening's front edge (at 0.010) (m)

// The phosphor runs on under the bezel (phosphor_scale, about 1.14), so the opening's edge
// crosses the dome inside its rim: at (1 / phosphor_scale)^2 of the way out, squared. The
// depths are measured there, where the picture meets the bezel.
DOME_OPEN_K2 :: 0.77

// The screen's apex, in front of the screen's plane (m). Like a real CRT's faceplate, the
// screen bulges out of the bezel: the middles of its edges sit right behind the opening,
// its corners further back (the dome, model.odin tube_bulge_z), its middle stands proud.
screen_z :: proc(s: ^Screen) -> f32 {
	return screen_base_z(s) + screen_bulge(s)
}

// The dome's base: its corners' depth (m). The dome (model.odin tube_bulge_z) is
// SCREEN_EDGE_Z deep where the opening's edge crosses it at the middle of each side.
screen_base_z :: proc(s: ^Screen) -> f32 {
	return SCREEN_EDGE_Z - screen_bulge(s) * (1 - DOME_OPEN_K2 * 0.5)
}
TUBE_BULGE    :: 0.12   // how far a TV's glass and phosphor bow out at the centre, per metre of screen height

// How far the screen's centre stands out from its edges (m): the glass's bulge, which the
// phosphor follows (booth.odin build_monitor uses the same for the glass). Every TV is a
// curved tube, plain or CRT; a big set bows more than a small one.
screen_bulge :: proc(s: ^Screen) -> f32 {
	return s.height * TUBE_BULGE
}

// The phosphor's size (m). Its edges curve back into the tube, so seen from the docked
// camera they look smaller than the bezel's opening in front of them; it is made just big
// enough that, from there, the picture reaches the bezel all round (no dark ring of tube
// wall between them), and the last few pixels tuck under the lip.
phosphor_size :: proc(s: ^Screen) -> Vec2 {
	return opening_size(s) * phosphor_scale(s)
}

// The bezel's opening (m): the glass and the lip's inner part (booth.odin build_monitor).
opening_size :: proc(s: ^Screen) -> Vec2 {
	g := screen_size(s)
	return g + tv_lip(g.y) * 1.2
}

// The phosphor's edges are behind the opening (its edges a bulge behind the apex, the
// opening's front edge 1 cm in front of the screen's plane): from the docked camera it is
// this much bigger than the opening when its edge lands exactly on the opening's edge.
// So the picture fills the opening, no more and no less, and the desktop is what you see.
phosphor_scale :: proc(s: ^Screen) -> f32 {
	dist, _ := dock_frame(s)
	// (and 3% more, like a real CRT's faceplate: its edges run on under the bezel, so no
	// gap shows round it from any angle near the docked one)
	// the corners (the deepest part, the dome's base) must reach the opening's corners
	return (dist + screen_bulge(s)) / (dist - (0.010 - screen_z(s))) * 1.08
}

// How many desktop pixels along each edge (top, right, bottom, left) the bezel hides from
// the docked camera. The screen (picture and glass, one surface) is bigger than the
// opening and sits behind it: its edges are a depth gap behind the opening's front edge,
// so the opening, seen from the camera, cuts into it. Windows are laid out inside what
// is left, plus the padding.
bezel_cover :: proc(s: ^Screen) -> [4]f32 {
	// Rays from the docked eye past points along the opening's front edge, onto the curved
	// screen (the same intersection clicks use). The lip curves back with the glass, so the
	// cover is least at the middle of each side and grows a little towards the corners,
	// where the windows' own rounded corners are: the middle is what the layout keeps clear.
	if s.surface_dims.x <= 0 do return {}
	dist, aim := dock_frame(s)
	eye := s.pos + s.normal * (screen_z(s) + dist) + s.right * aim.x + s.up * aim.y
	op := opening_size(s) * 0.5
	ds := desk_size(s)
	cover: [4]f32
	N :: 9
	for k in 0 ..= N {
		t := f32(k) / N * 2 - 1
		edges := [4]Vec2{{t * op.x, op.y}, {op.x, t * op.y}, {t * op.x, -op.y}, {-op.x, t * op.y}} // top, right, bottom, left
		for e, side in edges {
			// the lip follows the faceplate's dome (booth.odin build_monitor, Contour.dome):
			// level at the middle of each side, half the bulge further back at the corners
			n := e / op
			p := s.pos + s.right * e.x + s.up * e.y + s.normal * (0.010 - screen_bulge(s) * DOME_OPEN_K2 * 0.5 * (clamp(n.x * n.x + n.y * n.y, 1, 2) - 1))
			uv, _ := screen_uv(s, Ray{eye, linalg.normalize(p - eye)})
			px := uv * ds
			c: f32
			switch side {
			case 0: c = px.y
			case 1: c = ds.x - px.x
			case 2: c = ds.y - px.y
			case 3: c = px.x
			}
			cover[side] = c if k == 0 else min(cover[side], c)
		}
	}
	return cover
}

// The picture's corner radius, a fraction of its height: the opening's corners (radius
// min(0.03, h * 0.08) + lip * 0.4 in build_monitor), seen at the phosphor's depth.
screen_corner :: proc(s: ^Screen) -> f32 {
	h := s.height
	r := (min(0.008, h * 0.02) + tv_lip(h) * 0.4) * phosphor_scale(s)
	return r / phosphor_size(s).y
}

// Gets every workspace's screen ready for this frame: its texture at the desktop's size,
// and its mesh (a curved panel for a CRT, following the glass; flat otherwise).
screens_prepare :: proc() {
	for &ws in scene.workspaces {
		s := &ws.screen
		ds := desk_size(s)
		size := [2]i32{i32(ds.x), i32(ds.y)}
		if size != s.tube_size || texture_get(s.tube) == nil {
			texture_release(s.tube)
			s.tube = tube_texture_create(u32(max(size.x, 1)), u32(max(size.y, 1)))
			s.tube_size = size
		}
		dims := Vec3{ds.x * screen_scale(s), ds.y * screen_scale(s), screen_bulge(s)}
		if dims != s.surface_dims {
			mesh_destroy(&s.surface)
			b := prim_panel(dims.x, dims.y, 48, 36, dims.z, dome = true) // its edges all at one depth
			s.surface = builder_mesh(&b)
			s.surface_dims = dims
		}
	}
}

// The screen mesh's placement: centred on the screen, its apex at screen_z. It bulges
// like the glass (screen_bulge).
screen_surface_model :: proc(s: ^Screen) -> Mat4 {
	return trs(s.pos + s.normal * screen_base_z(s), s.rot, {1, 1, 1})
}

// The screen surface's draw in the scene: the TV's tube, solid glass.
screen_surface_draw :: proc(ws: ^Workspace, wi: int) -> Draw {
	s := &ws.screen
	amount := 1 - s.plain * s.plain * (3 - 2 * s.plain) // MODE, eased (scene_update)
	sq, snow, roll, flash := Vec2{1, 1}, f32(0), f32(0), f32(1)
	if wi == scene.current do sq, snow, roll, flash = flip_params()
	// the bezel's opening (half size, m), so the shader can shade the picture's last few
	// pixels inside its edge
	op := opening_size(s) * 0.5
	return Draw {
		mesh = &s.surface, model = screen_surface_model(s), texture = s.tube, effect = .Tube, blend = .Screen,
		color = {sq.x, sq.y, snow, roll}, uv_rect = {amount, s.degauss, screen_corner(s) * 0.25, flash}, // (its corners run on under the bezel's)
		intensity = op.x, opacity = 1,
		highlight = scene.hotspots[ws.hotspot].hover * 0.5, extra = {s.focus, s.power, op.y},
	}
}

// The screen textures to draw this frame.
screens_tube_passes :: proc() -> []Tube_Pass {
	out := make([dynamic]Tube_Pass, context.temp_allocator)
	for &ws in scene.workspaces {
		if texture_get(ws.screen.tube) != nil && !ws.screen.tube_skip do append(&out, Tube_Pass{texture = ws.screen.tube, draws = ws.screen.draws[:]})
	}
	return out[:]
}

// Where a ray meets a workspace's screen: the point on it as texture coordinates (0..1
// across the desktop, before the tube's bow), if it hits.
screen_uv :: proc(s: ^Screen, ray: Ray) -> (uv: Vec2, ok: bool) {
	dims := s.surface_dims
	if dims.x <= 0 || dims.y <= 0 do return {}, false
	base := s.pos + s.normal * screen_base_z(s)
	o := ray.origin - base
	ox, oy, oz := linalg.dot(o, s.right), linalg.dot(o, s.up), linalg.dot(o, s.normal)
	dx, dy, dz := linalg.dot(ray.dir, s.right), linalg.dot(ray.dir, s.up), linalg.dot(ray.dir, s.normal)
	if abs(dz) < 1e-6 do return {}, false
	// the surface is the faceplate's curve (tube_bulge_z): start from its apex plane and refine
	z := dims.z
	x, y: f32
	for _ in 0 ..< 5 {
		t := (z - oz) / dz
		x, y = ox + dx * t, oy + dy * t
		ex, ey := 2 * x / dims.x, 2 * y / dims.y
		z = tube_bulge_z(dims.z, ex, ey)
	}
	uv = {x / dims.x + 0.5, 0.5 - y / dims.y}
	return uv, uv.x >= 0 && uv.y >= 0 && uv.x < 1 && uv.y < 1
}

// What is drawn over everything, the docked TV's frame included: layer-shell bars,
// launchers and notifications, and (drag and drop) the dragged thing's icon under the
// pointer.
scene_build_top :: proc(out: ^[dynamic]Draw) {
	draw_layers(out, .Top, .Overlay)
	if icon, ok := drag_icon(); ok {
		items := make([dynamic]Surface_Item, context.temp_allocator)
		surface_items(icon, {i32(input.mouse.x), i32(input.mouse.y)}, &items)
		for it in items {
			w, h := it.rect.z, it.rect.w
			append(out, Draw {
				mesh = &scene.quad, model = pixel_quad(it.rect.x, it.rect.y, w, h), clip_space = true,
				uv_rect = it.uv, texture = it.texture, effect = .Screen, color = {0, 0, w, h},
				sampler = .Nearest, opacity = 0.85, extra = {1, 0, 0},
			})
		}
	}
}

// Layer-shell surfaces (with their subsurfaces and popups), flat in output pixels; behind
// the windows (`desk` set) they go into the docked screen's texture, moved into its
// desktop pixels.
@(private = "file")
draw_layers :: proc(out: ^[dynamic]Draw, lo, hi: Layer, desk: ^Screen = nil) {
	items := make([dynamic]Surface_Item, context.temp_allocator)
	for l in comp.layers {
		if !l.mapped || l.layer < lo || l.layer > hi || l.surface == nil do continue
		clear(&items)
		layer_items(l, &items)
		for it in items {
			x, y, w, h := it.rect.x, it.rect.y, it.rect.z, it.rect.w
			model := pixel_quad(x, y, w, h)
			if desk != nil {
				r := picture_rect(desk)
				d := screen_dot(desk)
				model = target_quad(desk_size(desk), (x - r[0]) / d, (y - r[1]) / d, w / d, h / d)
			}
			append(out, Draw {
				mesh = &scene.quad, model = model, clip_space = true,
				uv_rect = it.uv, texture = it.texture, effect = .Screen, color = {0, 0, w, h},
				sampler = .Nearest, opacity = 1, extra = {1, 0, 0},
			})
		}
	}
}

// The size of the desktop a window is on (desktop pixels).
window_desktop_size :: proc(w: Window) -> (Vec2, bool) {
	ws, _ := workspace_of(w)
	if ws == nil do return {}, false
	return desk_size(&ws.screen), true
}

// Where a window sits on its workspace's desktop (desktop pixels), if it is tiled there.
window_desktop_rect :: proc(w: Window) -> ([4]f32, bool) {
	for &ws in scene.workspaces {
		for &t in ws.screen.tiles {
			if t.window == w do return t.rect, true
		}
	}
	return {}, false
}
