// The pistol: picking it up, aiming, shooting, tracers and bullet holes.
package booth

import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import sdl "vendor:sdl3"
import "wc:core"
import "core:math"
import "core:math/linalg"
import stbi "vendor:stb/image"

// ---------------------------------------------------------------------------- the pistol

// The pistol's lights: a thin cyan line along each side of the slide's lower edge, and
// the glowing dots of its sights.
@(private)
gun_neon :: proc(out: ^[dynamic]Draw, m: Mat4) {
	for sx in ([]f32{-1, 1}) {
		append(out, Draw {
			mesh = &booth.tube, model = m * T({sx * 0.0147, 0.0118, 0.004}) * R({1, 0, 0}, -math.PI / 2) * S({0.0011, 0.15, 0.0011}),
			color = {0.2, 0.9, 1.0, 1}, effect = .Neon, intensity = 4, opacity = 1,
		})
	}
	dots := [3]Vec3{{-0.0044, 0.0435, 0.0092}, {0.0044, 0.0435, 0.0092}, {0, 0.044, -0.1598}}
	for d in dots {
		append(out, Draw {
			mesh = &booth.led, model = m * T(d) * R({1, 0, 0}, math.PI / 2) * S(0.0011 / 0.0045), color = {0.4, 1.0, 0.5, 1},
			effect = .Neon, intensity = 6, opacity = 1,
		})
	}
}

// In hand the pistol works like a first-person shooter's: the mouse turns the view, the
// crosshair stays in the middle of the screen and the shot goes where it points. The
// pointer is captured (it stays in the middle) until the pistol is put down, and then the
// view eases back to where it was.
gun_pick_up :: proc() {
	booth.gun_held = true
	booth.gun_look, booth.gun_sway = {}, {}
	mouse_capture(true) // the pointer stays in the middle; the motion turns the view
	script_toast("PISTOL: MOVE THE MOUSE TO AIM, CLICK TO SHOOT  ·  RIGHT-CLICK OR ESC PUTS IT DOWN", false)
}

gun_put_down :: proc() {
	booth.gun_held = false
	mouse_capture(false)
}

// The mouse moved by (dx, dy) pixels with the pistol in hand: turn the view.
gun_look_motion :: proc(dx, dy: f32) {
	b := &booth
	look := Vec2 {
		clamp(b.gun_look.x - dx * GUN_LOOK_SENS, -GUN_YAW_LIMIT, GUN_YAW_LIMIT),
		clamp(b.gun_look.y - dy * GUN_LOOK_SENS, -GUN_PITCH_LIMIT, GUN_PITCH_LIMIT),
	}
	// the gun sways only with the turn you actually got: pushing against the edge of the
	// cone does nothing, like a hand that will not go further
	moved := (b.gun_look - look) / GUN_LOOK_SENS
	b.gun_look = look
	b.gun_sway = {clamp(b.gun_sway.x + moved.x * 0.0005, -0.08, 0.08), clamp(b.gun_sway.y + moved.y * 0.0005, -0.08, 0.08)}
}

// Turns the camera by the pistol's look (after camera_update has placed it this frame).
@(private)
gun_apply_look :: proc(dt: f32) {
	b := &booth
	if !b.gun_held {
		b.gun_look = {damp(b.gun_look.x, 0, 9, dt), damp(b.gun_look.y, 0, 9, dt)}
		if abs(b.gun_look.x) < 1e-4 && abs(b.gun_look.y) < 1e-4 do b.gun_look = {}
	}
	b.gun_sway = {damp(b.gun_sway.x, 0, 7, dt), damp(b.gun_sway.y, 0, 7, dt)}
	if abs(b.gun_sway.x) < 1e-4 && abs(b.gun_sway.y) < 1e-4 do b.gun_sway = {} // settled (so the loop can idle)
	cam := &scene.camera
	if cam.free || b.gun_look == {} do return
	d := cam.target - cam.eye
	dist := linalg.length(d)
	if dist < 1e-5 do return
	fwd := d / dist
	right := linalg.normalize(linalg.cross(fwd, cam.up))
	q := quat_axis_angle(cam.up, b.gun_look.x) * quat_axis_angle(right, b.gun_look.y)
	cam.target = cam.eye + linalg.mul(q, fwd) * dist
}

// Is the pistol still moving (a shot's kick, flash or tracer, the view easing back)? The
// main loop keeps drawing frames until it is done, idle or not.
gun_animating :: proc() -> bool {
	b := &booth
	if b.gun_recoil > 0 || b.gun_flash > 0 || b.gun_sway != {} || (!b.gun_held && b.gun_look != {}) do return true
	for k in 0 ..< min(b.tracer_count, MAX_TRACERS) do if scene.time - b.tracers[k].born < TRACER_LIFE do return true
	return false
}

