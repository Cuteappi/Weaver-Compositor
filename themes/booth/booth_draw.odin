// Drawing the booth each frame, its lights, and shutting it down.
package booth

import "core:fmt"
import "core:os"
import "core:strings"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:time"

booth_build_draws :: proc(draws, refl: ^[dynamic]Draw) {
	b := &booth
	cam := &scene.camera
	t := scene.time
	// From afar (the overview, or flying there) the coarse copies of the meshes: the same
	// look, a fraction of the triangles (booth_init). The overview is ~4.3 m from the middle
	// screen, docked under a metre; past 3.2 m a pixel is over 2 mm and the coarse copies
	// cannot be told apart.
	b.far = linalg.length(cam.eye - Vec3{0, 1.78, 0.4}) > 3.2

	// (the sky goes into the scene after the opaque surfaces: see the draw order below)
	sky := Draw{mesh = &scene.sky, model = trs(cam.eye, 1, 10), effect = .Booth_Sky, opacity = 1, no_depth_write = true}
	append(refl, sky)

	// Everything that has a reflection in the street: opaque, transparent, glowing.
	solid := make([dynamic]Draw, context.temp_allocator)
	trans := make([dynamic]Draw, context.temp_allocator)
	glow := make([dynamic]Draw, context.temp_allocator)

	for &ws, i in scene.workspaces do draw_monitor(&solid, &trans, &glow, &ws, i)

	// interactive parts first (they are in front), then the baked structure
	// radio knobs and power button
	draw_model(&solid, &trans, &b.button, b.radio * T({0.245, -0.11, 0.003 if b.radio_on else 0}), prop_hover(.Radio_Power, 0))
	draw_model(&solid, &trans, &b.knob_l, b.radio * T({0.18, 0.04, 0}) * R({0, 0, 1}, -b.needle * 5), prop_hover(.Radio_Tune, 0))
	draw_model(&solid, &trans, &b.knob_s, b.radio * T({0.18, -0.075, 0}) * R({0, 0, 1}, 1.2 - f32(b.volume) * 1.2), prop_hover(.Radio_Volume, 0))
	// tape deck piano keys: PLAY stays down while playing, with a green LED above it
	for i in 0 ..< 2 {
		hd := prop_hover(.Deck, i)
		for k in 0 ..< 6 {
			x := -0.21 + f32(k) * 0.084
			down := b.key_press[i] * 0.008 if k == 1 else 0
			if k == 3 do down = math.sin(b.next_press[i] * math.PI) * 0.008
			draw_model(&solid, &trans, &b.key, b.decks[i] * T({x, -0.09 - down * 0.3, 0.012 - down}), hd)
		}
		if b.deck_playing[i] {
			append(&solid, Draw {
				mesh = &b.led, model = b.decks[i] * T({-0.126, -0.052, 0.0}) * Y2Z(), color = {0.2, 1.0, 0.4, 1},
				effect = .Neon, intensity = 5, opacity = 1,
			})
		}
	}
	// BT LINK: knob, buttons, LEDs and the neon headphones
	{
		fr := b.bt_frame
		snap := bt_snapshot()
		sel, has := bt_selected(&snap)
		linked := has && sel.connected
		draw_model(&solid, &trans, &b.knob_s, fr * T({BT_KNOB_X, BT_CONTROL_Y, 0}) * R({0, 0, 1}, -b.bt_turn), prop_hover(.Bt_Select, 0))
		for k in 0 ..< 2 {
			x := BT_LINK_X if k == 0 else BT_SCAN_X
			down := math.sin(b.bt_press[k] * math.PI) * 0.004
			draw_model(&solid, &trans, &b.button, fr * T({x, BT_CONTROL_Y, -down}), prop_hover(.Bt_Link if k == 0 else .Bt_Scan, 0))
		}
		// LEDs over the buttons: LINK is lit while connected and blinks while linking;
		// SCAN blinks while searching
		blink := f32(1) if math.mod(t * 3, 1) < 0.5 else 0.15
		link_led := f32(1) if linked else 0.0
		if snap.busy == "CONNECTING" || snap.busy == "PAIRING" || snap.busy == "DISCONNECTING" do link_led = blink
		scan_led := blink if snap.busy == "SCANNING" else 0
		for led, k in ([2]f32{link_led, scan_led}) {
			x := BT_LINK_X if k == 0 else BT_SCAN_X
			append(&solid, Draw {
				mesh = &b.led, model = fr * T({x, BT_CONTROL_Y + 0.028, 0}) * Y2Z(), color = {BT_BLUE.r, BT_BLUE.g, BT_BLUE.b, 1},
				effect = .Neon, intensity = 0.3 + 5 * led, opacity = 1,
			})
		}
		// the neon headphones, top right: a dim tube when idle, bright blue when linked
		append(&glow, Draw {
			mesh = &b.headphones, model = fr * T({0.17, 0.118, 0.006}) * S({0.017, 0.017, 0.017}), color = {BT_BLUE.r, BT_BLUE.g, BT_BLUE.b, 1},
			effect = .Neon, intensity = 0.4 + 6 * b.bt_glow, opacity = 1,
		})
	}

	// the pistol: on the counter, or in your hand, first-person: low on the right, pointing
	// at the crosshair, swinging a little behind as you turn, breathing, kicking up on a shot
	if b.gun_held {
		gc := &scene.camera
		fwd := linalg.normalize(gc.target - gc.eye)
		right := linalg.normalize(linalg.cross(fwd, gc.up))
		up := linalg.cross(right, fwd)
		// drawn at half size and half the distance: it looks the same, and it stays clear
		// of a TV the camera is docked close to
		breath := Vec2{math.sin(scene.time * 1.1) * 0.0007, math.sin(scene.time * 2.2) * 0.0005}
		base := gc.eye + fwd * 0.15 + right * (0.06 - b.gun_sway.x * 0.05 + breath.x) - up * (0.045 - b.gun_sway.y * 0.05 - breath.y)
		aim := linalg.normalize(gc.eye + fwd * 3 - base)
		aim = linalg.normalize(aim - right * b.gun_sway.x * 0.6 + up * b.gun_sway.y * 0.6)
		base -= aim * 0.012 * b.gun_recoil
		aim = linalg.normalize(aim + up * 0.35 * b.gun_recoil)
		zx := -aim
		xx := linalg.normalize(linalg.cross(up, zx))
		yx := linalg.cross(zx, xx)
		k := f32(0.5)
		m := Mat4 {
			xx.x * k, yx.x * k, zx.x * k, base.x,
			xx.y * k, yx.y * k, zx.y * k, base.y,
			xx.z * k, yx.z * k, zx.z * k, base.z,
			0, 0, 0, 1,
		}
		m = m * R({0, 1, 0}, 0.3) * R({0, 0, 1}, -0.18) // turned a little: you see its side
		draw_model(&solid, &trans, &b.gun, m)
		gun_neon(&solid, m)
		b.gun_muzzle = xf_point(m, {0, 0.026, -0.178})
		if b.gun_flash > 0 {
			append(&glow, Draw {
				mesh = &scene.quad, model = billboard(b.gun_muzzle, Vec2(0.05 * b.gun_flash + 0.01)), color = {1.0, 0.7, 0.3, 1},
				effect = .Glow, intensity = 12 * b.gun_flash, opacity = 1, blend = .Additive, no_depth_write = true,
			})
		}
	} else {
		draw_model(&solid, &trans, &b.gun, b.gun_frame, prop_hover(.Gun, 0))
		gun_neon(&solid, b.gun_frame)
	}
	gun_tracers_draw(&glow)

	// Speakers move with what is really playing (audio.odin): the woofer follows the bass
	// and punches out on every kick, its surround bulges with it, the tweeter shivers with
	// the treble and the ports glow and breathe with the low end.
	sv := &sound_view
	loud := 0.35 + 0.65 * f32(b.volume) / 2
	port_col := PALETTES[b.palette][1]
	for i in 0 ..< 2 {
		hv := prop_hover(.Speaker, i)
		exc := (sv.low * 0.006 + sv.punch * sv.punch * 0.014) * loud + math.sin(b.thump[i] * math.PI) * 0.014
		wf := b.speakers[i] * T(SPEAKER_WOOFER) * S(SPEAKER_WOOFER_SCALE)
		draw_model(&solid, &trans, &b.cone, wf * T({0, 0, exc}), hv)
		draw_model(&solid, &trans, &b.surround, wf * T({0, 0, exc * 0.3}) * S({1, 1, 1 + exc * 60}), hv)
		shiver := sv.high * loud * 0.0012 * (hash1(t * 61 + f32(i) * 7) - 0.5)
		draw_model(&solid, &trans, &b.tweeter, b.speakers[i] * T(SPEAKER_TWEETER + {0, 0, shiver}), hv)
		glow := 0.25 + 7 * (sv.low * 0.5 + sv.punch * 0.6) * loud
		for pc in SPEAKER_PORTS {
			append(&solid, Draw {
				mesh = &b.port_ring, model = b.speakers[i] * T(pc + {0, 0, -0.007}) * S(1 + exc * 2), color = {port_col.r, port_col.g, port_col.b, 1},
				effect = .Neon, intensity = glow, opacity = 1,
			})
		}
	}
	draw_model(&solid, &trans, &b.fan, b.fan_frame * T({0, 0, -0.1}) * R({0, 0, 1}, b.fan_angle), prop_hover(.Fan, 0))
	// drawers slide out on their trays
	for i in 0 ..< 12 {
		k := ease_in_out_cubic(b.drawer_anim[i])
		m := b.drawers[i] * T({0, 0, k * 0.32})
		draw_model(&solid, &trans, &b.drawer, m, prop_hover(.Drawer, i))
		if k > 0.01 {
			draw_model(&solid, &trans, &b.tray, m)
			if !drawers_has_apps(i) do draw_model(&solid, &trans, &b.drawer_items[i], m)
		}
	}
	drawers_build_draws(&solid, &glow)
	// the LIGHTS selector with an LED per colour scheme, and the RAIN switch
	{
		p := &b.props[b.lights_prop]
		c, r := prop_box(p)
		fr := trs(c, r, 1) * T({0, 0, -0.02})
		draw_model(&solid, &trans, &b.knob_l, fr * R({0, 0, 1}, 1.2 - f32(b.palette) * 0.8), p.hover)
		for k in 0 ..< len(PALETTES) {
			a := 1.2 - f32(k) * 0.8
			col := PALETTES[k][0]
			append(&solid, Draw {
				mesh = &b.led, model = fr * T({-math.sin(a) * 0.065, math.cos(a) * 0.065, 0}) * Y2Z(), color = {col.r, col.g, col.b, 1},
				effect = .Neon, intensity = 6 if k == b.palette else 0.6, opacity = 1,
			})
		}
		q := &b.props[b.rain_prop]
		c, r = prop_box(q)
		draw_model(&solid, &trans, &b.knob_l, trs(c, r, 1) * T({0, 0, -0.03}) * R({0, 0, 1}, f32(b.rain_level) * 1.0 - 1.0), q.hover)
	}
	// loose objects at their simulated poses
	for o, i in physics.objects do if o.kind < len(Loose_Kind) do draw_model(&solid, &trans, &loose_models[Loose_Kind(o.kind)], physics_object_matrix(i), o.hover)
	// the floor TV
	draw_model(&solid, &trans, &b.tv, b.tv_frame, prop_hover(.Floor_TV, 0))
	append(&solid, Draw {
		mesh = &b.tv_glass, model = b.tv_frame, effect = .Monitor, opacity = 1,
		uv_rect = {0.3, 0.23, 0, 0}, highlight = 1, extra = {f32(b.tv_style), b.tv_kick + 0.12, 0.7},
	})

	// baked structure: full detail in the scene, low-poly stand-ins in the reflection
	scene_static := make([dynamic]Draw, context.temp_allocator)
	refl_static := make([dynamic]Draw, context.temp_allocator)
	for &p in (b.far_statics if b.far else b.statics) do append(&scene_static if p.key.kind != 6 else &trans, key_draw(p.key, &p.mesh, 1))
	for &p in b.refl_statics do append(&refl_static, key_draw(p.key, &p.mesh, 1))

	// device faces with live parameters
	b.faces[b.vu_faces[0]].uv_rect.x = sound_view.low
	b.faces[b.vu_faces[1]].uv_rect.x = sound_view.high
	for i in 0 ..< 2 do b.faces[b.cassettes[i]].uv_rect = {b.reel[i], f32(i), 0, 0}
	// The decks' level displays show whatever is playing, like a deck's meters monitoring
	// its input: brightest on the deck that is playing, dimmer for the radio or the other
	// deck, and only the faint unlit segments when everything is quiet.
	{
		eq := audio_eq_data()
		any_playing := b.radio_on || b.deck_playing[0] || b.deck_playing[1]
		for i in 0 ..< 2 {
			lit := f32(1) if b.deck_playing[i] else 0.45 if any_playing else 0
			b.faces[b.deck_levels[i]].uv_rect = eq if any_playing else {}
			b.faces[b.deck_levels[i]].extra[2] = lit
		}
	}
	// the cassette labels name the track on each tape
	for i in 0 ..< 2 {
		tt := ui_text_texture(fmt.tprintf("deck.label.%d", i), &ui.font_cjk, music_tape_label(i), 48)
		if texture_get(tt.texture) == nil do continue
		lh := f32(0.017)
		lw := min(lh * f32(tt.size.x) / f32(tt.size.y), 0.29)
		append(&solid, Draw {
			mesh = &scene.quad, model = b.decks[i] * T({DECK_DOOR_X, 0.0785, 0.0036}) * S({lw, lh, 1}), color = {1, 1, 1, 1},
			texture = tt.texture, effect = .Metal, opacity = 1, extra = {3, 0, 0},
		})
	}
	b.faces[b.band_face].uv_rect = {b.needle, 1 if b.radio_on else 0, 0, 0}
	b.faces[b.lcd_face].uv_rect = {1 if b.radio_on else 0, 0, 0, 0}
	for k in 0 ..< 4 do b.faces[b.rack_faces[k]].uv_rect = {clamp(b.rack_boot * 0.6 - f32(k) * 0.25, 0, 1), 0, 0, 0}
	fan_glows := [3]f32{0.15, 0.7, 1.0}
	for gi in b.glow_faces {
		c := PALETTES[b.palette][0]
		b.faces[gi].color = {c.r, c.g, c.b, 1}
		b.faces[gi].extra[2] = fan_glows[b.fan_speed]
	}
	for f in b.faces do append(&solid, f)

	// neon
	for n in b.neon {
		col := n.color if n.role < 0 else PALETTES[b.palette][n.role]
		append(&solid, Draw {
			mesh = &b.tube, model = cylinder(n.a, n.b, n.radius), color = {col.r, col.g, col.b, 1},
			effect = .Neon, intensity = n.intensity * flicker(n.flicker), opacity = 1,
		})
	}
	for p, i in b.lamps {
		lv := b.lamp_level[i]
		append(&solid, Draw {
			mesh = &b.bulb, model = trs(p, 1, 1), color = {WARM.r, WARM.g, WARM.b, 1},
			effect = .Neon, intensity = 0.12 + 3.3 * lv, opacity = 1, highlight = prop_hover(.Lamp, i),
		})
		if lv > 0.02 {
			append(&glow, Draw {
				mesh = &scene.quad, model = billboard(p, 0.9), color = {1.0, 0.5, 0.2, 1},
				effect = .Glow, intensity = 0.35 * lv, opacity = 1, blend = .Additive, no_depth_write = true,
			})
		}
	}
	for p in b.string_bulbs {
		append(&solid, Draw{mesh = &b.bulb, model = trs(p, 1, 0.35), color = {WARM.r, WARM.g, WARM.b, 1}, effect = .Neon, intensity = 3, opacity = 1})
		append(&glow, Draw {
			mesh = &scene.quad, model = billboard(p, 0.35), color = {1.0, 0.55, 0.25, 1},
			effect = .Glow, intensity = 0.3, opacity = 1, blend = .Additive, no_depth_write = true,
		})
	}
	for sg in b.signs {
		world_text(&glow, sg.id, sg.font, sg.text, 96, sg.pos, sg.rot, sg.right, sg.height, .Center, sg.color, sg.intensity * flicker(sg.flicker), 1)
	}
	// the radio's LCD: the station for a few seconds after tuning, otherwise the clock
	if b.radio_on {
		pulse := scene.hotspots[scene.clock_hotspot].pulse if scene.clock_hotspot >= 0 else 0
		text: string
		if t - b.tuned_at < 3 {
			st := STATIONS[b.station]
			text = fmt.tprintf("%.1f %s", st.freq, st.name) if st.style != .Static else st.name
		} else {
			text = local_time_string(strings.clone_to_cstring(scene.clock_format, context.temp_allocator))
		}
		lcd_h := min(0.05, 0.285 / (f32(len(text)) * 0.443)) // long names shrink to fit the glass
		world_text(&glow, "radio.lcd", &ui.font_mono_bold, text, 64, xf_point(b.radio, {-0.08, 0.05, 0.0045}), frame_rot(b.radio), xf_dir(b.radio, {1, 0, 0}), lcd_h, .Center, {1.0, 0.42, 0.08}, 4 * (1 + pulse * 2), 2, 14)
	}

	// BT LINK's display: the selected device on top, what it is doing underneath
	{
		fr := b.bt_frame
		snap := bt_snapshot()
		sel, has := bt_selected(&snap)
		top, bottom, count := "BLUETOOTH", "", ""
		switch {
		case snap.status == .Starting:   bottom = "STARTING"
		case snap.status == .No_Tool:    bottom = "INSTALL BLUEZ-UTILS"
		case snap.status == .No_Adapter: bottom = "NO ADAPTER"
		case !has:
			top = "NO HEADPHONES"
			bottom = "PAIRING MODE + SCAN" if snap.status == .Ready else "OFF  SCAN TURNS IT ON"
		case:
			top = strings.to_upper(sel.name, context.temp_allocator)
			count = fmt.tprintf("%d/%d", index_of_device(&snap, sel.mac) + 1, len(snap.devices))
			bottom = "CONNECTED" if sel.connected else "PAIRED  LINK TO CONNECT" if sel.paired else "NEW  LINK TO PAIR"
		}
		if snap.busy != "" do bottom = fmt.tprintf("%s...", snap.busy)
		else if snap.failed != "" && time.duration_seconds(time.tick_since(snap.fail_at)) < 5 do bottom = snap.failed
		xr := xf_dir(fr, {1, 0, 0})
		rot := frame_rot(fr)
		top_h := min(f32(0.026), 0.30 / (f32(max(len(top), 1)) * 0.6))
		world_text(&glow, "bt.top", &ui.font_mono_bold, top, 64, xf_point(fr, {-BT_DISPLAY_W * 0.5 + 0.015, BT_DISPLAY_Y + 0.022, 0.0045}), rot, xr, top_h, .Left, VFD_CYAN, 2.2, 2, 12)
		world_text(&glow, "bt.count", &ui.font_mono_bold, count, 64, xf_point(fr, {BT_DISPLAY_W * 0.5 - 0.015, BT_DISPLAY_Y + 0.022, 0.0045}), rot, xr, 0.018, .Right, VFD_CYAN, 1.4, 2, 12)
		bottom_h := min(f32(0.017), 0.36 / (f32(max(len(bottom), 1)) * 0.6))
		color := BT_BLUE * 1.4 if has && sel.connected && snap.busy == "" else VFD_CYAN
		world_text(&glow, "bt.bottom", &ui.font_mono_bold, bottom, 64, xf_point(fr, {-BT_DISPLAY_W * 0.5 + 0.015, BT_DISPLAY_Y - 0.024, 0.0045}), rot, xr, bottom_h, .Left, color, 1.8, 2, 12)
	}

	// The mirrored scene goes to the reflection pass; the street samples it.
	view, proj := camera_view_proj()
	planes := frustum_planes(proj * view)
	emit :: proc(draws: ^[dynamic]Draw, list: []Draw, mirror: bool, planes: ^[6]Vec4) {
		for d in list {
			md := d
			if mirror {
				md.model = MIRROR_Y * d.model
				// tiny parts are sub-pixel in the low-resolution reflection
				ext := (d.mesh.bounds_max - d.mesh.bounds_min) * linalg.length(d.model[0].xyz)
				if max(ext[0], max(ext[1], ext[2])) < 0.08 do continue
			}
			if !draw_visible(&md, planes) do continue
			append(draws, md)
		}
	}
	emit(refl, solid[:], true, &planes)
	emit(refl, refl_static[:], true, &planes)
	emit(refl, trans[:], true, &planes)
	emit(refl, glow[:], true, &planes)
	// Draw order, nearest and biggest first. The GPU tests depth *before* running a pixel's
	// shader (no shader here discards or writes depth), so whatever is drawn first hides what
	// is behind it for free, and the booth's noise-heavy materials are expensive to shade.
	// The TV screens first: docked, one fills nine tenths of the view, and drawn last (as it
	// was) every booth pixel behind it was shaded and then painted over. The street, then the
	// sky (pinned to the far plane: it only fills what nothing else covered) after everything
	// opaque; then the transparent and glowing things, which must come after what they cover.
	screens := make([dynamic]Draw, context.temp_allocator)
	rest := make([dynamic]Draw, context.temp_allocator)
	for d in solid do append(&screens if d.effect == .Tube else &rest, d)
	emit(draws, screens[:], false, &planes)
	emit(draws, rest[:], false, &planes)
	emit(draws, scene_static[:], false, &planes)
	append(draws, Draw {
		mesh = &scene.quad, model = trs({0, 0, 2}, quat_axis_angle({1, 0, 0}, -math.PI / 2), {60, 60, 1}),
		effect = .Floor, opacity = 1, reflection = true,
	})
	append(draws, sky)
	emit(draws, trans[:], false, &planes)
	emit(draws, glow[:], false, &planes)

	// Docked on a workspace the screen fills the view: no rain or haze in front of it.
	if camera_settled() do return

	// Rain: streaks lit by the booth, thinning out with distance from it.
	fwd := linalg.normalize(cam.target - cam.eye)
	active := int(f32(RAIN_COUNT) * b.rain_amount)
	for d, i in b.rain {
		if i >= active do break
		rel := d.pos - cam.eye
		if linalg.dot(rel, fwd) < 0.4 do continue
		dir := linalg.normalize(Vec3{0.6, -d.speed, 0})
		view := linalg.normalize(rel)
		x := linalg.normalize(dir - view * linalg.dot(dir, view))
		y := linalg.cross(view, x)
		l, wdt := f32(0.22), f32(0.006)
		lit := 0.25 + 1.6 * math.exp(-linalg.length(d.pos - Vec3{0, 1.8, 0.8}) / 1.6)
		append(draws, Draw {
			mesh = &scene.quad, model = Mat4 {
				x.x * l, y.x * wdt, view.x, d.pos.x,
				x.y * l, y.y * wdt, view.y, d.pos.y,
				x.z * l, y.z * wdt, view.z, d.pos.z,
				0, 0, 0, 1,
			},
			color = {d.tint.r, d.tint.g, d.tint.b, 1}, effect = .Glow, intensity = lit * (1 + b.flash * 2),
			opacity = 1, blend = .Additive, no_depth_write = true,
		})
	}

	// Low haze drifting in the alley, tinted by the neon.
	pa, pb := PALETTES[b.palette][0], PALETTES[b.palette][1]
	Haze_Sprite :: struct {
		p: Vec3,
		s: f32,
		c: Vec3,
	}
	haze := [?]Haze_Sprite {
		{{-2.9, 0.6, 1.6}, 3.2, pa * 0.8},
		{{3.0, 0.8, 1.9}, 3.4, pb * 0.8},
		{{0.0, 0.3, 2.4}, 4.0, (pa + pb) * 0.4},
		{{-1.2, 3.4, 1.2}, 3.0, pa},
		{{1.6, 3.6, 1.4}, 3.0, pb * 0.7},
	}
	for hz, i in haze {
		p := hz.p + Vec3{math.sin(t * 0.07 + f32(i)) * 0.4, 0, 0}
		append(draws, Draw {
			mesh = &scene.quad, model = billboard(p, hz.s), color = {hz.c.r, hz.c.g, hz.c.b, 1},
			effect = .Glow, intensity = 0.05, opacity = 1, blend = .Additive, no_depth_write = true,
		})
	}
}

