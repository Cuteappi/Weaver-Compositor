// Installed applications, for the booth's drawers: the desktop entries a launcher would
// show, sorted into groups, and their icons, found the way icon themes find them.
//
// Desktop entries (freedesktop "Desktop Entry" spec) live in `applications/` under
// XDG_DATA_HOME (~/.local/share) and under every XDG_DATA_DIRS entry, searched in that
// order. A file's id is its path below `applications/` with '/' turned into '-'. The first
// directory that has an id wins, even when that entry is hidden: that is how a user
// hides or overrides a system app with a file of their own.
package wc

import "core:fmt"
import "core:hash"
import "core:log"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:time"
import "core:sys/posix"
import stbi "vendor:stb/image"

App_Group :: enum {
	Favourites,
	Development,
	Internet,
	Graphics,
	Audio_Video,
	Games,
	Office,
	System,
	Settings,
	Utilities,
	Science,
	Other,
}

APP_GROUP_NAMES := [App_Group]string {
	.Favourites  = "FAVOURITES",
	.Development = "DEVELOPMENT",
	.Internet    = "INTERNET",
	.Graphics    = "GRAPHICS",
	.Audio_Video = "AUDIO & VIDEO",
	.Games       = "GAMES",
	.Office      = "OFFICE",
	.System      = "SYSTEM",
	.Settings    = "SETTINGS",
	.Utilities   = "UTILITIES",
	.Science     = "SCIENCE",
	.Other       = "OTHER",
}

App :: struct {
	id:       string, // desktop file id, e.g. "org.xfce.thunar.desktop"
	name:     string,
	exec:     string, // command line, field codes removed (we never pass files or URLs)
	icon:     string, // Icon= (a theme icon name or an absolute path)
	terminal: bool,   // run inside a terminal emulator
	group:    App_Group,
	cats:     string, // Categories=, for picking favourites
	keywords: string, // Keywords=, lower case, for the launcher's search
	program:  string, // the command's program name, lower case ("firefox"), for search
	wm_class: string, // StartupWMClass=, lower case: the app_id its windows report
}

APP_ICON_PX :: 128 // icon textures are this square size

// Every visible application, sorted by name, each in one group. Strings are owned by the
// list (apps_free).
apps_load :: proc() -> [dynamic]App {
	apps := make([dynamic]App)
	seen := make(map[string]bool, allocator = context.temp_allocator)
	for dir in data_dirs() do scan_applications(fmt.tprintf("%s/applications", dir), "", &seen, &apps)
	slice.sort_by(apps[:], proc(a, b: App) -> bool { return strings.to_lower(a.name, context.temp_allocator) < strings.to_lower(b.name, context.temp_allocator) })
	pick_favourites(apps[:])
	return apps
}

// A number that changes when any applications folder changes (a .desktop file added,
// removed or renamed changes its folder's modification time).
apps_dirs_stamp :: proc() -> i64 {
	stamp: i64 = 1
	for dir in data_dirs() {
		t, err := os.modification_time_by_path(fmt.tprintf("%s/applications", dir))
		if err == nil do stamp = stamp * 31 + time.to_unix_nanoseconds(t)
	}
	return stamp
}

apps_free :: proc(apps: ^[dynamic]App) {
	for a in apps {
		delete(a.id)
		delete(a.name)
		delete(a.exec)
		delete(a.icon)
		delete(a.cats)
		delete(a.keywords)
		delete(a.program)
		delete(a.wm_class)
	}
	delete(apps^)
	apps^ = nil
}

// The command that starts an app (Terminal=true apps run inside $WC_TERMINAL or foot;
// `-e` is understood, or ignored as harmless, by the common terminals).
app_command :: proc(a: ^App) -> string {
	if !a.terminal do return a.exec
	term := os.get_env("WC_TERMINAL", context.temp_allocator)
	return fmt.tprintf("%s -e %s", term if term != "" else "foot", a.exec)
}

// XDG_DATA_HOME, then XDG_DATA_DIRS (each once, whatever trailing slashes it was given with).
@(private = "file")
data_dirs :: proc() -> []string {
	dirs := make([dynamic]string, context.temp_allocator)
	home := os.get_env("HOME", context.temp_allocator)
	data_home := os.get_env("XDG_DATA_HOME", context.temp_allocator)
	append(&dirs, data_home if data_home != "" else fmt.tprintf("%s/.local/share", home))
	rest := os.get_env("XDG_DATA_DIRS", context.temp_allocator)
	if rest == "" do rest = "/usr/local/share:/usr/share"
	for entry in strings.split(rest, ":", context.temp_allocator) {
		d := strings.trim_right(entry, "/")
		if d != "" && !slice.contains(dirs[:], d) do append(&dirs, d)
	}
	return dirs[:]
}

