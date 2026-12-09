// GPU clients:
//   zwp_linux_dmabuf_v1       clients hand us buffers in GPU memory (dma-buf fds) instead of
//                             shared memory; we sample them directly (render_dmabuf.odin)
//   wp_linux_drm_syncobj_v1   explicit sync: per commit, "ready at timeline point A" and
//                             "signal point R when you are done with it"
//
// A commit with a dma-buf is applied once the buffer's rendering is done (comp_state.odin):
// the acquire point's eventfd, or without explicit sync the dma-buf's own fence (implicit
// sync). wl_buffer.release is sent once the GPU has finished every frame that sampled it.
package wayland

import "wc:base"

import "core:log"
import "core:os"
import "core:sys/linux"
import "packages:wl"

// ---------------------------------------------------------------------------- buffers

Dmabuf_Buffer :: struct {
	resource:      ^wl.Resource,
	texture:       Texture_Handle,
	fd:            i32, // plane 0, kept for implicit-sync fences
	width, height: i32,
	y_invert:      bool, // rows stored bottom to top (flag from the client)
	attr:          Dmabuf_Attribs, // as created (our own fds): a recorder's buffer is imported again
	capture:       Image,          // ... as a copy target, the first time a frame goes into it
	capture_tried: bool,
}

// A recorder's dma-buf as an image WC can copy frames into (comp_image_copy.odin), or
// false if it cannot be one.
dmabuf_capture_image :: proc(b: ^Dmabuf_Buffer) -> (Image, bool) {
	if !b.capture_tried {
		b.capture_tried = true
		b.capture, _ = image_import_dmabuf_target(b.attr)
	}
	return b.capture, b.capture.image != 0
}

@(private = "file")
Dmabuf_Params :: struct {
	attr: Dmabuf_Attribs, // plane fds are ours until the params object is used or destroyed
	set:  [4]bool,
	used: bool,
}

@(private = "file")
dmabuf_buffer_impl := wl.Wl_Buffer_Requests {
	destroy = req_destroy,
}

// The dma-buf behind a wl_buffer, or nil if it is not one.
dmabuf_buffer_get :: proc "contextless" (res: ^wl.Resource) -> ^Dmabuf_Buffer {
	if res == nil || res.impl != &dmabuf_buffer_impl do return nil
	return (^Dmabuf_Buffer)(res.data)
}

@(private = "file")
dmabuf_buffer_destroyed :: proc "c" (res: ^wl.Resource) {
	context = base.g_context
	b := (^Dmabuf_Buffer)(wl.resource_get_user_data(res))
	texture_release(b.texture) // surfaces still showing it hold their own reference
	linux.close(linux.Fd(b.fd))
	for i in 0 ..< b.attr.n_planes do linux.close(linux.Fd(b.attr.planes[i].fd))
	if b.capture.image != 0 do defer_destroy(b.capture) // a frame being copied into it may still run
	free(b)
}

@(private = "file")
params_close :: proc(p: ^Dmabuf_Params) {
	for i in 0 ..< 4 {
		if p.set[i] do linux.close(linux.Fd(p.attr.planes[i].fd))
		p.set[i] = false
	}
}

@(private = "file")
Params_Error :: wl.Zwp_Linux_Buffer_Params_V1_Error

