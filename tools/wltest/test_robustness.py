"""Hostile and unusual request sequences: each one used to crash WC, leak, or break the
protocol. A case passes when WC answers with the right protocol error (or none) and keeps
serving other clients.

Run inside WC:  build/wc --exec 'python3 tools/wltest/test_robustness.py /tmp/result' ...
"""
import os
import struct
import sys

from wlclient import Client, Shmem, toplevel

results = []


def check(name, ok, detail=""):
    results.append(f"{'PASS' if ok else 'FAIL'} {name}" + (f" ({detail})" if detail and not ok else ""))


def fresh(*ifaces):
    c = Client()
    c.compositor = c.bind("wl_compositor", 6) if "wl_compositor" in ifaces else None
    return c


def surface(c):
    s = c.new_id()
    c.send(c.compositor, 0, "n", s)
    return s


def expect_error(name, fn, code=None):
    """Runs fn(client) on a new connection; it must end in a protocol error."""
    c = fresh("wl_compositor")
    try:
        fn(c)
        disconnected = c.drain()
    except (ConnectionError, BrokenPipeError):
        disconnected = True
    got = c.errors[0] if c.errors else None
    ok = got is not None and disconnected and (code is None or got[1] == code)
    check(name, ok, f"errors={c.errors} disconnected={disconnected}")


# -- the library -------------------------------------------------------------------------

# a destroyed surface named as a non-nullable argument used to reach handlers as nil
def zombie_arg(c):
    wm = c.bind("xdg_wm_base", 6)
    s = surface(c)
    c.send(s, 0, "")  # wl_surface.destroy
    c.send(wm, 2, "no", c.new_id(), s)  # get_xdg_surface(destroyed surface)
expect_error("destroyed object as a non-nullable argument is an error, not a crash", zombie_arg, 1)

def huge_version(c):
    name, _ = c.globals["wl_seat"]
    c.send(c.registry, 0, "usun", name, "wl_seat", 0xFFFFFFFF, c.new_id())  # raw: no clamping
expect_error("binding version 0xffffffff is refused", huge_version)

# 40 keymap events, each with an fd: more than one sendmsg can carry (28)
c = fresh()
seat = c.bind("wl_seat", 5)
for _ in range(40):
    c.send(seat, 1, "n", c.new_id())  # get_keyboard -> keymap event with an fd
c.roundtrip()
c.dispatch(0.3)
check("every fd arrives when more than 28 are queued", len(c.fds) == 40, f"got {len(c.fds)} fds")
for fd in c.fds:
    os.close(fd)

# fds of a message that fails to parse are closed, and hoarded fds are capped
def wc_pid():
    pid = os.getppid()
    for _ in range(3):
        with open(f"/proc/{pid}/comm") as f:
            if f.read().strip() == "wc":
                return pid
        with open(f"/proc/{pid}/stat") as f:
            pid = int(f.read().rsplit(")", 1)[1].split()[1])
    return None

def open_fds(pid):
    # Only the fds this test sent (memfds named "leak" and "hoard"): other clients
    # connecting at the same time (chaos.sh starts several) must not change the count.
    n = 0
    for fd in os.listdir(f"/proc/{pid}/fd"):
        try:
            target = os.readlink(f"/proc/{pid}/fd/{fd}")
        except OSError:
            continue
        if target.startswith(("/memfd:leak", "/memfd:hoard")):
            n += 1
    return n

pid = wc_pid()
if pid:
    before = open_fds(pid)
    for _ in range(20):
        c = fresh()
        shmem_id = c.bind("wl_shm", 1)
        fd = os.memfd_create("leak")
        # wl_shm.create_pool with the fd but without its size argument: too short
        import array, socket
        body = struct.pack("<I", c.new_id())
        header = struct.pack("<II", shmem_id, (8 + len(body)) << 16 | 0)
        c.sock.sendmsg([header + body], [(socket.SOL_SOCKET, socket.SCM_RIGHTS, array.array("i", [fd]))])
        os.close(fd)
        c.drain(0.05)
        c.sock.close()
    c = fresh()
    c.roundtrip()
    check("fds of malformed messages are not leaked", open_fds(pid) == before, f"{before} -> {open_fds(pid)}")

    c = fresh()
    import array, socket
    fd = os.memfd_create("hoard")
    try:
        for _ in range(50):  # 50 x 28 fds that no request asks for
            c.sock.sendmsg([struct.pack("<II", 1, 12 << 16 | 0) + struct.pack("<I", c.new_id())],
                           [(socket.SOL_SOCKET, socket.SCM_RIGHTS, array.array("i", [fd] * 28))])
    except OSError:
        pass
    os.close(fd)
    hoarder_dropped = c.drain(0.3)
    c = fresh()
    c.roundtrip()
    check("a client hoarding fds is disconnected and they are closed", hoarder_dropped and open_fds(pid) == before, f"dropped={hoarder_dropped} {before} -> {open_fds(pid)}")
