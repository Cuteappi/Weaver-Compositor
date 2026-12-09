// The audio thread: mixing the radio, the decks and the sounds, and the pistol's shot.
package booth

import "core:sync"
import sdl "vendor:sdl3"
import "core:math"
import "base:runtime"
import "core:c"
import "core:simd/x86"

// ---------------------------------------------------------------------------- audio thread

@(private)
sound_callback :: proc "c" (userdata: rawptr, stream: ^sdl.AudioStream, additional_amount, total_amount: c.int) {
	context = runtime.default_context()
	frames := int(additional_amount) / 8
	buf: [16 * AU_BLOCK][2]f32
	for frames > 0 {
		n := min((frames + AU_BLOCK - 1) / AU_BLOCK * AU_BLOCK, len(buf))
		sound_render(buf[:n])
		sdl.PutAudioStreamData(stream, &buf, c.int(n * 8))
		frames -= n
	}
}

// Renders output (a multiple of AU_BLOCK frames). Runs on the audio thread, or in tests.
sound_render :: proc(out: [][2]f32) #no_bounds_check {
	// Flush denormals to zero: decaying filters and reverbs otherwise crawl through tiny
	// numbers the CPU handles a hundred times slower.
	csr := denormals_off()
	defer denormals_restore(csr)
	sound_commands()
	for b := 0; b + AU_BLOCK <= len(out); b += AU_BLOCK {
		block := out[b:b + AU_BLOCK]
		render_source(block)
		finish_block(block)
	}
	m := &sound.meters
	sync.atomic_store_explicit(&sound.pub_level, transmute(u32)math.sqrt(m.ms), .Relaxed)
	sync.atomic_store_explicit(&sound.pub_low, transmute(u32)math.sqrt(m.low_ms), .Relaxed)
	sync.atomic_store_explicit(&sound.pub_high, transmute(u32)math.sqrt(m.high_ms), .Relaxed)
	for i in 0 ..< 8 do sync.atomic_store_explicit(&sound.pub_bands[i], transmute(u32)math.sqrt(m.band_ms[i]), .Relaxed)
	sync.atomic_store_explicit(&sound.pub_kicks, m.kicks, .Relaxed)
}

@(enable_target_feature = "sse")
denormals_off :: proc() -> u32 {
	when ODIN_ARCH == .amd64 {
		csr := x86._mm_getcsr()
		x86._mm_setcsr(csr | 0x8040) // flush-to-zero and denormals-are-zero
		return csr
	} else {
		return 0
	}
}

@(enable_target_feature = "sse")
denormals_restore :: proc(csr: u32) {
	when ODIN_ARCH == .amd64 do x86._mm_setcsr(csr)
}

@(private = "file")
sound_commands :: proc() {
	r := sync.atomic_load_explicit(&sound.cmd_r, .Relaxed)
	w := sync.atomic_load_explicit(&sound.cmd_w, .Acquire)
	for ; r != w; r += 1 {
		cmd := sound.cmds[r % SOUND_CMDS]
		switch cmd.kind {
		case .Source:
			sound.want = Audio_Source(cmd.a)
		case .Station:
			sound.radio_index = clamp(int(cmd.a), 0, len(STATIONS) - 1)
			sound.radio_style = STATIONS[sound.radio_index].style
			sound.restart = true
			if cmd.f > 0 {
				sound.burst = 1
				sound.whistle = 0
				sound.retune = i32(AU_SR * 0.35)
			} else {
				sound.retune = 0
			}
		case .Volume:
			sound.volume_target = cmd.f
		case .Next:
			tape_next(int(cmd.a))
		case .Thump:
			sound.thump_t = 0.0001
			sound.thump_ph = 0
		case .Click:
			sound.click_t = 0.0001
		case .Shot:
			sound.shot_t = 0.0001
			sound.shot_lp, sound.shot_lp2, sound.shot_ph = 0, 0, 0
			sound.shot_seed = au_f(&sound.rng)
			sound.shot_mech_c = {svf_coef(2400 + 500 * sound.shot_seed, 0.93), svf_coef(4300 + 300 * sound.shot_seed, 0.95), svf_coef(6100 - 700 * sound.shot_seed, 0.96)}
		case .Degauss:
			sound.degauss_t = 0.0001
		case .Impact:
			impact_start(Impact_Material(cmd.a & 0xff), cmd.f, f32((cmd.a >> 8) - 128) / 100)
		}
	}
	sync.atomic_store_explicit(&sound.cmd_r, r, .Release)
}

