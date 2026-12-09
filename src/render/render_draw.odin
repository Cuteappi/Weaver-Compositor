// Textures, meshes, pipelines and command recording.
package render

import "core:log"
import "core:os"
import "core:strings"
import vk "vendor:vulkan"
import "core:fmt"
import "core:reflect"

// ---------------------------------------------------------------------------- shared GPU types

// Mirrors `PC` in shaders/common.glsl. 128 bytes, the guaranteed push-constant minimum.
Push_Constants :: struct {
	model:   matrix[4, 4]f32,
	color:   [4]f32,
	uv_rect: [4]f32, // xy = offset, zw = scale (crops a surface to its window geometry)
	params:  [4]f32, // x = effect, y = sampler, z = emissive, w = opacity
	extra:   [4]f32, // x = highlight, yzw = effect specific
}

// ---------------------------------------------------------------------------- screen textures

// Every workspace's desktop is drawn into a texture of its own, one texel per desktop
// pixel (windows, the wallpaper, the TV's on-screen display), at the start of the frame.
// The scene then shows it on the workspace's screen mesh like any other texture.
Tube_Pass :: struct {
	texture: Texture_Handle, // a render target (tube_texture_create)
	draws:   []Draw,         // in the texture's clip space
}

// A texture that can be drawn into: a workspace's screen, or a window drawn alone for a
// recorder (`readable`: it is copied out afterwards, wayland/comp_screencopy.odin).
tube_texture_create :: proc(w, h: u32, readable := false) -> Texture_Handle {
	usage := vk.ImageUsageFlags{.COLOR_ATTACHMENT, .SAMPLED}
	if readable do usage += {.TRANSFER_SRC}
	img, ok := image_try_create(max(w, 1), max(h, 1), COLOR_FORMAT, usage, {.COLOR})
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
		case .Overlay:    want = r.overlay_sum_pipeline if d.blend == .Sum else r.overlay_pipeline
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