// Builds a wl_buffer from the params. `id` 0 = a server-allocated id (create).
// failed = the import did not work (the client may try something else); a protocol
// error is posted for misuse instead, with nil returned and failed = false.
@(private = "file")
params_create_buffer :: proc(client: ^wl.Client, resource: ^wl.Resource, id: u32, width, height: i32, format, flags: u32) -> (buffer: ^wl.Resource, failed: bool) {
	p := (^Dmabuf_Params)(wl.resource_get_user_data(resource))
	if p.used {
		wl.post_error(resource, u32(Params_Error.Already_Used), "params were already used")
		return nil, false
	}
	p.used = true
	defer params_close(p) // the import holds its own references

	n := 0
	for n < 4 && p.set[n] do n += 1
	for i in n ..< 4 {
		if p.set[i] {
			wl.post_error(resource, u32(Params_Error.Incomplete), "planes are not contiguous")
			return nil, false
		}
	}
	if n == 0 {
		wl.post_error(resource, u32(Params_Error.Incomplete), "no planes added")
		return nil, false
	}
	if width <= 0 || height <= 0 {
		wl.post_error(resource, u32(Params_Error.Invalid_Dimensions), "invalid width or height")
		return nil, false
	}
	for i in 0 ..< n {
		pl := p.attr.planes[i]
		size, err := linux.lseek(linux.Fd(pl.fd), 0, .END)
		if err != .NONE do continue // not seekable: cannot check
		if i64(pl.offset) >= size {
			wl.post_error(resource, u32(Params_Error.Out_Of_Bounds), "plane offset is past the end of the buffer")
			return nil, false
		}
		if i == 0 && i64(pl.offset) + i64(pl.stride) * i64(height) > size {
			wl.post_error(resource, u32(Params_Error.Out_Of_Bounds), "plane is larger than the buffer")
			return nil, false
		}
	}
	FLAG_Y_INVERT :: 1
	if flags & ~u32(FLAG_Y_INVERT) != 0 do return nil, true // interlaced buffers: not supported

	p.attr.width, p.attr.height, p.attr.format, p.attr.n_planes = width, height, format, n
	tex, ok := texture_import_dmabuf(p.attr)
	if !ok do return nil, true
	fd, derr := dup_cloexec(linux.Fd(p.attr.planes[0].fd))
	if derr != .NONE {
		texture_release(tex)
		return nil, true
	}

	res := wl.resource_create(client, &wl.wl_buffer_interface, 1, id)
	if res == nil {
		texture_release(tex)
		linux.close(fd)
		wl.client_post_no_memory(client)
		return nil, false
	}
	b := new(Dmabuf_Buffer)
	b^ = {resource = res, texture = tex, fd = i32(fd), width = width, height = height, y_invert = flags & FLAG_Y_INVERT != 0}
	b.attr = p.attr
	for i in 0 ..< n {
		dfd, e := dup_cloexec(linux.Fd(p.attr.planes[i].fd))
		b.attr.planes[i].fd = i32(dfd) if e == .NONE else -1
		if e != .NONE do b.attr.n_planes = 0 // (no capture into it, then)
	}
	wl.resource_set_implementation(res, &dmabuf_buffer_impl, b, dmabuf_buffer_destroyed)
	return res, false
}

@(private = "file")
params_impl := wl.Zwp_Linux_Buffer_Params_V1_Requests {
	destroy = req_destroy,
	add = proc "c" (client: ^wl.Client, resource: ^wl.Resource, fd: i32, plane_idx, offset, stride, modifier_hi, modifier_lo: u32) {
		context = base.g_context
		p := (^Dmabuf_Params)(wl.resource_get_user_data(resource))
		modifier := u64(modifier_hi) << 32 | u64(modifier_lo)
		code, msg := Params_Error(0), cstring("")
		switch {
		case p.used:                 code, msg = .Already_Used, "params were already used"
		case plane_idx >= 4:         code, msg = .Plane_Idx, "plane index out of bounds"
		case p.set[plane_idx]:       code, msg = .Plane_Set, "plane already set"
		case p.set[0] && p.attr.modifier != modifier:
			code, msg = .Invalid_Format, "planes have different modifiers"
		case:
			p.attr.planes[plane_idx] = {fd = fd, offset = offset, stride = stride}
			p.attr.modifier = modifier
			p.set[plane_idx] = true
			return
		}
		linux.close(linux.Fd(fd))
		wl.post_error(resource, u32(code), msg)
	},
	create = proc "c" (client: ^wl.Client, resource: ^wl.Resource, width, height: i32, format, flags: u32) {
		context = base.g_context
		buffer, failed := params_create_buffer(client, resource, 0, width, height, format, flags)
		if buffer != nil {
			wl.zwp_linux_buffer_params_v1_send_created(resource, buffer)
		} else if failed {
			wl.zwp_linux_buffer_params_v1_send_failed(resource)
		}
	},
	create_immed = proc "c" (client: ^wl.Client, resource: ^wl.Resource, buffer_id: u32, width, height: i32, format, flags: u32) {
		context = base.g_context
		_, failed := params_create_buffer(client, resource, buffer_id, width, height, format, flags)
		if failed do wl.post_error(resource, u32(Params_Error.Invalid_Wl_Buffer), "importing the dma-buf failed")
	},
	set_sampling_device = proc "c" (client: ^wl.Client, resource: ^wl.Resource, device: ^wl.Array) {},
}

