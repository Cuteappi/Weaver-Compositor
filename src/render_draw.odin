// Textures, meshes, pipelines and command recording.
package wc

import "core:fmt"
import "core:reflect"
import "core:strings"

import "base:runtime"
import "core:log"
import "core:os"
import vk "vendor:vulkan"

// ---------------------------------------------------------------------------- shared GPU types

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

// Mirrors `PC` in shaders/common.glsl. 128 bytes, the guaranteed push-constant minimum.
Push_Constants :: struct {
	model:   matrix[4, 4]f32,
	color:   [4]f32,
	uv_rect: [4]f32, // xy = offset, zw = scale (crops a surface to its window geometry)
	params:  [4]f32, // x = effect, y = sampler, z = emissive, w = opacity
	extra:   [4]f32, // x = highlight, yzw = effect specific
}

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

// ---------------------------------------------------------------------------- textures

Texture_Handle :: struct {
	index: u32,
	gen:   u32, // 0 is never a valid generation, so the zero handle is "none"
}

Texture :: struct {
	image:       Image,
	set:         vk.DescriptorSet,
	gen:         u32,
	alive:       bool,
	initialized: bool, // has had at least one upload recorded
	opaque:      bool,
	refs:        int,  // texture_release frees it when the last reference goes
	client_buf:  bool, // a client's dma-buf (render_dmabuf.odin): never written by us
	decode_srgb: bool, // UNORM/float storage of sRGB-encoded pixels: the shader linearizes
	yuv:         ^Yuv_Source, // a client's YUV video buffer, converted into `image`
}

MAX_TEXTURES :: 16384 // descriptor sets for textures (every client buffer is one)

// A texture we fill with texture_upload. Fails (zero handle) when GPU memory or
// descriptors run out; client buffers can be that big.
texture_create :: proc(w, h: u32, opaque: bool) -> Texture_Handle {
	img, ok := image_try_create(w, h, COLOR_FORMAT, {.SAMPLED, .TRANSFER_DST}, {.COLOR}, swizzle_alpha_one = opaque)
	if !ok {
		log.warnf("out of GPU memory for a %dx%d texture", w, h)
		return {}
	}
	return texture_from_image(img, opaque)
}

// A texture slot (with its descriptor set) around an existing image, which it now owns.
// On failure (descriptor pool exhausted) the image is destroyed and the handle is zero.
texture_from_image :: proc(img: Image, opaque: bool) -> Texture_Handle {
	set: vk.DescriptorSet
	if vk.AllocateDescriptorSets(r.device, &vk.DescriptorSetAllocateInfo {
		sType              = .DESCRIPTOR_SET_ALLOCATE_INFO,
		descriptorPool     = r.desc_pool,
		descriptorSetCount = 1,
		pSetLayouts        = &r.tex_set_layout,
	}, &set) != .SUCCESS {
		log.warnf("out of texture descriptors (%d textures alive)", len(r.textures) - len(r.texture_free))
		image_destroy(img)
		return {}
	}
	index: u32
	if len(r.texture_free) > 0 {
		index = pop(&r.texture_free)
	} else {
		append(&r.textures, Texture{})
		index = u32(len(r.textures) - 1)
	}
	t := &r.textures[index]
	gen := t.gen + 1
	t^ = {image = img, set = set, gen = gen, alive = true, opaque = opaque, refs = 1}
	info := vk.DescriptorImageInfo{imageView = t.image.view, imageLayout = .SHADER_READ_ONLY_OPTIMAL}
	vk.UpdateDescriptorSets(r.device, 1, &vk.WriteDescriptorSet {
		sType           = .WRITE_DESCRIPTOR_SET,
		dstSet          = t.set,
		descriptorCount = 1,
		descriptorType  = .SAMPLED_IMAGE,
		pImageInfo      = &info,
	}, 0, nil)
	return {index, t.gen}
}

texture_get :: proc(h: Texture_Handle) -> ^Texture {
	if h.gen == 0 || int(h.index) >= len(r.textures) do return nil
	t := &r.textures[h.index]
	if !t.alive || t.gen != h.gen do return nil
	return t
}

// Keeps a texture alive past its owner's texture_release (e.g. a closing window's last
// picture, animating out after the client destroyed its surface).
texture_retain :: proc(h: Texture_Handle) {
	if t := texture_get(h); t != nil do t.refs += 1
}

// Drops a reference; the last one retires the texture. Frames already submitted may still
// sample it, so its Vulkan objects go through defer_destroy (freed once the GPU timeline
// passes every frame submitted so far) and the slot is reused with a new generation.
texture_release :: proc(h: Texture_Handle) {
	t := texture_get(h)
	if t == nil do return
	if t.refs > 1 {
		t.refs -= 1
		return
	}
	defer_destroy(t.image)
	defer_destroy(t.set)
	if t.client_buf do dmabuf.live -= 1
	if t.yuv != nil do yuv_source_release(t)
	t.alive = false
	t.image = {}
	t.set = 0
	append(&r.texture_free, h.index)
}

texture_size :: proc(h: Texture_Handle) -> (w, h_: u32) {
	t := texture_get(h)
	if t == nil do return 0, 0
	return t.image.width, t.image.height
}

// Copies pixels (BGRA/BGRX, little-endian ARGB8888/XRGB8888) into this frame's staging
// buffer. The GPU copy is recorded at the start of the frame.
texture_upload :: proc(h: Texture_Handle, pixels: rawptr, stride: int, w, ht: u32) {
	t := texture_get(h)
	if t == nil || t.client_buf || t.yuv != nil || w != t.image.width || ht != t.image.height do return
	size := int(w) * int(ht) * 4
	offset, dst, ok := staging_alloc(size)
	if !ok {
		log.warnf("out of memory for a %dx%d upload; the window keeps its old picture", w, ht)
		return
	}
	row := int(w) * 4
	src := cast([^]u8)pixels
	if stride == row {
		runtime.mem_copy_non_overlapping(dst, src, size)
	} else {
		for y in 0 ..< int(ht) {
			runtime.mem_copy_non_overlapping(dst[y * row:], src[y * stride:], row)
		}
	}
	f := &r.frames[r.frame_slot]
	for &u in f.uploads {
		if u.tex == h { // a newer commit in the same frame replaces the older copy
			u.offset = offset
			return
		}
	}
	append(&f.uploads, Pending_Upload{tex = h, offset = offset, row_pixels = w, width = w, height = ht})
}

record_uploads :: proc(cmd: vk.CommandBuffer, f: ^Frame) {
	for u in f.uploads {
		t := texture_get(u.tex)
		if t == nil do continue
		// The previous contents are fully overwritten, so start from UNDEFINED. Earlier
		// frames may still be sampling the image, hence the fragment-shader source stage.
		transition(cmd, t.image.image, .UNDEFINED, .TRANSFER_DST_OPTIMAL,
			{.FRAGMENT_SHADER}, {}, {.COPY}, {.TRANSFER_WRITE})
		region := vk.BufferImageCopy {
			bufferOffset      = vk.DeviceSize(u.offset),
			bufferRowLength   = u.row_pixels,
			imageSubresource  = {aspectMask = {.COLOR}, layerCount = 1},
			imageExtent       = {u.width, u.height, 1},
		}
		vk.CmdCopyBufferToImage(cmd, f.staging.buf, t.image.image, .TRANSFER_DST_OPTIMAL, 1, &region)
		transition(cmd, t.image.image, .TRANSFER_DST_OPTIMAL, .SHADER_READ_ONLY_OPTIMAL,
			{.COPY}, {.TRANSFER_WRITE}, {.FRAGMENT_SHADER}, {.SHADER_SAMPLED_READ})
		t.initialized = true
	}
}

