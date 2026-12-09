// What the loose objects sound like when they strike something: modal synthesis. A struck
// object rings at a few frequencies of its own (its modes), each dying away at its own
// rate: a thin aluminium can clanks bright and short, a glass bottle rings clear and long,
// a crate's boards thud. Each mode is a two-pole resonator kicked by the hit, plus a click
// of filtered noise for the contact itself. A harder hit is louder and brighter (it excites
// the high modes more), and every hit is detuned a little so no two sound alike.
package booth

import "core:math"

Impact_Material :: enum u8 {
	Can,     // aluminium, thin and hollow
	Glass,   // a bottle
	Wood,    // a crate
	Rubber,  // the ball
	Plastic, // the cone
}

@(private = "file")
Mode :: struct {
	hz, decay, amp: f32, // frequency, seconds to fall by 1/e, level
}

@(private = "file")
Impact_Spec :: struct {
	modes:       [5]Mode,
	noise:       f32, // the contact click: level,
	noise_decay: f32, // ... length (s)
	noise_hz:    f32, // ... and brightness (low-pass cutoff)
	gain:        f32,
}

@(private = "file")
SPECS := [Impact_Material]Impact_Spec {
	.Can = {
		modes = {{520, 0.05, 0.45}, {1350, 0.09, 0.6}, {2850, 0.12, 0.45}, {4300, 0.08, 0.3}, {6900, 0.05, 0.18}},
		noise = 0.5, noise_decay = 0.006, noise_hz = 5000, gain = 0.30,
	},
	.Glass = {
		modes = {{310, 0.03, 0.35}, {1750, 0.35, 0.5}, {4100, 0.25, 0.32}, {6600, 0.18, 0.2}, {9200, 0.1, 0.1}},
		noise = 0.3, noise_decay = 0.003, noise_hz = 8000, gain = 0.28,
	},
	.Wood = {
		modes = {{140, 0.06, 0.9}, {310, 0.045, 0.5}, {720, 0.03, 0.3}, {1500, 0.02, 0.15}, {2600, 0.012, 0.06}},
		noise = 0.6, noise_decay = 0.012, noise_hz = 1800, gain = 0.42,
	},
	.Rubber = {
		modes = {{95, 0.05, 0.9}, {210, 0.03, 0.3}, {480, 0.015, 0.1}, {}, {}},
		noise = 0.2, noise_decay = 0.004, noise_hz = 900, gain = 0.45,
	},
	.Plastic = {
		modes = {{230, 0.04, 0.6}, {610, 0.035, 0.4}, {1400, 0.025, 0.25}, {2900, 0.015, 0.1}, {}},
		noise = 0.5, noise_decay = 0.008, noise_hz = 3000, gain = 0.32,
	},
}

IMPACT_VOICES :: 10

@(private = "file")
Resonator :: struct {
	c1, c2, y1, y2: f32,
}

@(private = "file")
Impact_Voice :: struct {
	on:      bool,
	t, life: f32, // seconds since the hit, and until it is silent
	res:     [5]Resonator,
	noise:   f32, // the click's level, decaying by noise_k a sample
	noise_k: f32,
	lp, lp_k: f32,
	gl, gr:  f32, // level in each ear
}

@(private = "file")
voices: [IMPACT_VOICES]Impact_Voice // audio thread only

// (audio thread) A hit of `material`, `strength` 0..1, at `pan` -1 (left) .. 1 (right).
impact_start :: proc(material: Impact_Material, strength, pan: f32) {
	// a free voice, or else the one furthest through its sound
	v := &voices[0]
	for &x in voices {
		if !x.on { v = &x; break }
		if x.t / x.life > v.t / v.life do v = &x
	}
	spec := SPECS[material]
	s := clamp(strength, 0, 1)
	v^ = {on = true}
	detune := 1 + au_bi(&sound.rng) * 0.05
	for m, i in spec.modes {
		if m.hz <= 0 do continue
		hz := m.hz * detune * (1 + au_bi(&sound.rng) * 0.015) // each mode a little on its own
		w := AU_TAU * min(hz, AU_SR * 0.45) / AU_SR
		r := math.exp(-1 / (m.decay * AU_SR))
		// a soft hit barely reaches the high modes
		amp := m.amp * (1 if i < 2 else 0.35 + 0.65 * s)
		v.res[i] = {c1 = 2 * r * math.cos(w), c2 = -r * r, y1 = amp * math.sin(w)} // kicked: rings at `amp`
		v.life = max(v.life, m.decay * 7)
	}
	v.noise = spec.noise
	v.noise_k = math.exp(-1 / (spec.noise_decay * AU_SR))
	v.lp_k = au_pole_hz(spec.noise_hz * (0.5 + 0.5 * s))
	g := spec.gain * 0.7 * math.pow(s, 1.3) // a full hit a little below the pistol
	p := clamp(pan, -1, 1)
	v.gl = g * math.cos((p + 1) * math.PI / 4) * math.SQRT_TWO
	v.gr = g * math.sin((p + 1) * math.PI / 4) * math.SQRT_TWO
}

// (audio thread) The next sample of every ringing hit.
impact_sample :: proc() -> (l, r: f32) #no_bounds_check {
	for &v in voices {
		if !v.on do continue
		x: f32
		for &m in v.res {
			y := m.c1 * m.y1 + m.c2 * m.y2
			m.y2, m.y1 = m.y1, y
			x += y
		}
		if v.noise > 1e-4 {
			n := au_bi(&sound.rng) * v.noise
			v.lp = n + (v.lp - n) * v.lp_k
			x += v.lp
			v.noise *= v.noise_k
		}
		l += x * v.gl
		r += x * v.gr
		v.t += 1 / AU_SR
		if v.t > v.life do v.on = false
	}
	return
}

// (main thread) A hit for the audio thread: material, strength 0..1, pan -1..1.
sound_impact :: proc(material: Impact_Material, strength, pan: f32) {
	if strength <= 0.01 do return
	p := i32(clamp(math.round(pan * 100), -100, 100)) + 128
	sound_push({.Impact, i32(material) | p << 8, strength})
}