@(private = "file")
tape_next :: proc(deck: int) {
	tape := TAPE_A[:] if deck == 0 else TAPE_B[:]
	sound.tape_track[deck] = (sound.tape_track[deck] + 1) % len(tape)
	t := tape[sound.tape_track[deck]]
	player_start(sound.players[1 + deck], t.style, t.seed)
	sound.tape_gap[deck] = 0
	sync.atomic_store_explicit(&sound.pub_track[deck], i32(sound.tape_track[deck]), .Release)
}

// A tape plays its track; at the end, a second of leader hiss, then the next track.
@(private = "file")
render_tape :: proc(deck: int, out: [][2]f32) {
	p := sound.players[1 + deck]
	if sound.tape_gap[deck] > 0 {
		for &o in out {
			h := au_bi(&sound.rng) * 0.002
			o = {h, h}
		}
		sound.tape_gap[deck] -= i32(len(out))
		if sound.tape_gap[deck] <= 0 do tape_next(deck)
		return
	}
	player_render(p, out)
	if p.finished do sound.tape_gap[deck] = i32(AUDIO_RATE * 6 / 5)
}

// Deck B with your files: the decoder's ring, or silence while it catches up.
@(private = "file")
render_feed :: proc(out: [][2]f32, f: ^Music_Feed, gain: f32 = 0.6) #no_bounds_check {
	flush := sync.atomic_load_explicit(&f.flush, .Acquire)
	w := sync.atomic_load_explicit(&f.w, .Acquire)
	r := sync.atomic_load_explicit(&f.r, .Relaxed)
	if flush != f.seen_flush {
		f.seen_flush = flush
		r = w
	}
	cap_frames := u64(len(f.ring) / 2)
	// (gain: mastered records are louder than our mixes)
	for &o in out {
		if r < w {
			slot := int(r % cap_frames) * 2
			o = {f.ring[slot] * gain, f.ring[slot + 1] * gain}
			r += 1
		} else {
			o = {}
		}
	}
	sync.atomic_store_explicit(&f.r, r, .Release)
}

// Radio static: band-passed noise with crackle; tuning adds a heterodyne whistle sweeping
// down as the dial passes the carrier.
@(private = "file")
static_sample :: proc(level: f32) -> f32 {
	n := au_bi(&sound.rng)
	_, bp, _ := svf(&sound.static_f, &sound.static_c, n)
	x := bp * 0.8 + n * 0.12
	if au_next(&sound.rng) % 3000 == 0 do x += au_bi(&sound.rng) * 0.8
	if sound.burst > 0 {
		f := 300 + 2600 * sound.burst * sound.burst
		sound.whistle = au_frac(sound.whistle + f / AU_SR)
		x += math.sin(AU_TAU * sound.whistle) * 0.12 * sound.burst
	}
	return x * level
}

@(private = "file")
render_source :: proc(out: [][2]f32) #no_bounds_check {
	for &o in sound.mix do o = {}
	mix := sound.mix[:len(out)]
	switch sound.source {
	case .None:
	case .Radio:
		if sound.retune > 0 do sound.retune -= i32(len(out))
		if sound.restart && sound.retune <= 0 && sound.radio_gain <= 0.001 {
			// the old station has faded out: the new one starts a fresh song
			sound.restart = false
			sound.radio_live = sound.radio_style != .Static
			if sound.radio_live {
				sound.radio_seed = au_next(&sound.rng)
				player_start(sound.players[0], sound.radio_style, sound.radio_seed)
			}
		}
		p := sound.players[0]
		// a station with a stream plays it; while it connects there is static; offline
		// (or a dead stream) it synthesizes its style instead
		streamed := STATIONS[sound.radio_index].url != ""
		state := sync.atomic_load_explicit(&sound.radio_feed.state, .Acquire)
		live_stream := streamed && state == RADIO_PLAYING
		connecting := streamed && state == RADIO_CONNECTING
		if live_stream {
			render_feed(mix, &sound.radio_feed, 0.55)
		} else if sound.radio_live && !connecting {
			player_render(p, mix)
			// the station plays on: a new song when one ends
			if p.finished do player_start(p, sound.radio_style, au_next(&sound.rng))
		}
		target := f32(1) if (sound.radio_live || live_stream) && !sound.restart else 0
		for &o in mix {
			sound.radio_gain += clamp(target - sound.radio_gain, -1 / (AU_SR * 0.01), 1 / (AU_SR * 0.08))
			level: f32 = 0.32 if (sound.radio_style == .Static || connecting) && !sound.restart else 0
			if connecting do level = 0.12 // faint hiss while the stream comes in
			if sound.burst > 0 {
				level = max(level, 0.45 * sound.burst)
				sound.burst = max(sound.burst - 1 / (AU_SR * 0.45), 0)
			}
			st := static_sample(level) if level > 0 else 0
			o = {o[0] * sound.radio_gain + st, o[1] * sound.radio_gain + st}
		}
	case .Deck_A:
		render_tape(0, mix)
	case .Deck_B:
		if len(sound.feed.files) > 0 do render_feed(mix, &sound.feed)
		else do render_tape(1, mix)
	}
	copy(out, mix)
}

