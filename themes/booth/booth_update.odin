// Clicking props, and the booth's per-frame update (lights, animation, weather).
package booth

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:math"
import "core:math/linalg"

// ---------------------------------------------------------------------------- interaction

// World-space pick box of a prop (monitor controls follow their screen; drawers slide).
@(private)
prop_box :: proc(p: ^Prop) -> (center: Vec3, rot: Quat) {
	if p.screen >= 0 && p.screen < len(scene.workspaces) {
		s := &scene.workspaces[p.screen].screen
		return s.pos + s.right * p.center.x + s.up * p.center.y + s.normal * p.center.z, s.rot
	}
	center, rot = p.center, p.rot
	if p.kind == .Drawer {
		center += linalg.mul(rot, Vec3{0, 0, 1}) * ease_in_out_cubic(booth.drawer_anim[p.index]) * 0.32
	}
	return
}

// The nearest prop under a ray, and its distance.
booth_pick :: proc(ray: Ray) -> (index: int, t: f32) {
	index, t = -1, max(f32)
	for &p, i in booth.props {
		c, r := prop_box(&p)
		if t0, ok := ray_box(ray, c, r, p.half); ok && t0 < t do index, t = i, t0
	}
	return
}

// The nearest of one monitor's frame controls under a ray (docked: the TV's frame).
booth_pick_on_screen :: proc(ray: Ray, screen: int) -> int {
	best, best_t := -1, max(f32)
	for &p, i in booth.props {
		if p.screen != screen || p.kind < .Tv_Plate do continue
		c, r := prop_box(&p)
		if t, ok := ray_box(ray, c, r, p.half); ok && t < best_t do best, best_t = i, t
	}
	return best
}

// Where a ray enters an oriented box (centre c, rotation r, half extents), if it does.
@(private = "file")
ray_box :: proc(ray: Ray, c: Vec3, r: Quat, half: Vec3) -> (t: f32, ok: bool) {
	inv := linalg.quaternion_inverse(r)
	o := linalg.mul(inv, ray.origin - c)
	d := linalg.mul(inv, ray.dir)
	t0, t1 := f32(-1e9), f32(1e9)
	for k in 0 ..< 3 {
		if abs(d[k]) < 1e-7 {
			if abs(o[k]) > half[k] do return 0, false
			continue
		}
		a := (-half[k] - o[k]) / d[k]
		bb := (half[k] - o[k]) / d[k]
		if a > bb do a, bb = bb, a
		t0 = max(t0, a)
		t1 = min(t1, bb)
		if t0 > t1 do return 0, false
	}
	return t0, t0 > 0
}

// What a prop says in its tooltip: its name and what clicking does.
booth_tooltip :: proc() -> (name, action: string, ok: bool) {
	b := &booth
	if dn, da, dok := drawers_tooltip(); dok do return dn, da, true
	if b.hover < 0 || b.hover >= len(b.props) do return "", "", false
	p := &b.props[b.hover]
	rain := [3]string{"lighter rain", "stop the rain", "heavy rain"}
	fan := [3]string{"start", "faster", "stop"}
	switch p.kind {
	case .Monitor_Power:   action = "turn off" if b.power[p.index] else "turn on"
	case .Monitor_Channel: action = "change channel"
	case .Radio_Power:     action = "turn off" if b.radio_on else "turn on"
	case .Radio_Tune:      action = fmt.tprintf("next station  (%s %.1f)", STATIONS[b.station].name, STATIONS[b.station].freq)
	case .Radio_Volume:    action = fmt.tprintf("volume %d/3", b.volume + 1)
	case .Deck:            action = fmt.tprintf("%s  (%s)", "pause" if b.deck_playing[p.index] else "play", music_tape_label(p.index))
	case .Deck_Next:       action = "next track"
	case .Drawer:          action = "close" if b.drawer_open[p.index] else "open"
	case .Lights:          action = "change the neon colours"
	case .Rain:            action = rain[b.rain_level]
	case .Fan:             action = fan[b.fan_speed]
	case .Lamp:            action = "turn off" if b.lamp_on[p.index] else "turn on"
	case .Rack:            action = "reboot"
	case .Speaker:         action = "thump"
	case .Floor_TV:        action = "kick it"
	case .Tv_Plate:        action = "back to the booth" if p.screen == scene.current else "go to this workspace"
	case .Tv_Bulb:         action = fmt.tprintf("go to workspace %d", p.index + 1)
	case .Tv_Layout:       action = "use this layout"
	case .Tv_Mode:         action = "plain / CRT"
	case .Tv_Glare:        action = "glare on the glass: click +10%, right-click or scroll down to lower"
	case .Tv_Dot:          action = "CRT pixel size: click or scroll up for bigger, right-click or scroll down for smaller"
	case .Gun:             action = "pick it up (then click a screen to shoot it; right-click puts it down)"
	case .Bt_Unit:         action = "back to the booth" if bt_view_active() else "zoom in"
	case .Bt_Select:       action = "next device" if bt_view_active() else "zoom in"
	case .Bt_Link:
		snap := bt_snapshot()
		action = "connect (pair if new)"
		if d, found := bt_selected(&snap); found && d.connected do action = fmt.tprintf("disconnect %s", d.name)
		else if found do action = fmt.tprintf("connect %s", d.name)
	case .Bt_Scan:         action = "search for headphones (put them in pairing mode)" if bt_view_active() else "zoom in"
	}
	return p.name, action, true
}