// ---------------------------------------------------------------------------- feedback
// Tells clients which GPU we composite on and which (format, modifier) pairs it can import,
// through a shared table: 16-byte entries of {u32 format, u32 pad, u64 modifier}.

@(private = "file")
format_table: linux.Fd = -1

@(private = "file")
format_table_size: u32

@(private = "file")
make_format_table :: proc() -> bool {
	Entry :: struct {
		format:   u32,
		_:        u32,
		modifier: u64,
	}
	entries := make([]Entry, len(dmabuf.formats), context.temp_allocator)
	for f, i in dmabuf.formats do entries[i] = {format = f.fourcc, modifier = f.modifier}
	fd, err := linux.memfd_create("wc-dmabuf-formats", {.CLOEXEC, .ALLOW_SEALING})
	if err != .NONE do return false
	bytes := ([^]u8)(raw_data(entries))[:len(entries) * size_of(Entry)]
	if n, werr := linux.write(fd, bytes); werr != .NONE || n != len(bytes) {
		linux.close(fd)
		return false
	}
	// read-only for everyone: clients map it, nobody can change it under them
	linux.fcntl_add_seals(fd, linux.F_ADD_SEALS, {.SEAL, .SHRINK, .GROW, .WRITE})
	format_table, format_table_size = fd, u32(len(bytes))
	return true
}

@(private = "file")
feedback_impl := wl.Zwp_Linux_Dmabuf_Feedback_V1_Requests {
	destroy = req_destroy,
}

@(private = "file")
send_feedback :: proc(client: ^wl.Client, resource: ^wl.Resource, id: u32) {
	res := wl.resource_create(client, &wl.zwp_linux_dmabuf_feedback_v1_interface, wl.resource_get_version(resource), id)
	if res == nil { wl.client_post_no_memory(client); return }
	wl.resource_set_implementation(res, &feedback_impl, nil, nil)

	dev := makedev(r.render_node[0], r.render_node[1])
	dev_array := wl.Array{size = size_of(dev), alloc = size_of(dev), data = &dev}
	indices := make([]u16, len(dmabuf.formats), context.temp_allocator)
	for i in 0 ..< len(indices) do indices[i] = u16(i)
	index_array := wl.Array{size = uint(len(indices) * 2), alloc = uint(len(indices) * 2), data = raw_data(indices)}

	wl.zwp_linux_dmabuf_feedback_v1_send_format_table(res, i32(format_table), format_table_size)
	wl.zwp_linux_dmabuf_feedback_v1_send_main_device(res, &dev_array)
	wl.zwp_linux_dmabuf_feedback_v1_send_tranche_target_device(res, &dev_array)
	wl.zwp_linux_dmabuf_feedback_v1_send_tranche_flags(res, 0)
	wl.zwp_linux_dmabuf_feedback_v1_send_tranche_formats(res, &index_array)
	wl.zwp_linux_dmabuf_feedback_v1_send_tranche_done(res)
	wl.zwp_linux_dmabuf_feedback_v1_send_done(res)
}

@(private = "file")
dmabuf_impl := wl.Zwp_Linux_Dmabuf_V1_Requests {
	destroy = req_destroy,
	create_params = proc "c" (client: ^wl.Client, resource: ^wl.Resource, params_id: u32) {
		context = base.g_context
		res := wl.resource_create(client, &wl.zwp_linux_buffer_params_v1_interface, wl.resource_get_version(resource), params_id)
		if res == nil { wl.client_post_no_memory(client); return }
		wl.resource_set_implementation(res, &params_impl, new(Dmabuf_Params), proc "c" (r: ^wl.Resource) {
			context = base.g_context
			p := (^Dmabuf_Params)(wl.resource_get_user_data(r))
			params_close(p)
			free(p)
		})
	},
	get_default_feedback = proc "c" (client: ^wl.Client, resource: ^wl.Resource, id: u32) {
		context = base.g_context
		send_feedback(client, resource, id)
	},
	get_surface_feedback = proc "c" (client: ^wl.Client, resource: ^wl.Resource, id: u32, surface: ^wl.Resource) {
		context = base.g_context
		send_feedback(client, resource, id) // one GPU, one output: same as the default
	},
}