booth_uniforms :: proc(u: ^Frame_Uniforms) {
	b := &booth
	n := 0
	push :: proc(u: ^Frame_Uniforms, n: ^int, a, bb: Vec3, range: f32, c: Vec3) {
		if n^ >= MAX_LIGHTS do return
		u.lights_a[n^] = {a.x, a.y, a.z, range}
		u.lights_b[n^] = {bb.x, bb.y, bb.z, 0}
		u.lights_c[n^] = {c.r, c.g, c.b, 0}
		n^ += 1
	}
	// the pistol's muzzle flash lights up the booth for a moment
	if b.gun_flash > 0 do push(u, &n, b.gun_muzzle, b.gun_muzzle, 3.5, Vec3{1.0, 0.65, 0.3} * 9 * b.gun_flash)
	// Monitor glow: the main screen on its own, the others in groups.
	groups := [4][]int{{0}, {1, 7}, {2, 3}, {4, 5, 6, 8}}
	for g in groups {
		sum: Vec3
		lo, hi := Vec3{1e9, 1e9, 1e9}, Vec3{-1e9, -1e9, -1e9}
		for i in g {
			if i >= len(scene.workspaces) do continue
			ws := &scene.workspaces[i]
			s := &ws.screen
			c := s.tint if ws_window_count(ws) == 0 else Vec3{0.6, 0.68, 0.9}
			sum += c * s.height * s.height * s.aspect * (0.55 + 0.45 * scene.hotspots[ws.hotspot].veins) * b.power_anim[i]
			p := s.pos + s.normal * 0.6
			lo = linalg.min(lo, p)
			hi = linalg.max(hi, p)
		}
		if lo.x > hi.x do continue
		mid := (lo + hi) * 0.5
		push(u, &n, {lo.x, mid.y, mid.z}, {hi.x, mid.y, mid.z}, 2.6, sum * 2.6)
	}
	fan_glows := [3]f32{0.15, 0.7, 1.0}
	for l in b.lights {
		c := l.color if l.role < 0 else PALETTES[b.palette][l.role] * l.color.r
		scale := flicker(l.flicker)
		#partial switch l.group {
		case .Lamp_L: scale *= b.lamp_level[0]
		case .Lamp_R: scale *= b.lamp_level[1]
		case .Fan:    scale *= fan_glows[b.fan_speed]
		}
		push(u, &n, l.a, l.b, l.range, c * scale)
	}
	u.world = {f32(n), BOOTH_FOG, 1, b.flash}
	u.booth_params = {b.rain_amount, b.audio, 0, 0}
	drawers_uniforms(u)
}

