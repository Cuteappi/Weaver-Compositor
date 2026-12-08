// Surface state and commits.
//
// Requests change a surface's *pending* state; wl_surface.commit applies it atomically.
// Between the two, a committed state can be held back:
//
//   * Synchronized subsurfaces (the default mode) collect their commits in a *cached*
//     state, applied when the parent's state is applied, so parent and children update
//     in the same frame (video players, toolkits drawing decorations in a subsurface).
//   * A state whose new buffer the GPU is still rendering waits in the surface's queue
//     until its fence signals: an eventfd on the client's DRM timeline point (explicit
//     sync) or the dma-buf's own sync_file (implicit sync), both watched by the event
//     loop. So a slow GPU client never stalls the compositor's frames, it just shows its
//     new picture when the picture is ready. States behind a waiting one wait too, so
//     commits apply in order.
package wayland

import "wc:base"

import "core:log"
import "core:sys/linux"
import "packages:wl"

Surface_State :: struct {
	attached:        bool, // the buffer below replaces the content (nil buffer = unmap)
	buffer:          ^wl.Resource,
	buffer_listener: wl.Listener, // clears `buffer` if the wl_buffer dies first
	scale:           i32,         // 0 = unchanged
	input:           Region,      // copied when set: regions may be destroyed before commit
	input_set:       bool,
	input_infinite:  bool,        // set_input_region(NULL): the whole surface
	frames:          [dynamic]^wl.Resource, // frame callbacks
	// wp_viewporter
	vp_set:          bool,
	vp_has_src:      bool,
	vp_has_dst:      bool,
	vp_src:          [4]f32,
	vp_dst:          [2]i32,
	// xdg_surface.set_window_geometry
	geometry:        [4]i32,
	geometry_set:    bool,
	// wp_linux_drm_syncobj_surface_v1
	acquire:         Sync_Point,
	release:         Sync_Point,
	// while queued: readable once the buffer's rendering is done (-1 = ready)
	fence:           linux.Fd,
	waiter:          ^wl.Event_Source,
}

state_set_buffer :: proc(st: ^Surface_State, buffer: ^wl.Resource) {
	wl.listener_detach(&st.buffer_listener)
	st.buffer = buffer
	if buffer != nil {
		st.buffer_listener.notify = state_buffer_destroyed
		wl.resource_add_destroy_listener(buffer, &st.buffer_listener)
	}
}

@(private = "file")
state_buffer_destroyed :: proc "c" (listener: ^wl.Listener, data: rawptr) {
	st := container_of(listener, Surface_State, "buffer_listener")
	wl.listener_detach(&st.buffer_listener)
	st.buffer = nil
}

// Folds `src` (newer) into `dst` and leaves `src` empty. `held` is the buffer the surface
// shows now (still in use, so never released here).
@(private = "file")
state_merge :: proc(dst, src: ^Surface_State, held: ^wl.Resource = nil) {
	if src.attached {
		// dst's buffer was committed but replaced before it was ever shown
		if dst.attached && dst.buffer != nil && dst.buffer != src.buffer && dst.buffer != held {
			wl.wl_buffer_send_release(dst.buffer)
		}
		if dst.release.timeline != nil {
			// ...so we will never read it for that commit: its release point can signal now
			// (also when the new attach is NULL and brings no release point of its own)
			syncobj_signal_with(dst.release.timeline.handle, dst.release.point, -1)
			sync_point_clear(&dst.release)
		}
		dst.attached = true
		state_set_buffer(dst, src.buffer)
		state_set_buffer(src, nil)
	}
	if src.scale > 0 do dst.scale = src.scale
	if src.input_set {
		clear(&dst.input.ops)
		append(&dst.input.ops, ..src.input.ops[:])
		dst.input_set, dst.input_infinite = true, src.input_infinite
	}
	append(&dst.frames, ..src.frames[:])
	clear(&src.frames)
	if src.vp_set {
		dst.vp_set, dst.vp_has_src, dst.vp_has_dst = true, src.vp_has_src, src.vp_has_dst
		dst.vp_src, dst.vp_dst = src.vp_src, src.vp_dst
	}
	if src.geometry_set do dst.geometry, dst.geometry_set = src.geometry, true
	if src.acquire.timeline != nil {
		sync_point_clear(&dst.acquire)
		dst.acquire, src.acquire = src.acquire, {}
	}
	if src.release.timeline != nil {
		sync_point_clear(&dst.release) // signalled above: src attached a buffer
		dst.release, src.release = src.release, {}
	}
	state_clear(src)
}

