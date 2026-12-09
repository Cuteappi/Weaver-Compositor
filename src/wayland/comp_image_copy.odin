// Capturing the output or a single window: ext-image-copy-capture-v1, with its sources
// (ext-image-capture-source-v1) and the list of windows to pick from
// (ext-foreign-toplevel-list-v1). This is what xdg-desktop-portal-wlr uses when it finds
// it, so OBS and browsers sharing a screen or a window come here. The frames come from the
// same copies as wlr-screencopy's (comp_screencopy.odin: streams).
//
// A recorder brings either shared memory (wl_shm) or GPU memory (a dma-buf, which the
// portal allocates when WC offers formats for it). Shared memory is filled from the
// stream's readback copy, at once if a fresh frame is there. A dma-buf is filled on the
// GPU: the next frame WC draws is copied into it in that frame's command buffer, and it is
// ready the moment the GPU is done (image_copy_poll, checked every millisecond while WC
// waits): no CPU copy anywhere, the way compositors hand frames to OBS on the GPU.
//
// The conversation:
//
//   foreign_toplevel_list            -> WC: a handle per window (identifier, title, app_id)
//   create_source(handle or output) -> a source
//   create_session(source)           -> WC: buffer_size, shm_format XRGB8888,
//                                       dmabuf_device, dmabuf_format XRGB8888 + modifiers, done
//                                       (again whenever the window changes size)
//   create_frame, attach_buffer, capture
//                                    -> WC fills it with the next frame the session has not had
//                                    -> WC: transform, damage, presentation_time, ready
//                                       (or failed: the buffer no longer fits, or the
//                                       window is gone)
//   ...                              -> WC: stopped, when the window closes
package wayland

import "wc:base"

import "core:fmt"
import "core:strings"
import "core:sys/linux"
import "packages:wl"
import vk "vendor:vulkan"

// ---------------------------------------------------------------------------- the window list

// A window as the list shows it, while it is mapped.
@(private = "file")
Listed :: struct {
	window:     Window,
	identifier: string,
	handles:    [dynamic]^wl.Resource,
}

@(private = "file")
listed: [dynamic]^Listed

@(private = "file")
lists: [dynamic]^wl.Resource // bound ext_foreign_toplevel_list_v1 that have not stopped

@(private = "file")
listed_count: u64 // identifiers are never reused

@(private = "file")
handle_impl := wl.Ext_Foreign_Toplevel_Handle_V1_Requests {
	destroy = req_destroy,
}

// The handle's window (closed: nil).
@(private = "file")
handle_listed :: proc(res: ^wl.Resource) -> ^Listed {
	return (^Listed)(wl.resource_get_user_data(res))
}

@(private = "file")
handle_send :: proc(h: ^wl.Resource, l: ^Listed, identifier: bool) {
	t := window_toplevel(l.window)
	if t == nil do return
	if identifier do wl.ext_foreign_toplevel_handle_v1_send_identifier(h, strings.clone_to_cstring(l.identifier, context.temp_allocator))
	wl.ext_foreign_toplevel_handle_v1_send_title(h, strings.clone_to_cstring(t.title, context.temp_allocator))
	wl.ext_foreign_toplevel_handle_v1_send_app_id(h, strings.clone_to_cstring(t.app_id, context.temp_allocator))
	wl.ext_foreign_toplevel_handle_v1_send_done(h)
}

// Tells list `list` about window `l`.
@(private = "file")
list_announce :: proc(list: ^wl.Resource, l: ^Listed) {
	client := wl.resource_get_client(list)
	h := wl.resource_create(client, &wl.ext_foreign_toplevel_handle_v1_interface, wl.resource_get_version(list), 0)
	if h == nil { wl.client_post_no_memory(client); return }
	wl.resource_set_implementation(h, &handle_impl, l, proc "c" (res: ^wl.Resource) {
		context = base.g_context
		l := handle_listed(res)
		if l == nil do return
		for x, i in l.handles do if x == res { unordered_remove(&l.handles, i); break }
	})
	append(&l.handles, h)
	wl.ext_foreign_toplevel_list_v1_send_toplevel(list, h)
	handle_send(h, l, true)
}

