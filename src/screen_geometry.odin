// A screen's geometry: the desktop texture's size, the docked camera, what the bezel hides,
// the curved glass, and the screen meshes and textures.
package wc

import "core:log"
import "core:math"
import "core:math/linalg"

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
		dwindle_sync(s, tiled[:])
		if s.dw_root > 0 do dwindle_place(s, tiled[:], s.dw_root - 1, area, gap, true)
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

// A tile moving or resizing (keeps the main loop at full rate until it settles).
tiles_moving: bool

// Tiles move and resize on a spring: fast at first, then easing in with a hint of
// overshoot, so a window making room or filling a gap feels like it has a little weight.
// (A critically damped spring would just ease; ζ < 1 lets it settle with a soft bounce.)
TILE_SPRING_HZ   :: 2.6  // natural frequency
TILE_SPRING_ZETA :: 0.78 // damping ratio

spring_rect :: proc(x, v: ^[4]f32, target: [4]f32, dt: f32) {
	w := f32(2 * math.PI * TILE_SPRING_HZ)
	steps := max(int(math.ceil(dt / 0.004)), 1) // small steps: stable at any frame rate
	h := dt / f32(steps)
	for _ in 0 ..< steps {
		for k in 0 ..< 4 {
			a := w * w * (target[k] - x[k]) - 2 * TILE_SPRING_ZETA * w * v[k]
			v[k] += a * h
			x[k] += v[k] * h
		}
	}
	// at rest: land exactly (whole pixels, nearest sampling)
	near := true
	for k in 0 ..< 4 do if abs(target[k] - x[k]) > 0.3 || abs(v[k]) > 8 do near = false
	if near do x^, v^ = target, {}
}