// Source crossfade, speaker thump, limiter, meters, volume, deck clicks, DC blocking.
@(private = "file")
finish_block :: proc(out: [][2]f32) #no_bounds_check {
	m := &sound.meters
	lim_rel := f32(0.99985) // ~140 ms
	dc_k := f32(0.9987)     // ~10 Hz
	k_rms := 1 - au_pole(0.06)
	k_band := 1 - au_pole(0.05)
	lp_k := au_pole_hz(140)
	hi_k := au_pole_hz(3500)
	for &o in out {
		// one source at a time: fade the old one out before the new one comes in
		if sound.source != sound.want {
			sound.src_gain -= 1 / (AU_SR * 0.012)
			if sound.src_gain <= 0 {
				sound.src_gain = 0
				sound.source = sound.want
			}
		} else {
			sound.src_gain = min(sound.src_gain + 1 / (AU_SR * 0.02), 1)
		}
		l, r := o[0] * sound.src_gain, o[1] * sound.src_gain

		// a gunshot: a sharp crack of noise, a low body thump under it, and a short tail
		// bouncing off the alley walls
		if sound.shot_t > 0 || sound.verb.energy > 1e-5 {
			// the dry shot (mono) and what of it goes to the room
			x, wet_in := shot_sample(sound.shot_t)
			if sound.shot_t > 0 {
				sound.shot_t += 1 / AU_SR
				if sound.shot_t > 1.2 do sound.shot_t = 0
			}
			wl, wr := shot_room(wet_in)
			l += x + wl
			r += x + wr
		}
		if sound.degauss_t > 0 {
			// the relay's clack, then the coil's mains hum (100 Hz and its overtones, buzzy)
			// swelling and dying away as the thermistor heats up
			t := sound.degauss_t
			clack := au_bi(&sound.rng) * math.exp(-t / 0.006) * 0.16
			hum := math.sin(AU_TAU * 100 * t) + 0.5 * math.sin(AU_TAU * 200 * t) + 0.3 * math.sin(AU_TAU * 300 * t) + 0.15 * math.sin(AU_TAU * 500 * t)
			env := min(t / 0.03, 1) * math.exp(-t / 0.22) * 0.09
			x := clack + hum * env
			l += x
			r += x
			sound.degauss_t += 1 / AU_SR
			if t > 1.2 do sound.degauss_t = 0
		}
		il, ir := impact_sample() // cans, bottles, crates striking things
		l += il
		r += ir
		if sound.thump_t > 0 {
			t := sound.thump_t
			f := 42 + 90 * math.exp(-t / 0.03)
			sound.thump_ph = au_frac(sound.thump_ph + f / AU_SR)
			x := math.sin(AU_TAU * sound.thump_ph) * math.exp(-t / 0.18) * min(t / 0.002, 1) * 0.7
			l += x
			r += x
			sound.thump_t += 1 / AU_SR
			if t > 1.2 do sound.thump_t = 0
		}

		// soft limiter: instant attack on the peak envelope, slow release, then a soft
		// clip that can approach but never reach full scale
		peak := max(abs(l), abs(r))
		sound.lim_env = peak if peak > sound.lim_env else sound.lim_env * lim_rel
		target := f32(1) if sound.lim_env < 0.7 else 0.7 / sound.lim_env
		sound.lim_gain = target if target < sound.lim_gain else sound.lim_gain + (target - sound.lim_gain) * 0.0005
		l = soft_clip(l * sound.lim_gain)
		r = soft_clip(r * sound.lim_gain)

		// meters (before the volume knob)
		mono := (l + r) * 0.5
		m.ms += (mono * mono - m.ms) * k_rms
		m.lp1 = mono + (m.lp1 - mono) * lp_k
		m.lp2 = m.lp1 + (m.lp2 - m.lp1) * lp_k
		m.low_ms += (m.lp2 * m.lp2 - m.low_ms) * k_rms
		m.hp_lp = mono + (m.hp_lp - mono) * hi_k
		hi := mono - m.hp_lp
		m.high_ms += (hi * hi - m.high_ms) * k_rms
		for i in 0 ..< 8 {
			_, bp, _ := svf(&m.band[i], &m.band_c[i], mono)
			m.band_ms[i] += (bp * bp - m.band_ms[i]) * k_band
		}
		// kick detector: the bass envelope jumping well above its recent average
		al := abs(m.lp2)
		m.fast = al if al > m.fast else m.fast * 0.9995
		m.slow += (m.fast - m.slow) * 0.00008
		m.since_kick += 1
		if m.fast > m.slow * 1.6 && m.fast > 0.04 && m.since_kick > AUDIO_RATE * 3 / 20 {
			m.kicks += 1
			m.since_kick = 0
		}

		sound.volume += (sound.volume_target - sound.volume) * 0.0005
		l *= sound.volume
		r *= sound.volume

		if sound.click_t > 0 {
			t := sound.click_t
			x := (au_bi(&sound.rng) * math.exp(-t / 0.004) * 0.1 + math.sin(AU_TAU * 1150 * t) * math.exp(-t / 0.01) * 0.05) * (0.3 + sound.volume)
			l += x
			r += x
			sound.click_t += 1 / AU_SR
			if t > 0.08 do sound.click_t = 0
		}

		// DC blocker
		for ch in 0 ..< 2 {
			x := l if ch == 0 else r
			y := x - sound.dc[ch][0] + dc_k * sound.dc[ch][1]
			sound.dc[ch] = {x, y}
			if ch == 0 do l = y
			else do r = y
		}
		o = {clamp(l, -1, 1), clamp(r, -1, 1)}
	}
}

