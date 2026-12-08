// Clients: accepting connections, reading their messages (and the file descriptors passed
// with them), parsing each request against its signature, and dispatching it to the
// resource's implementation.
package wl

import "core:c"
import "core:fmt"
import "core:mem"
import "core:sys/linux"

// ---------------------------------------------------------------------------- clients

@(private = "file")
display_impl := Wl_Display_Requests {
	sync = proc "c" (client: ^Client, resource: ^Resource, callback: u32) {
		context = lib_context
		cb := resource_create(client, &wl_callback_interface, 1, callback)
		if cb == nil do return
		wl_callback_send_done(cb, client.display.serial)
		resource_destroy(cb)
	},
	get_registry = proc "c" (client: ^Client, resource: ^Resource, id: u32) {
		context = lib_context
		reg := resource_create(client, &wl_registry_interface, 1, id)
		if reg == nil do return
		resource_set_implementation(reg, &registry_impl, nil, proc "c" (r: ^Resource) {
			context = lib_context
			cl := r.client
			for x, i in cl.registries {
				if x == r {
					unordered_remove(&cl.registries, i)
					break
				}
			}
		})
		append(&client.registries, reg)
		for g in client.display.globals do wl_registry_send_global(reg, g.name, g.interface.name, u32(g.version))
	},
}

@(private = "file")
registry_impl := Wl_Registry_Requests {
	bind = proc "c" (client: ^Client, resource: ^Resource, name: u32, interface_name: cstring, version: u32, id: u32) {
		context = lib_context
		for g in client.display.globals {
			if g.name != name do continue
			if string(g.interface.name) != string(interface_name) {
				post_error(resource, u32(Wl_Display_Error.Invalid_Object), fmt.ctprintf("invalid interface for global %d: have %s, wanted %s", name, interface_name, g.interface.name))
				return
			}
			if version == 0 || version > u32(g.version) {
				post_error(resource, u32(Wl_Display_Error.Invalid_Object), fmt.ctprintf("invalid version for global %s (%d): have %d, wanted %d", interface_name, name, g.version, version))
				return
			}
			g.bind(client, g.data, version, id)
			return
		}
		if iface, gone := client.display.removed_globals[name]; gone && string(iface.name) == string(interface_name) {
			resource_create(client, iface, c.int(version), id) // inert: no implementation
			return
		}
		post_error(resource, u32(Wl_Display_Error.Invalid_Object), fmt.ctprintf("invalid global %s (%d)", interface_name, name))
	},
}

@(private)
client_create :: proc(d: ^Display, fd: linux.Fd) -> ^Client {
	cl := new(Client)
	cl.display = d
	cl.fd = fd
	cl.next_server_id = SERVER_ID_START
	cl.pid = -1
	cred: struct {
		pid:      i32,
		uid, gid: u32,
	}
	// The raw syscall: Odin's getsockopt_base passes size_of(the pointer) = 8 as the buffer
	// length, so the kernel would fill in only pid and uid (12 bytes are needed).
	cred_len := u32(size_of(cred))
	if linux.syscall(linux.SYS_getsockopt, fd, 1 /* SOL_SOCKET */, 17 /* SO_PEERCRED */, &cred, &cred_len) == 0 {
		cl.pid, cl.uid, cl.gid = cred.pid, cred.uid, cred.gid
	}
	cl.source = loop_add(d.loop, fd, EVENT_READABLE, client_event, cl)
	append(&d.clients, cl)
	cl.display_res = resource_create(cl, &wl_display_interface, 1, 1)
	resource_set_implementation(cl.display_res, &display_impl, nil, nil)
	return cl
}

// Is the client going away (disconnected, or killed by a protocol error)? Destroy handlers
// use it to skip protocol errors about teardown order, which is arbitrary then.
client_is_dying :: proc "contextless" (cl: ^Client) -> bool {
	return cl == nil || cl.dead || cl.destroying
}

client_get_credentials :: proc(client: ^Client, pid: ^c.int, uid: ^u32, gid: ^u32) {
	if pid != nil do pid^ = client.pid
	if uid != nil do uid^ = client.uid
	if gid != nil do gid^ = client.gid
}

@(private = "file")
client_event :: proc(src: ^Event_Source, mask: u32) {
	cl := (^Client)(src.data)
	if mask & EVENT_WRITABLE != 0 {
		client_flush(cl)
	}
	if mask & EVENT_READABLE != 0 {
		client_read(cl)
	} else if mask & (EVENT_HANGUP | EVENT_ERROR) != 0 {
		cl.dead = true
	}
	reap_dead(cl.display)
}

@(private)
reap_dead :: proc(d: ^Display) {
	for i := len(d.clients) - 1; i >= 0; i -= 1 {
		if i < len(d.clients) && d.clients[i].dead {
			client_flush(d.clients[i]) // a protocol error should still reach the client
			client_destroy(d.clients[i])
		}
	}
}