// Lays out every workspace, tells clients their new sizes, and slides tiles into place.
tiling_update :: proc(dt: f32) {
	tiles_moving = false
	for &ws in scene.workspaces {
		s := &ws.screen
		layout_tiles(s, workspace_area(s), tile_gap(s))
		for &t in s.tiles {
			size := [2]i32{max(i32(t.rect[2]), 1), max(i32(t.rect[3]), 1)}
			if t.natural do size = {} // the client picks its size (placed when it maps)
			state := [2]bool{t.fullscreen, tile_floats(s, &t)}
			if (size != t.configured || state != t.sent_state) && window_alive(t.window) {
				window_set_state(t.window, state[0], state[1])
				// a new size for a window on screen: keep its picture as it is now, to
				// cross-fade from while it resizes (window_draw.odin)
				if t.configured != {} && size != t.configured && t.appear >= 1 && window_is_mapped(t.window) && !state[1] do t.snap_want = true
				window_configure(t.window, size)
				t.configured = size
				t.sent_state = state
				t.configure_ns = time_ns()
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
				t.anim, t.vel = t.rect, {}
				t.fresh = false
			} else if drag.kind != .None && drag.window == t.window {
				// held by the pointer: no easing
				t.anim, t.vel = {t.rect[0] + t.drag_offset.x, t.rect[1] + t.drag_offset.y, t.rect[2], t.rect[3]}, {}
			} else {
				spring_rect(&t.anim, &t.vel, t.rect, dt)
				if t.anim != t.rect do tiles_moving = true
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

// ---------------------------------------------------------------------------- screens

// A CRT's picture is on its phosphor, inside the tube, behind a thick curved faceplate of
// glass: the screen mesh is the phosphor, a centimetre behind the glass (booth.odin
// draws the glass in front of it), curved like it.
SCREEN_EDGE_Z :: 0.006 // the picture where the opening's edge crosses it, at the middle of each side: 4 mm behind the opening's front edge (at 0.010) (m)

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
	// first the resizing windows' snapshots and cross-fades: the screens sample them
	append(&out, ..snapshot_passes[:])
	clear(&snapshot_passes)
	for &ws in scene.workspaces {
		if texture_get(ws.screen.tube) != nil && !ws.screen.tube_skip do append(&out, Tube_Pass{texture = ws.screen.tube, draws = ws.screen.draws[:]})
	}
	capture_tube_passes(&out) // windows recorders capture on their own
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
@(private)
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

// ---------------------------------------------------------------------------- dwindle

// Brings the split tree in line with the tiled windows: windows that left are taken out
// (their sibling takes the parent's place), new ones split the window that had focus when
// they opened (Screen.split_target), on the side the pointer is on.
@(private = "file")
dwindle_sync :: proc(s: ^Screen, tiled: []int) {
	in_layout :: proc(s: ^Screen, tiled: []int, w: Window) -> bool {
		for i in tiled do if s.tiles[i].window == w do return true
		return false
	}
	for &n, i in s.dwindle {
		if n.used && n.child[0] < 0 && !in_layout(s, tiled, n.window) do dwindle_remove(s, i)
	}
	for i in tiled {
		w := s.tiles[i].window
		if dwindle_leaf(s, w) < 0 do dwindle_insert(s, w)
	}
}

dwindle_leaf :: proc(s: ^Screen, w: Window) -> int {
	for n, i in s.dwindle do if n.used && n.child[0] < 0 && n.window == w do return i
	return -1
}

@(private = "file")
dwindle_alloc :: proc(s: ^Screen, n: Dwindle_Node) -> int {
	node := n
	node.used = true
	for &x, i in s.dwindle do if !x.used {
		x = node
		return i
	}
	append(&s.dwindle, node)
	return len(s.dwindle) - 1
}

@(private = "file")
dwindle_insert :: proc(s: ^Screen, w: Window) {
	leaf := Dwindle_Node{window = w, parent = -1, child = {-1, -1}}
	if s.dw_root == 0 {
		s.dw_root = dwindle_alloc(s, leaf) + 1
		return
	}
	// the window to split: the one that had focus, else the last one laid out
	target := dwindle_leaf(s, s.split_target)
	if target < 0 {
		for n, i in s.dwindle do if n.used && n.child[0] < 0 do target = i
	}
	t := s.dwindle[target]
	// first or second half: the side of it the pointer is on (along the way it will
	// split: side by side when wider than tall), the second when the pointer is elsewhere
	first := false
	r := t.rect
	if m := dwindle_pointer(s); m.x >= r[0] && m.y >= r[1] && m.x < r[0] + r[2] && m.y < r[1] + r[3] {
		first = m.x < r[0] + r[2] * 0.5 if r[2] >= r[3] else m.y < r[1] + r[3] * 0.5
	}
	sp := dwindle_alloc(s, Dwindle_Node{parent = t.parent, rect = t.rect})
	nl := dwindle_alloc(s, Dwindle_Node{window = w, parent = sp, child = {-1, -1}, rect = t.rect})
	s.dwindle[sp].child = {nl, target} if first else {target, nl}
	if t.parent < 0 {
		s.dw_root = sp + 1
	} else {
		p := &s.dwindle[t.parent]
		if p.child[0] == target do p.child[0] = sp
		else do p.child[1] = sp
	}
	s.dwindle[target].parent = sp
}

// The pointer on this screen's desktop, or far away if the screen is not the one in use.
@(private = "file")
dwindle_pointer :: proc(s: ^Screen) -> Vec2 {
	ws := current_ws()
	if ws == nil || &ws.screen != s do return {-1e9, -1e9}
	return desk_point(s, input.mouse)
}

@(private = "file")
dwindle_remove :: proc(s: ^Screen, leaf: int) {
	p := s.dwindle[leaf].parent
	s.dwindle[leaf].used = false
	if p < 0 {
		s.dw_root = 0
		return
	}
	pn := s.dwindle[p]
	sib := pn.child[1] if pn.child[0] == leaf else pn.child[0]
	s.dwindle[sib].parent = pn.parent
	if pn.parent < 0 {
		s.dw_root = sib + 1
	} else {
		g := &s.dwindle[pn.parent]
		if g.child[0] == p do g.child[0] = sib
		else do g.child[1] = sib
	}
	s.dwindle[p].used = false
}

// Lays the tree out in `r`: a leaf's window gets the rect; a split halves it (the first,
// root split at the screen's ratio, MOD+[ / MOD+]).
@(private = "file")
dwindle_place :: proc(s: ^Screen, tiled: []int, node: int, r: [4]f32, gap: f32, root: bool) {
	n := &s.dwindle[node]
	n.rect = r
	if n.child[0] < 0 {
		for i in tiled do if s.tiles[i].window == n.window do s.tiles[i].rect = r
		return
	}
	a, b := split(r, s.ratio if root else 0.5, r[2] >= r[3], gap)
	c := n.child
	dwindle_place(s, tiled, c[0], a, gap, false)
	dwindle_place(s, tiled, c[1], b, gap, false)
}

// Two windows trade places in the tree (swapping tiles, dragging one onto another).
dwindle_swap :: proc(s: ^Screen, a, b: Window) {
	ia, ib := dwindle_leaf(s, a), dwindle_leaf(s, b)
	if ia < 0 || ib < 0 do return
	s.dwindle[ia].window, s.dwindle[ib].window = b, a
}

// The window in the first half of the first split (MOD+SHIFT+Enter makes the focused one it).
dwindle_first :: proc(s: ^Screen) -> Window {
	if s.dw_root == 0 do return {}
	n := s.dw_root - 1
	for s.dwindle[n].child[0] >= 0 do n = s.dwindle[n].child[0]
	return s.dwindle[n].window
}
