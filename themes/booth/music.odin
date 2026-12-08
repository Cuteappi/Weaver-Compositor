// Music for the booth's radio and tape decks, generated live rather than played from
// recordings: a small synthesizer (band-limited oscillators, a state-variable filter,
// ADSR envelopes, FM keys and bells), synthesized drums, studio effects (reverb,
// ping-pong delay, chorus, sidechain pump, tape and vinyl) and a composer that writes a
// whole song from a seed: key, tempo, two chord progressions, a bassline, melodies, drum
// patterns and a song form with intro, verses, choruses, breakdowns, drops and an ending.
//
// Everything here runs on SDL's audio thread (audio.odin), so nothing allocates: a
// Player's buffers are carved out once at startup, and a song is plain fixed-size data.
// Sound is made in blocks of AU_BLOCK samples: the sequencer, pitches and filter cutoffs
// update once per block, oscillators, envelopes and effects every sample.
package booth

import "core:math"

AUDIO_RATE :: 48000
AU_SR      :: f32(AUDIO_RATE)
AU_BLOCK   :: 32
AU_TAU     :: f32(math.TAU)

Music_Style :: enum u8 {
	Static, // the radio between stations: no music
	Synthwave,
	Lofi,
	Chiptune,
	Ambient,
	Citypop,
}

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

// ---------------------------------------------------------------------------- song

Chord_Quality :: enum u8 {
	Maj,
	Min,
	Maj7,
	Min7,
	Dom7,
	Maj9,
	Min9,
	Dom9,
	Sus2,
	Add9,
	Min_Add9,
}

CHORD_TONES := [Chord_Quality][5]i8 {
	.Maj      = {0, 4, 7, -1, -1},
	.Min      = {0, 3, 7, -1, -1},
	.Maj7     = {0, 4, 7, 11, -1},
	.Min7     = {0, 3, 7, 10, -1},
	.Dom7     = {0, 4, 7, 10, -1},
	.Maj9     = {0, 4, 7, 11, 14},
	.Min9     = {0, 3, 7, 10, 14},
	.Dom9     = {0, 4, 7, 10, 14},
	.Sus2     = {0, 2, 7, -1, -1},
	.Add9     = {0, 4, 7, 14, -1},
	.Min_Add9 = {0, 3, 7, 14, -1},
}

Chord :: struct {
	root:  i8, // semitones above the key's tonic
	q:     Chord_Quality,
	beats: u8,
}

Progression :: struct {
	chords: [6]Chord,
	n:      int,
}

prog :: proc "contextless" (chords: ..Chord) -> (p: Progression) {
	for c, i in chords do p.chords[i] = c
	p.n = len(chords)
	return
}

SCALE_MAJOR :: u16(0b1010_1011_0101) // bit i = pitch class i above the tonic
SCALE_MINOR :: u16(0b0101_1010_1101)

// Progressions per style (in a minor key for synthwave, chiptune and ambient; major for
// lo-fi and city pop). Each lasts four bars, the ambient ones eight.
SYNTHWAVE_PROGS := [?]Progression {
	prog({0, .Min, 4}, {8, .Maj, 4}, {3, .Maj, 4}, {10, .Maj, 4}),     // i VI III VII
	prog({0, .Min, 4}, {10, .Maj, 4}, {8, .Maj, 4}, {10, .Maj, 4}),    // i VII VI VII
	prog({8, .Maj, 4}, {10, .Maj, 4}, {0, .Min, 4}, {0, .Min, 4}),     // VI VII i i
	prog({0, .Min, 4}, {5, .Min, 4}, {8, .Maj, 4}, {7, .Maj, 4}),      // i iv VI V
	prog({5, .Min, 4}, {8, .Maj, 4}, {3, .Maj, 4}, {10, .Sus2, 4}),    // iv VI III VIIsus2
}

LOFI_PROGS := [?]Progression {
	prog({2, .Min9, 4}, {7, .Dom9, 4}, {0, .Maj9, 4}, {9, .Min7, 4}),  // ii V I vi
	prog({5, .Maj7, 4}, {4, .Min7, 4}, {2, .Min7, 4}, {0, .Maj9, 4}),  // IV iii ii I
	prog({5, .Maj9, 4}, {7, .Dom7, 4}, {4, .Min7, 4}, {9, .Min9, 4}),  // royal road
	prog({0, .Maj7, 4}, {9, .Min9, 4}, {2, .Min7, 4}, {7, .Dom9, 4}),  // I vi ii V
	prog({2, .Min9, 8}, {7, .Dom9, 8}),                                // dorian-ish vamp
}

CITYPOP_PROGS := [?]Progression {
	prog({5, .Maj7, 4}, {4, .Dom7, 4}, {9, .Min7, 4}, {7, .Min7, 2}, {0, .Dom7, 2}), // "just the two of us"
	prog({5, .Maj9, 4}, {7, .Dom9, 4}, {4, .Min7, 4}, {9, .Min7, 4}),               // royal road
	prog({2, .Min9, 4}, {7, .Dom9, 4}, {0, .Maj9, 4}, {9, .Dom7, 4}),               // ii V I VI7
	prog({0, .Maj9, 4}, {4, .Min7, 4}, {5, .Maj7, 4}, {7, .Dom9, 4}),               // I iii IV V
}

CHIP_PROGS := [?]Progression {
	prog({0, .Min, 4}, {8, .Maj, 4}, {10, .Maj, 4}, {0, .Min, 4}),     // i VI VII i
	prog({8, .Maj, 4}, {10, .Maj, 4}, {0, .Min, 4}, {0, .Min, 4}),     // VI VII i
	prog({0, .Min, 4}, {5, .Min, 4}, {10, .Maj, 4}, {3, .Maj, 4}),     // i iv VII III
	prog({0, .Min, 4}, {3, .Maj, 4}, {10, .Maj, 4}, {7, .Maj, 4}),     // i III VII V
}

AMBIENT_PROGS := [?]Progression {
	prog({0, .Min_Add9, 8}, {8, .Maj7, 8}, {5, .Min, 8}, {0, .Min_Add9, 8}),
	prog({0, .Min_Add9, 8}, {1, .Maj, 8}, {0, .Min_Add9, 8}, {10, .Sus2, 8}), // the dark flat II
	prog({0, .Min, 8}, {7, .Min, 8}, {8, .Maj7, 8}, {3, .Add9, 8}),
}

Sec_Kind :: enum u8 {
	Intro,
	Verse,
	Build,
	Chorus,
	Break,
	Drop,
	Outro,
}

Section :: struct {
	kind:        Sec_Kind,
	bars:        int,
	prog:        int, // 0 = verse progression, 1 = chorus progression
	drums:       int, // 0 none, 1 light, 2 full, 3 full with extras
	bass, pad, arp, lead, keys: bool,
	open0, open1: f32, // filter macro across the section (0 dark .. 1 open)
	lead_oct:    int,
}

sec :: proc(kind: Sec_Kind, bars, prog_i, drums: int, parts: string, open0: f32 = 1, open1: f32 = 1, lead_oct := 0) -> Section {
	s := Section{kind = kind, bars = bars, prog = prog_i, drums = drums, open0 = open0, open1 = open1, lead_oct = lead_oct}
	for c in parts {
		switch c {
		case 'B': s.bass = true
		case 'P': s.pad = true
		case 'A': s.arp = true
		case 'L': s.lead = true
		case 'K': s.keys = true
		}
	}
	return s
}

Mel_Note :: struct {
	pitch: u8, // 0 = nothing starts here
	steps: u8,
	vel:   u8,
}

Phrase :: struct {
	notes: [128]Mel_Note,
}

MAX_SECTIONS :: 12

Song :: struct {
	style:      Music_Style,
	seed:       u32,
	bpm, swing: f32,
	tonic:      int, // MIDI note of the key's tonic in octave 3
	scale:      u16,
	progs:      [2]Progression,
	sections:   [MAX_SECTIONS]Section,
	n_sections: int,
	starts:     [MAX_SECTIONS + 1]int, // first step of each section
	melody:     [2][2]Phrase, // [progression][call, answer]
	bass:       [2][16]u8,
	kick, snare, hat, ohat, clap: [2][16]u8,
	keys:       [16]u8,
	arp:        [16]u8, // indices into the arpeggio's chord tones
	arp_rate:   int,    // steps per arpeggio note
	lead_center: int,
	gain:       f32,
}

// ---------------------------------------------------------------------------- player

MAX_PENDING :: 48

Pending_Note :: struct {
	wait:  i32, // samples until it starts
	track: Track,
	note:  f32,
	len:   i32,
	vel:   f32,
	arp:   [4]f32,
	arp_n: int,
}

Player :: struct {
	song:      Song,
	rng:       Au_Rng,
	tracks:    [Track]Track_State,
	voices:    [MAX_VOICES]Synth_Voice,
	pending:   [MAX_PENDING]Pending_Note,
	kit:       Kit,
	step:      int,
	step_left: f32,
	age:       u32,
	pad_chord: [6]int, // the pad's last voicing (for voice leading)
	pad_n:     int,
	keys_chord: [6]int,
	keys_n:    int,
	duck:      f32,
	duck_up:   bool,
	duck_k:    f32,
	trem_ph:   f32,
	ending:    bool, // the song has played out; the tails ring
	tail:      i32,
	finished:  bool,
	tape_on:   bool, // cassette sound (the decks)
	vinyl:     bool, // lo-fi dust
	rev:       Reverb,
	dly:       Delay,
	cho:       Chorus,
	tape:      Tape,
	buf:       [Track][AU_BLOCK][2]f32,
	memory:    []f32,
}

