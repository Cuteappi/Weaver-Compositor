// The 3D desktop: workspaces, the camera and its flights, picking. The scene itself, a
// neon terminal booth in a rainy alley where every CRT is a workspace, is booth.odin.
//
// Engine side of the compositor/engine boundary: this file only refers to windows by
// `Window` handles and asks the compositor for their size and surface items.
package wc

import "wc:core"

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:strings"
import "core:c/libc"
import "core:os"
import "core:strconv"

MAX_WORKSPACES :: 9
FOV_Y          :: 50.0 * math.RAD_PER_DEG
NEAR_PLANE     :: 0.05

// Something in the scene the pointer can hover and click: a workspace's TV, the radio
// clock. Its bounding sphere is what picking tests.
Hotspot :: struct {
	home:   Vec3, // where it sits (the editor moves it)
	pos:    Vec3, // where it is this frame
	radius: f32,  // world-space bounding radius
	veins:  f32,  // a TV's screen brightness (scriptable, wc.veins)
	pulse:  f32,  // 1 right after a click, decays to 0
	hover:  f32,
}

Screen :: struct {
	pos:         Vec3,
	rot:         Quat,
	normal:      Vec3, // faces the viewer
	up, right:   Vec3,
	tiles:       [dynamic]Tile, // windows on this workspace, tiled
	ghosts:      [dynamic]Ghost, // closed windows animating out
	focused:     int,
	layout:      Layout_Kind,
	ratio:       f32, // master width / first split
	appear:      f32,
	effect:      Effect,
	focus:       f32, // animated focus glow (0..1)
	height:      f32,     // world height (m) of the screen
	aspect:      f32,     // width / height of the screen
	style:       int,     // idle animation
	tint:        Vec3,    // idle light colour
	power:       f32,     // 1 = on; a CRT switched off collapses its picture to a dot
	dot:         int,     // CRT workspaces: output pixels per desktop pixel (1..MAX_DOT)
	glare:       f32,     // how much the glass reflects, 0..1 (the GLARE knob)
	plain:       f32,     // animated MODE: 0 = CRT, 1 = plain (eases after a switch)
	degauss:     f32,     // 1 just after a MODE or DOT change, fading to 0 (the tube's degauss)
	// the screen: a texture the desktop is drawn into, and the mesh that shows it
	tube:         Texture_Handle,
	tube_size:    [2]i32,
	draws:        [dynamic]Draw, // this frame's desktop, in the texture's clip space
	surface:      Mesh,
	surface_dims: Vec3, // width, height, bulge (m) the mesh was built with
	// Redrawing a texture costs a full desktop's worth of pixels, nine times over: only the
	// ones in view are redrawn, and the small far ones less often (tube_needed)
	tube_skip:    bool, // not redrawn this frame: it keeps the last picture
	tube_ns:      u64,  // when it was last redrawn
}

Workspace :: struct {
	name:   string,
	hotspot:   int,
	screen: Screen,
	offset: Vec3, // moved by the editor away from its procedural spot
}

Camera :: struct {
	eye, target, up: Vec3,
	flying:          bool,
	t, duration:     f32,
	from_eye, from_target, from_up: Vec3,
	to_eye, to_target, to_up: Vec3,
	p1, p2:          Vec3, // the eye's path: a cubic Bezier from_eye, p1, p2, to_eye
	q1:              Vec3, // the look-at point's: from_target, q1, to_target, to_target
	vel, tvel:       Vec3, // eye and look-at velocity (m/s), carried into a new flight
	carry:           bool, // this flight started moving (a retarget): no ease-in
	roll:            f32,
	orbit:           Vec2, // user yaw/pitch offset around the target (MOD + right drag)
	zoom:            f32,  // user distance multiplier (1 = default)
	free:            bool, // placed by a test action (--at T cam:...); left alone
}

// With WC_SWITCH=channel, going from one docked TV to another is a channel change on the
// same set instead of a flight: the picture collapses into a bright line, static, then the
// new channel rolls into place. The camera jumps to the new screen while the static
// covers it.
Channel_Flip :: struct {
	active:  bool,
	t:       f32, // seconds since it started
	to:      int,
	swapped: bool, // the camera is on the new screen
}