// Linear up to 0.9, then a tanh shoulder up to 0.98.
@(private = "file")
soft_clip :: #force_inline proc(x: f32) -> f32 {
	a := abs(x)
	if a <= 0.9 do return x
	y := 0.9 + 0.08 * au_soft((a - 0.9) / 0.08)
	return y if x > 0 else -y
}

// ---------------------------------------------------------------------------- the pistol

// The booth's acoustics for the gunshot: a Schroeder reverb (four damped comb filters
// into two allpasses, per side, the right's delays a little longer so the tail is wide),
// and the slap of the street's far wall a sixth of a second later.
Shot_Room :: struct {
	comb:    [2][4][2400]f32,
	comb_i:  [2][4]int,
	comb_lp: [2][4]f32,
	ap:      [2][2][800]f32,
	ap_i:    [2][2]int,
	slap:    [8192]f32,
	slap_i:  int,
	slap_lp: f32,
	energy:  f32, // a running level of the tail, to stop working when it has died away
}

@(private = "file")
COMB_LEN := [4]int{1617, 1760, 1902, 2038} // 34-42 ms at 48 kHz
@(private = "file")
AP_LEN := [2]int{556, 222}
@(private = "file")
SLAP_LEN :: 7700 // 160 ms

// One sample of the gunshot, `t` seconds in (0: none; the room still rings): the dry
// sound, and what of it is sent to the room.
@(private = "file")
shot_sample :: proc(t: f32) -> (dry, send: f32) {
	if t <= 0 do return 0, 0
	n := au_bi(&sound.rng)
	// the crack: the muzzle blast's leading edge, a hard click and a few ms of hiss
	crack := n * math.exp(-t / 0.0022) * 1.3 + (1.0 if t < 0.00035 else 0)
	// the blast: noise through a two-pole lowpass that closes from bright to dull
	k := 0.9 * math.exp(-t / 0.018) + 0.035
	sound.shot_lp += (n - sound.shot_lp) * k
	sound.shot_lp2 += (sound.shot_lp - sound.shot_lp2) * k
	blast := sound.shot_lp2 * math.exp(-t / 0.05) * 2.2
	// the thump in the chest: a sine dropping from 170 to 52 Hz
	f := 52 + 118 * math.exp(-t / 0.011)
	sound.shot_ph = au_frac(sound.shot_ph + f / AU_SR)
	thump := math.sin(AU_TAU * sound.shot_ph) * math.exp(-t / 0.035) * 1.1 // a punch, not a note
	body := (crack + blast + thump) * min(t / 0.0002, 1)
	body = math.tanh(body * 1.6) * 0.95 // driven hard, the way a mic clips on a gunshot
	// the slide: back and home again, two short metal clacks ringing at the slide's pitch
	mech := f32(0)
	ex := f32(0)
	for hit, i in ([2]f32{0.055, 0.092}) {
		if t > hit {
			ht := t - hit
			ex += n * math.exp(-ht / 0.0025) * (1.0 if i == 0 else 0.75)
		}
	}
	_, bp0, _ := svf(&sound.shot_mech[0], &sound.shot_mech_c[0], ex)
	_, bp1, _ := svf(&sound.shot_mech[1], &sound.shot_mech_c[1], ex)
	mech += (bp0 * 0.5 + bp1 * 0.35) * 1.4
	// the spent casing: bounces on the counter, each sooner and softer than the last
	cx := f32(0)
	bounce := f32(0.36 + 0.06 * sound.shot_seed)
	gap := f32(0.11)
	amp := f32(1)
	for _ in 0 ..< 5 {
		if t > bounce && t < bounce + 0.003 do cx += n * amp
		bounce += gap
		gap *= 0.62
		amp *= 0.55
	}
	_, bp2, _ := svf(&sound.shot_mech[2], &sound.shot_mech_c[2], cx)
	casing := bp2 * 0.55
	dry = body * 0.95 + mech + casing
	// to the room: the blast's crack and body, not its thump (a small room does not hold
	// a 50 Hz note; with it the tail would boom on)
	s := (crack + blast) * 0.5 + mech * 0.25 + casing * 0.15
	sound.shot_send_lp += (s - sound.shot_send_lp) * 0.035 // ~270 Hz
	send = s - sound.shot_send_lp
	return
}