// ---------------------------------------------------------------------------- explicit sync

Syncobj_Timeline :: struct {
	handle: u32, // DRM syncobj on our render node
	refs:   int, // the protocol object + every sync point that names it
}

Sync_Point :: struct {
	timeline: ^Syncobj_Timeline,
	point:    u64,
}

Syncobj_Surface :: struct {
	resource: ^wl.Resource,
	surface:  ^Surface, // nil once the wl_surface is gone
	acquire:  Sync_Point, // pending, for the next commit
	release:  Sync_Point,
}

@(private = "file")
timeline_unref :: proc(t: ^Syncobj_Timeline) {
	t.refs -= 1
	if t.refs > 0 do return
	syncobj_destroy(t.handle)
	free(t)
}

@(private = "file")
sync_point_set :: proc(p: ^Sync_Point, t: ^Syncobj_Timeline, point: u64) {
	t.refs += 1
	sync_point_clear(p)
	p^ = {t, point}
}

sync_point_clear :: proc(p: ^Sync_Point) {
	if p.timeline != nil do timeline_unref(p.timeline)
	p^ = {}
}

@(private = "file")
Syncobj_Error :: wl.Wp_Linux_Drm_Syncobj_Surface_V1_Error

@(private = "file")
syncobj_surface_impl := wl.Wp_Linux_Drm_Syncobj_Surface_V1_Requests {
	destroy = req_destroy,
	set_acquire_point = proc "c" (client: ^wl.Client, resource: ^wl.Resource, timeline: ^wl.Resource, point_hi, point_lo: u32) {
		context = base.g_context
		so := (^Syncobj_Surface)(wl.resource_get_user_data(resource))
		if so.surface == nil {
			wl.post_error(resource, u32(Syncobj_Error.No_Surface), "the wl_surface was destroyed")
			return
		}
		sync_point_set(&so.acquire, (^Syncobj_Timeline)(wl.resource_get_user_data(timeline)), u64(point_hi) << 32 | u64(point_lo))
	},
	set_release_point = proc "c" (client: ^wl.Client, resource: ^wl.Resource, timeline: ^wl.Resource, point_hi, point_lo: u32) {
		context = base.g_context
		so := (^Syncobj_Surface)(wl.resource_get_user_data(resource))
		if so.surface == nil {
			wl.post_error(resource, u32(Syncobj_Error.No_Surface), "the wl_surface was destroyed")
			return
		}
		sync_point_set(&so.release, (^Syncobj_Timeline)(wl.resource_get_user_data(timeline)), u64(point_hi) << 32 | u64(point_lo))
	},
}

@(private = "file")
timeline_impl := wl.Wp_Linux_Drm_Syncobj_Timeline_V1_Requests {
	destroy = req_destroy,
}