// ---------------------------------------------------------------------------- meshes

mesh_create :: proc(vertices: []Vertex, indices: []u32) -> Mesh {
	m := Mesh{index_count = u32(len(indices))}
	m.vertices = buffer_create(len(vertices) * size_of(Vertex), {.VERTEX_BUFFER}, host_visible = true)
	m.indices = buffer_create(len(indices) * size_of(u32), {.INDEX_BUFFER}, host_visible = true)
	runtime.mem_copy(m.vertices.mapped, raw_data(vertices), len(vertices) * size_of(Vertex))
	runtime.mem_copy(m.indices.mapped, raw_data(indices), len(indices) * size_of(u32))
	m.bounds_min = max(f32)
	m.bounds_max = min(f32)
	for v in vertices {
		m.bounds_min = {min(m.bounds_min.x, v.pos.x), min(m.bounds_min.y, v.pos.y), min(m.bounds_min.z, v.pos.z)}
		m.bounds_max = {max(m.bounds_max.x, v.pos.x), max(m.bounds_max.y, v.pos.y), max(m.bounds_max.z, v.pos.z)}
	}
	return m
}

mesh_destroy :: proc(m: ^Mesh) {
	defer_destroy(m.vertices)
	defer_destroy(m.indices)
	m^ = {}
}

// ---------------------------------------------------------------------------- pipelines

MESH_VERT       := #load("../build/shaders/mesh.vert.spv")
MESH_FRAG       := #load("../build/shaders/mesh.frag.spv")
FULLSCREEN_VERT := #load("../build/shaders/fullscreen.vert.spv")
BLOOM_FRAG      := #load("../build/shaders/bloom.frag.spv")
POST_FRAG       := #load("../build/shaders/post.frag.spv")
RESOLVE_FRAG    := #load("../build/shaders/resolve.frag.spv")
FXAA_FRAG       := #load("../build/shaders/fxaa.frag.spv")

HDR_FORMAT   :: vk.Format.R16G16B16A16_SFLOAT
BLOOM_LEVELS :: 6

// Frame structure:
//   1. scene  : 3D scene -> HDR (4x MSAA, resolved)          "the wallpaper"
//   2. bloom  : 6-level downsample / upsample chain on the HDR image
//   3. final  : post (bloom, tonemap, grade) -> swapchain, then the overlay:
//               windows and 2D UI, drawn after post so their pixels are never filtered.
Targets :: struct {
	extent:     vk.Extent2D,
	hdr_msaa:   Image,
	hdr:        Image,
	depth:      Image,
	depth_1x:   Image, // for frames drawn without MSAA (docked)
	bloom:      [BLOOM_LEVELS]Image,
	hdr_set:    vk.DescriptorSet,
	bloom_sets: [BLOOM_LEVELS]vk.DescriptorSet,
	post_set:   vk.DescriptorSet,
	refl:       Image, // planar reflection (a third of the resolution, refl_extent)
	refl_depth: Image,
	refl_set:   vk.DescriptorSet,
	msaa_set:   vk.DescriptorSet, // hdr_msaa, read by the resolve pass
	ldr:        Image,            // the tonemapped scene, read by FXAA
	ldr_set:    vk.DescriptorSet,
}

@(private = "file")
shader_module :: proc(code: []u8) -> vk.ShaderModule {
	m: vk.ShaderModule
	vk_check(vk.CreateShaderModule(r.device, &vk.ShaderModuleCreateInfo {
		sType    = .SHADER_MODULE_CREATE_INFO,
		codeSize = len(code),
		pCode    = cast(^u32)raw_data(code),
	}, nil, &m), "vkCreateShaderModule")
	return m
}

Pipeline_Desc :: struct {
	vert, frag:    []u8,
	mesh_vertices: bool,
	color_format:  vk.Format,
	samples:       vk.SampleCountFlag,
	depth:         bool,
	blend:         enum {None, Premultiplied, Additive, Screen},
	layout:        vk.PipelineLayout,
	depth_only:    bool, // no fragment shader, no colour writes (the depth pre-pass)
}

pipeline_create :: proc(d: Pipeline_Desc) -> vk.Pipeline {
	vs := shader_module(d.vert)
	fs := shader_module(d.frag)
	defer vk.DestroyShaderModule(r.device, vs, nil)
	defer vk.DestroyShaderModule(r.device, fs, nil)

	stages := [2]vk.PipelineShaderStageCreateInfo {
		{sType = .PIPELINE_SHADER_STAGE_CREATE_INFO, stage = {.VERTEX}, module = vs, pName = "main"},
		{sType = .PIPELINE_SHADER_STAGE_CREATE_INFO, stage = {.FRAGMENT}, module = fs, pName = "main"},
	}

	bindings := [1]vk.VertexInputBindingDescription{{binding = 0, stride = size_of(Vertex), inputRate = .VERTEX}}
	attributes := [4]vk.VertexInputAttributeDescription {
		{location = 0, binding = 0, format = .R32G32B32_SFLOAT, offset = u32(offset_of(Vertex, pos))},
		{location = 1, binding = 0, format = .R32G32B32_SFLOAT, offset = u32(offset_of(Vertex, normal))},
		{location = 2, binding = 0, format = .R32G32_SFLOAT, offset = u32(offset_of(Vertex, uv))},
		{location = 3, binding = 0, format = .R32_SFLOAT, offset = u32(offset_of(Vertex, occl))},
	}
	vertex_input := vk.PipelineVertexInputStateCreateInfo{sType = .PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO}
	if d.mesh_vertices {
		vertex_input.vertexBindingDescriptionCount = 1
		vertex_input.pVertexBindingDescriptions = &bindings[0]
		vertex_input.vertexAttributeDescriptionCount = len(attributes)
		vertex_input.pVertexAttributeDescriptions = &attributes[0]
	}
	assembly := vk.PipelineInputAssemblyStateCreateInfo{sType = .PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO, topology = .TRIANGLE_LIST}
	viewport := vk.PipelineViewportStateCreateInfo{sType = .PIPELINE_VIEWPORT_STATE_CREATE_INFO, viewportCount = 1, scissorCount = 1}
	raster := vk.PipelineRasterizationStateCreateInfo {
		sType       = .PIPELINE_RASTERIZATION_STATE_CREATE_INFO,
		polygonMode = .FILL,
		frontFace   = .COUNTER_CLOCKWISE,
		lineWidth   = 1,
	}
	multisample := vk.PipelineMultisampleStateCreateInfo {
		sType                = .PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,
		rasterizationSamples = {d.samples},
	}
	depth := vk.PipelineDepthStencilStateCreateInfo {
		sType            = .PIPELINE_DEPTH_STENCIL_STATE_CREATE_INFO,
		depthTestEnable  = b32(d.depth),
		depthWriteEnable = b32(d.depth),
		depthCompareOp   = .GREATER_OR_EQUAL, // reversed-Z
	}
	blend_attachment := vk.PipelineColorBlendAttachmentState {
		blendEnable         = d.blend != .None,
		srcColorBlendFactor = .ONE,
		dstColorBlendFactor = .ONE if d.blend == .Additive else .ONE_MINUS_SRC_ALPHA,
		colorBlendOp        = .ADD,
		srcAlphaBlendFactor = .ZERO if d.blend == .Screen else .ONE,
		dstAlphaBlendFactor = .ONE_MINUS_SRC_ALPHA,
		alphaBlendOp        = .ADD,
		colorWriteMask      = {} if d.depth_only else {.R, .G, .B, .A},
	}
	blend := vk.PipelineColorBlendStateCreateInfo {
		sType           = .PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
		attachmentCount = 1,
		pAttachments    = &blend_attachment,
	}
	dynamic_states := [?]vk.DynamicState{.VIEWPORT, .SCISSOR, .DEPTH_WRITE_ENABLE}
	dynamic_state := vk.PipelineDynamicStateCreateInfo {
		sType             = .PIPELINE_DYNAMIC_STATE_CREATE_INFO,
		dynamicStateCount = len(dynamic_states) if d.depth else 2,
		pDynamicStates    = &dynamic_states[0],
	}
	color_format := d.color_format
	rendering := vk.PipelineRenderingCreateInfo {
		sType                   = .PIPELINE_RENDERING_CREATE_INFO,
		colorAttachmentCount    = 1,
		pColorAttachmentFormats = &color_format,
		depthAttachmentFormat   = DEPTH_FORMAT if d.depth else .UNDEFINED,
	}
	pipeline: vk.Pipeline
	vk_check(vk.CreateGraphicsPipelines(r.device, 0, 1, &vk.GraphicsPipelineCreateInfo {
		sType               = .GRAPHICS_PIPELINE_CREATE_INFO,
		pNext               = &rendering,
		stageCount          = 1 if d.depth_only else 2,
		pStages             = &stages[0],
		pVertexInputState   = &vertex_input,
		pInputAssemblyState = &assembly,
		pViewportState      = &viewport,
		pRasterizationState = &raster,
		pMultisampleState   = &multisample,
		pDepthStencilState  = &depth,
		pColorBlendState    = &blend,
		pDynamicState       = &dynamic_state,
		layout              = d.layout,
	}, nil, &pipeline), "vkCreateGraphicsPipelines")
	return pipeline
}

