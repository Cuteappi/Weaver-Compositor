// Songs and the player.
package music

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
