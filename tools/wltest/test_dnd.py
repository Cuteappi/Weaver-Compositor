"""Drag and drop between two clients, driven by WC's scripted pointer:

  build/wc --exec 'python3 tools/wltest/test_dnd.py /tmp/result' \\
           --at 3 down:400,300 --at 3.3 move:800,500 --at 3.6 move:1150,700 --at 4 up:1150,700

Client A (the first tile, on the left) starts a drag of "text/plain" when the button goes
down on it. Client B (the second tile, on the right) accepts, receives the data on drop and
finishes. The points suit a landscape output from 1280x800 (the SDL window) to 1920x1080:
the press lands in the left tile and the drop in the right one.
"""
import os
import struct
import sys
import time

from wlclient import Client, Shmem, toplevel


def fx(v):
    return struct.unpack("<i", v)[0] / 256


def window(c, title, rgb):
    c.compositor = c.bind("wl_compositor", 4)
    wm = c.bind("xdg_wm_base", 2)
    shmem = Shmem(c, 16 << 20)
    s, xs, tl = toplevel(c, wm, title)
    c.paint = lambda: paint(c, shmem, s, xs, rgb)
    seat = c.bind("wl_seat", 5)
    ddm = c.bind("wl_data_device_manager", 3)
    dev = c.new_id()
    c.send(ddm, 1, "no", dev, seat)  # get_data_device
    pointer = c.new_id()
    c.send(seat, 0, "n", pointer)  # get_pointer
    return s, seat, ddm, dev, pointer


def paint(c, shmem, s, xs, rgb):
    """A buffer the size of the tile WC gave us (ack the latest configure first)."""
    serials = []
    c.on(xs, 0, lambda p: serials.append(struct.unpack("<I", p)[0]))
    c.roundtrip()
    if serials:
        c.send(xs, 4, "u", serials[-1])
    w, h = c.configured_size
    c.send(s, 1, "oii", shmem.buffer(w or 400, h or 300, rgb), 0, 0)
    c.send(s, 6, "")
    c.roundtrip()


log = []

# ---- A: the source
a = Client()
a_surface, _, a_ddm, a_dev, a_ptr = window(a, "dnd-source", 0x803030)
a_state = {}


def a_button(p):
    serial, _, button, state = struct.unpack("<IIII", p)
    if state != 1 or "started" in a_state:
        return
    src = a.new_id()
    a.send(a_ddm, 0, "n", src)  # create_data_source
    a.send(src, 0, "s", "text/plain")  # offer
    a.send(src, 2, "u", 1 | 2)  # set_actions copy|move
    a.on(src, 0, lambda p: log.append("A target"))
    a.on(src, 1, a_send)
    a.on(src, 2, lambda p: a_state.__setitem__("cancelled", True))
    a.on(src, 3, lambda p: a_state.__setitem__("drop_performed", True))
    a.on(src, 4, lambda p: a_state.__setitem__("finished", True))
    a.on(src, 5, lambda p: a_state.__setitem__("action", struct.unpack("<I", p)[0]))
    a.send(a_dev, 0, "oooU".replace("U", "u"), src, a_surface, 0, serial)  # start_drag(source, origin, no icon)
    a_state["started"] = True


def a_send(p):
    fd = a.fds.pop(0)
    os.write(fd, b"hello from a drag")
    os.close(fd)
    a_state["sent"] = True


a.on(a_ptr, 3, a_button)

# ---- B: the target
b = Client()
b_surface, _, _, b_dev, _ = window(b, "dnd-target", 0x305080)
b_state = {"mimes": []}


def b_data_offer(p):
    (oid,) = struct.unpack("<I", p)
    b_state["offer"] = oid
    b.on(oid, 0, lambda q: b_state["mimes"].append(q[4 : 4 + struct.unpack_from("<I", q)[0] - 1].decode()))
    b.on(oid, 2, lambda q: b_state.__setitem__("action", struct.unpack("<I", q)[0]))


def b_enter(p):
    serial, surf = struct.unpack_from("<II", p)
    (offer,) = struct.unpack_from("<I", p, 16)
    b_state["entered"] = surf == b_surface
    if offer:
        b.send(offer, 0, "us", serial, "text/plain")  # accept
        b.send(offer, 4, "uu", 1 | 2, 2)  # set_actions copy|move, prefer move


def b_drop(p):
    offer = b_state.get("offer")
    r, w = os.pipe()
    b.send(offer, 1, "sh", "text/plain", w)  # receive
    os.close(w)
    b_state["dropped"] = True
    b_state["pipe"] = r


b.on(b_dev, 0, b_data_offer)
b.on(b_dev, 1, b_enter)
b.on(b_dev, 4, b_drop)
b.on(b_dev, 2, lambda p: b_state.__setitem__("left", True))

# both windows exist now: each gets its final tile, then draws at that size
time.sleep(0.3)
a.paint()
b.paint()

end = time.monotonic() + 7
while time.monotonic() < end and not a_state.get("finished"):
    a.dispatch(0.02)
    b.dispatch(0.02)
    if "pipe" in b_state and "data" not in b_state and a_state.get("sent"):
        data = b""
        while chunk := os.read(b_state["pipe"], 4096):
            data += chunk
        os.close(b_state["pipe"])
        b_state["data"] = data
        b.send(b_state["offer"], 3, "")  # finish
        b.send(b_state["offer"], 2, "")  # destroy

results = []


def check(name, ok, detail=""):
    results.append(f"{'PASS' if ok else 'FAIL'} {name}" + (f" ({detail})" if not ok else ""))


check("A started a drag on button press", a_state.get("started"))
check("B got enter on its surface with the offer", b_state.get("entered") and b_state["mimes"] == ["text/plain"], str(b_state))
check("both sides agreed on move", b_state.get("action") == 2 and a_state.get("action") == 2, f"A={a_state.get('action')} B={b_state.get('action')}")
check("B got drop and the data", b_state.get("data") == b"hello from a drag", str(b_state.get("data")))
check("A got dnd_drop_performed and dnd_finished", a_state.get("drop_performed") and a_state.get("finished"), str(a_state))
check("A was not cancelled", not a_state.get("cancelled"))
check("no protocol errors", not a.errors and not b.errors, str(a.errors + b.errors))

out = "\n".join(results) + "\n"
print(out, end="")
if len(sys.argv) > 1:
    with open(sys.argv[1], "w") as f:
        f.write(out)
