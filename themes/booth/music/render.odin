// Rendering the music to samples.
package music

import "core:math"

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