PLAYER_MEMORY :: REV_LINES * REV_MAX + 4 * 512 + 4800 + 2 * 96000 + 2 * 2048 + 2 * 2048

// Carves the player's delay lines out of one allocation (main thread, once).
player_create :: proc(p: ^Player) {
	p.memory = make([]f32, PLAYER_MEMORY)
	off := 0
	take :: proc(mem: []f32, off: ^int, n: int) -> []f32 {
		s := mem[off^:off^ + n]
		off^ += n
		return s
	}
	for i in 0 ..< REV_LINES do p.rev.lines[i] = take(p.memory, &off, REV_MAX)
	for i in 0 ..< 4 do p.rev.ap[i] = take(p.memory, &off, 512)
	p.rev.pre = take(p.memory, &off, 4800)
	p.dly.l = take(p.memory, &off, 96000)
	p.dly.r = take(p.memory, &off, 96000)
	p.cho.l = take(p.memory, &off, 2048)
	p.cho.r = take(p.memory, &off, 2048)
	p.tape.l = take(p.memory, &off, 2048)
	p.tape.r = take(p.memory, &off, 2048)
}

player_destroy :: proc(p: ^Player) {
	delete(p.memory)
	p.memory = nil
}

// ---------------------------------------------------------------------------- composer

// Pitch classes of a chord (absolute: bit i = pitch class i).
chord_mask :: proc(s: ^Song, c: Chord) -> u16 {
	m: u16
	for iv in CHORD_TONES[c.q] {
		if iv < 0 do continue
		m |= 1 << u16((s.tonic + int(c.root) + int(iv)) %% 12)
	}
	return m
}

// The key's scale bent to fit a chord: borrowed chord tones replace the scale notes a
// semitone away (so a melody over E7 in C uses G#, not G).
scale_mask :: proc(s: ^Song, c: Chord) -> u16 {
	m: u16
	for i in 0 ..< 12 do if s.scale & (1 << u16(i)) != 0 do m |= 1 << u16((s.tonic + i) %% 12)
	cm := chord_mask(s, c)
	for pc in 0 ..< 12 {
		bit := u16(1) << u16(pc)
		if cm & bit == 0 || m & bit != 0 do continue
		m |= bit
		// drop the neighbour it replaces, but never the tonic, fourth or fifth
		for nb in ([2]int{pc + 1, pc + 11}) {
			degree := (nb - s.tonic) %% 12
			if degree == 0 || degree == 5 || degree == 7 do continue
			if cm & (1 << u16(nb %% 12)) == 0 do m &~= 1 << u16(nb %% 12)
		}
	}
	return m | cm
}

in_mask :: #force_inline proc(m: u16, note: int) -> bool { return m & (1 << u16(note %% 12)) != 0 }

// Nearest note to `target` whose pitch class is in the mask (ties go up).
nearest_in :: proc(m: u16, target: int) -> int {
	for d in 0 ..< 12 {
		if in_mask(m, target + d) do return target + d
		if in_mask(m, target - d) do return target - d
	}
	return target
}

// The next note in the mask from `from` (inclusive) in direction dir.
next_in :: proc(m: u16, from, dir: int) -> int {
	n := from
	for _ in 0 ..< 12 {
		if in_mask(m, n) do return n
		n += dir
	}
	return from
}

prog_beats :: proc(p: ^Progression) -> int {
	n := 0
	for i in 0 ..< p.n do n += int(p.chords[i].beats)
	return n
}

// The chord sounding at a step of a progression, the step it began and the next chord.
chord_at :: proc(p: ^Progression, step: int) -> (c: Chord, start: int, next: Chord) {
	total := prog_beats(p) * 4
	st := step %% total
	acc := 0
	for i in 0 ..< p.n {
		l := int(p.chords[i].beats) * 4
		if st < acc + l do return p.chords[i], acc, p.chords[(i + 1) % p.n]
		acc += l
	}
	return p.chords[0], 0, p.chords[0]
}

// Chord tones in a register, voiced close to the previous chord: of the inversions that
// fit in [lo, lo + 14], the one whose notes move least (smooth voice leading).
voice_chord :: proc(s: ^Song, c: Chord, lo: int, prev: []int, out: ^[6]int, extensions := true) -> int {
	tones: [5]int
	n := 0
	for iv in CHORD_TONES[c.q] {
		if iv < 0 do continue
		if !extensions && iv > 11 do continue
		tones[n] = (s.tonic + int(c.root) + int(iv)) %% 12
		n += 1
	}
	best_cost := max(int)
	best: [6]int
	for inv in 0 ..< n {
		cand: [6]int
		note := lo + ((tones[inv] - lo) %% 12)
		cand[0] = note
		for k in 1 ..< n {
			pc := tones[(inv + k) % n]
			note += ((pc - note) %% 12)
			if note == cand[k - 1] do note += 12
			cand[k] = note
		}
		cost := 0
		if len(prev) == n {
			for k in 0 ..< n do cost += abs(cand[k] - prev[k])
		} else {
			cost = abs(cand[0] - lo - 4)
		}
		if cost < best_cost {
			best_cost = cost
			best = cand
		}
	}
	out^ = best
	return n
}

// Fills a 16-step pattern from a string: digits are velocities, letters are codes.
pattern :: proc(dst: ^[16]u8, src: string) {
	dst^ = {}
	for i in 0 ..< min(len(src), 16) do dst[i] = src[i] if src[i] != '.' else 0
}

pick :: proc(r: ^Au_Rng, options: []string) -> string { return options[au_int(r, len(options))] }

digit :: proc(c: u8) -> f32 { return f32(c) - 48 if c >= '0' && c <= '9' else 0 }

// A melody over a progression. A one-bar rhythm motif and a varied answer alternate, the
// third bar echoes the first bar's contour against its own chord (a sequence), and the
// phrase lands on the root or third of its last chord. Strong beats take chord tones,
// weak ones step through the (chord-bent) scale; after a leap the line steps back.
gen_phrase :: proc(s: ^Song, r: ^Au_Rng, p: ^Progression, out: ^Phrase, center: int, density, sync: f32, legato: bool, answer_phrase := false) {
	out^ = {}
	steps := min(prog_beats(p) * 4, 128)
	bars := steps / 16
	motif, answer, cadence: [16]bool
	for st in 0 ..< 16 {
		w := f32(0.12)
		if st % 8 == 0 do w = 0.95
		else if st % 4 == 0 do w = 0.7
		else if st % 2 == 0 do w = 0.4 + sync * 0.3
		else do w = 0.1 + sync * 0.25
		motif[st] = au_chance(r, w * density * 1.3)
	}
	motif[0] = !au_chance(r, sync * 0.5)
	if !motif[0] do motif[2] = true
	answer = motif
	for _ in 0 ..< 2 {
		k := 1 + au_int(r, 15)
		answer[k] = !answer[k]
	}
	cadence[0] = true
	if au_chance(r, 0.6) do cadence[6 if au_chance(r, 0.5) else 4] = true

	first: [16]int
	prev := 0
	dir := 1 if au_chance(r, 0.5) else -1
	if answer_phrase do dir = -dir
	lo, hi := center - 8, center + 10
	for bar in 0 ..< bars {
		rhythm := &motif if bar % 2 == 0 else &answer
		if bar == bars - 1 do rhythm = &cadence
		for st in 0 ..< 16 {
			if !rhythm[st] do continue
			idx := bar * 16 + st
			c, _, _ := chord_at(p, idx)
			cm := chord_mask(s, c)
			sm := scale_mask(s, c)
			strong := st % 4 == 0
			pitch: int
			if prev == 0 {
				pitch = nearest_in(cm, center)
			} else if bar == 2 && bars >= 4 && first[st] != 0 && au_chance(r, 0.7) {
				pitch = nearest_in(cm if strong else sm, first[st] + (2 if dir > 0 else -2))
			} else if strong {
				pitch = nearest_in(cm, prev + dir * (1 + au_int(r, 3)))
				if pitch == prev && au_chance(r, 0.6) do pitch = next_in(cm, prev + dir, dir)
			} else {
				pitch = next_in(sm, prev + dir, dir)
				if au_chance(r, 0.2) do pitch = next_in(sm, pitch + dir, dir)
			}
			if pitch > hi || pitch < lo {
				dir = -1 if pitch > hi else 1
				pitch = next_in(cm if strong else sm, prev + dir, dir)
			}
			if abs(pitch - prev) >= 5 && prev != 0 do dir = -1 if pitch > prev else 1
			else if au_chance(r, 0.25) do dir = -dir
			if bar == 0 do first[st] = pitch
			vel := 0.72 + (0.14 if strong else 0) + 0.08 * au_f(r)
			out.notes[idx] = {u8(pitch), 1, u8(vel * 127)}
			prev = pitch
		}
	}
	// Land the phrase: the call ends open (third or fifth of its last chord), the answer
	// comes home to the chord's root.
	last := -1
	for i in 0 ..< steps do if out.notes[i].pitch != 0 do last = i
	if last >= 0 {
		c, _, _ := chord_at(p, last)
		root := s.tonic + int(c.root)
		land := u16(1) << u16(root %% 12)
		if !answer_phrase do land = u16(1) << u16((root + int(CHORD_TONES[c.q][1])) %% 12) | u16(1) << u16((root + 7) %% 12)
		out.notes[last].pitch = u8(nearest_in(land, int(out.notes[last].pitch)))
	}
	// keep every note within reach of the centre (an octave jump keeps the pitch class)
	for &m in out.notes[:steps] {
		if m.pitch == 0 do continue
		for int(m.pitch) > center + 11 do m.pitch -= 12
		for int(m.pitch) < center - 10 do m.pitch += 12
	}
	// Lengths: up to the next note (legato) or a little shorter, the last one held.
	for i in 0 ..< steps {
		if out.notes[i].pitch == 0 do continue
		nxt := steps
		for j in i + 1 ..< steps do if out.notes[j].pitch != 0 {
			nxt = j
			break
		}
		gap := nxt - i
		l := gap if legato else max(gap - (1 if gap > 2 else 0), 1)
		if i == last do l = steps - i - 1
		out.notes[i].steps = u8(clamp(l, 1, 16))
	}
}