gun_held :: proc() -> bool {
	return booth.gun_held
}

// Fires where the crosshair is (the middle of the screen).
gun_fire :: proc() {
	gun_fire_ray(camera_ray(f32(scene.output.x) * 0.5, f32(scene.output.y) * 0.5))
}

// Fires along `ray`: the nearest TV glass on it gets a bullet hole (and its picture
// glitches); a loose object in front of it is knocked away instead. Either way a tracer
// streaks from the muzzle to where it landed.
gun_fire_ray :: proc(ray: Ray) {
	b := &booth
	b.gun_recoil, b.gun_flash = 1, 1
	sound_shot()
	best_t := f32(1e9)
	best_ws := -1
	best_pos: Vec2
	for &ws, i in scene.workspaces {
		s := &ws.screen
		uv, ok := screen_uv(s, ray)
		if !ok do continue
		dims := s.surface_dims
		x, y := (uv.x - 0.5) * dims.x, (0.5 - uv.y) * dims.y
		w, h := s.height * s.aspect, s.height
		if abs(x) > w * 0.5 - 0.004 || abs(y) > h * 0.5 - 0.004 do continue
		denom := linalg.dot(ray.dir, s.normal)
		if abs(denom) < 1e-4 do continue
		t := linalg.dot(s.pos - ray.origin, s.normal) / denom
		if t > 0 && t < best_t do best_t, best_ws, best_pos = t, i, {x, y}
	}
	tracer :: proc(to: Vec3, hit: bool) {
		b := &booth
		from := b.gun_muzzle if b.gun_muzzle != {} else scene.camera.eye
		b.tracers[b.tracer_count % MAX_TRACERS] = {from = from, to = to, born = scene.time, hit = hit}
		b.tracer_count += 1
	}
	// a loose object in front of every screen takes the round (physics_shoot pushes it)
	if _, pt := physics_pick(ray); pt > 0 && pt < best_t {
		physics_shoot(ray)
		tracer(ray.origin + ray.dir * pt, true)
		return
	}
	if best_ws < 0 {
		tracer(ray.origin + ray.dir * 12, false) // off into the street
		return
	}
	tracer(ray.origin + ray.dir * best_t, true)
	s := &scene.workspaces[best_ws].screen
	k := b.hole_count[best_ws] % MAX_HOLES
	b.holes[best_ws][k] = {
		pos = best_pos, size = 0.2 * rng_range(&b.rng, 0.85, 1.15) * clamp(s.height / 0.42, 0.6, 1),
		seed = rng_range(&b.rng, 0, 100), born = scene.time, angle = rng_range(&b.rng, 0, math.TAU),
	}
	b.hole_count[best_ws] += 1
	scene.hotspots[scene.workspaces[best_ws].hotspot].pulse = 0.6 // the picture jumps
}

// The rounds in flight and the smoke they left: a hot streak racing from the muzzle to
// where the round landed (slowed down to a few frames so you see it), a flash where it
// struck, and a thin line of smoke that widens and fades.
@(private)
gun_tracers_draw :: proc(glow: ^[dynamic]Draw) {
	b := &booth
	for k in 0 ..< min(b.tracer_count, MAX_TRACERS) {
		tr := b.tracers[k]
		age := scene.time - tr.born
		if age < 0 || age > TRACER_LIFE do continue
		d := tr.to - tr.from
		L := linalg.length(d)
		if L < 0.05 do continue
		dir := d / L
		FLY :: f32(0.07)
		if age < FLY {
			p := age / FLY
			head := min(p * 1.3, 1) * L
			tail := max(head - max(L * 0.4, 0.3), 0)
			if head - tail > 0.01 {
				a, z := tr.from + dir * tail, tr.from + dir * head
				append(glow, Draw {
					mesh = &b.tube, model = cylinder(a, z, 0.0011), color = {1.0, 0.85, 0.55, 1},
					effect = .Neon, intensity = 16, opacity = 1, blend = .Additive, no_depth_write = true,
				})
				append(glow, Draw {
					mesh = &b.tube, model = cylinder(a, z, 0.0045), color = {1.0, 0.45, 0.12, 1},
					effect = .Neon, intensity = 1.6 * (1 - p * 0.5), opacity = 1, blend = .Additive, no_depth_write = true,
				})
			}
		}
		// the smoke trail
		sm := 1 - age / TRACER_LIFE
		append(glow, Draw {
			mesh = &b.tube, model = cylinder(tr.from + dir * min(0.06, L * 0.5), tr.to, 0.0007 + age * 0.0035), color = {0.62, 0.62, 0.68, 1},
			effect = .Neon, intensity = 0.28 * sm * sm, opacity = 1, blend = .Additive, no_depth_write = true,
		})
		// the strike: a hot flash and a puff of glass dust
		if tr.hit && age < 0.12 {
			f := 1 - age / 0.12
			append(glow, Draw {
				mesh = &scene.quad, model = billboard(tr.to, Vec2(0.012 + 0.05 * (1 - f))), color = {1.0, 0.9, 0.7, 1},
				effect = .Glow, intensity = 14 * f * f, opacity = 1, blend = .Additive, no_depth_write = true,
			})
		}
		if tr.hit && age < 0.5 {
			f := 1 - age / 0.5
			append(glow, Draw {
				mesh = &scene.quad, model = billboard(tr.to, Vec2(0.03 + 0.09 * (1 - f))), color = {0.8, 0.85, 0.9, 1},
				effect = .Glow, intensity = 0.6 * f * f, opacity = 1, blend = .Additive, no_depth_write = true,
			})
		}
	}
}

