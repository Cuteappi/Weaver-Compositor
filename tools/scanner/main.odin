// Wayland protocol scanner: protocol XML -> Odin server-side bindings.
//
// Usage: scanner <protocol.xml> <out.odin>
//
// For every interface it emits:
//   * `<iface>_interface: Interface`: the message table (names, signatures, argument
//     interfaces) WC's Wayland server (packages/wl) marshals and validates with, plus a typed
//     dispatcher.
//   * `<Iface>_Requests`: a struct of `proc "c"` handlers in opcode order. A pointer to one
//     is passed to resource_set_implementation.
//   * `_<iface>_dispatch`: unpacks a request's wire arguments and calls the matching
//     handler with typed parameters (what libwayland needs libffi for).
//   * `<iface>_send_<event>`: typed event senders built on resource_post_event_array.
//   * enums, `*_SINCE` version constants and the interface version.
package scanner

import "core:encoding/xml"
import "core:fmt"
import "core:os"
import "core:strings"

Arg :: struct {
	name:      string,
	type:      string, // int uint fixed string object new_id array fd
	iface:     string,
	nullable:  bool,
}

Msg :: struct {
	name:  string,
	since: int,
	args:  [dynamic]Arg,
	is_destructor: bool,
}

Enum_Entry :: struct {
	name:  string,
	value: string,
}

Enum :: struct {
	name:     string,
	bitfield: bool,
	entries:  [dynamic]Enum_Entry,
}

Iface :: struct {
	name:     string,
	version:  int,
	requests: [dynamic]Msg,
	events:   [dynamic]Msg,
	enums:    [dynamic]Enum,
}

main :: proc() {
	args := os.args[1:]
	if len(args) > 0 && args[0] == "--foreign" do args = args[1:] // accepted for old build scripts
	if len(args) != 2 {
		fmt.eprintln("usage: scanner <protocol.xml> <out.odin>")
		os.exit(2)
	}

	doc, err := xml.load_from_file(args[0])
	if err != nil {
		fmt.eprintfln("scanner: failed to parse %s: %v", args[0], err)
		os.exit(1)
	}

	protocol_name := attr(doc, 0, "name")
	ifaces := parse_protocol(doc)

	b := strings.builder_make()
	emit(&b, protocol_name, ifaces[:])

	if werr := os.write_entire_file(args[1], b.buf[:]); werr != nil {
		fmt.eprintfln("scanner: failed to write %s: %v", args[1], werr)
		os.exit(1)
	}
}

// ---------------------------------------------------------------------------- parsing

attr :: proc(doc: ^xml.Document, id: xml.Element_ID, key: string) -> string {
	for a in doc.elements[id].attribs {
		if a.key == key do return a.val
	}
	return ""
}

children :: proc(doc: ^xml.Document, id: xml.Element_ID, ident: string) -> [dynamic]xml.Element_ID {
	out: [dynamic]xml.Element_ID
	for v in doc.elements[id].value {
		if child, ok := v.(xml.Element_ID); ok {
			if doc.elements[child].kind == .Element && doc.elements[child].ident == ident {
				append(&out, child)
			}
		}
	}
	return out
}

atoi :: proc(s: string, default := 0) -> int {
	if s == "" do return default
	n := 0
	for c in s {
		if c < '0' || c > '9' do return default
		n = n * 10 + int(c - '0')
	}
	return n
}

parse_msg :: proc(doc: ^xml.Document, id: xml.Element_ID) -> Msg {
	m := Msg {
		name          = attr(doc, id, "name"),
		since         = atoi(attr(doc, id, "since"), 1),
		is_destructor = attr(doc, id, "type") == "destructor",
	}
	for a in children(doc, id, "arg") {
		append(&m.args, Arg {
			name     = attr(doc, a, "name"),
			type     = attr(doc, a, "type"),
			iface    = attr(doc, a, "interface"),
			nullable = attr(doc, a, "allow-null") == "true",
		})
	}
	return m
}