@(private = "file")
list_impl := wl.Ext_Foreign_Toplevel_List_V1_Requests {
	stop = proc "c" (client: ^wl.Client, resource: ^wl.Resource) {
		context = base.g_context
		list_forget(resource)
		wl.ext_foreign_toplevel_list_v1_send_finished(resource)
	},
	destroy = req_destroy,
}

@(private = "file")
list_forget :: proc(res: ^wl.Resource) {
	for x, i in lists do if x == res { unordered_remove(&lists, i); break }
}

@(private = "file")
bind_list :: proc "c" (client: ^wl.Client, data: rawptr, version: u32, id: u32) {
	context = base.g_context
	res := wl.resource_create(client, &wl.ext_foreign_toplevel_list_v1_interface, i32(version), id)
	if res == nil { wl.client_post_no_memory(client); return }
	wl.resource_set_implementation(res, &list_impl, nil, proc "c" (res: ^wl.Resource) {
		context = base.g_context
		list_forget(res)
	})
	append(&lists, res)
	for l in listed do list_announce(res, l)
}

// A window was mapped: it joins the list.
toplevel_list_mapped :: proc(w: Window) {
	for l in listed do if l.window == w do return
	listed_count += 1
	l := new(Listed)
	l.window = w
	l.identifier = fmt.aprintf("wc-window-%d", listed_count)
	append(&listed, l)
	for list in lists do list_announce(list, l)
}

// A window's title or app id changed.
toplevel_list_changed :: proc(w: Window) {
	for l in listed do if l.window == w {
		for h in l.handles do handle_send(h, l, false)
	}
}

// A window was unmapped or destroyed: it leaves the list, and captures of it stop.
toplevel_list_closed :: proc(w: Window) {
	for l, i in listed do if l.window == w {
		for h in l.handles {
			wl.ext_foreign_toplevel_handle_v1_send_closed(h)
			wl.resource_set_user_data(h, nil)
		}
		delete(l.handles)
		delete(l.identifier)
		free(l)
		ordered_remove(&listed, i)
		break
	}
	image_copy_window_gone(w)
}

// ---------------------------------------------------------------------------- sources

@(private = "file")
Source :: struct {
	output: bool,
	window: Window, // (gone already: {}, and a session on it stops at once)
}

@(private = "file")
source_impl := wl.Ext_Image_Capture_Source_V1_Requests {
	destroy = req_destroy,
}

@(private = "file")
source_create :: proc(client: ^wl.Client, manager: ^wl.Resource, id: u32, src: Source) {
	res := wl.resource_create(client, &wl.ext_image_capture_source_v1_interface, wl.resource_get_version(manager), id)
	if res == nil { wl.client_post_no_memory(client); return }
	s := new(Source)
	s^ = src
	wl.resource_set_implementation(res, &source_impl, s, proc "c" (res: ^wl.Resource) {
		context = base.g_context
		free((^Source)(wl.resource_get_user_data(res)))
	})
}

@(private = "file")
output_source_manager_impl := wl.Ext_Output_Image_Capture_Source_Manager_V1_Requests {
	create_source = proc "c" (client: ^wl.Client, resource: ^wl.Resource, source: u32, output: ^wl.Resource) {
		context = base.g_context
		source_create(client, resource, source, {output = true})
	},
	destroy = req_destroy,
}

@(private = "file")
toplevel_source_manager_impl := wl.Ext_Foreign_Toplevel_Image_Capture_Source_Manager_V1_Requests {
	create_source = proc "c" (client: ^wl.Client, resource: ^wl.Resource, source: u32, toplevel_handle: ^wl.Resource) {
		context = base.g_context
		l := handle_listed(toplevel_handle)
		source_create(client, resource, source, {window = l.window if l != nil else {}})
	},
	destroy = req_destroy,
}