FLIP_COLLAPSE :: 0.13 // picture squeezes into a line
FLIP_STATIC   :: 0.11 // snow, the new channel's number on the OSD
FLIP_ROLL     :: 0.36 // the new picture rolls in and settles
FLIP_TIME     :: FLIP_COLLAPSE + FLIP_STATIC + FLIP_ROLL

Scene :: struct {
	build_seq:       u64, // counts scene_build_windows calls (comp_frame_done: which apps were shown)
	parallax:        Vec2, // overview: smoothed pointer position (-1..1)
	time:            f32,
	hotspots:           [dynamic]Hotspot,
	workspaces:      [dynamic]Workspace,
	current:         int, // -1 = overview
	camera:          Camera,

	quad, sky:       Mesh,

	clock_hotspot:      int,
	font:            Font,

	window_px:       [2]i32, // size windows are configured to
	output:          [2]i32,

	draws:           [dynamic]Draw,
	refl_draws:      [dynamic]Draw, // the mirrored scene for the planar reflection pass
	hover_hotspot:   int,
	next_lightning:  f32, // scene time of the next lightning strike (booth.odin; wc.lightning)
	clock_format:    string, // strftime format for the radio clock (scriptable)
	clock_offset:    Vec3,
	saved_offsets:   [][3]f32, // editor layout for workspaces created later
	mod_name:        string,
	flip:            Channel_Flip,
	osd_time:        f32, // when the on-screen display last appeared (channel, mode, pixel size)
	osd_text:        string,
}

scene: Scene

// ---------------------------------------------------------------------------- setup

scene_init :: proc(output_w, output_h: i32, mod_name: string) {
	scene.mod_name = mod_name
	scene.clock_format = strings.clone("%H:%M")
	scene.current = -1
	scene.hover_hotspot = -1
	scene.clock_hotspot = -1
	scene.font = font_load(core.FONT_CANDIDATES)

	scene.quad = quad_mesh()
	scene.sky = sphere_mesh(3)
	booth_init()
	scene_set_output(output_w, output_h)
	layout_load()
	eye, target := overview_pose()
	scene.camera = {eye = eye + {0, 1.2, 4}, target = target, up = {0, 1, 0}, zoom = 1}
	scene_go_to(-1, duration = 2.6) // opening shot: settle in from just above
}

add_hotspot :: proc(h: Hotspot) -> int {
	append(&scene.hotspots, h)
	return len(scene.hotspots) - 1
}

MAX_DOT :: 8 // the biggest CRT pixel: 8 x 8 output pixels

// The CRT pixel size new workspaces start with: WC_CRT_DOT (1..MAX_DOT), default 1 (one
// output pixel per desktop pixel; turn the DOT knob for fat pixels).
crt_dot_default :: proc() -> int {
	if v, ok := strconv.parse_int(os.get_env("WC_CRT_DOT", context.temp_allocator)); ok do return clamp(v, 1, MAX_DOT)
	return 1
}

workspace_create :: proc() -> int {
	i := len(scene.workspaces)
	if i >= MAX_WORKSPACES do return -1
	ws := booth_workspace_create(i)
	ws.screen.ratio = 0.55
	ws.screen.dot = crt_dot_default()
	ws.screen.glare = 0.15 // a hint of glass; the GLARE knob turns it anywhere from 0 to 100%
	append(&scene.workspaces, ws)
	if i < len(scene.saved_offsets) && scene.saved_offsets[i] != {} do move_hotspot_group(ws.hotspot, scene.saved_offsets[i])
	return i
}

// Windows are tiled over the output; the docked pose depends on its shape.
scene_set_output :: proc(w, h: i32) {
	changed := scene.output != {w, h}
	scene.output = {w, h}
	scene.window_px = {w, h}
	comp_set_output_size(w, h)
	if changed && scene.current >= 0 && !scene.camera.flying do scene_go_to(scene.current, duration = 0.01)
}

// ---------------------------------------------------------------------------- camera