@(private = "file")
create_set_layout :: proc(bindings: []vk.DescriptorSetLayoutBinding) -> vk.DescriptorSetLayout {
	layout: vk.DescriptorSetLayout
	vk_check(vk.CreateDescriptorSetLayout(r.device, &vk.DescriptorSetLayoutCreateInfo {
		sType        = .DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
		bindingCount = u32(len(bindings)),
		pBindings    = raw_data(bindings),
	}, nil, &layout), "descriptor set layout")
	return layout
}

@(private = "file")
create_pipeline_layout :: proc(sets: []vk.DescriptorSetLayout) -> vk.PipelineLayout {
	push := vk.PushConstantRange{stageFlags = {.VERTEX, .FRAGMENT}, size = size_of(Push_Constants)}
	layout: vk.PipelineLayout
	vk_check(vk.CreatePipelineLayout(r.device, &vk.PipelineLayoutCreateInfo {
		sType                  = .PIPELINE_LAYOUT_CREATE_INFO,
		setLayoutCount         = u32(len(sets)),
		pSetLayouts            = raw_data(sets),
		pushConstantRangeCount = 1,
		pPushConstantRanges    = &push,
	}, nil, &layout), "pipeline layout")
	return layout
}

// A descriptor set (texture layout) sampling `views`; one binding per view.
@(private = "file")
image_set :: proc(layout: vk.DescriptorSetLayout, views: ..vk.ImageView) -> vk.DescriptorSet {
	layout := layout
	set: vk.DescriptorSet
	vk_check(vk.AllocateDescriptorSets(r.device, &vk.DescriptorSetAllocateInfo {
		sType              = .DESCRIPTOR_SET_ALLOCATE_INFO,
		descriptorPool     = r.desc_pool,
		descriptorSetCount = 1,
		pSetLayouts        = &layout,
	}, &set), "image descriptor set")
	for v, i in views {
		info := vk.DescriptorImageInfo{imageView = v, imageLayout = .SHADER_READ_ONLY_OPTIMAL}
		vk.UpdateDescriptorSets(r.device, 1, &vk.WriteDescriptorSet {
			sType           = .WRITE_DESCRIPTOR_SET,
			dstSet          = set,
			dstBinding      = u32(i),
			descriptorCount = 1,
			descriptorType  = .SAMPLED_IMAGE,
			pImageInfo      = &info,
		}, 0, nil)
	}
	return set
}