parse_protocol :: proc(doc: ^xml.Document) -> [dynamic]Iface {
	out: [dynamic]Iface
	for i in children(doc, 0, "interface") {
		iface := Iface {
			name    = attr(doc, i, "name"),
			version = atoi(attr(doc, i, "version"), 1),
		}
		for r in children(doc, i, "request") do append(&iface.requests, parse_msg(doc, r))
		for e in children(doc, i, "event") do append(&iface.events, parse_msg(doc, e))
		for e in children(doc, i, "enum") {
			en := Enum {
				name     = attr(doc, e, "name"),
				bitfield = attr(doc, e, "bitfield") == "true",
			}
			for entry in children(doc, e, "entry") {
				append(&en.entries, Enum_Entry{attr(doc, entry, "name"), attr(doc, entry, "value")})
			}
			append(&iface.enums, en)
		}
		append(&out, iface)
	}
	return out
}

// ---------------------------------------------------------------------------- naming

// "xdg_toplevel" -> "Xdg_Toplevel"
ada_case :: proc(s: string) -> string {
	b := strings.builder_make()
	upper_next := true
	for c in s {
		if c == '_' {
			strings.write_rune(&b, '_')
			upper_next = true
			continue
		}
		if upper_next && c >= 'a' && c <= 'z' {
			strings.write_rune(&b, c - 32)
		} else {
			strings.write_rune(&b, c)
		}
		upper_next = false
	}
	return strings.to_string(b)
}

ODIN_RESERVED := []string {
	"map", "proc", "context", "in", "not_in", "struct", "union", "enum", "bit_set", "bit_field",
	"dynamic", "cast", "transmute", "auto_cast", "or_else", "or_return", "or_break", "or_continue",
	"defer", "when", "where", "if", "else", "for", "switch", "case", "return", "package", "import",
	"foreign", "using", "matrix", "fallthrough", "break", "continue", "distinct", "typeid", "do",
	"min", "max", "len", "cap", "size_of", "align_of", "type",
}

ident :: proc(s: string) -> string {
	for r in ODIN_RESERVED {
		if s == r do return fmt.aprintf("%s_", s)
	}
	return s
}

enum_entry_name :: proc(s: string) -> string {
	name := ada_case(s)
	if len(name) > 0 && name[0] >= '0' && name[0] <= '9' {
		return fmt.aprintf("_%s", name)
	}
	return name
}

UPPER :: proc(s: string) -> string {
	return strings.to_upper(s)
}

// ---------------------------------------------------------------------------- emitting

// Type chars as libwayland expects them in wl_message.signature.
sig_char :: proc(t: string) -> string {
	switch t {
	case "int":    return "i"
	case "uint":   return "u"
	case "fixed":  return "f"
	case "string": return "s"
	case "object": return "o"
	case "new_id": return "n"
	case "array":  return "a"
	case "fd":     return "h"
	}
	panic(fmt.tprintf("unknown arg type %q", t))
}

signature :: proc(m: Msg) -> string {
	b := strings.builder_make()
	if m.since > 1 do fmt.sbprintf(&b, "%d", m.since)
	for a in m.args {
		if a.nullable do strings.write_byte(&b, '?')
		if a.type == "new_id" && a.iface == "" {
			strings.write_string(&b, "sun") // untyped new_id is (interface, version, id)
		} else {
			strings.write_string(&b, sig_char(a.type))
		}
	}
	return strings.to_string(b)
}

// One wl_interface pointer (or nil) per signature type char.
type_refs :: proc(m: Msg) -> [dynamic]string {
	out: [dynamic]string
	for a in m.args {
		if a.type == "new_id" && a.iface == "" {
			append(&out, "nil", "nil", "nil")
		} else if (a.type == "object" || a.type == "new_id") && a.iface != "" {
			append(&out, fmt.aprintf("&%s_interface", a.iface))
		} else {
			append(&out, "nil")
		}
	}
	return out
}

// The wire argument(s) a request parameter comes from, as dispatcher code: `args[k].x`.
dispatch_args :: proc(a: Arg, k: ^int) -> string {
	i := k^
	k^ += 1
	switch a.type {
	case "int":    return fmt.aprintf("args[%d].i", i)
	case "uint":   return fmt.aprintf("args[%d].u", i)
	case "fixed":  return fmt.aprintf("args[%d].f", i)
	case "string": return fmt.aprintf("args[%d].s", i)
	case "object": return fmt.aprintf("cast(^Resource)args[%d].o", i)
	case "array":  return fmt.aprintf("args[%d].a", i)
	case "fd":     return fmt.aprintf("args[%d].h", i)
	case "new_id":
		if a.iface == "" {
			k^ += 2
			return fmt.aprintf("args[%d].s, args[%d].u, args[%d].n", i, i + 1, i + 2)
		}
		return fmt.aprintf("args[%d].n", i)
	}
	return ""
}