// ---------------------------------------------------------------------------- sessions and frames

@(private = "file")
Session :: struct {
	resource: ^wl.Resource,
	stream:   ^Stream, // nil: stopped
	last_seq: u64,     // the newest frame it was given (shared memory)
	last_gpu: u64,     // ... (dma-buf: Stream.gpu_seq)
	dma_until: u64,    // it brings dma-bufs: keep its stream's newest frame on the GPU until then
	frame:    ^Copy_Frame,
}

@(private = "file")
Copy_State :: enum {
	New,     // waiting for attach_buffer / capture
	Queued,  // capture was asked: fill it with the next frame the session has not had
	Copying, // (dma-buf) the GPU is copying a frame into it, in submission `done_at`
	Done,    // ready or failed was sent
}

@(private = "file")
Copy_Frame :: struct {
	resource:    ^wl.Resource,
	session:     ^Session, // nil once the session is destroyed
	state:       Copy_State,
	buffer:      ^wl.Resource,
	buffer_gone: wl.Listener,
	dma:         bool,     // the buffer is a dma-buf: filled on the GPU
	done_at:     u64,      // the submission whose completion makes it ready
}

@(private = "file")
copying: int // frames in the Copying state (image_copy_poll has work)

@(private = "file")
sessions: [dynamic]^Session

@(private = "file")
session_impl := wl.Ext_Image_Copy_Capture_Session_V1_Requests {
	create_frame = proc "c" (client: ^wl.Client, resource: ^wl.Resource, id: u32) {
		context = base.g_context
		s := (^Session)(wl.resource_get_user_data(resource))
		if s.frame != nil {
			wl.post_error(resource, u32(wl.Ext_Image_Copy_Capture_Session_V1_Error.Duplicate_Frame), "a frame of this session exists already")
			return
		}
		res := wl.resource_create(client, &wl.ext_image_copy_capture_frame_v1_interface, wl.resource_get_version(resource), id)
		if res == nil { wl.client_post_no_memory(client); return }
		f := new(Copy_Frame)
		f.resource, f.session = res, s
		s.frame = f
		wl.resource_set_implementation(res, &frame_impl, f, frame_destroyed)
	},
	destroy = req_destroy,
}

@(private = "file")
session_create :: proc(client: ^wl.Client, version: i32, id: u32, stream: ^Stream) {
	res := wl.resource_create(client, &wl.ext_image_copy_capture_session_v1_interface, version, id)
	if res == nil {
		if stream != nil do stream_release(stream)
		wl.client_post_no_memory(client)
		return
	}
	s := new(Session)
	s.resource, s.stream = res, stream
	wl.resource_set_implementation(res, &session_impl, s, session_destroyed)
	append(&sessions, s)
	if stream == nil {
		wl.ext_image_copy_capture_session_v1_send_stopped(res)
		return
	}
	stream_touch(stream)
	session_send_constraints(s)
}

@(private = "file")
session_send_constraints :: proc(s: ^Session) {
	size := stream_size(s.stream)
	wl.ext_image_copy_capture_session_v1_send_buffer_size(s.resource, u32(max(size.x, 1)), u32(max(size.y, 1)))
	wl.ext_image_copy_capture_session_v1_send_shm_format(s.resource, SCREENCOPY_FORMAT)
	if mods := dmabuf_capture_modifiers(); len(mods) > 0 {
		dev := makedev(r.render_node[0], r.render_node[1])
		dev_array := wl.Array{size = size_of(dev), alloc = size_of(dev), data = &dev}
		wl.ext_image_copy_capture_session_v1_send_dmabuf_device(s.resource, &dev_array)
		mod_array := wl.Array{size = uint(len(mods) * 8), alloc = uint(len(mods) * 8), data = raw_data(mods)}
		wl.ext_image_copy_capture_session_v1_send_dmabuf_format(s.resource, DRM_FORMAT_XRGB8888, &mod_array)
	}
	wl.ext_image_copy_capture_session_v1_send_done(s.resource)
}