@(private = "file")
scan_applications :: proc(dir, prefix: string, seen: ^map[string]bool, out: ^[dynamic]App) {
	infos, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return
	slice.sort_by(infos, proc(a, b: os.File_Info) -> bool { return a.name < b.name })
	for fi in infos {
		if fi.type == .Directory {
			scan_applications(fi.fullpath, fmt.tprintf("%s%s-", prefix, fi.name), seen, out)
			continue
		}
		if !strings.has_suffix(fi.name, ".desktop") do continue
		id := fmt.tprintf("%s%s", prefix, fi.name)
		if id in seen do continue
		seen[id] = true
		if app, ok := parse_desktop_entry(fi.fullpath, id); ok do append(out, app)
	}
}

// Reads the [Desktop Entry] group. Hidden and NoDisplay entries, links and directories
// (Type other than Application) are not apps to launch.
@(private = "file")
parse_desktop_entry :: proc(path, id: string) -> (app: App, ok: bool) {
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil do return
	text := string(data)
	in_entry := false
	type, name, exec, icon, cats, keywords, wm_class: string
	terminal, hidden: bool
	for raw in strings.split_lines_iterator(&text) {
		line := strings.trim_space(raw)
		if line == "" || line[0] == '#' do continue
		if line[0] == '[' {
			in_entry = line == "[Desktop Entry]"
			continue
		}
		eq := strings.index_byte(line, '=')
		if !in_entry || eq < 0 do continue
		value := strings.trim_space(line[eq + 1:])
		switch strings.trim_space(line[:eq]) {
		case "Type":       type = value
		case "Name":       name = value
		case "Exec":       exec = value
		case "Icon":       icon = value
		case "Categories": cats = value
		case "Keywords":   keywords = value
		case "StartupWMClass": wm_class = value
		case "Terminal":   terminal = value == "true"
		case "NoDisplay", "Hidden":
			if value == "true" do hidden = true
		}
	}
	if hidden || type != "Application" || name == "" || exec == "" do return
	cmd := strip_field_codes(unescape(exec))
	if cmd == "" do return
	return App {
		id = strings.clone(id), name = unescape(name, context.allocator), exec = strings.clone(cmd),
		icon = unescape(icon, context.allocator), terminal = terminal, group = category_group(cats), cats = strings.clone(cats),
		keywords = strings.to_lower(unescape(keywords)), program = strings.to_lower(program_name(cmd)),
		wm_class = strings.to_lower(wm_class),
	}, true
}

// The program a command line runs: the first word that is not `env` or a VAR=value
// assignment, without its directory.
@(private = "file")
program_name :: proc(cmd: string) -> string {
	for w in strings.fields(cmd, context.temp_allocator) {
		if w == "env" || strings.contains_rune(w, '=') || strings.has_prefix(w, "-") do continue
		return filepath.base(strings.trim(w, "\"'"))
	}
	return ""
}

// How well `query` (lower case) fuzzy-matches an app: its letters must appear in order in
// the name, the program or a keyword. Matches at the start, at word starts and in unbroken
// runs score higher, a name more than the rest, a short name more than a long one.
// 0 = no match.
app_match :: proc(a: ^App, query: string) -> int {
	best := fuzzy(query, a.name) * 3
	best = max(best, fuzzy(query, a.program) * 2)
	for k in strings.split(a.keywords, ";", context.temp_allocator) do best = max(best, fuzzy(query, k))
	return best
}

