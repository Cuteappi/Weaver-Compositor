"""Synchronized-subsurface semantics, checked through frame callbacks: a callback fires only
once the commit it belongs to has been applied.

Run inside WC:  build/wc --exec 'python3 tools/wltest/test_subsurface.py /tmp/result' ...
"""
import sys

from wlclient import Client, Shmem, toplevel

c = Client()
c.compositor = c.bind("wl_compositor", 4)
sub_comp = c.bind("wl_subcompositor", 1)
wm = c.bind("xdg_wm_base", 2)
shmem = Shmem(c)
results = []


def check(name, ok):
    results.append(f"{'PASS' if ok else 'FAIL'} {name}")


def settle(t=0.4):
    c.dispatch(t)


def surface():
    s = c.new_id()
    c.send(c.compositor, 0, "n", s)
    return s


def subsurface(s, parent):
    sub = c.new_id()
    c.send(sub_comp, 1, "noo", sub, s, parent)  # get_subsurface
    return sub


def commit(s, buffer=None, w=0, h=0):
    if buffer is not None:
        c.send(s, 1, "oii", buffer, 0, 0)  # attach
        c.send(s, 2, "iiii", 0, 0, w, h)  # damage
    c.send(s, 6, "")  # commit


parent, _, _ = toplevel(c, wm, "subsurface-test")
p0 = c.frame(parent)
commit(parent, shmem.buffer(300, 200, 0xC03030), 300, 200)
settle()
check("parent maps", bool(p0))

# 1. a synchronized child's commit waits for the parent's
child = surface()
sub = subsurface(child, parent)
c.send(sub, 1, "ii", 20, 20)  # set_position
a = c.frame(child)
commit(child, shmem.buffer(80, 60, 0x30C030), 80, 60)
settle()
check("sync child commit is cached", not a)
commit(parent)
settle()
check("cached state applies with the parent commit", bool(a))

# 2. desynchronized: applies on its own
c.send(sub, 5, "")  # set_desync
b = c.frame(child)
commit(child, shmem.buffer(80, 60, 0x3030C0), 80, 60)
settle()
check("desync child applies immediately", bool(b))

# 3. back to sync
c.send(sub, 4, "")  # set_sync
d = c.frame(child)
commit(child, shmem.buffer(80, 60, 0x30C030), 80, 60)
settle()
check("sync again: cached", not d)
commit(parent)
settle()
check("sync again: applies with parent", bool(d))

# 4. nested: a grandchild waits for its parent's apply, which waits for the root
grand = surface()
gsub = subsurface(grand, child)
g = c.frame(grand)
commit(grand, shmem.buffer(20, 20, 0xFFFFFF), 20, 20)
commit(child)
settle()
check("nested: grandchild cached while the child is cached", not g)
commit(parent)
settle()
check("nested: everything applies with the root commit", bool(g))

# 5. effectively synchronized: a desync child below a sync parent still waits
c.send(gsub, 5, "")  # grandchild desync, but its parent (child) is sync
h = c.frame(grand)
commit(grand, shmem.buffer(20, 20, 0xFFFF00), 20, 20)
settle()
check("desync below a sync parent is still synchronized", not h)
commit(child)
commit(parent)
settle()
check("... and applies with the root", bool(h))

# 6. a subsurface destroyed while it holds cached state
k = c.frame(grand)
commit(grand, shmem.buffer(20, 20, 0x00FFFF), 20, 20)
c.send(gsub, 0, "")  # wl_subsurface.destroy
c.send(grand, 0, "")  # wl_surface.destroy
commit(parent)
settle()
c.roundtrip()
check("destroying a surface with cached state is clean", not c.errors)

check("no protocol errors", not c.errors)
for e in c.errors:
    results.append(f"  error: {e}")

out = "\n".join(results) + "\n"
print(out, end="")
if len(sys.argv) > 1:
    with open(sys.argv[1], "w") as f:
        f.write(out)
sys.exit(0 if all(r.startswith("PASS") for r in results) else 1)