// The room: the reverb's two sides and the street's slap.
@(private = "file")
shot_room :: proc(x: f32) -> (l, r: f32) {
	v := &sound.verb
	// the slap off the far wall, dulled
	si := v.slap_i
	slap := v.slap[(si - SLAP_LEN + len(v.slap)) % len(v.slap)]
	v.slap[si] = x
	v.slap_i = (si + 1) % len(v.slap)
	v.slap_lp += (slap - v.slap_lp) * 0.18
	out: [2]f32
	for side in 0 ..< 2 {
		in_ := x * 0.22 + v.slap_lp * 0.08
		acc := f32(0)
		for c in 0 ..< 4 {
			n := COMB_LEN[c] + side * 23
			i := v.comb_i[side][c]
			y := v.comb[side][c][i]
			v.comb_lp[side][c] = y + (v.comb_lp[side][c] - y) * 0.32 // the room soaks up the highs
			v.comb[side][c][i] = in_ + v.comb_lp[side][c] * 0.80
			v.comb_i[side][c] = (i + 1) % n
			acc += y
		}
		y := acc * 0.25
		for a in 0 ..< 2 {
			n := AP_LEN[a] + side * 13
			i := v.ap_i[side][a]
			bufd := v.ap[side][a][i]
			o := -y * 0.5 + bufd
			v.ap[side][a][i] = y + bufd * 0.5
			v.ap_i[side][a] = (i + 1) % n
			y = o
		}
		out[side] = y * 0.9 + v.slap_lp * (0.22 if side == 0 else 0.16)
	}
	v.energy = v.energy * 0.9995 + (out[0] * out[0] + abs(x)) * 0.0005
	return out[0], out[1]
}