// Writes a song for a style from a seed: sound design, tempo, key, progressions, form,
// melodies and patterns. Called on the audio thread whenever a track starts.
song_make :: proc(s: ^Song, style: Music_Style, seed: u32) {
	s^ = {}
	s.style = style
	s.seed = seed
	r := au_rng(seed)
	key := au_int(&r, 12)
	s.tonic = 48 + key - (12 if key > 6 else 0) // between F#2 and F#3
	s.gain = 1
	vprog: []Progression
	A, B :: 0, 1
	switch style {
	case .Static, .Synthwave:
		s.bpm = 84 + f32(au_int(&r, 6)) * 5 // 84..109
		s.scale = SCALE_MINOR
		vprog = SYNTHWAVE_PROGS[:]
		intro := 8 if au_chance(&r, 0.6) else 4
		s.sections[0] = sec(.Intro, intro, A, 0, "PA", 0.1, 0.65)
		s.sections[1] = sec(.Verse, 16, A, 2, "BPA", 0.6, 0.8)
		s.sections[2] = sec(.Build, 4, A, 1, "BP", 0.5, 1)
		s.sections[3] = sec(.Chorus, 16, B, 3, "BPAL")
		s.sections[4] = sec(.Break, 8, B, 0, "PL", 0.35, 0.55)
		s.sections[5] = sec(.Build, 4, B, 1, "BPA", 0.5, 1)
		s.sections[6] = sec(.Drop, 16, B, 3, "BPAL", lead_oct = 1)
		s.sections[7] = sec(.Outro, 8, A, 0, "PA", 0.8, 0.15)
		s.n_sections = 8
		s.lead_center = 72
	case .Lofi:
		s.bpm = 68 + f32(au_int(&r, 8)) * 2.5 // 68..85
		s.swing = 0.14 + 0.08 * au_f(&r)
		s.scale = SCALE_MAJOR
		vprog = LOFI_PROGS[:]
		s.sections[0] = sec(.Intro, 4, A, 0, "K", 0.3, 0.7)
		s.sections[1] = sec(.Verse, 16, A, 2, "BK", 0.75, 0.8)
		s.sections[2] = sec(.Chorus, 16, B, 2, "BKL", 0.85, 0.85)
		s.sections[3] = sec(.Break, 4, B, 0, "KP", 0.5, 0.6)
		s.sections[4] = sec(.Verse, 8, A, 2, "BK", 0.8, 0.8)
		s.sections[5] = sec(.Chorus, 16, B, 3, "BKLP", 0.9, 0.9)
		s.sections[6] = sec(.Outro, 4, A, 0, "K", 0.7, 0.3)
		s.n_sections = 7
		s.lead_center = 72
	case .Chiptune:
		s.bpm = 128 + f32(au_int(&r, 5)) * 6 // 128..152
		s.scale = SCALE_MINOR
		vprog = CHIP_PROGS[:]
		s.sections[0] = sec(.Intro, 4, A, 1, "A")
		s.sections[1] = sec(.Verse, 16, A, 2, "BAL")
		s.sections[2] = sec(.Chorus, 16, B, 3, "BAL", lead_oct = 1)
		s.sections[3] = sec(.Break, 8, A, 1, "BA")
		s.sections[4] = sec(.Verse, 16, A, 2, "BAL")
		s.sections[5] = sec(.Build, 4, B, 1, "BA")
		s.sections[6] = sec(.Chorus, 16, B, 3, "BAL", lead_oct = 1)
		s.sections[7] = sec(.Outro, 4, A, 0, "A")
		s.n_sections = 8
		s.lead_center = 74
	case .Ambient:
		s.bpm = 58 + f32(au_int(&r, 4)) * 3
		s.scale = SCALE_MINOR
		vprog = AMBIENT_PROGS[:]
		s.sections[0] = sec(.Intro, 8, A, 0, "B", 0.15, 0.5)
		s.sections[1] = sec(.Verse, 16, A, 0, "BPA", 0.5, 0.65)
		s.sections[2] = sec(.Chorus, 16, B, 1, "BPAL", 0.65, 0.8)
		s.sections[3] = sec(.Break, 8, B, 0, "PB", 0.6, 0.4)
		s.sections[4] = sec(.Verse, 16, A, 0, "BPAL", 0.5, 0.7)
		s.sections[5] = sec(.Outro, 8, A, 0, "BP", 0.6, 0.1)
		s.n_sections = 6
		s.lead_center = 67
	case .Citypop:
		s.bpm = 102 + f32(au_int(&r, 5)) * 4 // 102..118
		s.swing = 0.05
		s.scale = SCALE_MAJOR
		vprog = CITYPOP_PROGS[:]
		s.sections[0] = sec(.Intro, 4, B, 1, "KP", 0.6, 0.9)
		s.sections[1] = sec(.Verse, 16, A, 2, "BKP", 0.8, 0.85)
		s.sections[2] = sec(.Build, 4, A, 2, "BKP", 0.8, 1)
		s.sections[3] = sec(.Chorus, 16, B, 3, "BKPL")
		s.sections[4] = sec(.Break, 8, A, 1, "BK", 0.7, 0.8)
		s.sections[5] = sec(.Chorus, 16, B, 3, "BKPL", lead_oct = 0)
		s.sections[6] = sec(.Outro, 4, B, 0, "KP", 0.9, 0.5)
		s.n_sections = 7
		s.lead_center = 74
	}
	ia := au_int(&r, len(vprog))
	ib := (ia + 1 + au_int(&r, len(vprog) - 1)) % len(vprog)
	s.progs = {vprog[ia], vprog[ib]}
	acc := 0
	for i in 0 ..< s.n_sections {
		s.starts[i] = acc
		acc += s.sections[i].bars * 16
	}
	s.starts[s.n_sections] = acc

	// melodies: the verse's is sparser and lower, the chorus's busier and hookier
	density, sync: f32 = 0.55, 0.2
	legato := false
	#partial switch style {
	case .Lofi:
		density, sync, legato = 0.4, 0.35, true
	case .Chiptune:
		density, sync = 0.8, 0.25
	case .Ambient:
		density, sync, legato = 0.28, 0.05, true
	case .Citypop:
		density, sync = 0.6, 0.55
	}
	// the answer reuses the call's rhythm (same random draws) with a new contour
	for i in 0 ..< 2 {
		center := s.lead_center + (2 if i == 1 else -2)
		dens := density if i == 1 else density * 0.85
		leg := legato || (style == .Synthwave && i == 1)
		fork := r
		gen_phrase(s, &r, &s.progs[i], &s.melody[i][0], center, dens, sync, leg)
		gen_phrase(s, &fork, &s.progs[i], &s.melody[i][1], center, dens, sync, leg, answer_phrase = true)
	}

	// patterns
	switch style {
	case .Static, .Synthwave:
		pattern(&s.bass[0], pick(&r, {"R.R.O.R.R.R.O.R.", "R..R..R.R..R..O.", "RRRRRRRRRRRRRRRR"}))
		pattern(&s.bass[1], pick(&r, {"RRRRRRRRRRRRRRRR", "R.ROR.ROR.ROR.RO", "R.R.O.R.R.R.O.RA"}))
		pattern(&s.kick[0], pick(&r, {"9.......9.6.....", "9.......9......."}))
		pattern(&s.kick[1], "9...9...9...9...")
		pattern(&s.snare[0], "....9.......9...")
		pattern(&s.snare[1], "....9.......9...")
		pattern(&s.clap[1], "....7.......7...")
		pattern(&s.hat[0], "6.4.6.4.6.4.6.4.")
		pattern(&s.hat[1], "4343434343434343")
		pattern(&s.ohat[1], "..6...6...6...6.")
		pattern(&s.arp, pick(&r, {"0123456701234567", "0123432101234321", "0213243504132435", "0312031203120312"}))
		s.arp_rate = 1
	case .Lofi:
		pattern(&s.bass[0], pick(&r, {"R.......F..R..A.", "R.....R...O..FA.", "R..R......F...A."}))
		pattern(&s.bass[1], pick(&r, {"R.....R.F...R.A.", "R......RF.....A.", "R..R....F..R..A."}))
		pattern(&s.kick[0], pick(&r, {"9.....7...8.....", "9......79.......", "9..6......8....."}))
		pattern(&s.kick[1], pick(&r, {"9......79.8.....", "9.....7.9..6...."}))
		pattern(&s.snare[0], "....9..2....9...")
		pattern(&s.snare[1], "....9..2....9..3")
		pattern(&s.hat[0], "7.4.7.4.7.4.7.4.")
		pattern(&s.hat[1], "7.4.7.4.7.4.7.46")
		pattern(&s.ohat[1], "..............5.")
		pattern(&s.keys, pick(&r, {"9.........6.....", "8.....6.....5...", "9..........5..6."}))
	case .Chiptune:
		pattern(&s.bass[0], pick(&r, {"R.O.R.O.R.O.R.O.", "RROORROORROORROO"}))
		pattern(&s.bass[1], pick(&r, {"R.RRO.R.R.RRO.RA", "R.O.R.O.R.O.R.OA"}))
		pattern(&s.kick[0], "9.......9.9.....")
		pattern(&s.kick[1], "9...9...9...9...")
		pattern(&s.snare[0], "....9.......9...")
		pattern(&s.snare[1], "....9.......9.7.")
		pattern(&s.hat[0], "5.5.5.5.5.5.5.5.")
		pattern(&s.hat[1], "6464646464646464")
		pattern(&s.arp, pick(&r, {"9..7..9.9..7..9.", "9.7.9.7.9.7.9.7.", "9..9..9.9..9..9."}))
		s.arp_rate = 1
	case .Ambient:
		for i in 0 ..< 2 do pattern(&s.bass[i], "R...............")
		pattern(&s.kick[0], "8..5............")
		pattern(&s.kick[1], "8..5............")
		pattern(&s.arp, "0415263704152637")
		s.arp_rate = 4
	case .Citypop:
		pattern(&s.bass[0], pick(&r, {"R.ROR..RR.O.R.OA", "R..OR.R.R.ORR.FA", "R.RRO.ROR.RFO.RA"}))
		pattern(&s.bass[1], pick(&r, {"R.ROR..RR.O.R.OA", "R..OR.R.R.ORR.FA"}))
		pattern(&s.kick[0], "9.....6.9.......")
		pattern(&s.kick[1], "9...9...9...9...")
		pattern(&s.snare[0], "....9.......9...")
		pattern(&s.snare[1], "....9.......9...")
		pattern(&s.clap[1], "....7.......7...")
		pattern(&s.hat[0], "6464646464646464")
		pattern(&s.hat[1], "5.5.5.5.5.5.5.5.")
		pattern(&s.ohat[1], "..7...7...7...7.")
		pattern(&s.keys, pick(&r, {"..7..7....7..7..", "7..6..7...6..7..", ".7.7..7..7..7..."}))
	}
}