// The bullet hole textures (themes/booth/textures/bullet_hole_N.png, RGBA with real
// transparency), loaded the first time a hole is drawn: halved to 512 px (they are seen at
// about a quarter of their size, and textures here have no mipmaps), premultiplied.
@(private)
hole_textures_load :: proc() {
	b := &booth
	b.hole_tex_tried = true
	N :: 512
	for k in 0 ..< HOLE_VARIANTS {
		name := fmt.tprintf("bullet_hole_%d.png", k + 1)
		path := ""
		for p in ([]string{data_file(fmt.tprintf("../themes/booth/textures/%s", name)), data_file(fmt.tprintf("../share/weaver/textures/%s", name)), fmt.tprintf("/usr/share/weaver/textures/%s", name)}) {
			if os.exists(p) {
				path = p
				break
			}
		}
		if path == "" do continue
		w, h, ch: i32
		px := stbi.load(strings.clone_to_cstring(path, context.temp_allocator), &w, &h, &ch, 4)
		if px == nil || w <= 0 || h <= 0 do continue
		defer stbi.image_free(px)
		rgba := make([]u8, N * N * 4, context.temp_allocator)
		if stbi.resize_uint8_srgb(px, w, h, 0, raw_data(rgba), N, N, 0, 4, 3, 0) == 0 do continue
		out := make([]u32, N * N, context.temp_allocator)
		for i in 0 ..< N * N {
			q := rgba[i * 4:]
			a := f32(q[3]) / 255
			pm :: proc(v: f32) -> u32 { return u32(clamp(v, 0, 1) * 255 + 0.5) }
			out[i] = pm(a) << 24 | pm(f32(q[0]) / 255 * a) << 16 | pm(f32(q[1]) / 255 * a) << 8 | pm(f32(q[2]) / 255 * a)
		}
		b.hole_tex[k] = texture_create(N, N, opaque = false)
		texture_upload(b.hole_tex[k], raw_data(out), N * 4, N, N)
		log.infof("bullet hole texture: %s", path)
	}
}

// New glass: clears the bullet holes in TV `ws` (-1: every TV).
gun_clear_holes :: proc(ws: int) {
	for i in 0 ..< MAX_WORKSPACES do if ws < 0 || ws == i do booth.hole_count[i] = 0
}

// Mouse buttons while the pistol is in hand: left fires, right puts it down. True if
// taken (nothing else gets the click).
gun_mouse_button :: proc(button: u8, down: bool) -> bool {
	if !booth.gun_held || (button != sdl.BUTTON_LEFT && button != sdl.BUTTON_RIGHT) do return false
	if down {
		if button == sdl.BUTTON_LEFT do gun_fire()
		else do gun_put_down()
	}
	return true
}

// The wheel (or a right click) over a prop that turns both ways: the DOT knobs. Returns
// whether the prop took it.
booth_turn :: proc(i: int, step: int) -> bool {
	b := &booth
	if i < 0 || i >= len(b.props) do return false
	p := &b.props[i]
	#partial switch p.kind {
	case .Tv_Dot:
		screen_step_dot(&scene.workspaces[p.screen].screen, step)
		return true
	case .Tv_Glare:
		screen_step_glare(&scene.workspaces[p.screen].screen, step) // 5% a wheel notch
		b.glare_press[p.screen] = 1
		return true
	}
	return false
}