// ---------------------------------------------------------------------------- update

@(private)
rain_spawn :: proc(y: f32) -> Drop {
	b := &booth
	tint := Vec3{0.75, 0.85, 1.0}
	r := rng_float(&b.rng)
	if r < 0.3 do tint = {1.0, 0.45, 0.8}
	else if r < 0.5 do tint = {0.45, 0.9, 1.0}
	return {pos = {rng_range(&b.rng, -3.1, 3.3), y, rng_range(&b.rng, 1.3, 8.5)}, speed = rng_range(&b.rng, 7, 10), tint = tint}
}

@(private)
hash1 :: proc(x: f32) -> f32 {
	v := math.sin(x * 12.9898) * 43758.5453
	return v - math.floor(v)
}

// Neon stutter: steady most of the time with short bursts of flicker, and every tube
// stutters for a moment right after the colour scheme changes.
@(private)
flicker :: proc(seed: f32) -> f32 {
	t := scene.time
	if t - booth.palette_t < 0.6 {
		return 0.05 if hash1(math.floor(t * 30) + seed * 7 + 3) < 0.5 else 1
	}
	if seed == 0 do return 1
	period := 7 + seed * 9
	if math.mod(t + seed * 31, period) > 0.9 do return 1
	return 0.08 if hash1(math.floor(t * 24) + seed * 100) < 0.45 else 1
}

booth_update :: proc(dt: f32) {
	b := &booth
	// the frame bulbs: the one for where you are lit, those with windows glowing; a
	// filament heats up fast and cools slowly
	for k in 0 ..< MAX_WORKSPACES {
		want := f32(0)
		if k < len(scene.workspaces) {
			if k == scene.current do want = 1
			else if ws_window_count(&scene.workspaces[k]) > 0 do want = 0.22
		}
		b.bulb_heat[k] = damp(b.bulb_heat[k], want, 16 if want > b.bulb_heat[k] else 3, dt)
	}
	for &ws, i in scene.workspaces {
		s := &ws.screen
		mode := 1 if s.effect == .CRT else 0
		b.mode_turn[i] = damp(b.mode_turn[i], f32(mode * 2 - 1) * 0.8, 12, dt)
		// 1x fully left, MAX_DOT fully right
		b.dot_turn[i] = damp(b.dot_turn[i], (f32(clamp(s.dot, 1, MAX_DOT) - 1) / f32(MAX_DOT - 1) * 2 - 1) * 2.2, 12, dt)
		b.glare_press[i] = max(b.glare_press[i] - dt * 4, 0)
	}
	t := scene.time

	rain_target := [3]f32{1, 0.35, 0}
	b.rain_amount = damp(b.rain_amount, rain_target[b.rain_level], 2, dt)
	for &d in b.rain {
		d.pos.y -= d.speed * dt
		d.pos.x += 0.6 * dt
		if d.pos.y < 0 || d.pos.x > 3.4 do d = rain_spawn(rng_range(&b.rng, 5.2, 6.0))
	}
	// lightning: wc.lightning() (or the timer) starts a strike, a double flash
	if t >= scene.next_lightning {
		b.strike = 0
		scene.next_lightning = t + rng_range(&b.rng, 14, 38)
	}
	b.strike += dt
	s := b.strike
	b.flash = math.exp(-s * 16) * 0.9 + (math.exp(-(s - 0.16) * 9) * 0.6 if s > 0.16 else 0)
	if s > 3 do b.flash = 0

	// CRTs take a moment to power up or down
	for i in 0 ..< MAX_WORKSPACES {
		target := f32(1) if b.power[i] else 0
		rate := f32(1.6) if b.power[i] else 2.4
		if b.power_anim[i] < target do b.power_anim[i] = min(b.power_anim[i] + dt * rate, 1)
		if b.power_anim[i] > target do b.power_anim[i] = max(b.power_anim[i] - dt * rate, 0)
		if i < len(scene.workspaces) do scene.workspaces[i].screen.power = b.power_anim[i]
	}

	// music: the meters follow the real output (audio.odin)
	station := STATIONS[b.station]
	audio_update(dt)
	b.audio = sound_view.level
	if b.radio_on do b.needle = damp(b.needle, (station.freq - 87.5) / 21, 5, dt)

	for i in 0 ..< 2 {
		if b.deck_playing[i] do b.reel[i] += dt * 2.4
		b.key_press[i] = damp(b.key_press[i], 1 if b.deck_playing[i] else 0, 20, dt)
		b.bt_press[i] = max(b.bt_press[i] - dt * 4, 0)
		if i == 0 && b.bt_view && !scene_looking_at() do b.bt_view = false // flew somewhere else
		if i == 0 {
			snap := bt_snapshot()
			sel, has := bt_selected(&snap)
			b.bt_glow = damp(b.bt_glow, 1 if has && sel.connected else 0, 4, dt)
			b.gun_recoil = max(b.gun_recoil - dt * 7, 0)
			b.gun_flash = max(b.gun_flash - dt * 16, 0)
			gun_apply_look(dt)
		}
		b.next_press[i] = max(b.next_press[i] - dt * 5, 0)
		b.thump[i] = max(b.thump[i] - dt * 3, 0)
		b.lamp_level[i] = damp(b.lamp_level[i], 1 if b.lamp_on[i] else 0, 14, dt)
	}
	for i in 0 ..< 12 do b.drawer_anim[i] = damp(b.drawer_anim[i], 1 if b.drawer_open[i] else 0, 9, dt)
	spins := [3]f32{0, 4, 14}
	b.fan_spin = damp(b.fan_spin, spins[b.fan_speed], 1.5, dt)
	b.fan_angle += b.fan_spin * dt
	b.rack_boot += dt
	b.tv_kick = max(b.tv_kick - dt * 2, 0)
	for &p, i in b.props do p.hover = damp(p.hover, 1 if i == b.hover else 0, 14, dt)

	if t >= b.stats_next do stats_update()
	drawers_update(dt)
}