// Reads everything the client sent (bytes and passed fds) and dispatches complete messages.
@(private = "file")
client_read :: proc(cl: ^Client) {
	buf: [8192]u8
	CMSG_SPACE :: 16 + 4 * 32
	cmsg_words: [CMSG_SPACE / 8]u64 // 8-byte aligned, as cmsghdr requires
	cmsg_buf := mem.slice_to_bytes(cmsg_words[:])
	// A bounded number of reads per wakeup: a client writing as fast as we read cannot
	// hold the loop (epoll is level-triggered, so the rest is read on the next turn).
	for reads := 0; !cl.dead && reads < MAX_READS; reads += 1 {
		iov := [1]linux.IO_Vec{{base = &buf[0], len = len(buf)}}
		hdr := linux.Msg_Hdr{iov = iov[:], control = cmsg_buf}
		n, err := linux.recvmsg(cl.fd, &hdr, {.CMSG_CLOEXEC, .DONTWAIT})
		if err == .EAGAIN do break
		if err == .EINTR do continue
		if err != .NONE || n == 0 {
			cl.dead = true
			break
		}
		if .CTRUNC in hdr.flags {
			// fds were dropped by the kernel: the client's later messages would get the wrong ones
			post_error(cl.display_res, u32(Wl_Display_Error.Implementation), "too many file descriptors in one message")
		}
		// fds arrive as SCM_RIGHTS control messages (cmsghdr: len u64, level i32, type i32)
		ctl := hdr.control
		for off := 0; off + 16 <= len(ctl); {
			clen := int((^u64)(&ctl[off])^)
			level := (^i32)(&ctl[off + 8])^
			typ := (^i32)(&ctl[off + 12])^
			if clen < 16 || off + clen > len(ctl) do break
			if level == 1 && typ == 1 { // SOL_SOCKET, SCM_RIGHTS
				count := (clen - 16) / 4
				for k in 0 ..< count {
					fd := linux.Fd((^i32)(&ctl[off + 16 + 4 * k])^)
					if len(cl.in_fds) >= MAX_FDS_IN {
						// fds no message has asked for yet pile up: a client hoarding them
						// could exhaust ours
						linux.close(fd)
						post_error(cl.display_res, u32(Wl_Display_Error.Implementation), "too many unclaimed file descriptors")
						continue
					}
					append(&cl.in_fds, fd)
				}
			}
			off += (clen + 7) &~ 7
		}
		append(&cl.in_data, ..buf[:n])
	}
	consumed := 0
	for !cl.dead && len(cl.in_data) - consumed >= 8 {
		p := cl.in_data[consumed:]
		id := (^u32)(&p[0])^
		word := (^u32)(&p[4])^
		size := int(word >> 16)
		if size < 8 || size % 4 != 0 || size > MAX_MESSAGE {
			post_error(cl.display_res, u32(Wl_Display_Error.Invalid_Method), "invalid message size")
			break
		}
		if len(p) < size do break
		dispatch_message(cl, id, word & 0xffff, p[8:size])
		consumed += size
	}
	if consumed > 0 {
		remaining := len(cl.in_data) - consumed
		copy(cl.in_data[:remaining], cl.in_data[consumed:])
		resize(&cl.in_data, remaining)
	}
}

// Closes an fd a request carried when no handler takes it (used by generated dispatchers).
close_fd :: proc(fd: i32) {
	linux.close(linux.Fd(fd))
}

@(private = "file")
pop_fd :: proc(cl: ^Client) -> (linux.Fd, bool) {
	if len(cl.in_fds) == 0 do return -1, false
	fd := cl.in_fds[0]
	ordered_remove(&cl.in_fds, 0)
	return fd, true
}

// Signature parsing: the "since" version prefix, then per argument an optional '?' and a
// type char. Returns the chars and the per-arg nullability.
@(private = "file")
Sig :: struct {
	since:    i32,
	types:    [MAX_ARGS]u8,
	nullable: [MAX_ARGS]bool,
	count:    int,
}

@(private)
parse_signature :: proc(s: cstring) -> (sig: Sig) {
	str := string(s)
	i := 0
	for i < len(str) && str[i] >= '0' && str[i] <= '9' {
		sig.since = sig.since * 10 + i32(str[i] - '0')
		i += 1
	}
	if sig.since == 0 do sig.since = 1
	null := false
	for ; i < len(str) && sig.count < MAX_ARGS; i += 1 {
		if str[i] == '?' {
			null = true
			continue
		}
		sig.types[sig.count] = str[i]
		sig.nullable[sig.count] = null
		sig.count += 1
		null = false
	}
	return
}