// The overview: straight on, a little below the middle screen, far enough back that the
// whole booth fits the output (its width on a tall output, its height on a wide one).
@(private = "file")
overview_pose :: proc() -> (eye, target: Vec3) {
	aspect := f32(scene.output.x) / max(f32(scene.output.y), 1)
	tan_h := math.tan(f32(FOV_Y) * 0.5) * aspect
	target = {0, 1.78, 0.4}
	dist := max(2.75 / tan_h, 1.75 / math.tan(f32(FOV_Y) * 0.5)) + 0.6
	return target + linalg.normalize(Vec3{0, -0.06, 1}) * dist, target
}

@(private = "file")
workspace_pose :: proc(i: int) -> (eye, target, up: Vec3) {
	if v, ok := held_view.?; ok && i < 0 do return v[0], v[1], {0, 1, 0}
	if i < 0 || i >= len(scene.workspaces) {
		eye, target = overview_pose()
		return eye, target, {0, 1, 0}
	}
	// face the screen from the distance at which its apex maps 1:1 onto the output,
	// aimed a little left and up so the TV's control bar and top strip are in view
	s := &scene.workspaces[i].screen
	dist, aim := dock_frame(s)
	look := s.pos + s.normal * screen_z(s) + s.right * aim.x + s.up * aim.y
	return look + s.normal * dist, look, s.up
}

scene_go_to :: proc(i: int, duration: f32 = -1) {
	held_view = nil
	cam := &scene.camera
	// Docked on one TV and going to another: change the channel instead of flying.
	if i >= 0 && i != scene.current && i < len(scene.workspaces) && duration < 0 && switch_by_channel() {
		if f := &scene.flip; f.active || camera_settled() {
			if !f.active {
				f^ = {active = true, to = i}
			} else if f.swapped {
				// already showing static or rolling in: jump straight to the next channel
				f.to = i
				f.t = FLIP_COLLAPSE
				f.swapped = false
			} else {
				f.to = i
			}
			return
		}
	}
	scene.flip = {}
	from_ws := scene.current
	scene.current = i
	to_eye, to_target, to_up := workspace_pose(i)
	cam.from_eye, cam.from_target, cam.from_up = cam.eye, cam.target, cam.up
	cam.to_eye, cam.to_target, cam.to_up = to_eye, to_target, to_up
	dist := linalg.length(to_eye - cam.eye)

	// A new flight picks up where the camera is, at the speed it is going: switching again
	// while flying swings smoothly towards the new screen instead of starting over.
	cam.carry = cam.flying
	if !cam.carry do cam.vel, cam.tvel = {}, {}
	if from_ws >= 0 && i >= 0 {
		// screen to screen: pull back until both are in view, swing across, push in
		sep := linalg.length(to_target - cam.target)
		cam.duration = clamp(0.6 + sep * 0.156, 0.66, 1.14) if !cam.carry else clamp(0.5 + sep * 0.12, 0.54, 0.96)
		pull := clamp(0.3 + sep * 0.5, 0.35, 1.6)
		from_back := linalg.normalize0(cam.from_eye - cam.from_target)
		to_n := linalg.normalize0(to_eye - to_target)
		cam.p1 = cam.from_eye + cam.vel * cam.duration / 3
		if !cam.carry do cam.p1 += from_back * pull * 1.1
		cam.p2 = to_eye + to_n * pull * 1.1
	} else {
		// to or from the overview: straight out from the screen, or straight in to it
		cam.duration = clamp(0.75 + dist * 0.09, 0.75, 1.4)
		back := linalg.normalize0(linalg.normalize0(cam.from_eye - cam.from_target) + linalg.normalize0(to_eye - to_target))
		cam.p1 = cam.from_eye + cam.vel * cam.duration / 3 + back * dist * 0.18
		cam.p2 = to_eye + linalg.normalize0(to_eye - to_target) * dist * 0.22
	}
	if duration > 0 do cam.duration = duration
	cam.q1 = cam.from_target + cam.tvel * cam.duration / 3
	cam.t = 0
	cam.flying = true
	cam.free = false
	cam.orbit = {}
	cam.zoom = 1

	arrive(i)
}