pipelines_init :: proc() {
	// Samplers: linear+anisotropic for 3D views, nearest for the 1:1 focus pose.
	vk_check(vk.CreateSampler(r.device, &vk.SamplerCreateInfo {
		sType            = .SAMPLER_CREATE_INFO,
		magFilter        = .LINEAR,
		minFilter        = .LINEAR,
		mipmapMode       = .LINEAR,
		addressModeU     = .CLAMP_TO_EDGE,
		addressModeV     = .CLAMP_TO_EDGE,
		addressModeW     = .CLAMP_TO_EDGE,
		anisotropyEnable = true,
		maxAnisotropy    = min(r.max_anisotropy, 16),
		maxLod           = vk.LOD_CLAMP_NONE,
	}, nil, &r.samplers[0]), "sampler")
	vk_check(vk.CreateSampler(r.device, &vk.SamplerCreateInfo {
		sType        = .SAMPLER_CREATE_INFO,
		magFilter    = .NEAREST,
		minFilter    = .NEAREST,
		mipmapMode   = .NEAREST,
		addressModeU = .CLAMP_TO_EDGE,
		addressModeV = .CLAMP_TO_EDGE,
		addressModeW = .CLAMP_TO_EDGE,
	}, nil, &r.samplers[1]), "sampler")
	vk_check(vk.CreateSampler(r.device, &vk.SamplerCreateInfo {
		sType        = .SAMPLER_CREATE_INFO,
		magFilter    = .LINEAR,
		minFilter    = .LINEAR,
		mipmapMode   = .NEAREST,
		addressModeU = .REPEAT,
		addressModeV = .REPEAT,
		addressModeW = .REPEAT,
	}, nil, &r.samplers[2]), "sampler")
	noise_texture_create()

	r.frame_set_layout = create_set_layout({
		{binding = 0, descriptorType = .UNIFORM_BUFFER, descriptorCount = 1, stageFlags = {.VERTEX, .FRAGMENT}},
		{binding = 1, descriptorType = .SAMPLER, descriptorCount = 3, stageFlags = {.VERTEX, .FRAGMENT}, pImmutableSamplers = &r.samplers[0]},
		{binding = 2, descriptorType = .SAMPLED_IMAGE, descriptorCount = 1, stageFlags = {.VERTEX, .FRAGMENT}},
	})
	r.tex_set_layout = create_set_layout({{binding = 0, descriptorType = .SAMPLED_IMAGE, descriptorCount = 1, stageFlags = {.FRAGMENT}}})
	r.post_set_layout = create_set_layout({
		{binding = 0, descriptorType = .SAMPLED_IMAGE, descriptorCount = 1, stageFlags = {.FRAGMENT}},
		{binding = 1, descriptorType = .SAMPLED_IMAGE, descriptorCount = 1, stageFlags = {.FRAGMENT}},
	})

	pool_sizes := [4]vk.DescriptorPoolSize {
		{type = .UNIFORM_BUFFER, descriptorCount = MAX_FRAMES},
		{type = .SAMPLER, descriptorCount = 3 * MAX_FRAMES},
		{type = .SAMPLED_IMAGE, descriptorCount = MAX_TEXTURES + MAX_FRAMES},
		{type = .COMBINED_IMAGE_SAMPLER, descriptorCount = 3 * MAX_YUV}, // YUV video (render_dmabuf.odin)
	}
	vk_check(vk.CreateDescriptorPool(r.device, &vk.DescriptorPoolCreateInfo {
		sType         = .DESCRIPTOR_POOL_CREATE_INFO,
		flags         = {.FREE_DESCRIPTOR_SET},
		maxSets       = MAX_TEXTURES + MAX_YUV + MAX_FRAMES,
		poolSizeCount = len(pool_sizes),
		pPoolSizes    = &pool_sizes[0],
	}, nil, &r.desc_pool), "descriptor pool")

	for &f in r.frames {
		vk_check(vk.AllocateDescriptorSets(r.device, &vk.DescriptorSetAllocateInfo {
			sType              = .DESCRIPTOR_SET_ALLOCATE_INFO,
			descriptorPool     = r.desc_pool,
			descriptorSetCount = 1,
			pSetLayouts        = &r.frame_set_layout,
		}, &f.frame_set), "frame set")
		info := vk.DescriptorBufferInfo{buffer = f.ubo.buf, range = size_of(Frame_Uniforms)}
		noise_info := vk.DescriptorImageInfo{imageView = r.noise.view, imageLayout = .SHADER_READ_ONLY_OPTIMAL}
		writes := [2]vk.WriteDescriptorSet {
			{sType = .WRITE_DESCRIPTOR_SET, dstSet = f.frame_set, dstBinding = 0, descriptorCount = 1, descriptorType = .UNIFORM_BUFFER, pBufferInfo = &info},
			{sType = .WRITE_DESCRIPTOR_SET, dstSet = f.frame_set, dstBinding = 2, descriptorCount = 1, descriptorType = .SAMPLED_IMAGE, pImageInfo = &noise_info},
		}
		vk.UpdateDescriptorSets(r.device, 2, &writes[0], 0, nil)
	}

	r.pipeline_layout = create_pipeline_layout({r.frame_set_layout, r.tex_set_layout})
	r.post_layout = create_pipeline_layout({r.frame_set_layout, r.post_set_layout})

	scene := Pipeline_Desc {
		vert = MESH_VERT, frag = MESH_FRAG, mesh_vertices = true, color_format = HDR_FORMAT,
		samples = r.msaa, depth = true, blend = .Premultiplied, layout = r.pipeline_layout,
	}
	r.mesh_pipeline = pipeline_create(scene)
	one := scene
	one.samples = ._1
	r.scene_1x[0] = pipeline_create(one)
	one.blend = .Additive
	r.scene_1x[1] = pipeline_create(one)
	one.blend = .Screen
	r.scene_1x[2] = pipeline_create(one)
	pre := scene
	pre.depth_only, pre.blend = true, .None
	r.depth_pipeline = pipeline_create(pre)
	scene.blend = .Additive
	r.additive_pipeline = pipeline_create(scene)
	scene.blend = .Screen
	r.screen_pipeline = pipeline_create(scene)
	r.refl_pipeline = pipeline_create({
		vert = MESH_VERT, frag = MESH_FRAG, mesh_vertices = true, color_format = HDR_FORMAT,
		samples = ._1, depth = true, blend = .Premultiplied, layout = r.pipeline_layout,
	})
	r.refl_additive_pipeline = pipeline_create({
		vert = MESH_VERT, frag = MESH_FRAG, mesh_vertices = true, color_format = HDR_FORMAT,
		samples = ._1, depth = true, blend = .Additive, layout = r.pipeline_layout,
	})
	r.overlay_pipeline = pipeline_create({
		vert = MESH_VERT, frag = MESH_FRAG, mesh_vertices = true, color_format = COLOR_FORMAT,
		samples = ._1, blend = .Premultiplied, layout = r.pipeline_layout,
	})
	r.bloom_down_pipeline = pipeline_create({
		vert = FULLSCREEN_VERT, frag = BLOOM_FRAG, color_format = HDR_FORMAT, samples = ._1, layout = r.pipeline_layout,
	})
	r.bloom_up_pipeline = pipeline_create({
		vert = FULLSCREEN_VERT, frag = BLOOM_FRAG, color_format = HDR_FORMAT, samples = ._1, blend = .Additive, layout = r.pipeline_layout,
	})
	r.resolve_pipeline = pipeline_create({
		vert = FULLSCREEN_VERT, frag = RESOLVE_FRAG, color_format = HDR_FORMAT, samples = ._1, layout = r.pipeline_layout,
	})
	r.fxaa_pipeline = pipeline_create({
		vert = FULLSCREEN_VERT, frag = FXAA_FRAG, color_format = COLOR_FORMAT, samples = ._1, layout = r.pipeline_layout,
	})
	r.post_pipeline = pipeline_create({
		vert = FULLSCREEN_VERT, frag = POST_FRAG, color_format = COLOR_FORMAT, samples = ._1, layout = r.post_layout,
	})
}

pipelines_shutdown :: proc() {
	for p in ([]vk.Pipeline{r.scene_1x[0], r.scene_1x[1], r.scene_1x[2], r.depth_pipeline, r.mesh_pipeline, r.additive_pipeline, r.refl_pipeline, r.refl_additive_pipeline, r.overlay_pipeline, r.bloom_down_pipeline, r.bloom_up_pipeline, r.post_pipeline, r.resolve_pipeline, r.fxaa_pipeline, r.screen_pipeline}) {
		vk.DestroyPipeline(r.device, p, nil)
	}
	vk.DestroyPipelineLayout(r.device, r.pipeline_layout, nil)
	vk.DestroyPipelineLayout(r.device, r.post_layout, nil)
	vk.DestroyDescriptorPool(r.device, r.desc_pool, nil)
	vk.DestroyDescriptorSetLayout(r.device, r.frame_set_layout, nil)
	vk.DestroyDescriptorSetLayout(r.device, r.tex_set_layout, nil)
	vk.DestroyDescriptorSetLayout(r.device, r.post_set_layout, nil)
	for s in r.samplers do vk.DestroySampler(r.device, s, nil)
	image_destroy(r.noise)
}

// ---------------------------------------------------------------------------- screen textures

// Every workspace's desktop is drawn into a texture of its own, one texel per desktop
// pixel (windows, the wallpaper, the TV's on-screen display), at the start of the frame.
// The scene then shows it on the workspace's screen mesh like any other texture.
Tube_Pass :: struct {
	texture: Texture_Handle, // a render target (tube_texture_create)
	draws:   []Draw,         // in the texture's clip space
}

// A texture that can be drawn into: a workspace's screen.
tube_texture_create :: proc(w, h: u32) -> Texture_Handle {
	img, ok := image_try_create(max(w, 1), max(h, 1), COLOR_FORMAT, {.COLOR_ATTACHMENT, .SAMPLED}, {.COLOR})
	if !ok {
		log.warnf("out of GPU memory for a %dx%d screen", w, h)
		return {}
	}
	t := texture_from_image(img, false)
	if tex := texture_get(t); tex != nil do tex.initialized = true
	return t
}