// Parameter type of a request handler.
handler_params :: proc(b: ^strings.Builder, a: Arg) {
	n := ident(a.name)
	switch a.type {
	case "int":    fmt.sbprintf(b, ", %s: i32", n)
	case "uint":   fmt.sbprintf(b, ", %s: u32", n)
	case "fixed":  fmt.sbprintf(b, ", %s: Fixed", n)
	case "string": fmt.sbprintf(b, ", %s: cstring", n)
	case "object": fmt.sbprintf(b, ", %s: ^Resource", n)
	case "array":  fmt.sbprintf(b, ", %s: ^Array", n)
	case "fd":     fmt.sbprintf(b, ", %s: i32", n)
	case "new_id":
		if a.iface == "" {
			fmt.sbprintf(b, ", interface_name: cstring, version: u32, %s: u32", n)
		} else {
			fmt.sbprintf(b, ", %s: u32", n)
		}
	}
}

event_param :: proc(b: ^strings.Builder, a: Arg) -> (field: string) {
	n := ident(a.name)
	switch a.type {
	case "int":    fmt.sbprintf(b, ", %s: i32", n);       return "i"
	case "uint":   fmt.sbprintf(b, ", %s: u32", n);       return "u"
	case "fixed":  fmt.sbprintf(b, ", %s: Fixed", n);     return "f"
	case "string": fmt.sbprintf(b, ", %s: cstring", n);   return "s"
	case "object": fmt.sbprintf(b, ", %s: ^Resource", n); return "o"
	case "new_id": fmt.sbprintf(b, ", %s: ^Resource", n); return "o" // server-created object
	case "array":  fmt.sbprintf(b, ", %s: ^Array", n);    return "a"
	case "fd":     fmt.sbprintf(b, ", %s: i32", n);       return "h"
	}
	return ""
}