// ---------------------------------------------------------------------------- sound design

// Instruments, mix and effects for the player's song.
player_setup_sound :: proc(p: ^Player) {
	s := &p.song
	tr := &p.tracks
	tr^ = {}
	k := &p.kit
	kit_noise, kit_lfsr := k.noise, k.lfsr
	k^ = {}
	k.noise, k.lfsr = kit_noise, kit_lfsr
	if k.noise.s == 0 do k.noise = au_rng(s.seed ~ 0xD5)
	if k.lfsr == 0 do k.lfsr = 1
	k.kick_t, k.snare_t, k.clap_t, k.hat_t, k.crash_t, k.riser_t = -1, -1, -1, -1, -1, -1
	k.kick_f0, k.kick_f1, k.kick_pk, k.kick_dk, k.kick_drive, k.kick_click = 160, 48, au_pole(0.035), au_pole(0.32), 1.6, 0.3
	k.sn_tone_k, k.sn_noise_k, k.sn_f0 = au_pole(0.07), au_pole(0.13), 185
	k.hat_closed_k, k.hat_open_k, k.crash_k = au_pole(0.022), au_pole(0.2), au_pole(0.7)
	k.gain, k.snare_rev, k.kick_amp = 0.42, 0.35, 0.75
	k.sn_c = svf_coef(3800, 0.2)
	k.clap_c = svf_coef(1200, 0.45)
	k.hat_c = svf_coef(9000, 0.3)
	k.hat_c2 = svf_coef(7000, 0.1)
	k.crash_c = svf_coef(5000, 0.1)

	rev_size, rev_time, rev_damp: f32 = 1.4, 2.2, 0.35
	dly_beats, dly_fb: f32 = 0.75, 0.38
	p.vinyl = false
	p.duck_k = au_pole(60 / s.bpm * 0.22)

	switch s.style {
	case .Static, .Synthwave:
		tr[.Pad] = {patch = {osc = .Supersaw, unison = 7, detune = 0.32, width = 0.9, cutoff = 1900, res = 0.15, fenv_amt = 0.6, key_track = 0.3,
			amp = {0.25, 1.5, 0.85, 0.9}, fenv = {0.6, 2.5, 0.3, 1}, gain = 0.10, poly = 6},
			gain = 1.9, rev = 0.45, dly = 0.05, duck = 0.6, chorus = true}
		tr[.Bass] = {patch = {osc = .Saw, sub = 0.6, cutoff = 300, res = 0.3, fenv_amt = 2.6, key_track = 0.4, vel_cut = 0.8,
			amp = {0.003, 0.4, 0.75, 0.06}, fenv = {0.002, 0.12, 0.15, 0.1}, drive = 1.4, gain = 0.34, poly = 1},
			gain = 1, duck = 0.45}
		tr[.Arp] = {patch = {osc = .Square, pw = 0.5, cutoff = 900, res = 0.35, fenv_amt = 2.6, key_track = 0.5, vel_cut = 1,
			amp = {0.002, 0.18, 0.0, 0.08}, fenv = {0.001, 0.09, 0, 0.1}, gain = 0.15, poly = 4},
			gain = 1.4, pan = 0.15, rev = 0.25, dly = 0.4, duck = 0.4}
		tr[.Lead] = {patch = {osc = .Supersaw, unison = 3, detune = 0.12, width = 0.4, cutoff = 2600, res = 0.2, fenv_amt = 1.2, key_track = 0.4,
			amp = {0.01, 0.8, 0.8, 0.3}, fenv = {0.01, 0.4, 0.4, 0.3}, glide = 0.045, vib_rate = 5.2, vib_depth = 0.18, vib_delay = 0.25, gain = 0.16, poly = 1},
			gain = 2.4, rev = 0.35, dly = 0.3, duck = 0.15}
		k.kick_f0, k.kick_f1, k.kick_dk, k.kick_drive = 150, 46, au_pole(0.4), 2
		k.snare_rev = 0.7 // the big 80s snare
		rev_size, rev_time = 1.8, 2.8
	case .Lofi:
		tr[.Keys] = {patch = {osc = .Ep, fm_ratio = 1, fm_index = 1.6, fm_decay = 0.45,
			amp = {0.004, 2.2, 0.0, 0.45}, gain = 0.2, poly = 8},
			gain = 0.85, rev = 0.3, dly = 0.06, trem = 0.35, chorus = true}
		tr[.Bass] = {patch = {osc = .Tri, sub = 0.8, cutoff = 520, res = 0.05, key_track = 0.5,
			amp = {0.006, 0.9, 0.55, 0.12}, glide = 0.03, drive = 1.2, gain = 0.4, poly = 1},
			gain = 1, duck = 0.15}
		tr[.Lead] = {patch = {osc = .Tri, cutoff = 2200, res = 0.05, noise = 0.012,
			amp = {0.04, 1.2, 0.7, 0.35}, glide = 0.06, vib_rate = 4.6, vib_depth = 0.22, vib_delay = 0.3, gain = 0.17, poly = 1},
			gain = 1.8, pan = -0.15, rev = 0.4, dly = 0.22}
		tr[.Pad] = {patch = {osc = .Supersaw, unison = 5, detune = 0.18, width = 0.8, cutoff = 900, res = 0.05,
			amp = {0.6, 2, 0.8, 1.5}, gain = 0.06, poly = 5},
			gain = 2, rev = 0.5}
		k.kick_f0, k.kick_f1, k.kick_dk, k.kick_drive, k.kick_click = 120, 50, au_pole(0.28), 1.3, 0.12
		k.sn_tone_k, k.sn_noise_k = au_pole(0.05), au_pole(0.1)
		k.bus_lp = au_pole_hz(5200)
		k.bus_drive = 1.6
		k.gain = 0.62
		k.snare_rev = 0.2
		rev_size, rev_time, rev_damp = 1.0, 1.4, 0.55
		p.vinyl = true
	case .Chiptune:
		tr[.Lead] = {patch = {osc = .Chip_Pulse, pw = 0.25, amp = {0.001, 0.35, 0.6, 0.04}, vib_rate = 6, vib_depth = 0.25, vib_delay = 0.18, gain = 0.15, poly = 1},
			gain = 1.4, rev = 0.1, dly = 0.18}
		tr[.Arp] = {patch = {osc = .Chip_Pulse, pw = 0.125, amp = {0.001, 0.12, 0.35, 0.03}, gain = 0.09, poly = 2},
			gain = 2, pan = 0.2, rev = 0.12}
		tr[.Bass] = {patch = {osc = .Chip_Tri, amp = {0.001, 0.3, 0.9, 0.02}, gain = 0.42, poly = 1}, gain = 0.9}
		k.chip = true
		k.gain = 0.3
		rev_size, rev_time, rev_damp = 0.8, 0.8, 0.5
		dly_beats, dly_fb = 0.5, 0.25
	case .Ambient:
		tr[.Pad] = {patch = {osc = .Supersaw, unison = 7, detune = 0.22, width = 1, cutoff = 650, res = 0.25, noise = 0.03, key_track = 0.2,
			amp = {3.0, 4, 0.9, 5}, gain = 0.1, poly = 6},
			gain = 2, rev = 0.8, chorus = true}
		tr[.Bass] = {patch = {osc = .Sine, sub = 0.5, amp = {2.5, 6, 0.9, 4}, glide = 1.2, gain = 0.32, poly = 1}, gain = 0.55, rev = 0.2}
		tr[.Arp] = {patch = {osc = .Bell, fm_ratio = 3.5, fm_index = 1.6, fm_decay = 0.9, amp = {0.002, 2.5, 0, 2.5}, gain = 0.1, poly = 6},
			gain = 1.6, pan = -0.2, rev = 0.8, dly = 0.45}
		tr[.Lead] = {patch = {osc = .Tri, cutoff = 1400, res = 0.1, amp = {0.8, 3, 0.7, 2}, glide = 0.3, vib_rate = 3, vib_depth = 0.12, gain = 0.12, poly = 1},
			gain = 1.8, rev = 0.9, dly = 0.3}
		k.kick_f0, k.kick_f1, k.kick_dk, k.kick_drive, k.kick_click = 70, 36, au_pole(0.6), 1, 0
		k.gain = 0.2
		rev_size, rev_time, rev_damp = 2.6, 7, 0.45
		dly_beats, dly_fb = 1.5, 0.5
	case .Citypop:
		tr[.Keys] = {patch = {osc = .Ep, fm_ratio = 1, fm_index = 2.2, fm_decay = 0.3,
			amp = {0.003, 1.4, 0.0, 0.2}, gain = 0.15, poly = 8},
			gain = 1, rev = 0.25, trem = 0.15, chorus = true, pan = 0.1}
		tr[.Bass] = {patch = {osc = .Saw, sub = 0.4, cutoff = 600, res = 0.35, fenv_amt = 2.4, key_track = 0.5, vel_cut = 1.2,
			amp = {0.002, 0.25, 0.5, 0.05}, fenv = {0.001, 0.09, 0.2, 0.05}, drive = 1.6, gain = 0.32, poly = 1},
			gain = 1.25, duck = 0.1}
		tr[.Pad] = {patch = {osc = .Supersaw, unison = 5, detune = 0.14, width = 0.9, cutoff = 2400, res = 0.1,
			amp = {0.35, 2, 0.8, 0.8}, gain = 0.06, poly = 6},
			gain = 1.6, rev = 0.45, chorus = true, duck = 0.2}
		tr[.Lead] = {patch = {osc = .Ep, fm_ratio = 2, fm_index = 1.4, fm_decay = 0.6, amp = {0.004, 1.5, 0.3, 0.3},
			vib_rate = 5.5, vib_depth = 0.1, vib_delay = 0.3, gain = 0.2, poly = 2},
			gain = 1, rev = 0.3, dly = 0.25}
		k.kick_f0, k.kick_f1, k.kick_dk = 130, 52, au_pole(0.25)
		k.snare_rev = 0.4
		rev_size, rev_time = 1.3, 1.8
	}
	for &t in p.tracks {
		t.amp_c = env_coef(t.patch.amp)
		t.fenv_c = env_coef(t.patch.fenv)
		t.open = 1
	}

	// reverb
	for i in 0 ..< REV_LINES {
		n := clamp(int(REV_LEN[i] * 1.09 * rev_size), 64, REV_MAX)
		p.rev.n[i] = n
		p.rev.g[i] = math.pow(f32(10), -3 * f32(n) / (rev_time * AU_SR))
	}
	p.rev.damp = rev_damp
	p.rev.pre_n = int(0.02 * AU_SR * rev_size)
	// delay
	p.dly.time = clamp(dly_beats * 60 / s.bpm * AU_SR, 100, f32(len(p.dly.l) - 2))
	p.dly.fb = dly_fb
	p.dly.lp_k = au_pole_hz(3200)
	p.dly.hp_k = au_pole_hz(250)
	// tape
	p.tape.wow_depth = 26
	p.tape.flut_depth = 0.8
	p.tape.drive = 1.5
	p.tape.lp_k = au_pole_hz(11000)
	p.tape.hiss = 0.0016
	p.tape.crackle = 0
	if p.vinyl {
		p.tape.wow_depth = 14
		p.tape.lp_k = au_pole_hz(7500)
		p.tape.crackle = 1
	}
	if p.tape.rng.s == 0 do p.tape.rng = au_rng(s.seed ~ 0x7A9E)
}

