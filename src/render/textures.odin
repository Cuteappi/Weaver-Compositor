// Textures (generational handles, uploads, client buffers) and meshes.
package render

import "base:runtime"
import "core:log"
import vk "vendor:vulkan"

// ---------------------------------------------------------------------------- textures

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
