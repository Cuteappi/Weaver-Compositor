// Text rendered to textures with stb_truetype (clock, labels, HUD).
package wc

import "core:log"
import "core:math"
import "core:os"
import "core:strings"
import stbtt "vendor:stb/truetype"

Font :: struct {
	data: []u8,
	info: stbtt.fontinfo,
	ok:   bool,
}

FONT_CANDIDATES := []string {
	"/usr/share/fonts/noto/NotoSans-Light.ttf",
	"/usr/share/fonts/noto/NotoSans-Regular.ttf",
	"/usr/share/fonts/TTF/DejaVuSans.ttf",
	"/usr/share/fonts/Adwaita/AdwaitaSans-Regular.ttf",
	"/usr/share/fonts/liberation/LiberationSans-Regular.ttf",
}

font_load :: proc(paths: []string) -> Font {
	for p in paths {
		data, err := os.read_entire_file(p, context.allocator)
		if err != nil do continue
		f := Font{data = data}
		offset := stbtt.GetFontOffsetForIndex(raw_data(data), 0) // .ttc collections: first face
		if offset >= 0 && stbtt.InitFont(&f.info, raw_data(data), offset) {
			f.ok = true
			log.infof("font: %s", p)
			return f
		}
		delete(data)
	}
	log.warn("no usable TTF font found; text will not render")
	return {}
}

// Measures and rasterises `text` at `px` pixels into a premultiplied white BGRA image
// with `pad` pixels of transparent border (room for the shader's glow).
text_image :: proc(f: ^Font, text: string, px: f32, pad: i32 = 16, allocator := context.allocator) -> (pixels: []u32, w, h: i32) {
	if !f.ok do return nil, 0, 0
	scale := stbtt.ScaleForPixelHeight(&f.info, px)
	ascent, descent, gap: i32
	stbtt.GetFontVMetrics(&f.info, &ascent, &descent, &gap)
	baseline := i32(math.ceil(f32(ascent) * scale))

	width := f32(0)
	prev: rune = 0
	for r in text {
		adv, lsb: i32
		stbtt.GetCodepointHMetrics(&f.info, r, &adv, &lsb)
		if prev != 0 do width += f32(stbtt.GetCodepointKernAdvance(&f.info, prev, r)) * scale
		width += f32(adv) * scale
		prev = r
	}
	w = i32(math.ceil(width)) + pad * 2
	h = i32(math.ceil(f32(ascent - descent) * scale)) + pad * 2
	alpha := make([]u8, w * h, context.temp_allocator)

	x := f32(pad)
	prev = 0
	for r in text {
		if prev != 0 do x += f32(stbtt.GetCodepointKernAdvance(&f.info, prev, r)) * scale
		adv, lsb: i32
		stbtt.GetCodepointHMetrics(&f.info, r, &adv, &lsb)
		x0, y0, x1, y1: i32
		stbtt.GetCodepointBitmapBox(&f.info, r, scale, scale, &x0, &y0, &x1, &y1)
		gx := i32(x) + x0
		gy := pad + baseline + y0
		gw, gh := x1 - x0, y1 - y0
		if gw > 0 && gh > 0 && gx >= 0 && gy >= 0 && gx + gw <= w && gy + gh <= h {
			stbtt.MakeCodepointBitmap(&f.info, raw_data(alpha[gy * w + gx:]), gw, gh, w, scale, scale, r)
		}
		x += f32(adv) * scale
		prev = r
	}

	pixels = make([]u32, w * h, allocator)
	for a, i in alpha {
		v := u32(a)
		pixels[i] = v << 24 | v << 16 | v << 8 | v // premultiplied white
	}
	return pixels, w, h
}

// How far the middle of the capital letters sits above the middle of a text texture's
// line box (ascent to descent), as a fraction of the text's pixel height: what to move a
// line of capitals by to centre them on a point (a legend under a knob).
font_caps_shift :: proc(f: ^Font) -> f32 {
	if !f.ok do return 0
	ascent, descent, gap: i32
	stbtt.GetFontVMetrics(&f.info, &ascent, &descent, &gap)
	x0, y0, x1, y1: i32
	if stbtt.GetCodepointBox(&f.info, 'H', &x0, &y0, &x1, &y1) == 0 do return 0
	box := f32(ascent - descent)
	// from the top: the box's middle at box / 2, the caps' middle at ascent - cap / 2
	return (box * 0.5 - (f32(ascent) - f32(y1) * 0.5)) / box
}

// The capitals' height as a fraction of the line box (ascent to descent): to size two
// faces so their capitals match.
font_caps_height :: proc(f: ^Font) -> f32 {
	if !f.ok do return 0.7
	ascent, descent, gap: i32
	stbtt.GetFontVMetrics(&f.info, &ascent, &descent, &gap)
	x0, y0, x1, y1: i32
	if stbtt.GetCodepointBox(&f.info, 'H', &x0, &y0, &x1, &y1) == 0 do return 0.7
	return f32(y1) / f32(ascent - descent)
}

// A texture holding a line of text; re-rendered only when the text changes.
Text_Texture :: struct {
	text:    string,
	texture: Texture_Handle,
	size:    [2]i32, // texture size, including `pad` on every side
	px:      f32,
	pad:     i32,
	font:    ^Font,
}

text_texture_set :: proc(tt: ^Text_Texture, f: ^Font, text: string, px: f32, pad: i32 = 16) {
	if tt.text == text && tt.px == px && tt.pad == pad && tt.font == f && texture_get(tt.texture) != nil do return
	tt.px, tt.pad, tt.font = px, pad, f
	pixels, w, h := text_image(f, text, px, pad, allocator = context.temp_allocator)
	if w == 0 do return
	if tt.size != {w, h} || texture_get(tt.texture) == nil {
		texture_release(tt.texture)
		tt.texture = texture_create(u32(w), u32(h), opaque = false)
		tt.size = {w, h}
	}
	texture_upload(tt.texture, raw_data(pixels), int(w) * 4, u32(w), u32(h))
	delete(tt.text)
	tt.text = strings.clone(text)
}