// Starts a song (or the next one) on a player.
player_start :: proc(p: ^Player, style: Music_Style, seed: u32) {
	song_make(&p.song, style, seed)
	p.rng = au_rng(seed ~ 0xA5A5)
	player_setup_sound(p)
	for &v in p.voices do v = {}
	for &n in p.pending do n = {}
	// a fresh song starts from silence: no echoes or reverb left from the last one
	for &x in p.memory do x = 0
	p.rev.lp, p.rev.pos, p.rev.ap_pos, p.rev.pre_pos = {}, {}, {}, 0
	p.dly.lp, p.dly.hp, p.dly.pos = {}, {}, 0
	p.cho.pos, p.tape.pos, p.tape.lp = 0, 0, {}
	p.step = 0
	p.step_left = 0
	p.pad_n, p.keys_n = 0, 0
	p.duck = 0
	p.ending, p.finished = false, false
	p.tail = 0
}

// ---------------------------------------------------------------------------- notes

note_on :: proc(p: ^Player, t: Track, note: f32, length: i32, vel: f32, arp: []f32 = nil) {
	tr := &p.tracks[t]
	pt := &tr.patch
	if pt.poly == 0 do return
	v: ^Synth_Voice
	if pt.poly == 1 {
		for &u in p.voices {
			if u.on && u.track == t {
				v = &u
				break
			}
		}
		if v != nil && pt.glide > 0 {
			// legato: slide to the new note; a released note swells back in
			v.target = note
			v.gate = length
			v.vel = vel
			if v.amp.stage == 3 {
				v.amp.stage = 1
				v.fenv.stage = 1
			}
			return
		}
	}
	if v == nil {
		count := 0
		oldest: ^Synth_Voice
		for &u in p.voices {
			if !u.on {
				if v == nil do v = &u
				continue
			}
			if u.track != t do continue
			count += 1
			if oldest == nil || u.age < oldest.age do oldest = &u
		}
		if count >= pt.poly || v == nil do v = oldest
		if v == nil do return
	}
	// A voice that is still sounding keeps its waveform phase and filter state and
	// restarts its envelopes from where they are: resetting them mid-cycle would click.
	fresh := !v.on
	if fresh do v^ = {}
	v.on = true
	v.track = t
	v.note = note
	v.target = note
	v.vel = vel
	v.gate = length
	v.t = 0
	v.arp_n = 0
	p.age += 1
	v.age = p.age
	v.amp.stage = 1
	v.fenv.stage = 1
	n := pt.unison if pt.osc == .Supersaw else 1
	for k in 0 ..< max(n, 1) {
		x := f32(k) / f32(n - 1) * 2 - 1 if n > 1 else 0
		v.ratio[k] = math.pow(f32(2), x * pt.detune * 0.5 / 12)
		pan := clamp(tr.pan + x * pt.width, -1, 1)
		w := f32(1) if n == 1 else (1 - 0.35 * abs(x)) / math.sqrt(f32(n))
		v.gl[k] = math.cos((pan + 1) * math.PI / 4) * w
		v.gr[k] = math.sin((pan + 1) * math.PI / 4) * w
		if fresh do v.ph[k] = au_f(&p.rng) if n > 1 else 0
	}
	for a, i in arp {
		if i >= 4 do break
		v.arp[i] = a
		v.arp_n = i + 1
	}
}

// Queues a note to start `wait` samples from now (strums, humanized timing, delays).
note_later :: proc(p: ^Player, wait: i32, t: Track, note: f32, length: i32, vel: f32) {
	if wait <= 0 {
		note_on(p, t, note, length, vel)
		return
	}
	for &q in p.pending {
		if q.wait > 0 do continue
		q = {wait = wait, track = t, note = note, len = length, vel = vel}
		return
	}
	note_on(p, t, note, length, vel)
}

release_all :: proc(p: ^Player) {
	for &v in p.voices do if v.on do v.gate = min(v.gate, 1)
}

// ---------------------------------------------------------------------------- sequencer

step_samples :: proc(p: ^Player, step: int) -> f32 {
	base := 60 / p.song.bpm / 4 * AU_SR
	return base * (1 + p.song.swing if step % 2 == 0 else 1 - p.song.swing)
}

drum_hit :: proc(p: ^Player, which: int, vel: f32) {
	k := &p.kit
	v := clamp(vel * (0.92 + 0.08 * au_bi(&p.rng)), 0, 1)
	switch which {
	case 0:
		k.kick_t, k.kick_v, k.kick_env, k.kick_pitch, k.kick_ph = 0, v, 1, 1, 0
		p.duck_up = true
	case 1:
		k.snare_t, k.snare_v, k.sn_tone, k.sn_noise = 0, v, 1, 1
	case 2:
		k.clap_t, k.clap_v = 0, v
	case 3:
		k.hat_t, k.hat_v, k.hat_env, k.hat_k = 0, v, 1, k.hat_closed_k
	case 4:
		k.hat_t, k.hat_v, k.hat_env, k.hat_k = 0, v, 1, k.hat_open_k
	case 5:
		k.crash_t, k.crash_v, k.crash_env = 0, v, 1
	}
}

