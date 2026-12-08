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