else:
    check("found the compositor's pid", False)

# -- subsurfaces ------------------------------------------------------------------------

def sub_twice(c):
    sc = c.bind("wl_subcompositor", 1)
    a, b, p = surface(c), surface(c), surface(c)
    c.send(sc, 1, "noo", c.new_id(), a, p)
    c.send(sc, 1, "noo", c.new_id(), a, b)  # a is already a subsurface
expect_error("a surface cannot be a subsurface twice", sub_twice, 0)

def sub_cycle(c):
    sc = c.bind("wl_subcompositor", 1)
    a, b = surface(c), surface(c)
    c.send(sc, 1, "noo", c.new_id(), a, b)
    c.send(sc, 1, "noo", c.new_id(), b, a)  # b under a under b
expect_error("subsurface parent cycles are refused", sub_cycle, 1)

def place_stranger(c):
    sc = c.bind("wl_subcompositor", 1)
    p, a, other = surface(c), surface(c), surface(c)
    sub = c.new_id()
    c.send(sc, 1, "noo", sub, a, p)
    c.send(sub, 2, "o", other)  # place_above a surface that is not a sibling
expect_error("place_above a non-sibling is an error", place_stranger, 0)

c = fresh("wl_compositor")
sc = c.bind("wl_subcompositor", 1)
p, a, b = surface(c), surface(c), surface(c)
sa, sb = c.new_id(), c.new_id()
c.send(sc, 1, "noo", sa, a, p)
c.send(sc, 1, "noo", sb, b, p)
c.send(sa, 2, "o", b)  # a above b
c.send(sb, 3, "o", p)  # b below the parent
c.send(p, 6, "")
check("place_above / place_below siblings and the parent", not c.drain(0.2), str(c.errors))

# -- xdg-shell --------------------------------------------------------------------------

def popup_incomplete(c):
    wm = c.bind("xdg_wm_base", 6)
    s = surface(c)
    xs, pos = c.new_id(), c.new_id()
    c.send(wm, 1, "n", pos)  # positioner with no size or anchor rect
    c.send(wm, 2, "no", xs, s)
    c.send(xs, 2, "noo", c.new_id(), 0, pos)
expect_error("a popup needs a complete positioner", popup_incomplete, 5)

def popup_cycle(c):
    wm = c.bind("xdg_wm_base", 6)
    s = surface(c)
    xs, pos = c.new_id(), c.new_id()
    c.send(wm, 1, "n", pos)
    c.send(pos, 1, "ii", 10, 10)  # set_size
    c.send(pos, 2, "iiii", 0, 0, 1, 1)  # set_anchor_rect
    c.send(wm, 2, "no", xs, s)
    c.send(xs, 2, "noo", c.new_id(), xs, pos)  # its own parent
expect_error("a popup cannot be its own parent", popup_cycle, 3)

def bad_ack(c):
    wm = c.bind("xdg_wm_base", 6)
    s, xs, tl = toplevel(c, wm, "bad-ack")
    c.send(xs, 4, "u", 0x7FFFFFF0)  # a serial we never sent
expect_error("ack_configure with an unknown serial is an error", bad_ack, 4)

def layer_as_popup(c):
    wm = c.bind("xdg_wm_base", 6)
    shell = c.bind("zwlr_layer_shell_v1", 4)
    s = surface(c)
    c.send(shell, 0, "nouus", c.new_id(), s, 0, 2, "test")
    c.send(wm, 2, "no", c.new_id(), s)  # an xdg_surface on a layer surface
expect_error("a layer surface cannot become an xdg surface", layer_as_popup, 0)

def deco_twice(c):
    wm = c.bind("xdg_wm_base", 6)
    dm = c.bind("zxdg_decoration_manager_v1", 1)
    s = surface(c)
    xs, tl = c.new_id(), c.new_id()
    c.send(wm, 2, "no", xs, s)
    c.send(xs, 1, "n", tl)
    c.send(dm, 1, "no", c.new_id(), tl)
    c.send(dm, 1, "no", c.new_id(), tl)