// One sixteenth note: everything that starts on this step.
on_step :: proc(p: ^Player) {
	s := &p.song
	if p.step >= s.starts[s.n_sections] {
		if !p.ending {
			p.ending = true
			p.tail = i32(AU_SR * (7 if s.style == .Ambient else 4))
		}
		return
	}
	si := 0
	for i in 0 ..< s.n_sections do if p.step >= s.starts[i] do si = i
	sc := &s.sections[si]
	local := p.step - s.starts[si]
	bar := local / 16
	st := local % 16
	pr := &s.progs[sc.prog]
	plen := prog_beats(pr) * 4
	ppos := local % plen
	chord, cstart, next := chord_at(pr, ppos)
	new_chord := ppos == cstart || local == 0
	last_bar := bar == sc.bars - 1
	final := si == s.n_sections - 1 && last_bar
	vi := 1 if sc.drums >= 3 else 0
	step_len := i32(step_samples(p, p.step))
	t := f32(local) / f32(sc.bars * 16)
	open := sc.open0 + (sc.open1 - sc.open0) * t
	for tk in Track do p.tracks[tk].open = math.pow(f32(2), (open - 1) * 3.5)

	if final {
		// The ending: the tonic chord rings out over the last bar.
		if st == 0 {
			tonic := Chord{0, .Min_Add9 if s.scale != SCALE_MAJOR else .Maj9, 4}
			hold := step_len * 16
			n := voice_chord(s, tonic, 55, p.pad_chord[:p.pad_n], &p.pad_chord)
			for i in 0 ..< n {
				if sc.pad do note_on(p, .Pad, f32(p.pad_chord[i]), hold, 0.8)
				if sc.keys do note_later(p, i32(i) * i32(AU_SR * 0.03), .Keys, f32(p.pad_chord[i]), hold, 0.6)
				if sc.arp do note_later(p, i32(i) * step_len, .Arp, f32(p.pad_chord[i] + 12), step_len * 2, 0.6)
			}
			note_on(p, .Bass, f32(s.tonic - (0 if s.tonic < 42 else 12)), hold, 0.8)
			if s.style != .Ambient && s.style != .Lofi do drum_hit(p, 5, 0.6)
		}
		return
	}

	// pad: a new voicing on every chord change
	if sc.pad && new_chord {
		hold := i32(f32(int(chord.beats) * 4 - (ppos - cstart)) * f32(step_len)) - step_len / 2
		lo := 53 if s.style != .Ambient else 48
		n := voice_chord(s, chord, lo, p.pad_chord[:p.pad_n], &p.pad_chord, s.style != .Synthwave)
		p.pad_n = n
		for i in 0 ..< n do note_on(p, .Pad, f32(p.pad_chord[i]), max(hold, step_len), 0.75)
	}

	// drums
	if sc.drums > 0 {
		is_fill := last_bar && sc.kind != .Build && si + 1 < s.n_sections && s.sections[si + 1].kind != sc.kind && sc.drums >= 2
		kv := digit(s.kick[vi][st])
		sv := digit(s.snare[vi][st])
		hv := digit(s.hat[vi][st])
		ov := digit(s.ohat[vi][st])
		cv := digit(s.clap[vi][st])
		if sc.drums == 1 {
			sv, cv, ov = 0, 0, 0
			if s.style == .Ambient do hv = 0
		}
		if sc.kind == .Build {
			// snare roll that doubles up each bar, over a rising noise sweep
			rate := [4]int{4, 2, 1, 1}
			r := rate[min(bar * 4 / max(sc.bars, 1), 3)]
			if st % r == 0 do sv = 3 + 6 * t
			if last_bar && st >= 12 do kv = 0
			if local == 0 {
				p.kit.riser_t, p.kit.riser_len, p.kit.riser_v = 0, f32(sc.bars * 16) * f32(step_len) / AU_SR, 0.5
			}
		}
		if is_fill && st >= 12 {
			sv = 4 + f32(st - 12) * 1.5 if s.style != .Lofi else (5 if st == 14 else 0)
			hv = 0
		}
		if s.style == .Lofi && hv > 0 && au_chance(&p.rng, 0.08) do hv = 0
		if local == 0 && (sc.kind == .Chorus || sc.kind == .Drop) && sc.drums >= 2 do drum_hit(p, 5, 0.8)
		if kv > 0 do drum_hit(p, 0, kv / 9)
		if sv > 0 do drum_hit(p, 1, sv / 9)
		if cv > 0 do drum_hit(p, 2, cv / 9)
		if ov > 0 do drum_hit(p, 4, ov / 9)
		else if hv > 0 do drum_hit(p, 3, hv / 9)
	}

	// bass
	if sc.bass {
		code := s.bass[vi][st]
		if s.style == .Ambient do code = 'R' if new_chord else 0
		if code != 0 && code != '-' {
			root := 36 + ((s.tonic + int(chord.root) - 36) %% 12)
			if root > 45 do root -= 12
			note := root
			switch code {
			case 'O': note = root + 12
			case 'F': note = root + 7
			case 'A':
				nroot := 36 + ((s.tonic + int(next.root) - 36) %% 12)
				if nroot > 45 do nroot -= 12
				note = nroot - 1 if au_chance(&p.rng, 0.6) else nroot + 2
			}
			if s.style == .Chiptune do note += 12
			// length: up to the next hit
			gap := 1
			for gap < 16 && s.bass[vi][(st + gap) % 16] == 0 do gap += 1
			gate := f32(0.85)
			#partial switch s.style {
			case .Citypop: gate = 0.45
			case .Lofi: gate = 0.97
			case .Ambient: gate = 1
			}
			length := i32(f32(gap) * f32(step_len) * gate)
			if s.style == .Ambient do length = step_len * i32(int(chord.beats) * 4)
			vel := f32(0.85) if st % 4 == 0 else 0.7
			note_on(p, .Bass, f32(note), max(length, step_len / 3), vel * (0.95 + 0.05 * au_bi(&p.rng)))
		}
	}

	// arpeggio (synthwave), chord stabs (chiptune), bells (ambient)
	if sc.arp && s.arp_rate > 0 && st % s.arp_rate == 0 {
		#partial switch s.style {
		case .Synthwave:
			tones: [6]int
			n := voice_chord(s, chord, 60, nil, &tones, false)
			idx := int(digit(s.arp[(local / s.arp_rate) % 16]))
			note := tones[idx % n] + 12 * (idx / n)
			vel := f32(0.9) if st % 4 == 0 else 0.65
			note_on(p, .Arp, f32(note), step_len / 2, vel)
		case .Chiptune:
			if s.arp[st] != 0 {
				tones: [6]int
				n := voice_chord(s, chord, 62, nil, &tones, false)
				offs: [4]f32
				for i in 0 ..< min(n, 3) do offs[i] = f32(tones[i] - tones[0])
				note_on(p, .Arp, f32(tones[0]), step_len * 2 - step_len / 4, digit(s.arp[st]) / 9, offs[:min(n, 3)])
			}
		case .Ambient:
			if au_chance(&p.rng, 0.45) {
				tones: [6]int
				n := voice_chord(s, chord, 72, nil, &tones)
				idx := int(digit(s.arp[(local / s.arp_rate) % 16]))
				note_on(p, .Arp, f32(tones[idx % n] + 12 * (idx / n) - (12 if au_chance(&p.rng, 0.3) else 0)), step_len * 4, 0.5 + 0.3 * au_f(&p.rng))
			}
		}
	}

	// electric piano comping: a strummed, rootless voicing
	if sc.keys && s.keys[st] != 0 {
		n := voice_chord(s, chord, 57, p.keys_chord[:p.keys_n], &p.keys_chord)
		p.keys_n = n
		gap := 1
		for gap < 16 && s.keys[(st + gap) % 16] == 0 do gap += 1
		length := i32(f32(gap) * f32(step_len) * (0.95 if s.style == .Lofi else 0.5))
		strum := AU_SR * (0.022 if s.style == .Lofi else 0.007)
		vel := digit(s.keys[st]) / 9
		for i in 0 ..< n {
			if s.style == .Lofi && i == 0 && n >= 4 do continue // rootless: the bass has the root
			humanize := i32(au_f(&p.rng) * AU_SR * 0.006)
			note_later(p, i32(f32(i) * strum) + humanize, .Keys, f32(p.keys_chord[i]), length, vel * (0.85 + 0.15 * au_f(&p.rng)))
		}
	}

	// melody
	if sc.lead {
		ph := &s.melody[sc.prog][(local / plen) % 2]
		m := ph.notes[ppos % 128]
		if m.pitch != 0 {
			vel := f32(m.vel) / 127 * (0.75 if sc.kind == .Break else 1)
			note := f32(int(m.pitch) + 12 * sc.lead_oct)
			length := i32(m.steps) * step_len - step_len / 8
			late := i32(au_f(&p.rng) * AU_SR * (0.012 if s.style == .Lofi else 0.004))
			note_later(p, late, .Lead, note, length, vel)
			if sc.kind == .Drop && s.style == .Synthwave do note_later(p, late, .Lead, note - 12, length, vel * 0.6)
		}
	}
}

// ---------------------------------------------------------------------------- rendering

