"""A minimal Wayland client speaking the wire protocol directly (stdlib only).

Used by WC's protocol tests to exercise exact request sequences that real toolkits only
produce by accident. Opcodes are written out by hand for the few interfaces used.
"""
import array
import mmap
import os
import select
import socket
import struct
import time


class Client:
    def __init__(self):
        path = os.path.join(os.environ["XDG_RUNTIME_DIR"], os.environ.get("WAYLAND_DISPLAY", "wayland-0"))
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.connect(path)
        self.next_id = 2  # 1 is wl_display
        self.buf = b""
        self.handlers = {}  # (object id, opcode) -> callable(payload)
        self.globals = {}  # interface -> (name, version)
        self.errors = []
        self.fds = []  # file descriptors received with events, in order
        self.closed = False
        self.on(1, 0, self._display_error)
        self.registry = self.new_id()
        self.on(self.registry, 0, self._global)
        self.send(1, 1, "n", self.registry)  # wl_display.get_registry
        self.roundtrip()

    # -- wire format --------------------------------------------------------------------

    def new_id(self):
        i = self.next_id
        self.next_id += 1
        return i

    def send(self, obj, opcode, sig, *args):
        body, fds = b"", []
        for t, a in zip(sig, args):
            if t in "uon":
                body += struct.pack("<I", a or 0)
            elif t == "i":
                body += struct.pack("<i", a)
            elif t == "s":
                raw = a.encode() + b"\0"
                body += struct.pack("<I", len(raw)) + raw + b"\0" * (-len(raw) % 4)
            elif t == "h":
                fds.append(a)
        header = struct.pack("<II", obj, (8 + len(body)) << 16 | opcode)
        anc = [(socket.SOL_SOCKET, socket.SCM_RIGHTS, array.array("i", fds))] if fds else []
        self.sock.sendmsg([header + body], anc)

    def on(self, obj, opcode, fn):
        self.handlers[(obj, opcode)] = fn

    def dispatch(self, timeout, until=None):
        """Reads and handles events for up to `timeout` seconds, or until `until()`."""
        end = time.monotonic() + timeout
        while True:
            if until is not None and until():
                return
            left = end - time.monotonic()
            if left <= 0:
                return
            r, _, _ = select.select([self.sock], [], [], left)
            if not r:
                return
            try:
                data, anc, _, _ = self.sock.recvmsg(65536, socket.CMSG_SPACE(253 * 4))
            except ConnectionResetError:
                data, anc = b"", []
            for level, kind, raw in anc:
                if level == socket.SOL_SOCKET and kind == socket.SCM_RIGHTS:
                    fds = array.array("i")
                    fds.frombytes(raw[: len(raw) - len(raw) % 4])
                    self.fds.extend(fds)
            if not data:
                self.closed = True
                raise ConnectionError("compositor closed the connection")
            self.buf += data
            while len(self.buf) >= 8:
                obj, word = struct.unpack_from("<II", self.buf)
                size = word >> 16
                if len(self.buf) < size:
                    break
                payload, self.buf = self.buf[8:size], self.buf[size:]
                fn = self.handlers.get((obj, word & 0xFFFF))
                if fn:
                    fn(payload)

    def roundtrip(self):
        done = []
        cb = self.new_id()
        self.on(cb, 0, lambda p: done.append(1))
        self.send(1, 0, "n", cb)  # wl_display.sync
        while not done:
            self.dispatch(1.0, until=lambda: bool(done))

    def drain(self, t=0.5):
        """Dispatches until the compositor disconnects us or `t` seconds pass; True if
        we were disconnected (after a protocol error)."""
        try:
            self.roundtrip()
            self.dispatch(t)
        except (ConnectionError, BrokenPipeError, OSError):
            self.closed = True
        return self.closed

    def _display_error(self, p):
        obj, code, n = struct.unpack_from("<III", p)
        self.errors.append((obj, code, p[12 : 12 + n - 1].decode()))

    def _global(self, p):
        name, n = struct.unpack_from("<II", p)
        iface = p[8 : 8 + n - 1].decode()
        (version,) = struct.unpack_from("<I", p, 8 + n + (-n % 4))
        self.globals[iface] = (name, version)

    def bind(self, iface, version):
        name, have = self.globals[iface]
        oid = self.new_id()
        self.send(self.registry, 0, "usun", name, iface, min(version, have), oid)
        return oid

    # -- helpers ------------------------------------------------------------------------

    def frame(self, surface):
        """Requests a frame callback; returns a list that gets an entry when it fires."""
        fired = []
        cb = self.new_id()
        self.on(cb, 0, lambda p: fired.append(time.monotonic()))
        self.send(surface, 3, "n", cb)  # wl_surface.frame
        return fired


class Shmem:
    """One shmem pool with solid-colour XRGB8888 buffers."""

    def __init__(self, c, size=4 << 20):
        self.c, self.size, self.used = c, size, 0
        self.shmem = c.bind("wl_shm", 1)
        fd = os.memfd_create("wltest")
        os.ftruncate(fd, size)
        self.map = mmap.mmap(fd, size)
        self.pool = c.new_id()
        c.send(self.shmem, 0, "nhi", self.pool, fd, size)  # wl_shm.create_pool
        os.close(fd)

    def buffer(self, w, h, rgb):
        off = self.used
        self.used += w * h * 4
        px = struct.pack("<I", 0xFF000000 | rgb)
        self.map[off : off + w * h * 4] = px * (w * h)
        b = self.c.new_id()
        self.c.send(self.pool, 0, "niiiiu", b, off, w, h, w * 4, 1)  # create_buffer, XRGB8888
        return b


def toplevel(c, wm, title):
    """A mapped-ready xdg_toplevel: returns (surface, xdg_surface, toplevel)."""
    comp = c.compositor
    s = c.new_id()
    c.send(comp, 0, "n", s)  # wl_compositor.create_surface
    xs, tl = c.new_id(), c.new_id()
    c.send(wm, 2, "no", xs, s)  # xdg_wm_base.get_xdg_surface
    c.send(xs, 1, "n", tl)  # xdg_surface.get_toplevel
    c.send(tl, 2, "s", title)  # xdg_toplevel.set_title
    serial = []
    c.on(xs, 0, lambda p: serial.append(struct.unpack("<I", p)[0]))
    c.configured_size = (0, 0)  # the latest xdg_toplevel.configure size
    c.on(tl, 0, lambda p: setattr(c, "configured_size", struct.unpack_from("<ii", p)))
    c.on(wm, 0, lambda p: c.send(wm, 3, "u", struct.unpack("<I", p)[0]))  # ping -> pong
    c.send(s, 6, "")  # initial commit
    while not serial:
        c.dispatch(1.0, until=lambda: bool(serial))
    c.send(xs, 4, "u", serial[-1])  # ack_configure
    return s, xs, tl