expect_error("a toplevel gets one decoration object", deco_twice, 1)

def frac_twice(c):
    fm = c.bind("wp_fractional_scale_manager_v1", 1)
    s = surface(c)
    c.send(fm, 1, "no", c.new_id(), s)
    c.send(fm, 1, "no", c.new_id(), s)
expect_error("a surface gets one fractional-scale object", frac_twice, 0)

# popup constraint adjustment: a popup anchored far off the right edge slides back on screen
c = fresh("wl_compositor")
wm = c.bind("xdg_wm_base", 6)
shmem = Shmem(c)
parent, pxs, _ = toplevel(c, wm, "constraint-test")
c.send(parent, 1, "oii", shmem.buffer(400, 300, 0x204060), 0, 0)
c.send(parent, 6, "")
c.roundtrip()
c.dispatch(0.3)

def popup_config(adjust, anchor_x):
    s = surface(c)
    xs, pos, pp = c.new_id(), c.new_id(), c.new_id()
    c.send(wm, 1, "n", pos)
    c.send(pos, 1, "ii", 200, 100)  # size
    c.send(pos, 2, "iiii", anchor_x, 10, 1, 1)  # anchor rect
    c.send(pos, 3, "u", 8)  # anchor bottom_right
    c.send(pos, 4, "u", 8)  # gravity bottom_right
    c.send(pos, 5, "u", adjust)
    got = []
    c.on(pp, 0, lambda p: got.append(struct.unpack("<iiii", p)))
    c.send(wm, 2, "no", xs, s)
    c.send(xs, 2, "noo", pp, pxs, pos)
    c.send(s, 6, "")
    c.roundtrip()
    return got[0] if got else None

free = popup_config(0, 100000)
slid = popup_config(1, 100000)  # slide_x
flipped = popup_config(4, 390)  # flip_x near the right edge of a window at the output's edge?
check("without adjustment the popup stays where asked", free is not None and free[0] == 100001, str(free))
check("slide_x brings the popup back on screen", slid is not None and slid[0] < 100000 - 200, str(slid))
check("constraint adjustment raised no errors", not c.errors, str(c.errors))

# -- layer-shell popups -----------------------------------------------------------------
c = fresh("wl_compositor")
wm = c.bind("xdg_wm_base", 6)
shell = c.bind("zwlr_layer_shell_v1", 4)
shmem = Shmem(c)
bar = surface(c)
ls = c.new_id()
c.send(shell, 0, "nouus", ls, bar, 0, 2, "bar")
c.send(ls, 0, "uu", 0, 30)  # set_size
c.send(ls, 1, "u", 1 | 4 | 8)  # anchor top, left, right
serial = []
c.on(ls, 0, lambda p: serial.append(struct.unpack_from("<I", p)[0]))
c.send(bar, 6, "")
c.roundtrip()
c.send(ls, 6, "u", serial[-1] if serial else 0)  # zwlr_layer_surface_v1.ack_configure
c.send(bar, 1, "oii", shmem.buffer(800, 30, 0x101010), 0, 0)
c.send(bar, 6, "")
ms = surface(c)
mxs, pos, pp = c.new_id(), c.new_id(), c.new_id()
c.send(wm, 1, "n", pos)
c.send(pos, 1, "ii", 150, 200)
c.send(pos, 2, "iiii", 20, 0, 40, 30)
c.send(pos, 3, "u", 2)  # anchor bottom
c.send(pos, 4, "u", 2)  # gravity bottom
got = []
c.on(pp, 0, lambda p: got.append(struct.unpack("<iiii", p)))
c.send(wm, 2, "no", mxs, ms)
c.send(mxs, 2, "noo", pp, 0, pos)  # null parent ...
c.send(ls, 5, "o", pp)  # ... given by the layer surface (get_popup)
c.send(ms, 6, "")
c.roundtrip()
c.dispatch(0.2)
check("a layer surface's popup is configured below the bar", bool(got) and got[0][1] == 30, str(got))
check("layer popups raise no errors", not c.errors, str(c.errors))

# the compositor is still serving clients
c = fresh()
check("WC still accepts clients afterwards", "wl_compositor" in c.globals)

out = "\n".join(results) + "\n"
print(out, end="")
if len(sys.argv) > 1:
    with open(sys.argv[1], "w") as f:
        f.write(out)
sys.exit(0 if all(r.startswith("PASS") for r in results) else 1)