// Live numbers for the SYS screen, from /proc and /sys, once a second.
@(private)
stats_update :: proc() {
	b := &booth
	b.stats_next = scene.time + 1
	read :: proc(path: string) -> string {
		data, err := os.read_entire_file(path, context.temp_allocator)
		return string(data) if err == nil else ""
	}
	if s := read("/proc/stat"); s != "" {
		nl := strings.index_byte(s, '\n')
		fields := strings.fields(s[:nl] if nl > 0 else s, context.temp_allocator)
		total, idle: u64
		for f, i in fields[1:] {
			v, _ := strconv.parse_u64(f)
			total += v
			if i == 3 || i == 4 do idle += v
		}
		busy := total - idle
		if b.cpu_prev[1] > 0 && total > b.cpu_prev[1] {
			b.stats[0] = f32(busy - b.cpu_prev[0]) / f32(total - b.cpu_prev[1])
		}
		b.cpu_prev = {busy, total}
	}
	if s := read("/proc/meminfo"); s != "" {
		total, avail: f32
		it := s
		for line in strings.split_lines_iterator(&it) {
			f := strings.fields(line, context.temp_allocator)
			if len(f) < 2 do continue
			v, _ := strconv.parse_f64(f[1])
			if f[0] == "MemTotal:" do total = f32(v)
			if f[0] == "MemAvailable:" do avail = f32(v)
		}
		if total > 0 do b.stats[1] = 1 - avail / total
	}
	temp := f32(0)
	for z in 0 ..< 12 {
		kind := strings.trim_space(read(fmt.tprintf("/sys/class/thermal/thermal_zone%d/type", z)))
		if kind == "" do break
		if kind == "x86_pkg_temp" || temp == 0 {
			v, _ := strconv.parse_f64(strings.trim_space(read(fmt.tprintf("/sys/class/thermal/thermal_zone%d/temp", z))))
			temp = f32(v) / 1000
			if kind == "x86_pkg_temp" do break
		}
	}
	b.stats[2] = clamp((temp - 30) / 70, 0, 1)
	rate := f32(0)
	if s := read("/proc/net/dev"); s != "" {
		bytes: u64
		it := s
		for line in strings.split_lines_iterator(&it) {
			colon := strings.index_byte(line, ':')
			if colon < 0 || strings.trim_space(line[:colon]) == "lo" do continue
			f := strings.fields(line[colon + 1:], context.temp_allocator)
			if len(f) < 9 do continue
			rx, _ := strconv.parse_u64(f[0])
			tx, _ := strconv.parse_u64(f[8])
			bytes += rx + tx
		}
		if b.net_prev > 0 && bytes >= b.net_prev do rate = f32(bytes - b.net_prev)
		b.net_prev = bytes
	}
	b.stats[3] = clamp(math.log10(1 + rate) / 7, 0, 1)
	for &st in b.stats_text do delete(st)
	b.stats_text[0] = fmt.aprintf("CPU %3d%%", int(b.stats[0] * 100))
	b.stats_text[1] = fmt.aprintf("RAM %3d%%", int(b.stats[1] * 100))
	b.stats_text[2] = fmt.aprintf("TMP %3dC", int(temp))
	b.stats_text[3] = fmt.aprintf("NET %s", human_rate(rate))
}

@(private = "file")
human_rate :: proc(r: f32) -> string {
	if r > 1e6 do return fmt.tprintf("%.1fM", r / 1e6)
	if r > 1e3 do return fmt.tprintf("%.0fK", r / 1e3)
	return fmt.tprintf("%.0fB", r)
}