@(private = "file")
record_tubes :: proc(cmd: vk.CommandBuffer, f: ^Frame, tubes: []Tube_Pass) {
	for tp in tubes {
		tex := texture_get(tp.texture)
		if tex == nil do continue
		img := tex.image
		to_attachment(cmd, img.image, .UNDEFINED)
		a := vk.RenderingAttachmentInfo {
			sType = .RENDERING_ATTACHMENT_INFO, imageView = img.view, imageLayout = .COLOR_ATTACHMENT_OPTIMAL,
			loadOp = .CLEAR, storeOp = .STORE, clearValue = {color = {float32 = {0, 0, 0, 0}}},
		}
		e := vk.Extent2D{img.width, img.height}
		vk.CmdBeginRendering(cmd, &vk.RenderingInfo {
			sType = .RENDERING_INFO, renderArea = {extent = e}, layerCount = 1,
			colorAttachmentCount = 1, pColorAttachments = &a,
		})
		set_viewport(cmd, e)
		vk.CmdBindDescriptorSets(cmd, .GRAPHICS, r.pipeline_layout, 0, 1, &f.frame_set, 0, nil)
		draw_list(cmd, tp.draws, .Overlay)
		vk.CmdEndRendering(cmd)
		to_sampled(cmd, img.image)
	}
}

// ---------------------------------------------------------------------------- render targets

bloom_extent :: proc(level: int) -> vk.Extent2D {
	e := r.targets.extent
	return {max(e.width >> u32(level + 1), 1), max(e.height >> u32(level + 1), 1)}
}

// Size-dependent targets. Called with the device idle (startup / swapchain recreation).
targets_create :: proc(extent: vk.Extent2D) {
	t := &r.targets
	t.extent = extent
	if r.msaa != ._1 {
		// sampled, not transient: our own resolve pass reads every sample
		t.hdr_msaa = image_create(extent.width, extent.height, HDR_FORMAT, {.COLOR_ATTACHMENT, .SAMPLED}, {.COLOR}, {r.msaa})
		t.msaa_set = image_set(r.tex_set_layout, t.hdr_msaa.view)
	}
	t.depth = image_create(extent.width, extent.height, DEPTH_FORMAT, {.DEPTH_STENCIL_ATTACHMENT, .TRANSIENT_ATTACHMENT}, {.DEPTH}, {r.msaa})
	if r.msaa != ._1 do t.depth_1x = image_create(extent.width, extent.height, DEPTH_FORMAT, {.DEPTH_STENCIL_ATTACHMENT, .TRANSIENT_ATTACHMENT}, {.DEPTH})
	if r.fxaa {
		t.ldr = image_create(extent.width, extent.height, COLOR_FORMAT, {.COLOR_ATTACHMENT, .SAMPLED}, {.COLOR})
		t.ldr_set = image_set(r.tex_set_layout, t.ldr.view)
	}
	t.hdr = image_create(extent.width, extent.height, HDR_FORMAT, {.COLOR_ATTACHMENT, .SAMPLED}, {.COLOR})
	t.hdr_set = image_set(r.tex_set_layout, t.hdr.view)
	for i in 0 ..< BLOOM_LEVELS {
		e := bloom_extent(i)
		t.bloom[i] = image_create(e.width, e.height, HDR_FORMAT, {.COLOR_ATTACHMENT, .SAMPLED}, {.COLOR})
		t.bloom_sets[i] = image_set(r.tex_set_layout, t.bloom[i].view)
	}
	t.post_set = image_set(r.post_set_layout, t.hdr.view, t.bloom[0].view)
	re := refl_extent()
	t.refl = image_create(re.width, re.height, HDR_FORMAT, {.COLOR_ATTACHMENT, .SAMPLED}, {.COLOR})
	t.refl_depth = image_create(re.width, re.height, DEPTH_FORMAT, {.DEPTH_STENCIL_ATTACHMENT, .TRANSIENT_ATTACHMENT}, {.DEPTH})
	t.refl_set = image_set(r.tex_set_layout, t.refl.view)
}

refl_extent :: proc() -> vk.Extent2D {
	e := r.targets.extent
	return {max(e.width / 3, 1), max(e.height / 3, 1)}
}

targets_destroy :: proc() {
	t := &r.targets
	if t.hdr.image == 0 do return
	sets := make([dynamic]vk.DescriptorSet, context.temp_allocator)
	append(&sets, t.hdr_set, t.post_set, t.refl_set)
	if t.msaa_set != 0 do append(&sets, t.msaa_set)
	if t.ldr_set != 0 do append(&sets, t.ldr_set)
	for s in t.bloom_sets do append(&sets, s)
	vk.FreeDescriptorSets(r.device, r.desc_pool, u32(len(sets)), raw_data(sets))
	image_destroy(t.hdr_msaa)
	image_destroy(t.ldr)
	image_destroy(t.depth)
	if t.depth_1x.image != 0 do image_destroy(t.depth_1x)
	image_destroy(t.hdr)
	image_destroy(t.refl)
	image_destroy(t.refl_depth)
	for b in t.bloom do image_destroy(b)
	t^ = {}
}

// ---------------------------------------------------------------------------- recording

set_viewport :: proc(cmd: vk.CommandBuffer, e: vk.Extent2D) {
	vk.CmdSetViewport(cmd, 0, 1, &vk.Viewport{width = f32(e.width), height = f32(e.height), maxDepth = 1})
	vk.CmdSetScissor(cmd, 0, 1, &vk.Rect2D{extent = e})
}

@(private = "file")
Pass :: enum {
	Scene,
	Reflection,
	Overlay,
}

@(private = "file")
draw_list :: proc(cmd: vk.CommandBuffer, draws: []Draw, pass: Pass) {
	white := texture_get(r.white)
	bound: vk.Pipeline
	overlay := pass == .Overlay
	@(static) skip: string
	@(static) skip_read: bool
	if !skip_read {
		skip_read = true
		skip = strings.clone(os.get_env("WC_PROFILE_SKIP", context.temp_allocator)) // "chrome,paint": leave these out (what does each cost?)
	}
	for d, i in draws {
		if d.mesh == nil do continue
		if skip != "" && pass == .Scene {
			name := reflect.enum_string(d.effect)
			if d.effect == .Metal do name = METAL_NAMES[clamp(int(d.extra.x + 0.5), 0, len(METAL_NAMES) - 1)]
			if d.blend == .Additive do name = "additive"
			if strings.contains(fmt.tprintf(",%s,", skip), fmt.tprintf(",%s,", name)) do continue
		}
		want: vk.Pipeline
		switch pass {
		case .Overlay:    want = r.overlay_pipeline
		case .Scene:
			if r.no_msaa {
				want = r.scene_1x[1] if d.blend == .Additive else r.scene_1x[2] if d.blend == .Screen else r.scene_1x[0]
			} else {
				want = r.additive_pipeline if d.blend == .Additive else r.screen_pipeline if d.blend == .Screen else r.mesh_pipeline
			}
		case .Reflection: want = r.refl_additive_pipeline if d.blend == .Additive else r.refl_pipeline
		}
		if want != bound {
			vk.CmdBindPipeline(cmd, .GRAPHICS, want)
			bound = want
		}
		decode := false
		if d.backdrop {
			vk.CmdBindDescriptorSets(cmd, .GRAPHICS, r.pipeline_layout, 1, 1, &r.targets.bloom_sets[1], 0, nil)
		} else if d.reflection {
			vk.CmdBindDescriptorSets(cmd, .GRAPHICS, r.pipeline_layout, 1, 1, &r.targets.refl_set, 0, nil)
		} else {
			tex := texture_get(d.texture)
			if tex == nil || !tex.initialized do tex = white
			decode = tex.decode_srgb
			vk.CmdBindDescriptorSets(cmd, .GRAPHICS, r.pipeline_layout, 1, 1, &tex.set, 0, nil)
		}
		if !overlay do vk.CmdSetDepthWriteEnable(cmd, b32(!d.no_depth_write))
		pc := Push_Constants {
			model   = d.model,
			color   = d.color,
			uv_rect = d.uv_rect,
			params  = {f32(d.effect) + (EFFECT_CLIP_FLAG if d.clip_space else 0), f32(int(d.sampler) | (2 if decode else 0)), d.intensity, d.opacity},
			extra   = {d.highlight, d.extra.x, d.extra.y, d.extra.z},
		}
		vk.CmdPushConstants(cmd, r.pipeline_layout, {.VERTEX, .FRAGMENT}, 0, size_of(pc), &pc)
		offset: vk.DeviceSize
		vk.CmdBindVertexBuffers(cmd, 0, 1, &d.mesh.vertices.buf, &offset)
		vk.CmdBindIndexBuffer(cmd, d.mesh.indices.buf, 0, .UINT32)
		vk.CmdDrawIndexed(cmd, d.mesh.index_count, 1, 0, 0, 0)
		// WC_PROFILE: time each material inside the scene pass (a mark where it changes)
		if pass == .Scene && gpu_profiling() {
			name := reflect.enum_string(d.effect)
			if d.effect == .Metal do name = METAL_NAMES[clamp(int(d.extra.x + 0.5), 0, len(METAL_NAMES) - 1)]
			if d.blend == .Additive do name = "additive"
			if i + 1 >= len(draws) || draws[i + 1].effect != d.effect || draws[i + 1].blend != d.blend || d.effect == .Metal && draws[i + 1].extra.x != d.extra.x {
				gpu_mark(cmd, name)
			}
		}
	}
}

