// Descriptor layouts, samplers and the graphics pipelines, and the 3D noise texture the
// scene's materials sample.
package render

import "base:runtime"
import vk "vendor:vulkan"

// ---------------------------------------------------------------------------- pipelines

MESH_VERT       := #load("../../build/shaders/mesh.vert.spv")
MESH_FRAG       := #load("../../build/shaders/mesh.frag.spv")
FULLSCREEN_VERT := #load("../../build/shaders/fullscreen.vert.spv")
BLOOM_FRAG      := #load("../../build/shaders/bloom.frag.spv")
POST_FRAG       := #load("../../build/shaders/post.frag.spv")
RESOLVE_FRAG    := #load("../../build/shaders/resolve.frag.spv")
FXAA_FRAG       := #load("../../build/shaders/fxaa.frag.spv")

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
	blend:         enum {None, Premultiplied, Additive, Screen, Sum},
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
		dstColorBlendFactor = .ONE if d.blend == .Additive || d.blend == .Sum else .ONE_MINUS_SRC_ALPHA,
		colorBlendOp        = .ADD,
		srcAlphaBlendFactor = .ZERO if d.blend == .Screen else .ONE,
		dstAlphaBlendFactor = .ONE if d.blend == .Sum else .ONE_MINUS_SRC_ALPHA,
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
@(private)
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
	r.overlay_sum_pipeline = pipeline_create({
		vert = MESH_VERT, frag = MESH_FRAG, mesh_vertices = true, color_format = COLOR_FORMAT,
		samples = ._1, blend = .Sum, layout = r.pipeline_layout,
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
	for p in ([]vk.Pipeline{r.scene_1x[0], r.scene_1x[1], r.scene_1x[2], r.depth_pipeline, r.mesh_pipeline, r.additive_pipeline, r.refl_pipeline, r.refl_additive_pipeline, r.overlay_pipeline, r.overlay_sum_pipeline, r.bloom_down_pipeline, r.bloom_up_pipeline, r.post_pipeline, r.resolve_pipeline, r.fxaa_pipeline, r.screen_pipeline}) {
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

// A builder's triangles as a GPU mesh (the builders are core/model.odin).
builder_mesh :: proc(b: ^Builder) -> Mesh {
	return mesh_create(b.vertices[:], b.indices[:])
}