@(private = "file")
syncobj_manager_impl := wl.Wp_Linux_Drm_Syncobj_Manager_V1_Requests {
	destroy = req_destroy,
	get_surface = proc "c" (client: ^wl.Client, resource: ^wl.Resource, id: u32, surface: ^wl.Resource) {
		context = base.g_context
		s := surface_from(surface)
		if s.syncobj != nil {
			wl.post_error(resource, u32(wl.Wp_Linux_Drm_Syncobj_Manager_V1_Error.Surface_Exists), "the surface already has a syncobj object")
			return
		}
		res := wl.resource_create(client, &wl.wp_linux_drm_syncobj_surface_v1_interface, wl.resource_get_version(resource), id)
		if res == nil { wl.client_post_no_memory(client); return }
		so := new(Syncobj_Surface)
		so^ = {resource = res, surface = s}
		s.syncobj = so
		wl.resource_set_implementation(res, &syncobj_surface_impl, so, proc "c" (r: ^wl.Resource) {
			context = base.g_context
			so := (^Syncobj_Surface)(wl.resource_get_user_data(r))
			if so.surface != nil do so.surface.syncobj = nil
			sync_point_clear(&so.acquire)
			sync_point_clear(&so.release)
			free(so)
		})
	},
	import_timeline = proc "c" (client: ^wl.Client, resource: ^wl.Resource, id: u32, fd: i32) {
		context = base.g_context
		handle := syncobj_import(fd)
		linux.close(linux.Fd(fd))
		if handle == 0 {
			wl.post_error(resource, u32(wl.Wp_Linux_Drm_Syncobj_Manager_V1_Error.Invalid_Timeline), "not a DRM syncobj")
			return
		}
		res := wl.resource_create(client, &wl.wp_linux_drm_syncobj_timeline_v1_interface, wl.resource_get_version(resource), id)
		if res == nil {
			syncobj_destroy(handle)
			wl.client_post_no_memory(client)
			return
		}
		t := new(Syncobj_Timeline)
		t^ = {handle = handle, refs = 1}
		wl.resource_set_implementation(res, &timeline_impl, t, proc "c" (r: ^wl.Resource) {
			context = base.g_context
			timeline_unref((^Syncobj_Timeline)(wl.resource_get_user_data(r)))
		})
	},
}

// At commit, before anything is applied: is the explicit-sync state consistent?
// false = a protocol error was posted.
syncobj_commit_check :: proc(s: ^Surface) -> bool {
	so := s.syncobj
	if so == nil do return true
	new_buffer := s.pending.attached && s.pending.buffer != nil
	code, msg := Syncobj_Error(0), cstring("")
	switch {
	case !new_buffer && (so.acquire.timeline != nil || so.release.timeline != nil):
		code, msg = .No_Buffer, "sync points set without attaching a buffer"
	case !new_buffer:
		return true
	case so.acquire.timeline == nil:
		code, msg = .No_Acquire_Point, "buffer attached without an acquire point"
	case so.release.timeline == nil:
		code, msg = .No_Release_Point, "buffer attached without a release point"
	case so.acquire.timeline == so.release.timeline && so.acquire.point >= so.release.point:
		code, msg = .Conflicting_Points, "acquire point is not before the release point"
	case dmabuf_buffer_get(s.pending.buffer) == nil:
		code, msg = .Unsupported_Buffer, "explicit sync needs a dma-buf buffer"
	case:
		return true
	}
	wl.post_error(so.resource, u32(code), msg)
	return false
}

// ---------------------------------------------------------------------------- surfaces

// A dma-buf becomes the surface's content (its rendering has finished, see
// comp_state.odin): sample it directly, and give the previous one back.
surface_attach_dmabuf :: proc(s: ^Surface, buffer: ^wl.Resource, b: ^Dmabuf_Buffer, st: ^Surface_State) {
	if s.held_buffer != buffer do surface_release_held(s)
	if s.held_buffer == nil {
		s.held_buffer = buffer
		s.held_listener.notify = held_buffer_destroyed
		wl.resource_add_destroy_listener(buffer, &s.held_listener)
	}
	if st.release.timeline != nil {
		// The same buffer committed again with a new release point: the old point covers
		// the frames that sampled it so far, so it gets our latest fence before it is
		// replaced (otherwise a client waiting on it would wait forever).
		if s.held_release.timeline != nil {
			syncobj_signal_with(s.held_release.timeline.handle, s.held_release.point, renderer_done_fence())
		}
		sync_point_clear(&s.held_release)
		s.held_release, st.release = st.release, {} // the reference moves along
	}

	if s.texture != b.texture {
		texture_retain(b.texture)
		texture_release(s.texture)
		s.texture = b.texture
	}
	dmabuf_texture_changed(b.texture) // new content (a video buffer is converted again)
	s.y_invert = b.y_invert
	scale := max(s.scale, 1)
	s.size = {b.width / scale, b.height / scale}
	s.buffer_size = {b.width, b.height}
	s.has_buffer = true
}

@(private = "file")
held_buffer_destroyed :: proc "c" (listener: ^wl.Listener, data: rawptr) {
	s := container_of(listener, Surface, "held_listener")
	wl.listener_detach(&s.held_listener)
	s.held_buffer = nil // the texture lives on through the surface's reference
}

