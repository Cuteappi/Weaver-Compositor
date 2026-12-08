// The music's building blocks: a small DSP kit, instruments, drums, effects.
package music

import "core:math"

// ---------------------------------------------------------------------------- small DSP kit

// xorshift32: the audio thread's own random numbers (seeded, so a song is repeatable).
Au_Rng :: struct {
	s: u32,
}

au_rng :: proc(seed: u32) -> Au_Rng {
	x := seed * 0x9E3779B9 + 0x7F4A7C15
	x ~= x >> 16
	x *= 0x85EBCA6B
	x ~= x >> 13
	return {x if x != 0 else 1}
}

au_next :: #force_inline proc(r: ^Au_Rng) -> u32 {
	x := r.s
	x ~= x << 13
	x ~= x >> 17
	x ~= x << 5
	r.s = x
	return x
}

au_f :: #force_inline proc(r: ^Au_Rng) -> f32 { return f32(au_next(r) >> 8) / 16777216 }
au_bi :: #force_inline proc(r: ^Au_Rng) -> f32 { return au_f(r) * 2 - 1 }
au_chance :: #force_inline proc(r: ^Au_Rng, p: f32) -> bool { return au_f(r) < p }
au_int :: #force_inline proc(r: ^Au_Rng, n: int) -> int { return int(au_next(r) % u32(max(n, 1))) }

midi_hz :: proc(n: f32) -> f32 { return 440 * math.pow(f32(2), (n - 69) / 12) }

// PolyBLEP: subtracts the aliasing of a waveform's jump, so saws and squares stay clean
// up high (t = phase 0..1, dt = phase increment per sample).
au_blep :: #force_inline proc(t, dt: f32) -> f32 {
	if t < dt {
		x := t / dt
		return x + x - x * x - 1
	}
	if t > 1 - dt {
		x := (t - 1) / dt
		return x * x + x + x + 1
	}
	return 0
}

// A cheap tanh: smooth saturation that never exceeds +-1.
au_soft :: #force_inline proc(x: f32) -> f32 {
	if x > 3 do return 1
	if x < -3 do return -1
	x2 := x * x
	return x * (27 + x2) / (27 + 9 * x2)
}

au_frac :: #force_inline proc(x: f32) -> f32 { return x - math.floor(x) }

// Topology-preserving state-variable filter (Simper): stable under fast cutoff changes,
// which envelopes and sweeps need. One set of coefficients gives low, band and high pass.
Svf :: struct {
	ic1, ic2: f32,
}

Svf_Coef :: struct {
	a1, a2, a3, k: f32,
}

svf_coef :: proc(cutoff, res: f32) -> Svf_Coef {
	g := math.tan(math.PI * clamp(cutoff, 20, AU_SR * 0.45) / AU_SR)
	k := 2 - 2 * clamp(res, 0, 0.96)
	a1 := 1 / (1 + g * (g + k))
	return {a1, g * a1, g * g * a1, k}
}

svf :: #force_inline proc(s: ^Svf, c: ^Svf_Coef, x: f32) -> (lp, bp, hp: f32) {
	v3 := x - s.ic2
	v1 := c.a1 * s.ic1 + c.a2 * v3
	v2 := s.ic2 + c.a2 * s.ic1 + c.a3 * v3
	s.ic1 = 2 * v1 - s.ic1
	s.ic2 = 2 * v2 - s.ic2
	return v2, v1, x - c.k * v1 - v2
}

// One-pole smoothing coefficient for a time constant in seconds.
au_pole :: proc(seconds: f32) -> f32 { return math.exp(-1 / max(seconds * AU_SR, 1)) }

// One-pole coefficient for a cutoff frequency.
au_pole_hz :: proc(hz: f32) -> f32 { return math.exp(-AU_TAU * hz / AU_SR) }

// ADSR with a linear attack and exponential decay and release (times are time constants).
Env_Shape :: struct {
	att, dec, sus, rel: f32,
}

Env_Coef :: struct {
	att, dec, sus, rel: f32,
}

Env :: struct {
	stage: u8, // 0 idle, 1 attack, 2 decay/sustain, 3 release
	v:     f32,
}

env_coef :: proc(s: Env_Shape) -> Env_Coef {
	return {1 / max(s.att * AU_SR, 1), au_pole(s.dec), s.sus, au_pole(s.rel)}
}

env_tick :: #force_inline proc(e: ^Env, c: ^Env_Coef) -> f32 {
	switch e.stage {
	case 1:
		e.v += c.att
		if e.v >= 1 {
			e.v = 1
			e.stage = 2
		}
	case 2:
		e.v = c.sus + (e.v - c.sus) * c.dec
	case 3:
		e.v *= c.rel
		if e.v < 1e-4 {
			e.v = 0
			e.stage = 0
		}
	}
	return e.v
}

// Reads a delay line `d` samples behind `pos`, linearly interpolated.
delay_read :: #force_inline proc(buf: []f32, pos: int, d: f32) -> f32 #no_bounds_check {
	n := len(buf)
	fp := f32(pos) - d
	for fp < 0 do fp += f32(n)
	i := int(fp)
	fr := fp - f32(i)
	a := buf[i % n]
	b := buf[(i + 1) % n]
	return a + (b - a) * fr
}

// ---------------------------------------------------------------------------- instruments