// Resets a state to "nothing changed", keeping its allocations.
@(private = "file")
state_clear :: proc(st: ^Surface_State) {
	state_set_buffer(st, nil)
	input := st.input
	frames := st.frames
	clear(&input.ops)
	clear(&frames)
	sync_point_clear(&st.acquire)
	sync_point_clear(&st.release)
	if st.waiter != nil do wl.event_source_remove(st.waiter)
	if st.fence >= 0 do linux.close(st.fence)
	st^ = {input = input, frames = frames, fence = -1}
}

// Frees what a state owns. Frame callbacks still in it outlive the surface (the client
// destroys them), so they forget it.
state_destroy :: proc(st: ^Surface_State) {
	for cb in st.frames do wl.resource_set_user_data(cb, nil)
	clear(&st.frames)
	state_clear(st)
	delete(st.input.ops)
	delete(st.frames)
}

// Is the surface a synchronized subsurface, itself or through an ancestor?
surface_synchronized :: proc(s: ^Surface) -> bool {
	for sub := s.subsurface; sub != nil; {
		if sub.sync do return true
		p := sub.parent
		if p == nil do return false
		sub = p.subsurface
	}
	return false
}

// wl_surface.commit
surface_commit :: proc "c" (client: ^wl.Client, resource: ^wl.Resource) {
	context = base.g_context
	s := surface_from(resource)
	if !syncobj_commit_check(s) do return

	st := new(Surface_State)
	st.fence = -1
	state_merge(st, &s.pending)
	if so := s.syncobj; so != nil {
		st.acquire, so.acquire = so.acquire, {}
		st.release, so.release = so.release, {}
	}

	if surface_synchronized(s) {
		// held until the parent's state is applied
		state_merge(&s.cached, st, s.held_buffer)
		s.has_cached = true
		state_destroy(st)
		free(st)
		return
	}
	if s.has_cached {
		// desynchronized since: the cache and this commit apply as a whole
		state_merge(&s.cached, st, s.held_buffer)
		s.has_cached = false
		state_merge(st, &s.cached, s.held_buffer)
	}
	surface_enqueue(s, st)
}

@(private = "file")
surface_enqueue :: proc(s: ^Surface, st: ^Surface_State) {
	if st.attached && st.buffer != nil {
		if b := dmabuf_buffer_get(st.buffer); b != nil do st.fence = buffer_fence(st, b)
	}
	append(&s.queue, st)
	surface_flush_queue(s)
}

// A fd that becomes readable when the client's rendering into `b` is done, or -1 if it
// already is (or cannot be waited for).
@(private = "file")
buffer_fence :: proc(st: ^Surface_State, b: ^Dmabuf_Buffer) -> linux.Fd {
	if st.acquire.timeline != nil {
		h, p := st.acquire.timeline.handle, st.acquire.point
		if syncobj_point_signaled(h, p) do return -1
		fd := syncobj_eventfd(h, p)
		if fd < 0 do log.warnf("cannot wait for timeline point %d: showing the buffer as is", p)
		return fd
	}
	fd := linux.Fd(dmabuf_export_sync_file(b.fd)) // implicit sync
	if fd < 0 do return -1
	pfd := []linux.Poll_Fd{{fd = fd, events = {.IN}}}
	if n, _ := linux.poll(pfd, 0); n > 0 {
		linux.close(fd) // signalled already
		return -1
	}
	return fd
}