// The dma-buf the surface showed is replaced (or the surface is gone): the client gets
// it back once the GPU is done with every frame that might have sampled it.
surface_release_held :: proc(s: ^Surface) {
	if s.held_release.timeline != nil {
		syncobj_signal_with(s.held_release.timeline.handle, s.held_release.point, renderer_done_fence())
		sync_point_clear(&s.held_release)
	}
	if s.held_buffer == nil do return
	wl.listener_detach(&s.held_listener)
	buffer_release_later(s.held_buffer)
	s.held_buffer = nil
}

// Pending wl_buffer.release events, sent when the GPU timeline passes `after`.
@(private = "file")
Pending_Release :: struct {
	buffer:   ^wl.Resource,
	listener: wl.Listener,
	after:    u64,
}

@(private = "file")
pending_releases: [dynamic]^Pending_Release

@(private = "file")
buffer_release_later :: proc(buffer: ^wl.Resource) {
	pr := new(Pending_Release)
	pr.buffer = buffer
	_, pr.after = renderer_progress()
	pr.listener.notify = proc "c" (listener: ^wl.Listener, data: rawptr) {
		pr := container_of(listener, Pending_Release, "listener")
		wl.listener_detach(&pr.listener)
		pr.buffer = nil
	}
	wl.resource_add_destroy_listener(buffer, &pr.listener)
	append(&pending_releases, pr)
}

// Sends the wl_buffer.release events whose frames the GPU has finished.
comp_release_buffers :: proc() {
	if len(pending_releases) == 0 do return
	completed, _ := renderer_progress()
	for i := 0; i < len(pending_releases); {
		pr := pending_releases[i]
		if pr.buffer != nil && pr.after > completed {
			i += 1
			continue
		}
		if pr.buffer != nil {
			wl.listener_detach(&pr.listener)
			wl.wl_buffer_send_release(pr.buffer)
		}
		free(pr)
		unordered_remove(&pending_releases, i)
	}
}

// ---------------------------------------------------------------------------- globals

dmabuf_protocol_init :: proc() {
	if !dmabuf.supported do return // GPU clients use wl_shm
	if !make_format_table() {
		log.warn("cannot create the dma-buf format table")
		return
	}
	wl.global_create(comp.display, &wl.zwp_linux_dmabuf_v1_interface, 4, nil, proc "c" (client: ^wl.Client, data: rawptr, version: u32, id: u32) {
		context = base.g_context
		res := wl.resource_create(client, &wl.zwp_linux_dmabuf_v1_interface, i32(version), id)
		if res == nil { wl.client_post_no_memory(client); return }
		wl.resource_set_implementation(res, &dmabuf_impl, nil, nil)
		if version >= 4 do return // feedback objects describe the formats instead
		for f in dmabuf.formats {
			if version >= 3 {
				wl.zwp_linux_dmabuf_v1_send_modifier(res, f.fourcc, u32(f.modifier >> 32), u32(f.modifier))
			} else {
				wl.zwp_linux_dmabuf_v1_send_format(res, f.fourcc)
			}
		}
	})
	// WC_EXPLICIT_SYNC=0 hides explicit sync (debugging: clients fall back to implicit sync)
	if dmabuf.sync_fd && os.get_env("WC_EXPLICIT_SYNC", context.temp_allocator) != "0" {
		wl.global_create(comp.display, &wl.wp_linux_drm_syncobj_manager_v1_interface, 1, nil, proc "c" (client: ^wl.Client, data: rawptr, version: u32, id: u32) {
			res := wl.resource_create(client, &wl.wp_linux_drm_syncobj_manager_v1_interface, i32(version), id)
			if res == nil { wl.client_post_no_memory(client); return }
			wl.resource_set_implementation(res, &syncobj_manager_impl, nil, nil)
		})
	}
}

dmabuf_protocol_shutdown :: proc() {
	for pr in pending_releases {
		if pr.buffer != nil do wl.listener_detach(&pr.listener)
		free(pr)
	}
	delete(pending_releases)
	if format_table >= 0 do linux.close(format_table)
	format_table = -1
}