@(private = "file")
render_voice :: proc(p: ^Player, v: ^Synth_Voice) #no_bounds_check {
	tr := &p.tracks[v.track]
	pt := &tr.patch
	out := &p.buf[v.track]
	if pt.glide > 0 {
		v.note += (v.target - v.note) * (1 - math.exp(-f32(AU_BLOCK) / (pt.glide * AU_SR)))
	} else {
		v.note = v.target
	}
	n := v.note
	if pt.vib_depth > 0 && v.t > pt.vib_delay {
		n += pt.vib_depth * math.sin(AU_TAU * pt.vib_rate * v.t) * min((v.t - pt.vib_delay) * 2, 1)
	}
	if v.arp_n > 1 do n += v.arp[int(v.t * 60) % v.arp_n]
	dt := midi_hz(n) / AU_SR
	// Cutoff and FM depth change per block; they glide across it sample by sample so the
	// steps do not buzz at the block rate.
	use_filter := pt.cutoff > 0
	coef, dcoef: Svf_Coef
	if use_filter {
		cut := pt.cutoff * tr.open * math.pow(f32(2), pt.fenv_amt * v.fenv.v + pt.vel_cut * (v.vel - 0.75) + pt.key_track * (n - 60) / 12)
		target := svf_coef(cut, pt.res)
		coef = v.coef if v.smooth else target
		inv := 1 / f32(AU_BLOCK)
		dcoef = {(target.a1 - coef.a1) * inv, (target.a2 - coef.a2) * inv, (target.a3 - coef.a3) * inv, (target.k - coef.k) * inv}
		v.coef = target
	}
	fm_target := pt.fm_index * (0.35 + v.vel) * (0.3 + math.exp(-v.t / max(pt.fm_decay, 0.01)))
	tine_target := 0.25 * v.vel * math.exp(-v.t / 0.03)
	fm_idx := v.fm_last if v.smooth else fm_target
	tine := v.tine_last if v.smooth else tine_target
	dfm := (fm_target - fm_idx) / f32(AU_BLOCK)
	dtine := (tine_target - tine) / f32(AU_BLOCK)
	v.fm_last, v.tine_last = fm_target, tine_target
	v.smooth = true
	pan_l, pan_r := math.cos((tr.pan + 1) * math.PI / 4), math.sin((tr.pan + 1) * math.PI / 4)
	gain := pt.gain * v.vel
	chip := pt.osc == .Chip_Pulse || pt.osc == .Chip_Tri

	for i in 0 ..< AU_BLOCK {
		l, r: f32
		mono := true
		x: f32
		switch pt.osc {
		case .Saw:
			ph := v.ph[0]
			x = 2 * ph - 1 - au_blep(ph, dt)
			v.ph[0] = au_frac(ph + dt)
		case .Supersaw:
			mono = false
			for k in 0 ..< pt.unison {
				d := dt * v.ratio[k]
				ph := v.ph[k]
				s := 2 * ph - 1 - au_blep(ph, d)
				ph += d
				if ph >= 1 do ph -= 1
				v.ph[k] = ph
				l += s * v.gl[k]
				r += s * v.gr[k]
			}
		case .Square, .Chip_Pulse:
			ph := v.ph[0]
			pw := pt.pw if pt.pw > 0 else 0.5
			x = (1 if ph < pw else -1) + au_blep(ph, dt) - au_blep(au_frac(ph + 1 - pw), dt)
			v.ph[0] = au_frac(ph + dt)
		case .Tri:
			ph := v.ph[0]
			x = 4 * abs(ph - 0.5) - 1
			v.ph[0] = au_frac(ph + dt)
		case .Chip_Tri:
			ph := v.ph[0]
			x = math.floor((4 * abs(ph - 0.5) - 1) * 8) / 8
			v.ph[0] = au_frac(ph + dt)
		case .Sine:
			x = math.sin(AU_TAU * v.ph[0])
			v.ph[0] = au_frac(v.ph[0] + dt)
		case .Ep, .Bell:
			m := math.sin(AU_TAU * v.ph_mod) * fm_idx
			x = math.sin(AU_TAU * v.ph[0] + m)
			if pt.osc == .Ep do x += math.sin(AU_TAU * v.ph_tine) * tine
			v.ph[0] = au_frac(v.ph[0] + dt)
			v.ph_mod = au_frac(v.ph_mod + dt * pt.fm_ratio)
			v.ph_tine = au_frac(v.ph_tine + dt * 14)
		}
		if pt.sub > 0 {
			sub := math.sin(AU_TAU * v.ph_sub) * pt.sub
			v.ph_sub = au_frac(v.ph_sub + dt * 0.5)
			if mono do x += sub
			else {
				l += sub * 0.7
				r += sub * 0.7
			}
		}
		if pt.noise > 0 {
			nz := au_bi(&p.rng) * pt.noise
			if mono do x += nz
			else {
				l += nz
				r += nz
			}
		}
		if pt.drive > 0 {
			if mono do x = au_soft(x * pt.drive)
			else {
				l = au_soft(l * pt.drive)
				r = au_soft(r * pt.drive)
			}
		}
		fm_idx += dfm
		tine += dtine
		if use_filter {
			coef.a1 += dcoef.a1
			coef.a2 += dcoef.a2
			coef.a3 += dcoef.a3
			coef.k += dcoef.k
			if mono {
				x, _, _ = svf(&v.flt[0], &coef, x)
			} else {
				l, _, _ = svf(&v.flt[0], &coef, l)
				r, _, _ = svf(&v.flt[1], &coef, r)
			}
		}
		a := env_tick(&v.amp, &tr.amp_c)
		env_tick(&v.fenv, &tr.fenv_c)
		if chip do a = math.floor(a * 15) / 15
		a *= gain
		if mono {
			out[i][0] += x * a * pan_l
			out[i][1] += x * a * pan_r
		} else {
			out[i][0] += l * a
			out[i][1] += r * a
		}
	}
	v.t += f32(AU_BLOCK) / AU_SR
	if v.gate > 0 {
		v.gate -= AU_BLOCK
		if v.gate <= 0 {
			v.amp.stage = 3
			v.fenv.stage = 3
		}
	}
	if v.amp.stage == 0 do v.on = false
}

// One sample of the drum kit: (left, right, reverb send).
@(private = "file")
render_kit :: proc(p: ^Player) -> (l, r, send: f32) #no_bounds_check {
	k := &p.kit
	inv := 1 / AU_SR
	if k.kick_t >= 0 {
		f := k.kick_f1 + (k.kick_f0 - k.kick_f1) * k.kick_pitch
		if k.chip do f *= 1.6
		k.kick_ph = au_frac(k.kick_ph + f * inv)
		x: f32
		if k.chip {
			x = math.floor((4 * abs(k.kick_ph - 0.5) - 1) * 8) / 8
		} else {
			x = au_soft(math.sin(AU_TAU * k.kick_ph) * k.kick_drive)
			if k.kick_t < 0.004 do x += au_bi(&k.noise) * k.kick_click * (1 - k.kick_t / 0.004)
		}
		attack := min(k.kick_t / 0.0015, 1)
		x *= k.kick_env * k.kick_v * attack * k.kick_amp
		k.kick_env *= k.kick_dk
		k.kick_pitch *= k.kick_pk
		k.kick_t += inv
		if k.kick_env < 1e-4 do k.kick_t = -1
		l += x
		r += x
	}
	if k.snare_t >= 0 {
		x: f32
		if k.chip {
			k.lfsr_div += 1
			if k.lfsr_div >= 3 {
				k.lfsr_div = 0
				bit := (k.lfsr ~ (k.lfsr >> 1)) & 1
				k.lfsr = (k.lfsr >> 1) | (bit << 14)
			}
			x = (1 if k.lfsr & 1 != 0 else -1) * k.sn_noise * 0.5
		} else {
			k.sn_ph1 = au_frac(k.sn_ph1 + k.sn_f0 * inv)
			k.sn_ph2 = au_frac(k.sn_ph2 + k.sn_f0 * 1.78 * inv)
			tone := (math.sin(AU_TAU * k.sn_ph1) * 0.6 + math.sin(AU_TAU * k.sn_ph2) * 0.4) * k.sn_tone
			_, bp, hp := svf(&k.sn_f, &k.sn_c, au_bi(&k.noise))
			x = tone * 0.55 + (bp * 0.8 + hp * 0.5) * k.sn_noise
		}
		x *= k.snare_v * 0.7
		k.sn_tone *= k.sn_tone_k
		k.sn_noise *= k.sn_noise_k
		k.snare_t += inv
		if k.sn_noise < 1e-4 do k.snare_t = -1
		l += x
		r += x
		send += x * k.snare_rev
	}
	if k.clap_t >= 0 {
		t := k.clap_t
		e: f32
		if t < 0.03 do e = math.exp(-math.mod(t, 0.01) / 0.0025)
		else do e = 0.8 * math.exp(-(t - 0.03) / 0.11)
		_, bp, _ := svf(&k.clap_f, &k.clap_c, au_bi(&k.noise))
		x := bp * e * k.clap_v * 0.9
		k.clap_t += inv
		if t > 0.6 do k.clap_t = -1
		l += x * 0.9
		r += x
		send += x * 0.6
	}
	if k.hat_t >= 0 {
		x: f32
		if k.chip {
			x = (1 if au_next(&k.noise) & 1 != 0 else -1) * 0.35
		} else {
			// six detuned square waves (the 808's metal) plus noise, high-passed
			freqs := [6]f32{205.3, 304.4, 369.6, 522.7, 540, 800}
			metal: f32
			for i in 0 ..< 6 {
				k.hat_ph[i] = au_frac(k.hat_ph[i] + freqs[i] * 1.6 * inv)
				metal += 1 if k.hat_ph[i] < 0.5 else -1
			}
			_, bp, _ := svf(&k.hat_f, &k.hat_c, metal * 0.15 + au_bi(&k.noise) * 0.6)
			_, _, hp := svf(&k.hat_f2, &k.hat_c2, bp)
			x = hp
		}
		x *= k.hat_env * k.hat_v * 0.55
		k.hat_env *= k.hat_k
		k.hat_t += inv
		if k.hat_env < 1e-4 do k.hat_t = -1
		l += x * 0.8
		r += x
		send += x * 0.1
	}
	if k.crash_t >= 0 {
		_, _, hp := svf(&k.crash_f, &k.crash_c, au_bi(&k.noise))
		x := hp * k.crash_env * k.crash_v * 0.3
		k.crash_env *= k.crash_k
		k.crash_t += inv
		if k.crash_env < 1e-4 do k.crash_t = -1
		l += x
		r += x * 0.85
		send += x * 0.4
	}
	if k.riser_t >= 0 {
		x := k.riser_t / max(k.riser_len, 0.01)
		c := svf_coef(300 * math.pow(f32(2), 5 * x), 0.5)
		_, bp, _ := svf(&k.riser_f, &c, au_bi(&k.noise))
		y := bp * x * x * k.riser_v
		k.riser_t += inv
		if x >= 1 do k.riser_t = -1
		l += y * 0.8
		r += y
		send += y * 0.6
	}
	if k.bus_lp > 0 {
		k.bus[0] = l + (k.bus[0] - l) * k.bus_lp
		k.bus[1] = r + (k.bus[1] - r) * k.bus_lp
		l, r = au_soft(k.bus[0] * k.bus_drive) / k.bus_drive, au_soft(k.bus[1] * k.bus_drive) / k.bus_drive
	}
	return l * k.gain, r * k.gain, send * k.gain
}