// The depth pre-pass: the scene's opaque surfaces' depth first, with no shading at all, so
// the shading pass that follows (depth test greater-or-equal) shades every pixel once,
// on the front surface, instead of again for every surface hidden behind it. The booth's
// materials are noise-heavy and stacked deep (wall, panels, devices, knobs), so this
// would save the scene pass's overdraw. Measured on the booth it costs more than it saves (the
// scene is shading-bound, not overdraw-bound), so it is off; WC_PREPASS=1 turns it on.
@(private = "file")
depth_prepass :: proc(cmd: vk.CommandBuffer, draws: []Draw) {
	@(static) mode := -1
	if mode < 0 do mode = 1 if os.get_env("WC_PREPASS", context.temp_allocator) == "1" else 0
	if mode == 0 || r.no_msaa && r.msaa != ._1 do return // (its pipeline is built for MSAA)
	vk.CmdBindPipeline(cmd, .GRAPHICS, r.depth_pipeline)
	vk.CmdSetDepthWriteEnable(cmd, true)
	for d in draws {
		if d.mesh == nil || d.blend != .Premultiplied || d.no_depth_write || d.opacity < 0.999 || d.clip_space do continue
		#partial switch d.effect {
		case .Lit, .Device, .Neon, .Floor, .Facade:
		case .Metal:
			if int(d.extra.x + 0.5) == 6 do continue // glass
		case:
			continue
		}
		pc := Push_Constants{model = d.model, params = {f32(d.effect), 0, 0, 1}}
		vk.CmdPushConstants(cmd, r.pipeline_layout, {.VERTEX, .FRAGMENT}, 0, size_of(pc), &pc)
		offset: vk.DeviceSize
		vk.CmdBindVertexBuffers(cmd, 0, 1, &d.mesh.vertices.buf, &offset)
		vk.CmdBindIndexBuffer(cmd, d.mesh.indices.buf, 0, .UINT32)
		vk.CmdDrawIndexed(cmd, d.mesh.index_count, 1, 0, 0, 0)
	}
}

// One fullscreen-triangle pass into `target`.
@(private = "file")
fullscreen_pass :: proc(cmd: vk.CommandBuffer, f: ^Frame, target: Image, load: bool, pipeline: vk.Pipeline, source: vk.DescriptorSet, pc: Push_Constants) {
	attachment := vk.RenderingAttachmentInfo {
		sType       = .RENDERING_ATTACHMENT_INFO,
		imageView   = target.view,
		imageLayout = .COLOR_ATTACHMENT_OPTIMAL,
		loadOp      = .LOAD if load else .DONT_CARE,
		storeOp     = .STORE,
	}
	e := vk.Extent2D{target.width, target.height}
	vk.CmdBeginRendering(cmd, &vk.RenderingInfo {
		sType = .RENDERING_INFO, renderArea = {extent = e}, layerCount = 1,
		colorAttachmentCount = 1, pColorAttachments = &attachment,
	})
	set_viewport(cmd, e)
	vk.CmdBindPipeline(cmd, .GRAPHICS, pipeline)
	sets := [2]vk.DescriptorSet{f.frame_set, source}
	vk.CmdBindDescriptorSets(cmd, .GRAPHICS, r.pipeline_layout, 0, 2, &sets[0], 0, nil)
	pc := pc
	vk.CmdPushConstants(cmd, r.pipeline_layout, {.VERTEX, .FRAGMENT}, 0, size_of(pc), &pc)
	vk.CmdDraw(cmd, 3, 1, 0, 0)
	vk.CmdEndRendering(cmd)
}

@(private = "file")
to_attachment :: proc(cmd: vk.CommandBuffer, img: vk.Image, from: vk.ImageLayout) {
	transition(cmd, img, from, .COLOR_ATTACHMENT_OPTIMAL,
		{.FRAGMENT_SHADER, .COLOR_ATTACHMENT_OUTPUT}, {.SHADER_SAMPLED_READ, .COLOR_ATTACHMENT_WRITE},
		{.COLOR_ATTACHMENT_OUTPUT}, {.COLOR_ATTACHMENT_WRITE, .COLOR_ATTACHMENT_READ})
}

@(private = "file")
to_sampled :: proc(cmd: vk.CommandBuffer, img: vk.Image) {
	transition(cmd, img, .COLOR_ATTACHMENT_OPTIMAL, .SHADER_READ_ONLY_OPTIMAL,
		{.COLOR_ATTACHMENT_OUTPUT}, {.COLOR_ATTACHMENT_WRITE}, {.FRAGMENT_SHADER}, {.SHADER_SAMPLED_READ})
}