// Docked TV to docked TV flies between them; WC_SWITCH=channel changes the channel on
// the same set instead.
@(private = "file")
switch_by_channel :: proc() -> bool {
	@(static) mode := -1
	if mode < 0 do mode = 1 if os.get_env("WC_SWITCH", context.temp_allocator) == "channel" else 0
	return mode == 1
}

// Focus, script hook and on-screen display for the workspace just switched to.
@(private = "file")
arrive :: proc(i: int) {
	if i >= 0 {
		seat_focus_window(ws_focused_window(&scene.workspaces[i]))
		osd_show(fmt.tprintf("CH %02d  %s", i + 1, scene.workspaces[i].name))
	}
	script_on_workspace(i + 1)
	ui_on_arrive()
}

// Shows a line on the docked TV's on-screen display (green, top left, a few seconds).
osd_show :: proc(text: string) {
	delete(scene.osd_text)
	scene.osd_text = strings.clone(text)
	scene.osd_time = scene.time
}

// Runs a channel change: the camera jumps to the new screen once the picture has collapsed.
@(private = "file")
flip_update :: proc(dt: f32) {
	f := &scene.flip
	if !f.active do return
	f.t += dt
	if !f.swapped && f.t >= FLIP_COLLAPSE {
		f.swapped = true
		f.t = FLIP_COLLAPSE
		scene.current = f.to
		scene.workspaces[f.to].screen.focus = 1
		arrive(f.to)
	}
	if f.t >= FLIP_TIME do f^ = {}
}

// The workspace the camera is docked on, or -1 (flying, the overview).
docked_workspace :: proc() -> int {
	return scene.current if camera_settled() else -1
}

// The CRT pass's channel-change parameters: vertical and horizontal squeeze (1 = full
// picture), snow, vertical roll (picture heights) and brightness.
flip_params :: proc() -> (squeeze: Vec2, snow, roll, flash: f32) {
	f := &scene.flip
	squeeze = {1, 1}
	flash = 1
	if !f.active do return
	if !f.swapped {
		k := clamp(f.t / FLIP_COLLAPSE, 0, 1)
		e := k * k
		squeeze = {1 - 0.15 * e, max(1 - e, 0.006)}
		flash = 1 + 2.5 * e
		return
	}
	t := f.t - FLIP_COLLAPSE
	if t < FLIP_STATIC {
		return {1, 1}, 1, 0, 1
	}
	u := clamp((t - FLIP_STATIC) / FLIP_ROLL, 0, 1)
	snow = clamp(1 - u * 4, 0, 1) * 0.7
	// vertical hold catching: a fast roll that slows and settles with a small bounce
	roll = (1 - u) * (1 - u) * (1 - u) * 0.9 * math.cos(u * 7)
	flash = 1 + 0.35 * (1 - u)
	return
}

// A pose of the camera's own that the overview rests at instead (scene_look_at).
@(private = "file")
held_view: Maybe([2]Vec3) // eye, target

// Flies to an arbitrary pose and stays there, still in overview terms (scene.current = -1,
// so props and loose objects stay clickable) but without the overview's drift and lean.
// The next scene_go_to (a workspace, MOD+0) ends it. The booth's drawer view uses it.
scene_look_at :: proc(eye, target: Vec3, duration: f32 = -1) {
	scene_go_to(-1)
	held_view = [2]Vec3{eye, target}
	cam := &scene.camera
	cam.to_eye, cam.to_target, cam.to_up = eye, target, {0, 1, 0}
	dist := linalg.length(eye - cam.eye)
	cam.duration = duration if duration > 0 else clamp(0.7 + dist * 0.15, 0.7, 1.2)
	// a gentle arc over the top, carrying any speed the camera already has
	lift := Vec3{0, dist * 0.15, 0}
	cam.p1 = cam.from_eye + cam.vel * cam.duration / 3 + lift
	cam.p2 = eye + lift
	cam.q1 = cam.from_target + cam.tvel * cam.duration / 3
}

scene_looking_at :: proc() -> bool {
	return held_view != nil
}