Osc_Kind :: enum u8 {
	Saw,
	Supersaw,   // detuned unison saws spread across the stereo field
	Square,
	Tri,
	Sine,
	Ep,         // two-operator FM electric piano (bright attack, mellow tail)
	Bell,       // inharmonic FM bell
	Chip_Pulse, // NES-style pulse: stepped volume, chord arpeggios at 60 Hz
	Chip_Tri,   // NES-style 4-bit triangle
}

Patch :: struct {
	osc:       Osc_Kind,
	unison:    int,
	detune:    f32, // semitones between the outermost unison voices
	width:     f32, // stereo spread of the unison voices
	pw:        f32, // pulse width
	sub:       f32, // sine an octave down
	noise:     f32,
	cutoff:    f32, // Hz; 0 = no filter
	res:       f32,
	fenv_amt:  f32, // octaves the filter envelope opens
	key_track: f32,
	vel_cut:   f32, // octaves of cutoff per unit of velocity
	amp, fenv: Env_Shape,
	glide:     f32, // seconds (legato voices slide)
	vib_rate:  f32,
	vib_depth: f32, // semitones
	vib_delay: f32,
	fm_ratio:  f32,
	fm_index:  f32,
	fm_decay:  f32,
	drive:     f32,
	gain:      f32,
	poly:      int, // voices this instrument may use; 1 = mono with legato
}

Track :: enum u8 {
	Pad,
	Bass,
	Arp,
	Lead,
	Keys,
}

Track_State :: struct {
	patch:        Patch,
	amp_c, fenv_c: Env_Coef,
	gain, pan:    f32,
	rev, dly:     f32, // effect sends
	duck:         f32, // sidechain depth (kick ducks this track)
	chorus:       bool,
	trem:         f32, // stereo tremolo depth (electric piano)
	open:         f32, // cutoff multiplier from the song form (filter sweeps)
}

MAX_VOICES :: 40

Synth_Voice :: struct {
	on:          bool,
	track:       Track,
	note, target: f32,
	vel:         f32,
	gate:        i32, // samples until the key is released
	age:         u32,
	t:           f32, // seconds since the note began
	ph:          [7]f32,
	ratio:       [7]f32,
	gl, gr:      [7]f32,
	ph_sub, ph_mod, ph_tine: f32,
	amp, fenv:   Env,
	flt:         [2]Svf,
	coef:        Svf_Coef, // last block's filter coefficients (interpolated from)
	fm_last:     f32,
	tine_last:   f32,
	smooth:      bool,      // the above are valid
	arp:         [4]f32, // chip chord arpeggio offsets (semitones)
	arp_n:       int,
}

// ---------------------------------------------------------------------------- drums

Kit :: struct {
	kick_t, kick_v, kick_ph, kick_env, kick_pitch: f32,
	snare_t, snare_v, sn_ph1, sn_ph2, sn_tone, sn_noise: f32,
	clap_t, clap_v: f32,
	hat_t, hat_v, hat_env, hat_k: f32,
	hat_ph:     [6]f32,
	crash_t, crash_v, crash_env: f32,
	riser_t, riser_len, riser_v: f32,
	sn_f, clap_f, hat_f, hat_f2, crash_f, riser_f: Svf,
	sn_c, clap_c, hat_c, hat_c2, crash_c: Svf_Coef,
	noise:      Au_Rng,
	lfsr:       u32,
	lfsr_div:   int,
	// sound of the kit, per style
	kick_f0, kick_f1, kick_pk, kick_dk, kick_drive, kick_click, kick_amp: f32,
	sn_tone_k, sn_noise_k, sn_f0: f32,
	hat_closed_k, hat_open_k: f32,
	crash_k:    f32,
	chip:       bool,
	gain:       f32,
	snare_rev:  f32,
	bus_lp:     f32, // one-pole coefficient (0 = open)
	bus:        [2]f32,
	bus_drive:  f32,
}

// ---------------------------------------------------------------------------- effects

// Reverb: input diffusion through four allpasses, then an eight-line feedback delay
// network mixed by a Hadamard matrix, with damping (high frequencies die first) in the loop.
REV_LINES :: 8
REV_MAX   :: 4800
REV_LEN   := [REV_LINES]f32{1557, 1617, 1491, 1422, 1277, 1356, 1188, 1116}
REV_AP    := [4]int{142, 107, 379, 277}

Reverb :: struct {
	lines:  [REV_LINES][]f32,
	n:      [REV_LINES]int,
	pos:    [REV_LINES]int,
	lp:     [REV_LINES]f32,
	g:      [REV_LINES]f32,
	damp:   f32,
	ap:     [4][]f32,
	ap_pos: [4]int,
	pre:    []f32,
	pre_pos, pre_n: int,
}

// Ping-pong delay: echoes bounce left and right, darker and thinner each time.
Delay :: struct {
	l, r:       []f32,
	pos:        int,
	time:       f32,
	fb:         f32,
	lp_k, hp_k: f32,
	lp, hp:     [2]f32,
}

Chorus :: struct {
	l, r:  []f32,
	pos:   int,
	phase: f32,
}

// Tape: wow (slow) and flutter (fast) pitch wobble through a modulated delay, saturation,
// head loss and hiss. Vinyl (lo-fi) adds crackle and pops.
Tape :: struct {
	l, r:              []f32,
	pos:               int,
	wow, flutter:      f32,
	drift, drift_t:    f32,
	wow_depth, flut_depth: f32,
	drive, lp_k, hiss: f32,
	crackle:           f32,
	lp:                [2]f32,
	pop:               f32,
	pop_f:             f32,
	rng:               Au_Rng,
}