record_frame :: proc(cmd: vk.CommandBuffer, f: ^Frame, refl_draws, scene_draws, overlay_draws: []Draw, tubes: []Tube_Pass) {
	t := &r.targets
	extent := r.swap_extent

	gpu_profile_begin(cmd)
	// The workspaces' screens first: the scene samples them.
	record_tubes(cmd, f, tubes)
	gpu_pass_mark(cmd, "tubes")

	// 0. Planar reflection (the mirrored scene) at a third of the resolution, sampled by the street.
	{
		re := refl_extent()
		to_attachment(cmd, t.refl.image, .UNDEFINED)
		transition(cmd, t.refl_depth.image, .UNDEFINED, .DEPTH_ATTACHMENT_OPTIMAL,
			{.EARLY_FRAGMENT_TESTS, .LATE_FRAGMENT_TESTS}, {.DEPTH_STENCIL_ATTACHMENT_WRITE},
			{.EARLY_FRAGMENT_TESTS, .LATE_FRAGMENT_TESTS}, {.DEPTH_STENCIL_ATTACHMENT_WRITE, .DEPTH_STENCIL_ATTACHMENT_READ},
			aspect = {.DEPTH})
		rc := vk.RenderingAttachmentInfo {
			sType = .RENDERING_ATTACHMENT_INFO, imageView = t.refl.view, imageLayout = .COLOR_ATTACHMENT_OPTIMAL,
			loadOp = .CLEAR, storeOp = .STORE, clearValue = {color = {float32 = {0, 0, 0, 1}}},
		}
		rd := vk.RenderingAttachmentInfo {
			sType = .RENDERING_ATTACHMENT_INFO, imageView = t.refl_depth.view, imageLayout = .DEPTH_ATTACHMENT_OPTIMAL,
			loadOp = .CLEAR, storeOp = .DONT_CARE, clearValue = {depthStencil = {depth = 0}},
		}
		vk.CmdBeginRendering(cmd, &vk.RenderingInfo {
			sType = .RENDERING_INFO, renderArea = {extent = re}, layerCount = 1,
			colorAttachmentCount = 1, pColorAttachments = &rc, pDepthAttachment = &rd,
		})
		set_viewport(cmd, re)
		vk.CmdBindDescriptorSets(cmd, .GRAPHICS, r.pipeline_layout, 0, 1, &f.frame_set, 0, nil)
		// docked, the street is out of view: the reflection is only cleared
		if !r.no_msaa do draw_list(cmd, refl_draws, .Reflection)
		vk.CmdEndRendering(cmd)
		to_sampled(cmd, t.refl.image)
	}
	gpu_pass_mark(cmd, "reflection")

	// 1. Scene -> HDR (multisampled, then resolved by our own pass; see shaders/resolve.slang)
	// Docked, the view is the TV's screen (its own pixel-exact texture, smoothed by the
	// CRT pass) and a strip of frame: MSAA would cost a lot for nothing there, so those
	// frames are drawn without it (r.no_msaa, set by the caller).
	msaa := r.msaa != ._1 && !r.no_msaa
	depth_img := t.depth if msaa || r.msaa == ._1 else t.depth_1x
	if msaa do to_attachment(cmd, t.hdr_msaa.image, .UNDEFINED)
	to_attachment(cmd, t.hdr.image, .UNDEFINED)
	transition(cmd, depth_img.image, .UNDEFINED, .DEPTH_ATTACHMENT_OPTIMAL,
		{.EARLY_FRAGMENT_TESTS, .LATE_FRAGMENT_TESTS}, {.DEPTH_STENCIL_ATTACHMENT_WRITE},
		{.EARLY_FRAGMENT_TESTS, .LATE_FRAGMENT_TESTS}, {.DEPTH_STENCIL_ATTACHMENT_WRITE, .DEPTH_STENCIL_ATTACHMENT_READ},
		aspect = {.DEPTH})
	color := vk.RenderingAttachmentInfo {
		sType       = .RENDERING_ATTACHMENT_INFO,
		imageView   = t.hdr_msaa.view if msaa else t.hdr.view,
		imageLayout = .COLOR_ATTACHMENT_OPTIMAL,
		loadOp      = .CLEAR,
		storeOp     = .STORE,
		clearValue  = {color = {float32 = {0, 0, 0, 1}}},
	}
	depth := vk.RenderingAttachmentInfo {
		sType       = .RENDERING_ATTACHMENT_INFO,
		imageView   = depth_img.view,
		imageLayout = .DEPTH_ATTACHMENT_OPTIMAL,
		loadOp      = .CLEAR,
		storeOp     = .DONT_CARE,
		clearValue  = {depthStencil = {depth = 0}}, // reversed-Z: 0 = far
	}
	vk.CmdBeginRendering(cmd, &vk.RenderingInfo {
		sType = .RENDERING_INFO, renderArea = {extent = t.extent}, layerCount = 1,
		colorAttachmentCount = 1, pColorAttachments = &color, pDepthAttachment = &depth,
	})
	set_viewport(cmd, t.extent)
	vk.CmdBindDescriptorSets(cmd, .GRAPHICS, r.pipeline_layout, 0, 1, &f.frame_set, 0, nil)
	depth_prepass(cmd, scene_draws)
	gpu_mark(cmd, "depth prepass")
	draw_list(cmd, scene_draws, .Scene)
	vk.CmdEndRendering(cmd)
	gpu_pass_mark(cmd, "scene")
	if msaa {
		to_sampled(cmd, t.hdr_msaa.image)
		fullscreen_pass(cmd, f, t.hdr, false, r.resolve_pipeline, t.msaa_set, {})
	}
	to_sampled(cmd, t.hdr.image)
	gpu_pass_mark(cmd, "resolve")

	// 2. Bloom: downsample chain, then upsample back up, accumulating.
	source := t.hdr_set
	src_extent := t.extent
	for i in 0 ..< BLOOM_LEVELS {
		to_attachment(cmd, t.bloom[i].image, .UNDEFINED)
		pc := Push_Constants{params = {1 if i == 0 else 0, 1 / f32(src_extent.width), 1 / f32(src_extent.height), 0}}
		fullscreen_pass(cmd, f, t.bloom[i], false, r.bloom_down_pipeline, source, pc)
		to_sampled(cmd, t.bloom[i].image)
		source = t.bloom_sets[i]
		src_extent = bloom_extent(i)
	}
	for i := BLOOM_LEVELS - 1; i >= 1; i -= 1 {
		to_attachment(cmd, t.bloom[i - 1].image, .SHADER_READ_ONLY_OPTIMAL)
		e := bloom_extent(i)
		pc := Push_Constants{params = {2, 1 / f32(e.width), 1 / f32(e.height), 0}}
		fullscreen_pass(cmd, f, t.bloom[i - 1], true, r.bloom_up_pipeline, t.bloom_sets[i], pc)
		to_sampled(cmd, t.bloom[i - 1].image)
	}

	gpu_pass_mark(cmd, "bloom")
	// Docked there are no 3D edges to smooth: the view is the pixel-exact desktop (and FXAA
	// leaves those pixels alone anyway) and a strip of TV frame
	fxaa := r.fxaa && !r.no_msaa
	// 3. Post -> (FXAA ->) swapchain, then the 2D UI on top. With FXAA the post pass writes
	// the tonemapped scene to `ldr`, and FXAA copies it, smoothed, to the swapchain.
	if fxaa {
		to_attachment(cmd, t.ldr.image, .UNDEFINED)
		post := vk.RenderingAttachmentInfo {
			sType = .RENDERING_ATTACHMENT_INFO, imageView = t.ldr.view, imageLayout = .COLOR_ATTACHMENT_OPTIMAL,
			loadOp = .DONT_CARE, storeOp = .STORE,
		}
		vk.CmdBeginRendering(cmd, &vk.RenderingInfo {
			sType = .RENDERING_INFO, renderArea = {extent = extent}, layerCount = 1,
			colorAttachmentCount = 1, pColorAttachments = &post,
		})
		set_viewport(cmd, extent)
		vk.CmdBindPipeline(cmd, .GRAPHICS, r.post_pipeline)
		sets := [2]vk.DescriptorSet{f.frame_set, t.post_set}
		vk.CmdBindDescriptorSets(cmd, .GRAPHICS, r.post_layout, 0, 2, &sets[0], 0, nil)
		vk.CmdDraw(cmd, 3, 1, 0, 0)
		vk.CmdEndRendering(cmd)
		to_sampled(cmd, t.ldr.image)
	}
	swap_image := r.swap_images[r.image_index]
	transition(cmd, swap_image, .UNDEFINED, .COLOR_ATTACHMENT_OPTIMAL,
		{.COLOR_ATTACHMENT_OUTPUT}, {.COLOR_ATTACHMENT_WRITE}, {.COLOR_ATTACHMENT_OUTPUT}, {.COLOR_ATTACHMENT_WRITE})
	final := vk.RenderingAttachmentInfo {
		sType       = .RENDERING_ATTACHMENT_INFO,
		imageView   = r.swap_views[r.image_index],
		imageLayout = .COLOR_ATTACHMENT_OPTIMAL,
		loadOp      = .DONT_CARE, // post covers every pixel
		storeOp     = .STORE,
	}
	vk.CmdBeginRendering(cmd, &vk.RenderingInfo {
		sType = .RENDERING_INFO, renderArea = {extent = extent}, layerCount = 1,
		colorAttachmentCount = 1, pColorAttachments = &final,
	})
	set_viewport(cmd, extent)
	if fxaa {
		vk.CmdBindPipeline(cmd, .GRAPHICS, r.fxaa_pipeline)
		sets := [2]vk.DescriptorSet{f.frame_set, t.ldr_set}
		vk.CmdBindDescriptorSets(cmd, .GRAPHICS, r.pipeline_layout, 0, 2, &sets[0], 0, nil)
		vk.CmdDraw(cmd, 3, 1, 0, 0)
	} else {
		vk.CmdBindPipeline(cmd, .GRAPHICS, r.post_pipeline)
		post_sets := [2]vk.DescriptorSet{f.frame_set, t.post_set}
		vk.CmdBindDescriptorSets(cmd, .GRAPHICS, r.post_layout, 0, 2, &post_sets[0], 0, nil)
		vk.CmdDraw(cmd, 3, 1, 0, 0)
	}

	vk.CmdBindDescriptorSets(cmd, .GRAPHICS, r.pipeline_layout, 0, 1, &f.frame_set, 0, nil)
	draw_list(cmd, overlay_draws, .Overlay)
	vk.CmdEndRendering(cmd)
	gpu_pass_mark(cmd, "post+ui")
	gpu_profile_end(cmd)
	_ = log.info
}