camera_settled :: proc() -> bool {
	c := &scene.camera
	return !c.flying && c.orbit == {} && c.zoom == 1 && scene.current >= 0
}

@(private = "file")
camera_update :: proc(dt: f32) {
	cam := &scene.camera
	if cam.free do return
	if cam.flying {
		cam.t = min(cam.t + dt / cam.duration, 1)
		t := cam.t
		// A fresh flight eases in and out. One that was already moving keeps its speed at
		// the start (the path's first control points carry its velocity) and eases out.
		k := ease_in_out_cubic(t) if !cam.carry else t + t * t - t * t * t
		prev, prev_target := cam.eye, cam.target
		cam.eye = bezier3(cam.from_eye, cam.p1, cam.p2, cam.to_eye, k)
		cam.target = bezier3(cam.from_target, cam.q1, cam.to_target, cam.to_target, k)
		cam.vel = (cam.eye - prev) / max(dt, 1e-4)
		cam.tvel = (cam.target - prev_target) / max(dt, 1e-4)
		base_up := linalg.normalize(linalg.lerp(cam.from_up, cam.to_up, k))

		// Bank into the turn: roll with the sideways component of the velocity.
		fwd := linalg.normalize(cam.target - cam.eye)
		side := linalg.normalize(linalg.cross(fwd, base_up))
		vel := (cam.eye - prev) / max(dt, 1e-4)
		want_roll := clamp(-linalg.dot(vel, side) * 0.006, -0.35, 0.35) * math.sin(k * math.PI)
		cam.roll = damp(cam.roll, want_roll, 6, dt)
		cam.up = linalg.normalize(linalg.mul(quat_axis_angle(fwd, cam.roll), base_up))

		if cam.t >= 1 {
			cam.flying = false
			cam.eye, cam.target, cam.up = cam.to_eye, cam.to_target, cam.to_up
			cam.roll = 0
			cam.vel, cam.tvel = {}, {}
		}
	} else {
		eye, target, up := workspace_pose(scene.current)
		offset := (eye - target) * cam.zoom
		yaw := quat_axis_angle(up, cam.orbit.x)
		right := linalg.normalize(linalg.cross(up, offset))
		pitch := quat_axis_angle(right, cam.orbit.y)
		cam.eye = target + linalg.mul(pitch * yaw, offset)
		cam.target = target
		cam.up = up
		if scene.current < 0 && held_view == nil {
			// Overview: a slow cinematic drift, and the view leans towards the pointer, so
			// the scene reacts to the hand before anything is clicked.
			cam.eye += Vec3{math.sin(scene.time * 0.05) * 0.18, math.sin(scene.time * 0.07) * 0.06, 0}
			if scene.output.x > 0 {
				m := Vec2{input.mouse.x / f32(scene.output.x) * 2 - 1, input.mouse.y / f32(scene.output.y) * 2 - 1}
				scene.parallax = damp3({scene.parallax.x, scene.parallax.y, 0}, {clamp(m.x, -1, 1), clamp(m.y, -1, 1), 0}, 3, dt).xy
				cam.eye += Vec3{scene.parallax.x * 0.35, -scene.parallax.y * 0.18, 0}
				cam.target += Vec3{scene.parallax.x * 0.12, -scene.parallax.y * 0.06, 0}
			}
		}
	}
}

camera_view_proj :: proc() -> (view, proj: Mat4) {
	cam := &scene.camera
	aspect := f32(scene.output.x) / max(f32(scene.output.y), 1)
	return look_at(cam.eye, cam.target, cam.up), perspective_reversed_z(FOV_Y, aspect, NEAR_PLANE)
}

// Ray through output pixel (x, y).
camera_ray :: proc(x, y: f32) -> Ray {
	cam := &scene.camera
	fwd := linalg.normalize(cam.target - cam.eye)
	right := linalg.normalize(linalg.cross(fwd, cam.up))
	up := linalg.cross(right, fwd)
	t := math.tan(f32(FOV_Y) * 0.5)
	aspect := f32(scene.output.x) / max(f32(scene.output.y), 1)
	nx := (2 * x / f32(scene.output.x) - 1) * t * aspect
	ny := (1 - 2 * y / f32(scene.output.y)) * t
	return {cam.eye, linalg.normalize(fwd + right * nx + up * ny)}
}