@(private = "file")
render_reverb :: proc(rv: ^Reverb, x: f32) -> (l, r: f32) #no_bounds_check {
	// pre-delay, then diffusion
	rv.pre[rv.pre_pos] = x
	rd := (rv.pre_pos - rv.pre_n + len(rv.pre)) % len(rv.pre)
	y := rv.pre[rd]
	rv.pre_pos = (rv.pre_pos + 1) % len(rv.pre)
	for i in 0 ..< 4 {
		buf := rv.ap[i]
		n := REV_AP[i]
		pos := rv.ap_pos[i]
		d := buf[pos]
		w := y + d * 0.6
		buf[pos] = w
		y = d - w * 0.6
		rv.ap_pos[i] = (pos + 1) % n
	}
	o: [REV_LINES]f32
	for i in 0 ..< REV_LINES {
		v := rv.lines[i][rv.pos[i]]
		rv.lp[i] = v + (rv.lp[i] - v) * rv.damp
		o[i] = rv.lp[i]
	}
	l = (o[0] + o[2] + o[4] + o[6]) * 0.35
	r = (o[1] + o[3] + o[5] + o[7]) * 0.35
	// Hadamard mixing: every line feeds every other, energy preserved
	for h := 1; h < REV_LINES; h *= 2 {
		for i := 0; i < REV_LINES; i += 2 * h {
			for j in i ..< i + h {
				a, b := o[j], o[j + h]
				o[j], o[j + h] = a + b, a - b
			}
		}
	}
	norm := f32(0.35355339) // 1/sqrt(8)
	for i in 0 ..< REV_LINES {
		sign := f32(1) if i % 2 == 0 else -1
		rv.lines[i][rv.pos[i]] = o[i] * norm * rv.g[i] + y * sign * 0.5
		rv.pos[i] = (rv.pos[i] + 1) % rv.n[i]
	}
	return
}

@(private = "file")
render_delay :: proc(d: ^Delay, x: f32) -> (l, r: f32) #no_bounds_check {
	l = delay_read(d.l, d.pos, d.time)
	r = delay_read(d.r, d.pos, d.time)
	fb := [2]f32{r, l}
	for c in 0 ..< 2 {
		d.lp[c] = fb[c] + (d.lp[c] - fb[c]) * d.lp_k
		d.hp[c] = d.lp[c] + (d.hp[c] - d.lp[c]) * d.hp_k
		fb[c] = (d.lp[c] - d.hp[c]) * d.fb
	}
	d.l[d.pos] = x + fb[0]
	d.r[d.pos] = fb[1]
	d.pos = (d.pos + 1) % len(d.l)
	return
}

@(private = "file")
render_chorus :: proc(c: ^Chorus, l, r: f32) -> (ol, or_: f32) #no_bounds_check {
	c.l[c.pos] = l
	c.r[c.pos] = r
	c.phase = au_frac(c.phase + 0.45 / AU_SR)
	dl := (0.011 + 0.0035 * math.sin(AU_TAU * c.phase)) * AU_SR
	dr := (0.011 + 0.0035 * math.sin(AU_TAU * (c.phase + 0.25))) * AU_SR
	wl := delay_read(c.l, c.pos, dl)
	wr := delay_read(c.r, c.pos, dr)
	c.pos = (c.pos + 1) % len(c.l)
	return l + wl * 0.6 - wr * 0.15, r + wr * 0.6 - wl * 0.15
}

// Tape (or vinyl): wobble, saturation, head loss, hiss, crackle.
tape_process :: proc(tp: ^Tape, l, r: f32, amount: f32) -> (ol, or_: f32) #no_bounds_check {
	tp.l[tp.pos] = l
	tp.r[tp.pos] = r
	tp.wow = au_frac(tp.wow + 0.5 / AU_SR)
	tp.flutter = au_frac(tp.flutter + 6.3 / AU_SR)
	tp.drift_t -= 1
	if tp.drift_t <= 0 {
		tp.drift_t = AU_SR * 0.25
		tp.pop_f = au_bi(&tp.rng) * 6 * amount
	}
	tp.drift += (tp.pop_f - tp.drift) * 0.00005
	d := 400 + (tp.wow_depth * math.sin(AU_TAU * tp.wow) + tp.flut_depth * math.sin(AU_TAU * tp.flutter) + tp.drift) * amount
	x := [2]f32{delay_read(tp.l, tp.pos, d), delay_read(tp.r, tp.pos, d)}
	tp.pos = (tp.pos + 1) % len(tp.l)
	hiss := au_bi(&tp.rng) * tp.hiss * amount
	crack: f32
	if tp.crackle > 0 {
		if au_next(&tp.rng) % 9000 == 0 do tp.pop = au_f(&tp.rng) * au_f(&tp.rng) * 0.25
		crack = tp.pop * au_bi(&tp.rng)
		tp.pop *= 0.6
		hiss += au_bi(&tp.rng) * 0.0018
	}
	dr := 1 + (tp.drive - 1) * amount
	for c in 0 ..< 2 {
		y := au_soft(x[c] * dr + 0.05) - au_soft(0.05)
		y /= dr * 0.92
		tp.lp[c] = y + (tp.lp[c] - y) * tp.lp_k
		x[c] = tp.lp[c] + hiss + crack
	}
	return x[0], x[1]
}

// Renders `frames` (a multiple of AU_BLOCK) of the player's song into out (stereo pairs).
player_render :: proc(p: ^Player, out: [][2]f32) #no_bounds_check {
	s := &p.song
	for b := 0; b + AU_BLOCK <= len(out); b += AU_BLOCK {
		// sequencer: steps that start in this block
		if !p.ending {
			for p.step_left <= 0 {
				on_step(p)
				p.step_left += step_samples(p, p.step)
				p.step += 1
				if p.ending do break
			}
			p.step_left -= AU_BLOCK
		} else {
			p.tail -= AU_BLOCK
			if p.tail <= 0 do p.finished = true
		}
		for &q in p.pending {
			if q.wait <= 0 do continue
			q.wait -= AU_BLOCK
			if q.wait <= 0 do note_on(p, q.track, q.note, q.len, q.vel)
		}
		for &tb in p.buf do tb = {}
		for &v in p.voices do if v.on do render_voice(p, &v)

		trem_rate := AU_TAU * 4.2 / AU_SR
		for i in 0 ..< AU_BLOCK {
			// sidechain pump: a fast duck on every kick, recovering over the beat
			if p.duck_up {
				p.duck += (1 - p.duck) * 0.007 // ~3 ms: fast, but not a click
				if p.duck > 0.95 do p.duck_up = false
			} else {
				p.duck *= p.duck_k
			}
			p.trem_ph += trem_rate
			if p.trem_ph > AU_TAU do p.trem_ph -= AU_TAU
			trem := math.sin(p.trem_ph)

			dl, dr, cl, cr, rev_in, dly_in: f32
			for tk in Track {
				t := &p.tracks[tk]
				x := p.buf[tk][i]
				g := t.gain * (1 - t.duck * p.duck)
				xl, xr := x[0] * g, x[1] * g
				if t.trem > 0 {
					xl *= 1 + t.trem * trem
					xr *= 1 - t.trem * trem
				}
				if t.chorus {
					cl += xl
					cr += xr
				} else {
					dl += xl
					dr += xr
				}
				m := (xl + xr) * 0.5
				rev_in += m * t.rev
				dly_in += m * t.dly
			}
			chl, chr := render_chorus(&p.cho, cl, cr)
			dl += chl
			dr += chr
			kl, kr, ks := render_kit(p)
			dl += kl
			dr += kr
			rev_in += ks
			el, er := render_delay(&p.dly, dly_in)
			rev_in += (el + er) * 0.15
			rl, rr := render_reverb(&p.rev, rev_in)
			ol := dl + el * 0.5 + rl
			or_ := dr + er * 0.5 + rr
			if p.vinyl || p.tape_on {
				ol, or_ = tape_process(&p.tape, ol, or_, 1 if p.tape_on else 0.6)
			}
			out[b + i] = {ol * s.gain, or_ * s.gain}
		}
	}
}
