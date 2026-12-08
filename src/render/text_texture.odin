// Lines of text as GPU textures (the rasterizing is core/text.odin).
package render

import "core:strings"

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