emit :: proc(b: ^strings.Builder, protocol: string, ifaces: []Iface) {
	fmt.sbprintf(b, "// Code generated by tools/scanner from the %q protocol. DO NOT EDIT.\n", protocol)
	fmt.sbprintln(b, "package wl\n")
	fmt.sbprintln(b, "import \"core:c\"\n")
	fmt.sbprintln(b, "_ :: c\n")

	// --- interface tables
	{
		for i in ifaces do fmt.sbprintfln(b, "%s_interface: Interface", i.name)
		fmt.sbprintln(b)

		for i in ifaces {
			for kind in ([]string{"req", "evt"}) {
				msgs := i.requests[:] if kind == "req" else i.events[:]
				for m in msgs {
					refs := type_refs(m)
					if len(refs) > 0 {
						fmt.sbprintfln(b, "@(private = \"file\") _%s_%s_%s_types: [%d]^Interface", i.name, kind, m.name, len(refs))
					}
				}
				if len(msgs) > 0 {
					fmt.sbprintfln(b, "@(private = \"file\") _%s_%s: [%d]Message", i.name, kind, len(msgs))
				}
			}
		}

		fmt.sbprintfln(b, "\n@(init, private = \"file\")")
		fmt.sbprintfln(b, "_init_%s_interfaces :: proc \"contextless\" () {{", protocol)
		for i in ifaces {
			for kind in ([]string{"req", "evt"}) {
				msgs := i.requests[:] if kind == "req" else i.events[:]
				for m, idx in msgs {
					refs := type_refs(m)
					types := "nil"
					if len(refs) > 0 {
						fmt.sbprintf(b, "\t_%s_%s_%s_types = {{", i.name, kind, m.name)
						for r, ri in refs {
							if ri > 0 do fmt.sbprint(b, ", ")
							fmt.sbprint(b, r)
						}
						fmt.sbprintln(b, "}")
						types = fmt.aprintf("&_%s_%s_%s_types[0]", i.name, kind, m.name)
					}
					fmt.sbprintfln(b, "\t_%s_%s[%d] = {{%q, %q, %s}}", i.name, kind, idx, m.name, signature(m), types)
				}
			}
			reqs := fmt.aprintf("&_%s_req[0]", i.name) if len(i.requests) > 0 else "nil"
			evts := fmt.aprintf("&_%s_evt[0]", i.name) if len(i.events) > 0 else "nil"
			disp := fmt.aprintf("_%s_dispatch", i.name) if len(i.requests) > 0 else "nil"
			fmt.sbprintfln(b, "\t%s_interface = {{%q, %d, %d, %s, %d, %s, %s}}\n", i.name, i.name, i.version, len(i.requests), reqs, len(i.events), evts, disp)
		}
		fmt.sbprintln(b, "}\n")
	}

	for i in ifaces {
		IFACE := UPPER(i.name)
		Iface_Name := ada_case(i.name)
		fmt.sbprintfln(b, "// ---------------------------------------------------------------- %s\n", i.name)
		fmt.sbprintfln(b, "%s_VERSION :: %d\n", IFACE, i.version)

		// enums
		for e in i.enums {
			fmt.sbprintfln(b, "%s_%s :: enum u32 {{", Iface_Name, ada_case(e.name))
			for entry in e.entries {
				fmt.sbprintfln(b, "\t%s = %s,", enum_entry_name(entry.name), entry.value)
			}
			fmt.sbprintln(b, "}\n")
		}

		// request handler vtable
		if len(i.requests) > 0 {
			fmt.sbprintfln(b, "%s_Requests :: struct {{", Iface_Name)
			for m in i.requests {
				pb := strings.builder_make()
				for a in m.args do handler_params(&pb, a)
				fmt.sbprintfln(b, "\t%s: proc \"c\" (client: ^Client, resource: ^Resource%s),", ident(m.name), strings.to_string(pb))
			}
			fmt.sbprintln(b, "}\n")

			// dispatcher: wire arguments -> typed handler call
			fmt.sbprintfln(b, "@(private = \"file\")")
			fmt.sbprintfln(b, "_%s_dispatch :: proc(impl: rawptr, client: ^Client, resource: ^Resource, opcode: u32, args: []Argument) {{", i.name)
			fmt.sbprintfln(b, "\tvt := (^%s_Requests)(impl)", Iface_Name)
			fmt.sbprintln(b, "\tswitch opcode {")
			for m, opcode in i.requests {
				k := 0
				params := strings.builder_make()
				fds := strings.builder_make() // a request nobody handles still owns its fds
				for a in m.args {
					if a.type == "fd" do fmt.sbprintf(&fds, "%sclose_fd(args[%d].h)", "; " if strings.builder_len(fds) > 0 else "", k)
					strings.write_string(&params, ", ")
					strings.write_string(&params, dispatch_args(a, &k))
				}
				if strings.builder_len(fds) > 0 {
					fmt.sbprintfln(b, "\tcase %d: if vt.%s != nil do vt.%s(client, resource%s)\n\t\telse {{ %s }}", opcode, ident(m.name), ident(m.name), strings.to_string(params), strings.to_string(fds))
				} else {
					fmt.sbprintfln(b, "\tcase %d: if vt.%s != nil do vt.%s(client, resource%s)", opcode, ident(m.name), ident(m.name), strings.to_string(params))
				}
			}
			fmt.sbprintln(b, "\t}")
			fmt.sbprintln(b, "}\n")
		}

		// event senders
		for m, opcode in i.events {
			fmt.sbprintfln(b, "%s_%s_SINCE :: %d", IFACE, UPPER(m.name), m.since)
			pb := strings.builder_make()
			fields: [dynamic]string
			for a in m.args do append(&fields, event_param(&pb, a))
			fmt.sbprintfln(b, "%s_send_%s :: proc \"contextless\" (resource: ^Resource%s) {{", i.name, m.name, strings.to_string(pb))
			if len(m.args) == 0 {
				fmt.sbprintfln(b, "\tresource_post_event_array(resource, %d, nil)", opcode)
			} else {
				fmt.sbprintfln(b, "\targs: [%d]Argument", len(m.args))
				for a, ai in m.args {
					f := fields[ai]
					if f == "o" {
						fmt.sbprintfln(b, "\targs[%d].o = cast(^Object)%s", ai, ident(a.name))
					} else {
						fmt.sbprintfln(b, "\targs[%d].%s = %s", ai, f, ident(a.name))
					}
				}
				fmt.sbprintfln(b, "\tresource_post_event_array(resource, %d, &args[0])", opcode)
			}
			fmt.sbprintln(b, "}\n")
		}
		for m in i.requests {
			if m.since > 1 do fmt.sbprintfln(b, "%s_REQ_%s_SINCE :: %d", IFACE, UPPER(m.name), m.since)
		}
		fmt.sbprintln(b)
	}
}