// Material names for the profiler (Metal's extra.x: booth.slang metal_fx).
METAL_NAMES := [?]string{"paint", "steel", "rubber", "paper", "chrome", "gloss", "glass", "concrete", "printed", "tv-glass", "m10", "m11", "m12", "bullet-hole", "bar-icon"}

// ---------------------------------------------------------------------------- noise

NOISE_SIZE :: 128

// The booth's materials are built from value noise: a random value at every integer point
// of space, blended smoothly in between. Computed in the shader, each sample is 8 hashes
// and 7 blends, and a rusty panel takes a dozen samples per pixel, every pixel, every frame.
// So the random values are worked out once, here, into a 128³ texture (the same hash the
// shader used, shaders/noise.slang hash_u), and the shader reads one filtered texel per
// sample instead: the hardware does the blending (noise.slang vnoise). It repeats every
// 128 units of noise space, which at the booth's scales is never in view twice.
noise_texture_create :: proc() {
	N :: NOISE_SIZE
	hash_u :: proc(p: [3]u32) -> u32 {
		q := p * [3]u32{1597334673, 3812015801, 2798796415}
		n := (q.x ~ q.y ~ q.z) * 1597334673
		n ~= n >> 16
		n *= 0x7feb352d
		n ~= n >> 15
		return n
	}
	data := make([]u16, N * N * N, context.temp_allocator)
	for z in 0 ..< N do for y in 0 ..< N do for x in 0 ..< N {
		data[(z * N + y) * N + x] = u16(hash_u({u32(x), u32(y), u32(z)}) >> 16)
	}

	img := &r.noise
	img.width, img.height = N, N
	vk_check(vk.CreateImage(r.device, &vk.ImageCreateInfo {
		sType = .IMAGE_CREATE_INFO, imageType = .D3, format = .R16_UNORM, extent = {N, N, N},
		mipLevels = 1, arrayLayers = 1, samples = {._1}, tiling = .OPTIMAL,
		usage = {.SAMPLED, .TRANSFER_DST}, sharingMode = .EXCLUSIVE, initialLayout = .UNDEFINED,
	}, nil, &img.image), "noise image")
	req: vk.MemoryRequirements
	vk.GetImageMemoryRequirements(r.device, img.image, &req)
	vk_check(vk.AllocateMemory(r.device, &vk.MemoryAllocateInfo {
		sType = .MEMORY_ALLOCATE_INFO, allocationSize = req.size, memoryTypeIndex = find_memory_type(req.memoryTypeBits, {.DEVICE_LOCAL}),
	}, nil, &img.mem), "noise memory")
	vk.BindImageMemory(r.device, img.image, img.mem, 0)
	vk_check(vk.CreateImageView(r.device, &vk.ImageViewCreateInfo {
		sType = .IMAGE_VIEW_CREATE_INFO, image = img.image, viewType = .D3, format = .R16_UNORM,
		subresourceRange = {aspectMask = {.COLOR}, levelCount = 1, layerCount = 1},
	}, nil, &img.view), "noise view")

	// upload once: a staging buffer and a one-off command buffer, waited for
	staging := buffer_create(len(data) * 2, {.TRANSFER_SRC}, host_visible = true)
	defer buffer_destroy(staging)
	runtime.mem_copy(staging.mapped, raw_data(data), len(data) * 2)
	cmd: vk.CommandBuffer
	vk_check(vk.AllocateCommandBuffers(r.device, &vk.CommandBufferAllocateInfo {
		sType = .COMMAND_BUFFER_ALLOCATE_INFO, commandPool = r.frames[0].cmd_pool, level = .PRIMARY, commandBufferCount = 1,
	}, &cmd), "noise upload commands")
	defer vk.FreeCommandBuffers(r.device, r.frames[0].cmd_pool, 1, &cmd)
	vk.BeginCommandBuffer(cmd, &vk.CommandBufferBeginInfo{sType = .COMMAND_BUFFER_BEGIN_INFO, flags = {.ONE_TIME_SUBMIT}})
	transition(cmd, img.image, .UNDEFINED, .TRANSFER_DST_OPTIMAL, {.TOP_OF_PIPE}, {}, {.COPY}, {.TRANSFER_WRITE})
	region := vk.BufferImageCopy{imageSubresource = {aspectMask = {.COLOR}, layerCount = 1}, imageExtent = {N, N, N}}
	vk.CmdCopyBufferToImage(cmd, staging.buf, img.image, .TRANSFER_DST_OPTIMAL, 1, &region)
	transition(cmd, img.image, .TRANSFER_DST_OPTIMAL, .SHADER_READ_ONLY_OPTIMAL, {.COPY}, {.TRANSFER_WRITE}, {.FRAGMENT_SHADER, .VERTEX_SHADER}, {.SHADER_SAMPLED_READ})
	vk.EndCommandBuffer(cmd)
	cmd_info := vk.CommandBufferSubmitInfo{sType = .COMMAND_BUFFER_SUBMIT_INFO, commandBuffer = cmd}
	vk_check(vk.QueueSubmit2(r.queue, 1, &vk.SubmitInfo2{sType = .SUBMIT_INFO_2, commandBufferInfoCount = 1, pCommandBufferInfos = &cmd_info}, 0), "noise upload")
	vk.QueueWaitIdle(r.queue)
}