@(private = "file")
dispatch_message :: proc(cl: ^Client, id: u32, opcode: u32, body: []u8) {
	r := cl.objects[id]
	if r == nil {
		// A request to an object we destroyed but the client has not heard of yet: drop it
		// (its fds too). Anything else is a protocol error.
		if iface, zombie := cl.zombies[id]; zombie {
			if opcode < u32(iface.method_count) {
				sig := parse_signature(iface.methods[opcode].signature)
				for k in 0 ..< sig.count do if sig.types[k] == 'h' {
					if fd, ok := pop_fd(cl); ok do linux.close(fd)
				}
			}
			return
		}
		post_error(cl.display_res, u32(Wl_Display_Error.Invalid_Object), fmt.ctprintf("invalid object %d", id))
		return
	}
	iface := r.interface
	if opcode >= u32(iface.method_count) {
		post_error(cl.display_res, u32(Wl_Display_Error.Invalid_Method), fmt.ctprintf("invalid method %d, object %s#%d", opcode, iface.name, id))
		return
	}
	msg := &iface.methods[opcode]
	sig := parse_signature(msg.signature)
	if r.version < sig.since {
		post_error(cl.display_res, u32(Wl_Display_Error.Invalid_Method), fmt.ctprintf("invalid method %d (since %d < %d), object %s#%d", opcode, r.version, sig.since, iface.name, id))
		return
	}

	args: [MAX_ARGS]Argument
	arrays: [MAX_ARGS]Array
	taken_fds: [MAX_ARGS]linux.Fd
	nfds := 0
	pos := 0
	handed_over := false
	// fds taken for a message that is never dispatched are ours to close
	defer if !handed_over do for f in taken_fds[:nfds] do linux.close(f)
	fail :: proc(cl: ^Client, iface: ^Interface, id: u32, msg: ^Message, what: string) {
		post_error(cl.display_res, u32(Wl_Display_Error.Invalid_Method), fmt.ctprintf("%s@%d.%s: %s", iface.name, id, msg.name, what))
	}
	read_u32 :: proc(body: []u8, pos: ^int) -> (u32, bool) {
		if pos^ + 4 > len(body) do return 0, false
		v := (^u32)(&body[pos^])^
		pos^ += 4
		return v, true
	}
	for k in 0 ..< sig.count {
		t := sig.types[k]
		switch t {
		case 'i', 'u', 'f':
			v, ok := read_u32(body, &pos)
			if !ok { fail(cl, iface, id, msg, "message too short"); return }
			args[k].u = v
		case 's':
			n, ok := read_u32(body, &pos)
			if !ok { fail(cl, iface, id, msg, "message too short"); return }
			if n == 0 {
				if !sig.nullable[k] { fail(cl, iface, id, msg, "null string"); return }
				args[k].s = nil
				continue
			}
			padded := (int(n) + 3) &~ 3
			if pos + padded > len(body) || body[pos + int(n) - 1] != 0 { fail(cl, iface, id, msg, "malformed string"); return }
			args[k].s = cstring(&body[pos])
			pos += padded
		case 'o':
			oid, ok := read_u32(body, &pos)
			if !ok { fail(cl, iface, id, msg, "message too short"); return }
			if oid == 0 {
				if !sig.nullable[k] { fail(cl, iface, id, msg, "null object"); return }
				args[k].o = nil
				continue
			}
			obj := cl.objects[oid]
			if obj == nil {
				// An object that was destroyed: as null where null is allowed. Otherwise it is
				// an error, never a nil handlers would have to expect.
				if _, zombie := cl.zombies[oid]; zombie && sig.nullable[k] {
					args[k].o = nil
					continue
				}
				fail(cl, iface, id, msg, fmt.tprintf("unknown object %d", oid))
				return
			}
			want := msg.types[k] if msg.types != nil else nil
			if want != nil && string(want.name) != string(obj.interface.name) {
				fail(cl, iface, id, msg, fmt.tprintf("object %d is a %s, not a %s", oid, obj.interface.name, want.name))
				return
			}
			args[k].o = (^Object)(obj)
		case 'n':
			nid, ok := read_u32(body, &pos)
			if !ok { fail(cl, iface, id, msg, "message too short"); return }
			if nid == 0 || nid >= SERVER_ID_START || nid in cl.objects {
				post_error(cl.display_res, u32(Wl_Display_Error.Invalid_Object), fmt.ctprintf("invalid new id %d", nid))
				return
			}
			args[k].n = nid
		case 'a':
			n, ok := read_u32(body, &pos)
			if !ok { fail(cl, iface, id, msg, "message too short"); return }
			padded := (int(n) + 3) &~ 3
			if pos + padded > len(body) { fail(cl, iface, id, msg, "malformed array"); return }
			arrays[k] = {size = c.size_t(n), alloc = c.size_t(n), data = &body[pos] if n > 0 else nil}
			args[k].a = &arrays[k]
			pos += padded
		case 'h':
			fd, ok := pop_fd(cl)
			if !ok { fail(cl, iface, id, msg, "missing file descriptor"); return }
			args[k].h = i32(fd)
			taken_fds[nfds] = fd
			nfds += 1
		case:
			fail(cl, iface, id, msg, "bad signature")
			return
		}
	}

	if iface.dispatch == nil || r.impl == nil do return // nobody to hand them to
	handed_over = true
	iface.dispatch(r.impl, cl, r, opcode, args[:sig.count])
}
