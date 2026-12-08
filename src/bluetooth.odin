// Bluetooth headphones for the booth's BT LINK unit (booth.odin bt_unit), through BlueZ's
// own command-line client, bluetoothctl.
//
// Talking to Bluetooth is slow: connecting takes seconds, a scan ten. None of that may hold
// up a frame, so a worker thread owns every bluetoothctl call. It refreshes the device list
// every few seconds (and right after a command), and publishes a snapshot under a lock; the
// main thread reads the snapshot and queues commands (link, scan). Pairing a new set needs
// it to be in pairing mode; LINK then pairs, trusts and connects it in one go. Once
// connected, PipeWire makes the headphones the default output, and WC's music follows (SDL
// plays to the default device).
package wc

import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

Bt_Device :: struct {
	mac, name, icon:             string,
	paired, trusted, connected: bool,
}

Bt_Status :: enum {
	Starting,
	No_Tool,    // bluetoothctl is not installed
	No_Adapter, // no Bluetooth controller (or the service is not running)
	Off,        // the controller is powered off
	Ready,
}

Bt_Command_Kind :: enum {
	Link, // connect (pairing and trusting first when needed), or disconnect when connected
	Scan,
}

Bt_Command :: struct {
	kind: Bt_Command_Kind,
	mac:  string,
}

Bt_Snapshot :: struct {
	status:  Bt_Status,
	devices: []Bt_Device, // audio devices first, then connected, then paired
	busy:    string,      // "CONNECTING", "SCANNING", ... while the worker is at it
	failed:  string,      // the last command's failure, shown for a few seconds
	fail_at: time.Tick,
	gen:     int,         // bumps on every publish
}

@(private = "file")
Bt :: struct {
	lock:     sync.Mutex,
	cond:     sync.Cond,
	queue:    [dynamic]Bt_Command,
	snap:     Bt_Snapshot,
	quit:     bool,
	worker:   ^thread.Thread,
	poll_now: bool,
}

@(private = "file")
bt: Bt

BT_POLL :: 5 * time.Second

bt_init :: proc() {
	if os.get_env("WC_BLUETOOTH", context.temp_allocator) == "0" do return
	bt.worker = thread.create_and_start(bt_worker, init_context = context)
}

bt_shutdown :: proc() {
	if bt.worker == nil do return
	{
		sync.guard(&bt.lock)
		bt.quit = true
		sync.cond_signal(&bt.cond)
	}
	thread.join(bt.worker) // at most one bluetoothctl call in flight (they all time out)
	thread.destroy(bt.worker)
	bt_free_devices(bt.snap.devices)
	delete(bt.snap.busy)
	delete(bt.snap.failed)
	for c in bt.queue do delete(c.mac)
	delete(bt.queue)
}

// A copy of the latest snapshot (temp-allocated; valid for this frame).
bt_snapshot :: proc() -> Bt_Snapshot {
	sync.guard(&bt.lock)
	s := bt.snap
	s.devices = make([]Bt_Device, len(bt.snap.devices), context.temp_allocator)
	for d, i in bt.snap.devices {
		s.devices[i] = d
		s.devices[i].mac = strings.clone(d.mac, context.temp_allocator)
		s.devices[i].name = strings.clone(d.name, context.temp_allocator)
		s.devices[i].icon = strings.clone(d.icon, context.temp_allocator)
	}
	s.busy = strings.clone(bt.snap.busy, context.temp_allocator)
	s.failed = strings.clone(bt.snap.failed, context.temp_allocator)
	return s
}

bt_command :: proc(kind: Bt_Command_Kind, mac := "") {
	if bt.worker == nil do return
	sync.guard(&bt.lock)
	if len(bt.queue) >= 4 do return
	append(&bt.queue, Bt_Command{kind, strings.clone(mac)})
	sync.cond_signal(&bt.cond)
}

// ---------------------------------------------------------------------------- worker

@(private = "file")
bt_worker :: proc() {
	if !bt_tool_exists() {
		bt_publish_status(.No_Tool)
		return
	}
	bt_refresh()
	for {
		cmd: Bt_Command
		have: bool
		{
			sync.guard(&bt.lock)
			if len(bt.queue) == 0 && !bt.quit do sync.cond_wait_with_timeout(&bt.cond, &bt.lock, BT_POLL)
			if bt.quit do return
			if len(bt.queue) > 0 {
				cmd = pop_front(&bt.queue)
				have = true
			}
		}
		if have {
			bt_run_command(cmd)
			delete(cmd.mac)
		}
		bt_refresh()
		free_all(context.temp_allocator)
	}
}

@(private = "file")
bt_tool_exists :: proc() -> bool {
	for dir in strings.split(os.get_env("PATH", context.temp_allocator), ":", context.temp_allocator) {
		if os.exists(strings.concatenate({dir, "/bluetoothctl"}, context.temp_allocator)) do return true
	}
	return false
}

// Runs bluetoothctl; returns what it printed and whether it succeeded. Commands return
// when they are done (BlueZ gives up on a connect by itself). `scan_s` > 0 keeps it
// running that long: `--timeout` always waits the full time, which only a scan wants.
@(private = "file")
btctl :: proc(scan_s: int, args: ..string) -> (out: string, ok: bool) {
	cmd := make([dynamic]string, context.temp_allocator)
	append(&cmd, "bluetoothctl")
	if scan_s > 0 do append(&cmd, "--timeout", fmt.tprint(scan_s))
	append(&cmd, ..args)
	state, stdout, stderr, err := os.process_exec({command = cmd[:]}, context.temp_allocator)
	_ = stderr
	if err != nil do return "", false
	return string(stdout), state.exited && state.exit_code == 0
}

