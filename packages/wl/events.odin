// Events: marshalling a resource's event into the client's output buffer, and flushing it.
package wl

import "core:log"
import "core:mem"
import "core:sys/linux"

// ---------------------------------------------------------------------------- events

// Marshals an event into the client's output buffer (sent by client_flush).
resource_post_event_array :: proc "contextless" (r: ^Resource, opcode: u32, args: [^]Argument) {
	context = lib_context
	if r == nil || r.client == nil || r.client.dead || r.client.destroying do return
	cl := r.client
	iface := r.interface
	if opcode >= u32(iface.event_count) do return
	msg := &iface.events[opcode]
	sig := parse_signature(msg.signature)

	buf: [MAX_MESSAGE]u8
	pos := 8
	ok := true
	fds: [MAX_ARGS]linux.Fd
	nfds := 0
	put :: proc(buf: []u8, pos: ^int, v: u32) -> bool {
		if pos^ + 4 > len(buf) do return false
		(^u32)(&buf[pos^])^ = v
		pos^ += 4
		return true
	}
	for k in 0 ..< sig.count {
		a := args[k]
		switch sig.types[k] {
		case 'i', 'u', 'f':
			ok &= put(buf[:], &pos, a.u)
		case 's':
			if a.s == nil {
				ok &= put(buf[:], &pos, 0)
				continue
			}
			str := string(a.s)
			n := len(str) + 1
			ok &= put(buf[:], &pos, u32(n))
			padded := (n + 3) &~ 3
			if !ok || pos + padded > len(buf) { ok = false; break }
			copy(buf[pos:], str)
			for j in pos + len(str) ..< pos + padded do buf[j] = 0
			pos += padded
		case 'o', 'n':
			obj := (^Resource)(a.o)
			ok &= put(buf[:], &pos, obj.id if obj != nil else 0)
		case 'a':
			arr := a.a
			n := int(arr.size) if arr != nil else 0
			ok &= put(buf[:], &pos, u32(n))
			padded := (n + 3) &~ 3
			if !ok || pos + padded > len(buf) { ok = false; break }
			if n > 0 do copy(buf[pos:pos + n], ([^]u8)(arr.data)[:n])
			for j in pos + n ..< pos + padded do buf[j] = 0
			pos += padded
		case 'h':
			// close-on-exec: a program the compositor starts must not inherit it
			fd, err := linux.fcntl(linux.Fd(a.h), linux.F_DUPFD_CLOEXEC, 0)
			if err != .NONE {
				// sending the event without its fd would shift every later fd by one
				log.errorf("wl: cannot duplicate an fd for %s.%s: %v; disconnecting the client", iface.name, msg.name, err)
				ok = false
				cl.dead = true
				break
			}
			fds[nfds] = fd
			nfds += 1
		}
	}
	if !ok {
		for f in fds[:nfds] do linux.close(f)
		if !cl.dead do log.errorf("wl: event %s.%s does not fit in %d bytes; dropped", iface.name, msg.name, MAX_MESSAGE)
		return
	}
	(^u32)(&buf[0])^ = r.id
	(^u32)(&buf[4])^ = u32(pos) << 16 | opcode
	if nfds > 0 {
		append(&cl.out_fd_msgs, Fd_Message{start = len(cl.out_data), count = nfds})
		append(&cl.out_fds, ..fds[:nfds])
	}
	append(&cl.out_data, ..buf[:pos])
	if len(cl.out_data) > 64 * 1024 do client_flush(cl)
	if len(cl.out_data) > MAX_OUT_BUFFER {
		log.warnf("wl: client %d is not reading its events (%d bytes queued); disconnecting it", cl.pid, len(cl.out_data))
		cl.dead = true
	}
}

// Sends what is buffered; whatever the socket cannot take now waits for EPOLLOUT.
//
// One sendmsg carries at most MAX_FDS_OUT fds, and a message's fds must arrive no later
// than its bytes. So when more fds are queued, a send stops at the first message whose
// fds would not fit, and the next send carries the rest.
client_flush :: proc(cl: ^Client) {
	for len(cl.out_data) > 0 && !cl.destroying {
		nfds, nmsgs, limit := 0, 0, len(cl.out_data)
		for m in cl.out_fd_msgs {
			if nfds + m.count > MAX_FDS_OUT {
				limit = m.start
				break
			}
			nfds += m.count
			nmsgs += 1
		}
		cmsg_words: [(16 + 4 * MAX_FDS_OUT + 7) / 8]u64 // 8-byte aligned
		cmsg := mem.slice_to_bytes(cmsg_words[:])
		hdr: linux.Msg_Hdr
		iov := [1]linux.IO_Vec{{base = raw_data(cl.out_data), len = uint(limit)}}
		hdr.iov = iov[:]
		if nfds > 0 {
			clen := 16 + 4 * nfds
			(^u64)(&cmsg[0])^ = u64(clen)
			(^i32)(&cmsg[8])^ = 1  // SOL_SOCKET
			(^i32)(&cmsg[12])^ = 1 // SCM_RIGHTS
			for k in 0 ..< nfds do (^i32)(&cmsg[16 + 4 * k])^ = i32(cl.out_fds[k])
			hdr.control = cmsg[:(clen + 7) &~ 7]
		}
		n, err := linux.sendmsg(cl.fd, &hdr, {.NOSIGNAL, .DONTWAIT})
		if err == .EINTR do continue
		if err == .EAGAIN {
			if !cl.writable_wait {
				cl.writable_wait = true
				loop_update(cl.source, EVENT_READABLE | EVENT_WRITABLE)
			}
			return
		}
		if err != .NONE {
			cl.dead = true
			return
		}
		// the kernel took the fds with the first byte sent
		for k in 0 ..< nfds do linux.close(cl.out_fds[k])
		remove_range(&cl.out_fds, 0, nfds)
		remove_range(&cl.out_fd_msgs, 0, nmsgs)
		for &m in cl.out_fd_msgs do m.start -= n
		remove_range(&cl.out_data, 0, n)
	}
	if cl.writable_wait && len(cl.out_data) == 0 {
		cl.writable_wait = false
		loop_update(cl.source, EVENT_READABLE)
	}
}