@(private = "file")
session_destroyed :: proc "c" (resource: ^wl.Resource) {
	context = base.g_context
	s := (^Session)(wl.resource_get_user_data(resource))
	if s.frame != nil do s.frame.session = nil
	if s.stream != nil do stream_release(s.stream)
	for x, i in sessions do if x == s { ordered_remove(&sessions, i); break }
	free(s)
}

// The session can produce no more frames: tell its client, and fail a waiting frame.
@(private = "file")
session_stop :: proc(s: ^Session) {
	if s.stream == nil do return
	if f := s.frame; f != nil && f.state == .Queued do frame_fail(f, .Stopped)
	stream_release(s.stream)
	s.stream = nil
	wl.ext_image_copy_capture_session_v1_send_stopped(s.resource)
}

@(private = "file")
frame_impl := wl.Ext_Image_Copy_Capture_Frame_V1_Requests {
	destroy = req_destroy,
	attach_buffer = proc "c" (client: ^wl.Client, resource: ^wl.Resource, buffer: ^wl.Resource) {
		context = base.g_context
		f := (^Copy_Frame)(wl.resource_get_user_data(resource))
		if f.state != .New {
			wl.post_error(resource, u32(wl.Ext_Image_Copy_Capture_Frame_V1_Error.Already_Captured), "capture was already requested")
			return
		}
		frame_detach(f)
		f.buffer = buffer
		f.dma = dmabuf_buffer_get(buffer) != nil
		f.buffer_gone.notify = proc "c" (listener: ^wl.Listener, data: rawptr) {
			f := container_of(listener, Copy_Frame, "buffer_gone")
			wl.listener_detach(&f.buffer_gone)
			f.buffer = nil
		}
		wl.resource_add_destroy_listener(buffer, &f.buffer_gone)
	},
	damage_buffer = proc "c" (client: ^wl.Client, resource: ^wl.Resource, x, y, width, height: i32) {
		if x < 0 || y < 0 || width <= 0 || height <= 0 {
			wl.post_error(resource, u32(wl.Ext_Image_Copy_Capture_Frame_V1_Error.Invalid_Buffer_Damage), "invalid buffer damage")
		}
		// (the whole picture is copied every time)
	},
	capture = proc "c" (client: ^wl.Client, resource: ^wl.Resource) {
		context = base.g_context
		f := (^Copy_Frame)(wl.resource_get_user_data(resource))
		if f.state != .New {
			wl.post_error(resource, u32(wl.Ext_Image_Copy_Capture_Frame_V1_Error.Already_Captured), "capture was already requested")
			return
		}
		if f.buffer == nil {
			wl.post_error(resource, u32(wl.Ext_Image_Copy_Capture_Frame_V1_Error.No_Buffer), "no buffer attached")
			return
		}
		f.state = .Queued
		s := f.session
		if s == nil || s.stream == nil {
			frame_fail(f, .Stopped)
			return
		}
		if !buffer_fits(f.buffer, s.stream) {
			frame_fail(f, .Buffer_Constraints)
			return
		}
		stream_touch(s.stream, shm = !f.dma)
		// a frame this session has not had yet, now: from host memory, or for a dma-buf,
		// copied on the GPU from the one kept there (else the next frame drawn)
		if f.dma {
			s.dma_until = time_ns() + 1_000_000_000
			dma_from_kept(f)
			return
		}
		if slot, ok := stream_fresh(s.stream, s.last_seq); ok do frame_fill(f, slot)
	},
}

