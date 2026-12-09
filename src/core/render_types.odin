// The types a frame is described with, shared by WC and its themes: what to draw (Draw),
// with which mesh and texture, and the per-frame uniforms. The renderer (src/render*.odin)
// does the drawing; a theme only builds these.
package core

import vk "vendor:vulkan"

Buffer :: struct {
	buf:    vk.Buffer,
	mem:    vk.DeviceMemory,
	size:   int,
	mapped: [^]u8,
}

// Mirrors `Frame` in shaders/common.glsl (std140).
Frame_Uniforms :: struct #align (16) {
	view_proj:  matrix[4, 4]f32,
	camera_pos: [4]f32,
	params:     [4]f32, // x = time (s), y = output width, z = output height
	post:       [4]f32, // x = exposure, y = bloom strength, w = grain
	// Local lights: line segments a..b; a point light has a == b.
	lights_a:   [MAX_LIGHTS][4]f32, // xyz = segment start, w = range
	lights_b:   [MAX_LIGHTS][4]f32, // xyz = segment end
	lights_c:   [MAX_LIGHTS][4]f32, // rgb = colour * intensity
	world:      [4]f32, // x = light count, y = fog density, w = lightning flash
	booth_params: [4]f32, // x = rain amount, y = music level
}

MAX_LIGHTS :: 24

Effect :: enum u32 {
	Lit          = 0,
	Screen       = 1,  // client surface; color = item rect, extra = {appear, window w, window h}
	CRT          = 2,
	Unlit        = 4,
	Booth_Sky    = 5,  // overcast city sky
	Glow         = 10, // additive sprite
	Metal        = 11, // booth materials; extra.y = material, extra.z = box edges/rivets
	Device       = 12, // a box whose front face is a device (speaker, rack, ...); extra.y = kind
	Neon         = 13, // emissive tube / caged lamp
	Window_Frame = 15, // shadow/border/focus glow behind a window
	Monitor      = 16, // CRT screen: idle animation, or the glow behind a window
	Screen_Text  = 17, // emissive text (CRT phosphor, neon sign, LCD); additive
	Floor        = 18, // wet street, blended over the mirrored scene
	Facade       = 19, // alley buildings
	Tube         = 20, // a workspace's screen: its screen texture, through a CRT or plain glass
	UI_Rect      = 21, // 2D from here on: model maps straight to clip space
	UI_Glass     = 22,
	UI_Text      = 23,
	UI_Image     = 24,
	Wallpaper    = 25, // a CRT's idle picture, painted into its screen texture
}

Blend :: enum u8 {
	Premultiplied,
	Additive,
	// A screen in the scene: colour blends like Premultiplied, but alpha records how much
	// of the pixel is screen (alpha = 1 - coverage). The post pass shows those pixels as
	// they are, without tonemapping, grading or grain, so a docked desktop reaches the
	// output exactly as the windows drew it.
	Screen,
	// Colour and alpha both summed: two pictures weighted t and 1 - t add up to their exact
	// mix (a resizing window's cross-fade, window_draw.odin). Overlay pass only.
	Sum,
}

Sampler_Kind :: enum u32 {
	Linear  = 0,
	Nearest = 1,
}

Draw :: struct {
	mesh:    ^Mesh,
	model:   matrix[4, 4]f32,
	color:   [4]f32,
	uv_rect: [4]f32,
	effect:  Effect,
	sampler: Sampler_Kind,
	intensity: f32,
	opacity:  f32,
	highlight: f32,
	extra:    [3]f32, // effect specific (push constant extra.yzw)
	texture:  Texture_Handle,
	blend:    Blend,
	no_depth_write: bool,
	backdrop: bool, // bind the blurred scene instead of `texture` (glass UI)
	reflection: bool, // bind the planar reflection instead of `texture` (wet street)
	clip_space: bool, // the model maps straight to clip space (a window drawn flat, docked)
}

EFFECT_CLIP_FLAG :: 64 // added to the effect id: shaders treat the model as clip space

Vertex :: struct {
	pos:    [3]f32,
	normal: [3]f32,
	uv:     [2]f32,
	occl:   f32, // baked ambient occlusion (0 = open, 1 = fully occluded)
}

Mesh :: struct {
	vertices:    Buffer,
	indices:     Buffer,
	index_count: u32,
	bounds_min:  [3]f32,
	bounds_max:  [3]f32,
}

Texture_Handle :: struct {
	index: u32,
	gen:   u32, // 0 is never a valid generation, so the zero handle is "none"
}