// ---------------------------------------------------------------------------- windows

scene_pick_hotspot :: proc(ray: Ray, max_t: f32) -> int {
	best, best_t := -1, max_t
	for &hotspot, i in scene.hotspots {
		t, hit := ray_sphere(ray, hotspot.pos, hotspot.radius * 0.8)
		if hit && t < best_t do best, best_t = i, t
	}
	return best
}

scene_click_hotspot :: proc(i: int) {
	if i < 0 do return
	if script_on_click(i) do return // the script handled it
	scene.hotspots[i].pulse = 1
	for ws, wi in scene.workspaces {
		if ws.hotspot == i && wi != scene.current do scene_go_to(wi) // clicking a TV flies there
	}
}

// ---------------------------------------------------------------------------- update

scene_update :: proc(dt: f32) {
	scene.time += dt

	for &hotspot, i in scene.hotspots {
		hotspot.pos = hotspot.home
		hotspot.pulse = max(hotspot.pulse - dt * 0.4, 0)
		hotspot.hover = damp(hotspot.hover, i == scene.hover_hotspot ? 1 : 0, 12, dt)
	}

	for &ws, wi in scene.workspaces {
		s := &ws.screen
		s.focus = damp(s.focus, 1 if wi == scene.current && !scene.camera.flying else 0, 8, dt)
		// MODE eases over half a second; the degauss wobble fades out over most of a second
		target := f32(0) if s.effect == .CRT else 1
		step := dt / 0.5
		s.plain = min(s.plain + step, target) if s.plain < target else max(s.plain - step, target)
		s.degauss = max(s.degauss - dt / 0.9, 0)
	}
	flip_update(dt)
	tiling_update(dt)

	camera_update(dt)
	booth_update(dt)
}

local_time_string :: proc(format: cstring) -> string {
	now := libc.time(nil)
	tm := libc.localtime(&now)
	buf := make([]u8, 128, context.temp_allocator)
	n := libc.strftime(raw_data(buf), len(buf), format, tm)
	return string(buf[:n])
}

// ---------------------------------------------------------------------------- drawing

billboard :: proc(pos: Vec3, size: Vec2) -> Mat4 {
	cam := &scene.camera
	fwd := linalg.normalize(cam.target - cam.eye)
	return trs(pos, quat_look(fwd, cam.up), {size.x, size.y, 1})
}

// The 3D layer: everything here goes through bloom and the filmic grade.
scene_build_draws :: proc() -> []Draw {
	clear(&scene.draws)
	clear(&scene.refl_draws)
	booth_build_draws(&scene.draws, &scene.refl_draws)
	return scene.draws[:]
}

// GPU resources are freed directly; call only after the device is idle.
scene_shutdown :: proc() {
	tiling_shutdown()
	booth_shutdown()
	for m in ([]^Mesh{&scene.quad, &scene.sky}) do if m.index_count > 0 do mesh_free_now(m)
}

mesh_free_now :: proc(m: ^Mesh) {
	buffer_destroy(m.vertices)
	buffer_destroy(m.indices)
	m^ = {}
}

scene_frame_uniforms :: proc() -> Frame_Uniforms {
	view, proj := camera_view_proj()
	u := Frame_Uniforms {
		view_proj  = proj * view,
		camera_pos = {scene.camera.eye.x, scene.camera.eye.y, scene.camera.eye.z, 1},
		params     = {scene.time, f32(scene.output.x), f32(scene.output.y), 0},
		post       = {1.0, 0.085, 0, 0.018}, // exposure, bloom, (unused), grain
	}
	// Docked at a screen, a big bright CRT right in front of the camera would flood the
	// bezel with bloom; ease it off.
	if scene.current >= 0 do u.post.y -= 0.045 * scene.workspaces[scene.current].screen.focus
	booth_uniforms(&u)
	return u
}