// Applies queued states in order, up to the first whose buffer is still being rendered.
@(private = "file")
surface_flush_queue :: proc(s: ^Surface) {
	for len(s.queue) > 0 {
		head := s.queue[0]
		if head.fence >= 0 {
			if head.waiter == nil {
				head.waiter = wl.event_loop_add_fd(comp.loop, i32(head.fence), wl.EVENT_READABLE, fence_signalled, s)
			}
			return
		}
		ordered_remove(&s.queue, 0)
		surface_apply(s, head)
		state_destroy(head)
		free(head)
	}
}

@(private = "file")
fence_signalled :: proc "c" (fd: i32, mask: u32, data: rawptr) -> i32 {
	context = base.g_context
	s := (^Surface)(data)
	head := s.queue[0]
	wl.event_source_remove(head.waiter)
	head.waiter = nil
	linux.close(head.fence)
	head.fence = -1
	surface_flush_queue(s)
	return 0
}

// The heart of a commit: make the state current.
@(private = "file")
surface_apply :: proc(s: ^Surface, st: ^Surface_State) {
	if st.scale > 0 do s.scale = st.scale
	if st.input_set {
		clear(&s.input_region.ops)
		append(&s.input_region.ops, ..st.input.ops[:])
		s.has_input_region = !st.input_infinite
	}
	if st.attached {
		if st.buffer == nil {
			surface_release_held(s)
			s.has_buffer = false
			s.size = {}
		} else {
			surface_import_buffer(s, st.buffer, st)
		}
	}
	if st.vp_set {
		s.vp_has_src, s.vp_src = st.vp_has_src, st.vp_src
		s.vp_has_dst, s.vp_dst = st.vp_has_dst, st.vp_dst
	}
	surface_apply_viewport(s) // size and shown buffer part (wp_viewporter)
	if st.geometry_set && s.xdg != nil {
		s.xdg.geometry = st.geometry
		s.xdg.has_geometry = true
	}
	comp.last_commit_ns = time_ns()

	append(&s.frame_current, ..st.frames[:])
	clear(&st.frames)

	if s.has_buffer && !s.entered_output {
		s.entered_output = true
		for out in comp.outputs {
			if wl.resource_get_client(out) == s.client do wl.wl_surface_send_enter(s.resource, out)
		}
	}

	surface_apply_stack(s)

	// Children: their new positions, and what synchronized ones committed meanwhile.
	for i := 0; i < len(s.children); i += 1 {
		sub := s.children[i]
		if sub.position_set {
			sub.position, sub.position_set = sub.pending_position, false
		}
		c := sub.surface
		if c == nil || !c.has_cached do continue
		cst := new(Surface_State)
		cst.fence = -1
		state_merge(cst, &c.cached)
		c.has_cached = false
		surface_enqueue(c, cst)
	}

	if s.xdg != nil do xdg_surface_commit(s.xdg)
	if s.role == .Layer do layer_surface_commit(s)
}

// The surface is going away: everything it had pending, cached or queued goes too.
surface_states_destroy :: proc(s: ^Surface) {
	state_destroy(&s.pending)
	state_destroy(&s.cached)
	for st in s.queue {
		state_destroy(st)
		free(st)
	}
	delete(s.queue)
}

// A frame callback is being destroyed: forget it wherever the surface keeps it.
surface_forget_callback :: proc(s: ^Surface, cb: ^wl.Resource) {
	forget :: proc(list: ^[dynamic]^wl.Resource, cb: ^wl.Resource) {
		for x, i in list {
			if x == cb { ordered_remove(list, i); return }
		}
	}
	forget(&s.pending.frames, cb)
	forget(&s.cached.frames, cb)
	forget(&s.frame_current, cb)
	for st in s.queue do forget(&st.frames, cb)
}
