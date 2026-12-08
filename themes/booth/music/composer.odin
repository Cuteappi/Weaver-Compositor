// The composer: writing a song in a station's style, and its sound design.
package music

import "core:math"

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