// Click on a prop. The script's on_prop(name) runs first and may take over.
booth_click :: proc(i: int) {
	b := &booth
	if i < 0 || i >= len(b.props) do return
	p := &b.props[i]
	if script_on_prop(p.name) do return
	booth_activate(i)
}

booth_activate :: proc(i: int) {
	b := &booth
	p := &b.props[i]
	t := scene.time
	switch p.kind {
	case .Monitor_Power:
		b.power[p.index] = !b.power[p.index]
	case .Monitor_Channel:
		s := &scene.workspaces[p.index].screen
		s.style = (s.style + 1) % 9
		b.channel_turn[p.index] += math.PI / 4.5
		scene.hotspots[scene.workspaces[p.index].hotspot].pulse = 0.5
	case .Radio_Power:
		b.radio_on = !b.radio_on
		b.tuned_at = t
		if b.radio_on do b.deck_playing = false
		music_apply()
	case .Radio_Tune:
		b.station = (b.station + 1) % len(STATIONS)
		b.tuned_at = t
		b.radio_on = true
		b.deck_playing = false
		music_apply(tuned = true)
	case .Radio_Volume:
		b.volume = (b.volume + 1) % 3
		music_apply()
	case .Deck:
		// one source at a time: a tape takes over from the radio and the other deck
		b.deck_playing[p.index] = !b.deck_playing[p.index]
		if b.deck_playing[p.index] {
			b.deck_playing[1 - p.index] = false
			b.radio_on = false
		}
		music_click()
		music_apply()
	case .Deck_Next:
		b.next_press[p.index] = 1
		music_next(p.index)
	case .Drawer:
		drawers_click(p.index)
	case .Lights:
		b.palette = (b.palette + 1) % len(PALETTES)
		b.palette_t = t
	case .Rain:
		b.rain_level = (b.rain_level + 1) % 3
	case .Fan:
		b.fan_speed = (b.fan_speed + 1) % 3
	case .Lamp:
		b.lamp_on[p.index] = !b.lamp_on[p.index]
	case .Rack:
		b.rack_boot = 0
	case .Speaker:
		b.thump[p.index] = 1
		music_thump()
	case .Floor_TV:
		b.tv_kick = 1
		b.tv_style = (b.tv_style + 3) % 9
	case .Gun:
		gun_pick_up()
	case .Bt_Unit:
		if bt_view_active() do bt_leave()
		else do bt_zoom()
	case .Bt_Select:
		if !bt_view_active() {
			bt_zoom() // from the booth a click zooms in first; then the controls work
			break
		}
		snap := bt_snapshot()
		if len(snap.devices) > 0 {
			next := 0
			for d, k in snap.devices do if d.mac == b.bt_mac do next = (k + 1) % len(snap.devices)
			delete(b.bt_mac)
			b.bt_mac = strings.clone(snap.devices[next].mac)
		}
		b.bt_turn += math.PI / 5
		music_click()
	case .Bt_Link:
		if !bt_view_active() {
			bt_zoom()
			break
		}
		b.bt_press[0] = 1
		snap := bt_snapshot()
		if d, ok := bt_selected(&snap); ok do bt_command(.Link, d.mac)
		music_click()
	case .Bt_Scan:
		if !bt_view_active() {
			bt_zoom()
			break
		}
		b.bt_press[1] = 1
		bt_command(.Scan)
		music_click()
	case .Tv_Plate:
		scene_go_to(-1 if p.screen == scene.current else p.screen)
	case .Tv_Bulb:
		if p.index < len(scene.workspaces) && p.index != scene.current do scene_go_to(p.index)
	case .Tv_Layout:
		ws := &scene.workspaces[p.screen]
		workspace_set_layout(ws, Layout_Kind(p.index))
		if p.screen == scene.current do osd_show(fmt.tprintf("LAYOUT  %s", strings.to_upper(core.LAYOUT_NAMES[Layout_Kind(p.index)], context.temp_allocator)))
	case .Tv_Mode:
		screen_cycle_effect(&scene.workspaces[p.screen].screen)
	case .Tv_Dot:
		screen_cycle_dot(&scene.workspaces[p.screen].screen)
	case .Tv_Glare:
		sc := &scene.workspaces[p.screen].screen
		screen_step_glare(sc, 2 if sc.glare < 1 else -20) // +10% a click; past 100% back to 0
		b.glare_press[p.screen] = 1
	}
}

// Finds a prop by name (for scripts): exact match, or the first whose name starts with it.
booth_prop_by_name :: proc(name: string) -> int {
	for &p, i in booth.props do if p.name == name do return i
	for &p, i in booth.props do if strings.has_prefix(p.name, name) do return i
	return -1
}