@(private = "file")
bt_set_busy :: proc(busy: string) {
	sync.guard(&bt.lock)
	delete(bt.snap.busy)
	bt.snap.busy = strings.clone(busy)
	bt.snap.gen += 1
}

@(private = "file")
bt_set_failed :: proc(what: string) {
	sync.guard(&bt.lock)
	delete(bt.snap.failed)
	bt.snap.failed = strings.clone(what)
	bt.snap.fail_at = time.tick_now()
	bt.snap.gen += 1
}

@(private = "file")
bt_publish_status :: proc(status: Bt_Status) {
	sync.guard(&bt.lock)
	bt.snap.status = status
	bt.snap.gen += 1
}

@(private = "file")
bt_run_command :: proc(c: Bt_Command) {
	switch c.kind {
	case .Scan:
		bt_power_on()
		bt_set_busy("SCANNING")
		// discovery for 12 s; what it finds shows up in `bluetoothctl devices`
		btctl(12, "scan", "on")
	case .Link:
		if c.mac == "" do break
		d, found := bt_info(c.mac)
		defer bt_free_device(d)
		if found && d.connected {
			bt_set_busy("DISCONNECTING")
			if _, ok := btctl(0, "disconnect", c.mac); !ok do bt_set_failed("DISCONNECT FAILED")
			break
		}
		bt_power_on()
		if !found || !d.paired {
			bt_set_busy("PAIRING")
			if _, ok := btctl(0, "pair", c.mac); !ok {
				bt_set_failed("PAIRING FAILED: PAIRING MODE?")
				break
			}
		}
		if !found || !d.trusted do btctl(0, "trust", c.mac) // reconnects by itself from now on
		bt_set_busy("CONNECTING")
		out, ok := btctl(0, "connect", c.mac)
		if !ok || !strings.contains(out, "Connection successful") {
			bt_set_failed("CONNECT FAILED")
			log.warnf("bluetooth: could not connect %s", c.mac)
		} else {
			log.infof("bluetooth: connected %s", c.mac)
		}
	}
	bt_set_busy("")
}

@(private = "file")
bt_power_on :: proc() {
	if out, _ := btctl(0, "show"); strings.contains(out, "Powered: no") do btctl(0, "power", "on")
}

// `bluetoothctl info MAC`: name, icon and the paired / trusted / connected flags.
@(private = "file")
bt_info :: proc(mac: string) -> (d: Bt_Device, ok: bool) {
	out, _ := btctl(0, "info", mac)
	if !strings.contains(out, "Device ") do return {}, false
	d.mac = strings.clone(mac)
	for line in strings.split_lines(out, context.temp_allocator) {
		l := strings.trim_space(line)
		key, _, val := strings.partition(l, ": ")
		switch key {
		case "Name":      d.name = strings.clone(val)
		case "Icon":      d.icon = strings.clone(val)
		case "Paired":    d.paired = val == "yes"
		case "Trusted":   d.trusted = val == "yes"
		case "Connected": d.connected = val == "yes"
		}
	}
	if d.name == "" do d.name = strings.clone(mac)
	return d, true
}

@(private = "file")
bt_free_device :: proc(d: Bt_Device) {
	delete(d.mac)
	delete(d.name)
	delete(d.icon)
}

@(private = "file")
bt_free_devices :: proc(list: []Bt_Device) {
	for d in list do bt_free_device(d)
	delete(list)
}

// Re-reads the controller and every known device. Devices that are not audio and neither
// paired nor connected (phones and laptops nearby, unnamed beacons) are left out: this
// unit is for headphones and speakers.
@(private = "file")
bt_refresh :: proc() {
	show, _ := btctl(0, "show")
	status := Bt_Status.Ready
	switch {
	case !strings.contains(show, "Controller "): status = .No_Adapter
	case strings.contains(show, "Powered: no"):  status = .Off
	}
	list := make([dynamic]Bt_Device)
	if status != .No_Adapter {
		out, _ := btctl(0, "devices")
		for line in strings.split_lines(out, context.temp_allocator) {
			fields := strings.fields(line, context.temp_allocator)
			if len(fields) < 2 || fields[0] != "Device" do continue
			d, ok := bt_info(fields[1])
			if !ok do continue
			if !strings.has_prefix(d.icon, "audio") && !d.paired && !d.connected {
				bt_free_device(d)
				continue
			}
			append(&list, d)
		}
	}
	// connected first, then paired, then the rest; audio before anything else
	rank :: proc(d: Bt_Device) -> int {
		r := 0
		if !strings.has_prefix(d.icon, "audio") do r += 4
		if !d.connected do r += 2
		if !d.paired do r += 1
		return r
	}
	for i in 1 ..< len(list) {
		for j := i; j > 0 && rank(list[j]) < rank(list[j - 1]); j -= 1 do list[j], list[j - 1] = list[j - 1], list[j]
	}
	sync.guard(&bt.lock)
	bt_free_devices(bt.snap.devices)
	bt.snap.devices = list[:]
	bt.snap.status = status
	bt.snap.gen += 1
}