// A writable XRGB8888 wl_shm buffer of the stream's current size, or an XRGB8888 dma-buf
// of that size with a modifier WC can copy into.
@(private = "file")
buffer_fits :: proc(buffer: ^wl.Resource, stream: ^Stream) -> bool {
	size := stream_size(stream)
	if d := dmabuf_buffer_get(buffer); d != nil {
		if d.width != size.x || d.height != size.y do return false
		_, ok := dmabuf_capture_image(d)
		return ok
	}
	b := wl.shmem_buffer_get(buffer)
	return b != nil && wl.shmem_buffer_get_format(b) == SCREENCOPY_FORMAT &&
		wl.shmem_buffer_get_width(b) == size.x && wl.shmem_buffer_get_height(b) == size.y &&
		wl.shmem_buffer_get_stride(b) >= size.x * 4 && wl.shmem_buffer_writable(b)
}

@(private = "file")
frame_detach :: proc(f: ^Copy_Frame) {
	if f.buffer != nil do wl.listener_detach(&f.buffer_gone)
	f.buffer = nil
}

@(private = "file")
frame_destroyed :: proc "c" (resource: ^wl.Resource) {
	context = base.g_context
	f := (^Copy_Frame)(wl.resource_get_user_data(resource))
	if f.state == .Copying do copying -= 1 // (the copy runs on; its buffer outlives it)
	frame_detach(f)
	if f.session != nil do f.session.frame = nil
	free(f)
}

@(private = "file")
frame_fail :: proc(f: ^Copy_Frame, reason: wl.Ext_Image_Copy_Capture_Frame_V1_Failure_Reason) {
	if f.state == .Copying do copying -= 1
	f.state = .Done
	frame_detach(f)
	wl.ext_image_copy_capture_frame_v1_send_failed(f.resource, u32(reason))
}

// Fills a queued frame's buffer from its stream's slot `slot` and tells the client.
@(private = "file")
frame_fill :: proc(f: ^Copy_Frame, slot: int) {
	s := f.session
	size := stream_size(s.stream)
	if !stream_copy(s.stream, slot, f.buffer, {0, 0, size.x, size.y}) {
		// the frame is of another size than the buffer (the window was just resized): the
		// next one will fit, unless the buffer does not
		if f.buffer != nil && buffer_fits(f.buffer, s.stream) do return
		frame_fail(f, .Buffer_Constraints)
		return
	}
	s.last_seq = s.stream.latest_seq
	frame_ready(f, size)
}

// Tells the client its buffer holds the frame.
@(private = "file")
frame_ready :: proc(f: ^Copy_Frame, size: [2]i32) {
	if f.state == .Copying do copying -= 1
	f.state = .Done
	frame_detach(f)
	ts, _ := linux.clock_gettime(.MONOTONIC)
	sec := u64(ts.time_sec)
	wl.ext_image_copy_capture_frame_v1_send_transform(f.resource, u32(wl.Wl_Output_Transform.Normal))
	wl.ext_image_copy_capture_frame_v1_send_damage(f.resource, 0, 0, size.x, size.y)
	wl.ext_image_copy_capture_frame_v1_send_presentation_time(f.resource, u32(sec >> 32), u32(sec), u32(ts.time_nsec))
	wl.ext_image_copy_capture_frame_v1_send_ready(f.resource)
}

// ---------------------------------------------------------------------------- the manager

@(private = "file")
cursor_session_impl := wl.Ext_Image_Copy_Capture_Cursor_Session_V1_Requests {
	destroy = req_destroy,
	// WC draws the pointer into its frames itself; there is no cursor image of its own to
	// capture, so this session is stopped from the start
	get_capture_session = proc "c" (client: ^wl.Client, resource: ^wl.Resource, id: u32) {
		context = base.g_context
		session_create(client, wl.resource_get_version(resource), id, nil)
	},
}

