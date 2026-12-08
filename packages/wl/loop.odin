// The server's event loop: one epoll set for the listening socket, every client socket,
// and any extra file descriptors the compositor adds.
package wl

import "core:c"
import "core:sys/linux"

EVENT_READABLE :: 0x01
EVENT_WRITABLE :: 0x02
EVENT_HANGUP   :: 0x04
EVENT_ERROR    :: 0x08

Event_Loop_Fd_Proc :: #type proc "c" (fd: c.int, mask: u32, data: rawptr) -> c.int

Event_Loop :: struct {
	epfd:    linux.Fd,
	removed: [dynamic]^Event_Source, // freed after the current dispatch
}

Event_Source :: struct {
	loop:    ^Event_Loop,
	fd:      linux.Fd,
	handler: proc(src: ^Event_Source, mask: u32), // library sources
	c_func:  Event_Loop_Fd_Proc,                  // sources added through event_loop_add_fd
	data:    rawptr,
	removed: bool,
}

event_loop_create :: proc() -> ^Event_Loop {
	l := new(Event_Loop)
	fd, _ := linux.epoll_create1({.FDCLOEXEC})
	l.epfd = fd
	return l
}

event_loop_destroy :: proc(l: ^Event_Loop) {
	free_removed(l)
	delete(l.removed)
	linux.close(l.epfd)
	free(l)
}

event_loop_get_fd :: proc(l: ^Event_Loop) -> c.int { return c.int(l.epfd) }

@(private = "file")
epoll_mask :: proc(mask: u32) -> linux.EPoll_Event_Set {
	set: linux.EPoll_Event_Set
	if mask & EVENT_READABLE != 0 do set += {.IN}
	if mask & EVENT_WRITABLE != 0 do set += {.OUT}
	return set
}

@(private)
loop_add :: proc(l: ^Event_Loop, fd: linux.Fd, mask: u32, handler: proc(src: ^Event_Source, mask: u32), data: rawptr) -> ^Event_Source {
	src := new(Event_Source)
	src^ = {loop = l, fd = fd, handler = handler, data = data}
	ev := linux.EPoll_Event{events = epoll_mask(mask), data = {ptr = src}}
	if linux.epoll_ctl(l.epfd, .ADD, fd, &ev) != .NONE {
		free(src)
		return nil
	}
	return src
}

@(private)
loop_update :: proc(src: ^Event_Source, mask: u32) {
	ev := linux.EPoll_Event{events = epoll_mask(mask), data = {ptr = src}}
	linux.epoll_ctl(src.loop.epfd, .MOD, src.fd, &ev)
}

// A file descriptor watched by the loop, calling a C-convention handler.
event_loop_add_fd :: proc(l: ^Event_Loop, fd: c.int, mask: u32, func: Event_Loop_Fd_Proc, data: rawptr) -> ^Event_Source {
	src := loop_add(l, linux.Fd(fd), mask, nil, data)
	if src != nil do src.c_func = func
	return src
}

event_source_remove :: proc(src: ^Event_Source) -> c.int {
	if src == nil || src.removed do return 0
	src.removed = true
	linux.epoll_ctl(src.loop.epfd, .DEL, src.fd, nil)
	append(&src.loop.removed, src)
	return 0
}

@(private = "file")
free_removed :: proc(l: ^Event_Loop) {
	for src in l.removed do free(src)
	clear(&l.removed)
}

// Waits up to `timeout` ms (0 = poll, -1 = forever) and runs the handlers of ready fds.
event_loop_dispatch :: proc(l: ^Event_Loop, timeout: c.int) -> c.int {
	events: [32]linux.EPoll_Event
	n, err := linux.epoll_wait(l.epfd, &events[0], len(events), i32(timeout))
	if err != .NONE && err != .EINTR do return -1
	for i in 0 ..< int(max(n, 0)) {
		src := (^Event_Source)(events[i].data.ptr)
		if src == nil || src.removed do continue
		mask: u32
		if .IN in events[i].events do mask |= EVENT_READABLE
		if .OUT in events[i].events do mask |= EVENT_WRITABLE
		if .HUP in events[i].events do mask |= EVENT_HANGUP
		if .ERR in events[i].events do mask |= EVENT_ERROR
		if src.handler != nil {
			src.handler(src, mask)
		} else if src.c_func != nil {
			src.c_func(c.int(src.fd), mask, src.data)
		}
	}
	free_removed(l)
	return 0
}
