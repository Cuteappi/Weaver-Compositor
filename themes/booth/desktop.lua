-- WC desktop script. Edit and save: the compositor reloads it within half a second.
-- A broken edit is reported on screen and the previous version keeps running.
--
-- API (hotspot ids and workspace numbers are plain integers). A hotspot is something you
-- can click: a workspace's monitor, or the radio's LCD clock.
--   wc.go(n)                fly to workspace n (0 = overview)
--   wc.workspace()          current workspace (0 = overview)
--   wc.workspaces()         number of workspaces
--   wc.hotspot_of(n)        hotspot id of workspace n's monitor
--   wc.clock_hotspot()      hotspot id of the clock
--   wc.pulse(id [, power])  screen glitch          wc.effect(n, "screen"|"crt")
--   wc.veins(id, glow)      screen brightness      wc.dot(n [, size]) CRT pixel size 1..8
--   wc.spawn(cmd)           launch a client        wc.notify(text)
--   wc.lightning()          a lightning strike
--   wc.bind("MOD+G", fn)    keybind (MOD = the compositor modifier)
--   wc.clock_format(fmt)    strftime format for the clock
--   wc.time()  wc.clock()  wc.window_title(n)  print(...)
--   wc.prop(name)           operate a prop as if clicked ("LIGHTS", "RAIN", "FAN",
--                           "RADIO / TUNING", "TAPE DECK A", "03 FEED / POWER", ...)
--   wc.layout([name [, n]]) get or set a workspace's layout: "dwindle", "master", "floating"
--
-- Callbacks: on_update(dt), on_click(id) -> handled?,
--            on_window_open(app_id, title) -> workspace, floats? (e.g. `return nil, true`),
--            on_workspace(n), on_prop(name) -> handled? (props, before their default)

local twelve_hour = false

-- Clicking the clock on the radio toggles 12/24-hour time.
function on_click(id)
  if id == wc.clock_hotspot() then
    twelve_hour = not twelve_hour
    wc.clock_format(twelve_hour and "%I:%M %p" or "%H:%M")
    wc.pulse(id)
    wc.notify(twelve_hour and "12-hour clock" or "24-hour clock")
    return true
  end
  return false -- default: glitch the monitor / fly to its workspace
end

-- Browsers go to workspace 2, chat apps to 3; everything else uses the default rule.
function on_window_open(app_id, title)
  app_id = string.lower(app_id or "")
  if app_id:find("firefox") or app_id:find("chrom") then return 2 end
  if app_id:find("discord") or app_id:find("vesktop") then return 3 end
  return nil
end

-- The workspace you are on glows brighter.
function on_workspace(n)
  for i = 1, wc.workspaces() do
    wc.veins(wc.hotspot_of(i), i == n and 1.1 or 0.45)
  end
end

-- MOD+N cycles the neon colour scheme, MOD+SHIFT+R toggles the rain.
wc.bind("MOD+N", function() wc.prop("LIGHTS") end)
wc.bind("MOD+SHIFT+R", function() wc.prop("RAIN") end)

-- Tuning the radio also says what is on.
function on_prop(name)
  if name == "RADIO / TUNING" then wc.notify("tuning...") end
  return false -- keep the default behaviour
end

-- MOD+L: lightning on demand (it takes over MOD+L, focus right: MOD+Right still does that). MOD+SHIFT+C: every screen goes plain (press again for CRTs).
wc.bind("MOD+L", function() wc.lightning() end)

local retro = true -- every screen starts as a CRT
wc.bind("MOD+SHIFT+C", function()
  retro = not retro
  for i = 1, wc.workspaces() do wc.effect(i, retro and "crt" or "screen") end
  wc.notify(retro and "retro mode" or "modern mode")
end)

-- The clock pulses once a minute, on the minute.
local last_minute = nil
function on_update(dt)
  local minute = wc.clock():sub(1, 5)
  if last_minute and minute ~= last_minute then
    wc.pulse(wc.clock_hotspot(), 0.6)
  end
  last_minute = minute
end