booth_shutdown :: proc() {
	b := &booth
	audio_shutdown()
	drawers_shutdown()
	free_model :: proc(m: ^Model) {
		for &p in m.parts do mesh_free_now(&p.mesh)
		delete(m.parts)
		for &p in m.far do mesh_free_now(&p.mesh)
		delete(m.far)
	}
	for &p in b.statics do mesh_free_now(&p.mesh)
	delete(b.statics)
	for &p in b.far_statics do mesh_free_now(&p.mesh)
	delete(b.far_statics)
	for &p in b.refl_statics do mesh_free_now(&p.mesh)
	delete(b.refl_statics)
	for m in ([]^Mesh{&b.box, &b.tube, &b.bulb, &b.led, &b.globe, &b.filament, &b.headphones, &b.tv_glass, &b.port_ring}) do mesh_free_now(m)
	delete(b.bt_mac)
	for m in ([]^Model{&b.gun, &b.knob_s, &b.knob_l, &b.button, &b.key, &b.fan, &b.cone, &b.surround, &b.tweeter, &b.drawer, &b.tray, &b.tv}) do free_model(m)
	for t in b.hole_tex do texture_release(t)
	for &m in b.drawer_items do free_model(&m)
	for &m in loose_models do free_model(&m)
	for &ls in LOOSE_SHAPES {
		if h, ok := ls.shape.(Phys_Hull); ok do delete(h.points)
	}
	LOOSE_SHAPES = {}
	physics_shutdown()
	for &m in b.monitor do free_model(&m)
	for &g in b.glass do mesh_free_now(&g)
	delete(b.faces)
	delete(b.neon)
	delete(b.lights)
	delete(b.occluders)
	for p in b.props do if p.screen >= 0 do delete(p.name)
	delete(b.props)
	delete(b.glow_faces)
	delete(b.string_bulbs)
	for &st in b.stats_text do delete(st)
	for s in b.signs {
		if strings.has_prefix(s.id, "sign.l.") || strings.has_prefix(s.id, "sign.r.") do delete(s.id)
	}
	delete(b.signs)
}

@(private)
ao_cache_path :: proc() -> string {
	base := os.get_env("XDG_CACHE_HOME", context.temp_allocator)
	if base == "" do base = fmt.tprintf("%s/.cache", os.get_env("HOME", context.temp_allocator))
	return fmt.tprintf("%s/wc/booth-ao.bin", base)
}

@(private)
sorted_keys :: proc(m: map[Mat_Key]Builder) -> []Mat_Key {
	keys := make([dynamic]Mat_Key, context.temp_allocator)
	for k in m do append(&keys, k)
	slice.sort_by(keys[:], proc(a, b: Mat_Key) -> bool {
		if a.effect != b.effect do return a.effect < b.effect
		if a.kind != b.kind do return a.kind < b.kind
		for i in 0 ..< 3 do if a.color[i] != b.color[i] do return a.color[i] < b.color[i]
		return !a.detail && b.detail
	})
	return keys[:]
}