@(private = "file")
fuzzy :: proc(query, text: string) -> int {
	if query == "" || text == "" do return 0
	lower :: proc(c: u8) -> u8 { return c + 32 if c >= 'A' && c <= 'Z' else c }
	alnum :: proc(c: u8) -> bool { return c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' }
	score, run, qi := 0, 0, 0
	for i in 0 ..< len(text) {
		if qi == len(query) do break
		if lower(text[i]) != query[qi] {
			run = 0
			continue
		}
		s := 1 + run * 3
		if i == 0 || !alnum(text[i - 1]) do s += 8 // start of a word
		if i == 0 do s += 12                        // ... and of the whole name
		score += s
		run += 1
		qi += 1
	}
	if qi < len(query) do return 0
	return max(score * 8 - len(text), 1)
}

// The spec's escapes in string values: \s \n \t \r \\.
@(private = "file")
unescape :: proc(s: string, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	for i := 0; i < len(s); i += 1 {
		if s[i] == '\\' && i + 1 < len(s) {
			i += 1
			switch s[i] {
			case 's':  strings.write_byte(&b, ' ')
			case 'n':  strings.write_byte(&b, '\n')
			case 't':  strings.write_byte(&b, '\t')
			case 'r':  strings.write_byte(&b, '\r')
			case '\\': strings.write_byte(&b, '\\')
			case:      strings.write_byte(&b, '\\'); strings.write_byte(&b, s[i]) // Exec's own quoting: the shell reads it
			}
			continue
		}
		strings.write_byte(&b, s[i])
	}
	return strings.to_string(b)
}

// Exec field codes (%f %F %u %U %i %c %k, and the deprecated ones) expand to the files,
// URLs, icon or name to open. A tile launches the app on its own, so they all go; %% is a
// literal percent sign.
@(private = "file")
strip_field_codes :: proc(exec: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i := 0; i < len(exec); i += 1 {
		if exec[i] == '%' && i + 1 < len(exec) {
			i += 1
			if exec[i] == '%' do strings.write_byte(&b, '%')
			continue
		}
		strings.write_byte(&b, exec[i])
	}
	return strings.trim_space(strings.to_string(b))
}

// An app with several main categories goes where it is most specific: a game that is also
// a network app is a game, an editor that is also a utility is a development tool.
@(private = "file")
GROUP_PRIORITY := [?]App_Group{.Games, .Graphics, .Audio_Video, .Development, .Office, .Internet, .Settings, .System, .Science, .Utilities, .Other}

@(private = "file")
category_group :: proc(cats: string) -> App_Group {
	rank :: proc(g: App_Group) -> int {
		for p, i in GROUP_PRIORITY do if p == g do return i
		return len(GROUP_PRIORITY)
	}
	best := App_Group.Other
	for c in strings.split(cats, ";", context.temp_allocator) {
		g: App_Group
		switch c {
		case "Game":                       g = .Games
		case "Graphics":                   g = .Graphics
		case "AudioVideo", "Audio", "Video": g = .Audio_Video
		case "Development":                g = .Development
		case "Office":                     g = .Office
		case "Network":                    g = .Internet
		case "Settings":                   g = .Settings
		case "System":                     g = .System
		case "Education", "Science":       g = .Science
		case "Utility":                    g = .Utilities
		case:                              continue
		}
		if rank(g) < rank(best) do best = g
	}
	return best
}

// Favourites: the terminal WC launches, then the user's default browser, file manager and
// text editor (mimeapps.list), falling back to the first app of each kind.
@(private = "file")
pick_favourites :: proc(apps: []App) {
	defaults := mime_defaults()
	term := os.get_env("WC_TERMINAL", context.temp_allocator)
	if term == "" do term = "foot"
	find :: proc(apps: []App, id, cat: string, exe := "", skip_terminal := false) -> int {
		for &a, i in apps do if id != "" && a.id == id do return i
		for &a, i in apps {
			if exe != "" && a.group != .Favourites && filepath.base(strings.fields(a.exec, context.temp_allocator)[0]) == exe do return i
		}
		for &a, i in apps {
			if a.group == .Favourites || (skip_terminal && a.terminal) do continue
			for c in strings.split(a.cats, ";", context.temp_allocator) do if c == cat do return i
		}
		return -1
	}
	picks := [?]int {
		find(apps, "", "TerminalEmulator", exe = term),
		find(apps, defaults[0], "WebBrowser"),
		find(apps, defaults[1], "FileManager"),
		find(apps, defaults[2], "IDE", skip_terminal = true),
	}
	if picks[3] < 0 do picks[3] = find(apps, "", "TextEditor", skip_terminal = true)
	for p in picks do if p >= 0 do apps[p].group = .Favourites
}

// Default apps for https, directories and plain text, from ~/.config/mimeapps.list.
@(private = "file")
mime_defaults :: proc() -> (ids: [3]string) {
	cfg := os.get_env("XDG_CONFIG_HOME", context.temp_allocator)
	if cfg == "" do cfg = fmt.tprintf("%s/.config", os.get_env("HOME", context.temp_allocator))
	data, err := os.read_entire_file_from_path(fmt.tprintf("%s/mimeapps.list", cfg), context.temp_allocator)
	if err != nil do return
	text := string(data)
	in_defaults := false
	for raw in strings.split_lines_iterator(&text) {
		line := strings.trim_space(raw)
		if strings.has_prefix(line, "[") {
			in_defaults = line == "[Default Applications]"
			continue
		}
		eq := strings.index_byte(line, '=')
		if !in_defaults || eq < 0 do continue
		first := strings.split(line[eq + 1:], ";", context.temp_allocator)[0]
		switch line[:eq] {
		case "x-scheme-handler/https", "text/html":
			if ids[0] == "" do ids[0] = first
		case "inode/directory":
			if ids[1] == "" do ids[1] = first
		case "text/plain":
			if ids[2] == "" do ids[2] = first
		}
	}
	return
}

// ---------------------------------------------------------------------------- icons

// Icon themes in lookup order: the user's theme, the themes it inherits from, hicolor.
// Computed once.
@(private = "file")
icon_state: struct {
	ready:      bool,
	themes:     [dynamic]string,
	bases:      [dynamic]string, // directories that hold themes: ~/.icons, <data dir>/icons
	pixmaps:    [dynamic]string,
	cache:      string, // rasterized SVGs: ~/.cache/wc/icons
	no_rsvg:    bool,   // rsvg-convert could not be started: SVG icons get generated faces
	told:       bool,
}

@(private = "file")
icons_init :: proc() {
	st := &icon_state
	if st.ready do return
	st.ready = true
	home := os.get_env("HOME", context.temp_allocator)
	append(&st.bases, fmt.aprintf("%s/.icons", home))
	for d in data_dirs() {
		append(&st.bases, fmt.aprintf("%s/icons", d))
		append(&st.pixmaps, fmt.aprintf("%s/pixmaps", d))
	}
	cache := os.get_env("XDG_CACHE_HOME", context.temp_allocator)
	st.cache = fmt.aprintf("%s/wc/icons", cache if cache != "" else fmt.tprintf("%s/.cache", home))
	add_theme(user_icon_theme())
	add_theme("hicolor")
	log.infof("apps: icon themes %v", st.themes[:])
}

@(private = "file")
add_theme :: proc(name: string) {
	st := &icon_state
	if name == "" || slice.contains(st.themes[:], name) do return
	index := ""
	for b in st.bases {
		if data, err := os.read_entire_file_from_path(fmt.tprintf("%s/%s/index.theme", b, name), context.temp_allocator); err == nil {
			index = string(data)
			break
		}
	}
	if index == "" do return
	append(&st.themes, strings.clone(name))
	for line in strings.split_lines_iterator(&index) {
		if strings.has_prefix(line, "Inherits=") {
			for parent in strings.split(strings.trim_space(line[len("Inherits="):]), ",", context.temp_allocator) do add_theme(strings.trim_space(parent))
			break
		}
	}
}

// The icon theme GTK uses: gsettings, or the GTK 3 settings file.
@(private = "file")
user_icon_theme :: proc() -> string {
	if fp := posix.popen("gsettings get org.gnome.desktop.interface icon-theme 2>/dev/null", "r"); fp != nil {
		buf: [256]u8
		line := ""
		if posix.fgets(raw_data(buf[:]), len(buf), fp) != nil do line = strings.clone(string(cstring(raw_data(buf[:]))), context.temp_allocator)
		posix.pclose(fp)
		name := strings.trim(strings.trim_space(line), "'\"")
		if name != "" do return name
	}
	cfg := os.get_env("XDG_CONFIG_HOME", context.temp_allocator)
	if cfg == "" do cfg = fmt.tprintf("%s/.config", os.get_env("HOME", context.temp_allocator))
	data, err := os.read_entire_file_from_path(fmt.tprintf("%s/gtk-3.0/settings.ini", cfg), context.temp_allocator)
	if err != nil do return ""
	text := string(data)
	for raw in strings.split_lines_iterator(&text) {
		line := strings.trim_space(raw)
		if strings.has_prefix(line, "gtk-icon-theme-name") {
			if eq := strings.index_byte(line, '='); eq >= 0 do return strings.trim(strings.trim_space(line[eq + 1:]), "'\"")
		}
	}
	return ""
}

// Where an icon's file is: theme by theme, a big PNG first, then SVG (it scales), then a
// small PNG; then the pixmaps directories. "" if there is none.
icon_path :: proc(name: string) -> string {
	if name == "" do return ""
	if strings.has_prefix(name, "/") do return name if os.exists(name) else ""
	st := &icon_state
	BIG   :: [?]string{"256x256/apps", "128x128/apps", "512x512/apps", "96x96/apps", "64x64/apps"}
	SVG   :: [?]string{"scalable/apps", "128x128/apps", "96x96/apps", "64x64/apps", "48x48/apps", "apps/scalable", "apps/64", "apps/48"}
	SMALL :: [?]string{"48x48/apps", "apps/48", "32x32/apps", "24x24/apps", "22x22/apps", "16x16/apps"}
	for theme in st.themes {
		for base in st.bases {
			dir := fmt.tprintf("%s/%s", base, theme)
			if !os.is_dir(dir) do continue
			for sub in BIG do if p := fmt.tprintf("%s/%s/%s.png", dir, sub, name); os.exists(p) do return p
			for sub in SVG do if p := fmt.tprintf("%s/%s/%s.svg", dir, sub, name); os.exists(p) do return p
			for sub in SMALL do if p := fmt.tprintf("%s/%s/%s.png", dir, sub, name); os.exists(p) do return p
		}
	}
	for dir in st.pixmaps {
		for ext in ([]string{"png", "svg"}) do if p := fmt.tprintf("%s/%s.%s", dir, name, ext); os.exists(p) do return p
	}
	return ""
}

// The cached PNG of an SVG icon (named after its path, so a theme change finds new ones).
@(private = "file")
svg_cache_path :: proc(svg: string) -> string {
	return fmt.tprintf("%s/%s-%x.png", icon_state.cache, filepath.stem(svg), hash.fnv64a(transmute([]u8)svg))
}

// Icon pictures for some apps, as APP_ICON_PX square premultiplied BGRA images (temp
// memory). SVGs are rasterized once with rsvg-convert, all in parallel, into the cache;
// an app without a usable icon gets a generated face (a colour from its name and its
// initials).
apps_icons :: proc(apps: []^App) -> [][]u32 {
	icons_init()
	st := &icon_state
	paths := make([]string, len(apps), context.temp_allocator)
	pids := make([dynamic]posix.pid_t, context.temp_allocator)
	for a, i in apps {
		p := icon_path(a.icon)
		if strings.has_suffix(p, ".svg") {
			png := svg_cache_path(p)
			if !os.exists(png) && !st.no_rsvg {
				os.make_directory_all(st.cache)
				argv := []cstring{"rsvg-convert", "-w", fmt.ctprintf("%d", APP_ICON_PX), "-h", fmt.ctprintf("%d", APP_ICON_PX), "-o", strings.clone_to_cstring(png, context.temp_allocator), strings.clone_to_cstring(p, context.temp_allocator), nil}
				pid: posix.pid_t
				if posix.posix_spawnp(&pid, "rsvg-convert", nil, nil, raw_data(argv), posix.environ) == .NONE {
					append(&pids, pid)
				} else {
					st.no_rsvg = true
					log.warn("apps: rsvg-convert is not installed: SVG icons get generated faces")
				}
			}
			p = png
		}
		paths[i] = p
	}
	for pid in pids {
		status: i32
		posix.waitpid(pid, &status, {})
	}
	if len(pids) > 0 && !st.told {
		st.told = true
		log.infof("apps: rasterized %d SVG icons with rsvg-convert into %s", len(pids), st.cache)
	}
	out := make([][]u32, len(apps), context.temp_allocator)
	for a, i in apps {
		out[i] = load_icon(paths[i]) if paths[i] != "" else nil
		if out[i] == nil do out[i] = generated_icon(a.name)
	}
	return out
}

// A PNG resampled to APP_ICON_PX square (stb_image_resize: alpha-weighted, in linear
// light), premultiplied BGRA.
@(private = "file")
load_icon :: proc(path: string) -> []u32 {
	if !strings.has_suffix(path, ".png") do return nil
	w, h, ch: i32
	px := stbi.load(strings.clone_to_cstring(path, context.temp_allocator), &w, &h, &ch, 4)
	if px == nil || w <= 0 || h <= 0 do return nil
	defer stbi.image_free(px)
	N :: APP_ICON_PX
	rgba := make([]u8, N * N * 4, context.temp_allocator)
	if stbi.resize_uint8_srgb(px, w, h, 0, raw_data(rgba), N, N, 0, 4, 3, 0) == 0 do return nil
	out := make([]u32, N * N, context.temp_allocator)
	for i in 0 ..< N * N {
		p := rgba[i * 4:]
		a := f32(p[3]) / 255
		out[i] = bgra({f32(p[0]) / 255 * a, f32(p[1]) / 255 * a, f32(p[2]) / 255 * a, a})
	}
	return out
}

@(private = "file")
bgra :: proc(c: [4]f32) -> u32 {
	q :: proc(v: f32) -> u32 { return u32(clamp(v, 0, 1) * 255 + 0.5) }
	return q(c.a) << 24 | q(c.r) << 16 | q(c.g) << 8 | q(c.b)
}

// A face for an app without an icon: a rounded square in a colour from the name's hash,
// with its initials.
generated_icon :: proc(full_name: string) -> []u32 {
	N :: APP_ICON_PX
	// an app_id like com.example.MyApp: name it after its last part
	name := full_name
	if dot := strings.last_index_byte(name, '.'); dot >= 0 && dot + 1 < len(name) && !strings.contains_rune(name, ' ') do name = name[dot + 1:]
	h := hash.fnv32a(transmute([]u8)name)
	col := hsv(f32(h % 360) / 360, 0.55, 0.72)
	col2 := hsv(f32((h + 40) % 360) / 360, 0.65, 0.42)
	initials := make([dynamic]u8, context.temp_allocator)
	for word in strings.fields(name, context.temp_allocator) {
		if len(initials) < 2 && (word[0] < 0x80) do append(&initials, word[0] - 32 if word[0] >= 'a' && word[0] <= 'z' else word[0])
	}
	text := text_canvas(&ui.font_bold, string(initials[:]), N, N, 60)
	out := make([]u32, N * N, context.temp_allocator)
	R :: f32(N) * 0.2
	for y in 0 ..< N {
		for x in 0 ..< N {
			// signed distance to the rounded square, for an anti-aliased edge
			q := [2]f32{abs(f32(x) + 0.5 - N * 0.5), abs(f32(y) + 0.5 - N * 0.5)} - (f32(N) * 0.5 - 4 - R)
			d := math.sqrt(max(q.x, 0) * max(q.x, 0) + max(q.y, 0) * max(q.y, 0)) + min(max(q.x, q.y), 0) - R
			a := clamp(0.5 - d, 0, 1)
			k := f32(x + y) / f32(2 * N) // a diagonal gradient, and a thin light rim
			g := col * (1 - k) + col2 * k
			rim := clamp(1 - abs(d + 3) / 1.5, 0, 1) * 0.35
			c := [4]f32{(g.r + rim) * a, (g.g + rim) * a, (g.b + rim) * a, a}
			ink := f32(text[y * N + x] >> 24) / 255 // white text over it
			c = c * (1 - ink) + {ink, ink, ink, ink}
			out[y * N + x] = bgra(c)
		}
	}
	return out
}

@(private = "file")
hsv :: proc(h, s, v: f32) -> Vec3 {
	k := Vec3{5, 3, 1}
	out: Vec3
	for i in 0 ..< 3 {
		t := math.mod(k[i] + h * 6, 6)
		out[i] = v - v * s * clamp(min(t, 4 - t), 0, 1)
	}
	return out
}

// `text` centred on a w x h transparent canvas, as big as fits up to `max_px` (premultiplied
// white, temp memory).
text_canvas :: proc(font: ^Font, text: string, w, h: i32, max_px: f32) -> []u32 {
	out := make([]u32, w * h, context.temp_allocator)
	if text == "" do return out
	px := max_px
	pix, tw, th := text_image(font, text, px, 0, context.temp_allocator)
	if tw > w || th > h {
		px *= min(f32(w) / f32(tw), f32(h) / f32(th)) * 0.98
		pix, tw, th = text_image(font, text, px, 0, context.temp_allocator)
	}
	ox, oy := (w - tw) / 2, (h - th) / 2
	for y in 0 ..< th {
		for x in 0 ..< tw {
			cx, cy := x + ox, y + oy
			if cx >= 0 && cy >= 0 && cx < w && cy < h do out[cy * w + cx] = pix[y * tw + x]
		}
	}
	return out
}

apps_icons_free :: proc() {
	st := &icon_state
	for s in st.themes do delete(s)
	for s in st.bases do delete(s)
	for s in st.pixmaps do delete(s)
	delete(st.themes)
	delete(st.bases)
	delete(st.pixmaps)
	delete(st.cache)
	st^ = {}
}