@(private = "file")
manager_impl := wl.Ext_Image_Copy_Capture_Manager_V1_Requests {
	create_session = proc "c" (client: ^wl.Client, resource: ^wl.Resource, session: u32, source: ^wl.Resource, options: u32) {
		context = base.g_context
		if options & ~u32(wl.Ext_Image_Copy_Capture_Manager_V1_Options.Paint_Cursors) != 0 {
			wl.post_error(resource, u32(wl.Ext_Image_Copy_Capture_Manager_V1_Error.Invalid_Option), "unknown option")
			return
		}
		src := (^Source)(wl.resource_get_user_data(source))
		stream: ^Stream
		if src.output {
			stream = stream_output()
		} else if window_is_mapped(src.window) {
			stream = stream_window_acquire(src.window)
		}
		session_create(client, wl.resource_get_version(resource), session, stream)
	},
	create_pointer_cursor_session = proc "c" (client: ^wl.Client, resource: ^wl.Resource, session: u32, source: ^wl.Resource, pointer: ^wl.Resource) {
		context = base.g_context
		res := wl.resource_create(client, &wl.ext_image_copy_capture_cursor_session_v1_interface, wl.resource_get_version(resource), session)
		if res == nil { wl.client_post_no_memory(client); return }
		wl.resource_set_implementation(res, &cursor_session_impl, nil, nil)
	},
	destroy = req_destroy,
}

@(private = "file")
bind_manager :: proc "c" (client: ^wl.Client, data: rawptr, version: u32, id: u32) {
	res := wl.resource_create(client, &wl.ext_image_copy_capture_manager_v1_interface, i32(version), id)
	if res == nil { wl.client_post_no_memory(client); return }
	wl.resource_set_implementation(res, &manager_impl, nil, nil)
}

@(private = "file")
bind_output_sources :: proc "c" (client: ^wl.Client, data: rawptr, version: u32, id: u32) {
	res := wl.resource_create(client, &wl.ext_output_image_capture_source_manager_v1_interface, i32(version), id)
	if res == nil { wl.client_post_no_memory(client); return }
	wl.resource_set_implementation(res, &output_source_manager_impl, nil, nil)
}

@(private = "file")
bind_toplevel_sources :: proc "c" (client: ^wl.Client, data: rawptr, version: u32, id: u32) {
	res := wl.resource_create(client, &wl.ext_foreign_toplevel_image_capture_source_manager_v1_interface, i32(version), id)
	if res == nil { wl.client_post_no_memory(client); return }
	wl.resource_set_implementation(res, &toplevel_source_manager_impl, nil, nil)
}

image_copy_init :: proc() {
	wl.global_create(comp.display, &wl.ext_foreign_toplevel_list_v1_interface, 1, nil, bind_list)
	wl.global_create(comp.display, &wl.ext_output_image_capture_source_manager_v1_interface, 1, nil, bind_output_sources)
	wl.global_create(comp.display, &wl.ext_foreign_toplevel_image_capture_source_manager_v1_interface, 1, nil, bind_toplevel_sources)
	wl.global_create(comp.display, &wl.ext_image_copy_capture_manager_v1_interface, 1, nil, bind_manager)
}

image_copy_shutdown :: proc() {
	for l in listed {
		delete(l.handles)
		delete(l.identifier)
		free(l)
	}
	delete(listed)
	delete(lists)
	delete(sessions)
}

// ---------------------------------------------------------------------------- from the streams

// Does a frame of `s` wait to be filled: one in shared memory (`dma` false), or one in a
// dma-buf (true)?
image_copy_waiting :: proc(stream: ^Stream, dma: bool) -> bool {
	for s in sessions do if s.stream == stream && s.frame != nil && s.frame.state == .Queued && s.frame.dma == dma do return true
	return false
}

// Slot `slot` holds a new frame of `stream`: the sessions waiting for one in shared memory
// get it.
image_copy_finished :: proc(stream: ^Stream, slot: int) {
	for s in sessions {
		if s.stream != stream || s.frame == nil || s.frame.state != .Queued || s.frame.dma || s.last_seq >= stream.latest_seq do continue
		frame_fill(s.frame, slot)
	}
}

// A dma-buf frame asking: if the stream's newest frame kept on the GPU is recent and new to
// this session, it is copied into the buffer now, in a submission of its own.
@(private = "file")
dma_from_kept :: proc(f: ^Copy_Frame) {
	s := f.session
	st := s.stream
	if st.gpu_last.image == 0 || st.gpu_seq <= s.last_gpu || time_ns() - st.gpu_ns > 50_000_000 do return
	d := dmabuf_buffer_get(f.buffer)
	if d == nil || u32(d.width) != st.gpu_last.width || u32(d.height) != st.gpu_last.height do return
	img, ok := dmabuf_capture_image(d)
	if !ok do return
	done_at, sent := dmabuf_submit_capture(st.gpu_last.image, img.image, {st.gpu_last.width, st.gpu_last.height})
	if !sent do return
	s.last_gpu = st.gpu_seq
	f.state, f.done_at = .Copying, done_at
	copying += 1
}

// Does a session on `stream` bring dma-bufs (lately)? Its newest frame is then kept on the
// GPU.
image_copy_dma_active :: proc(stream: ^Stream) -> bool {
	now := time_ns()
	for s in sessions do if s.stream == stream && now < s.dma_until do return true
	return false
}

// Records, in this frame's command buffer, copies of `src` (`stream`'s picture, `size`
// pixels, in TRANSFER_SRC_OPTIMAL) into every dma-buf waiting for a frame of it. Each is
// ready once this frame's submission is done (image_copy_poll).
image_copy_record_dma :: proc(cmd: vk.CommandBuffer, stream: ^Stream, src: vk.Image, size: [2]u32) {
	_, submitted := renderer_progress()
	for s in sessions {
		f := s.frame
		if s.stream != stream || f == nil || f.state != .Queued || !f.dma do continue
		d := dmabuf_buffer_get(f.buffer) if f.buffer != nil else nil
		img: Image
		ok := false
		if d != nil do img, ok = dmabuf_capture_image(d)
		if !ok || d.width != i32(size.x) || d.height != i32(size.y) {
			// the window was resized since it asked: the next frame fits, unless the buffer does not
			if f.buffer == nil || !buffer_fits(f.buffer, stream) do frame_fail(f, .Buffer_Constraints)
			continue
		}
		dmabuf_record_capture(cmd, src, img.image, size)
		f.state, f.done_at = .Copying, submitted + 1 // (this frame is submitted next)
		s.last_gpu = stream.gpu_seq + 1 // (keep_on_gpu keeps this same frame, after this)
		copying += 1
	}
}

// Sends ready for the dma-bufs whose copy the GPU has finished. Cheap: called whenever WC
// handles clients (also every millisecond while it waits for the GPU).
image_copy_poll :: proc() {
	if copying <= 0 do return
	done, _ := renderer_progress()
	for s in sessions {
		f := s.frame
		if f == nil || f.state != .Copying || f.done_at > done do continue
		size := stream_size(s.stream) if s.stream != nil else {}
		frame_ready(f, size)
	}
}

// `stream` (a window) changed size: its sessions are told, and a waiting frame whose buffer
// no longer fits fails (its client brings a new one).
image_copy_resized :: proc(stream: ^Stream) {
	for s in sessions {
		if s.stream != stream do continue
		session_send_constraints(s)
		if f := s.frame; f != nil && f.state == .Queued && (f.buffer == nil || !buffer_fits(f.buffer, stream)) do frame_fail(f, .Buffer_Constraints)
	}
}

// Window `w` is gone: captures of it stop.
@(private = "file")
image_copy_window_gone :: proc(w: Window) {
	for s in sessions do if s.stream != nil && s.stream.window == w && s.stream != stream_output() do session_stop(s)
}
