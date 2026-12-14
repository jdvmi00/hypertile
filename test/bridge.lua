-- Bridge tests: JSON, spec <-> Lua round trips, save/list/load, CLI smoke.
-- Run from the repo root: lua test/bridge.lua

local function shell_out(cmd)
  local p = assert(io.popen(cmd))
  local out = p:read("a")
  p:close()
  return (out:gsub("%s+$", ""))
end

local script_dir = (arg and arg[0] or "test/bridge.lua"):match("^(.*)/[^/]*$") or "."
local root = shell_out("cd '" .. script_dir .. "/..' && pwd")
package.path = root .. "/?.lua;" .. package.path

local tmp = shell_out("mktemp -d /tmp/hypertile-test-XXXXXX")
os.execute("mkdir -p '" .. tmp .. "/layouts' '" .. tmp .. "/runtime'")

-- The bridge resolves its paths at require time; point them into tmp afterwards.
local hypertile = require("hypertile")
local json = require("hypertile-json")
local bridge = require("hypertile-bridge")
bridge.paths.layouts_dir = tmp .. "/layouts"
bridge.paths.rules_dir = tmp .. "/workspace-rules"
bridge.paths.workspace_state_dir = tmp .. "/workspace-layouts"
bridge.paths.runtime = tmp .. "/runtime"
bridge.paths.displays_path = tmp .. "/confirmed.json"
bridge.paths.scene_state_path = tmp .. "/scene-state.json"
bridge.looknfeel_path = tmp .. "/looknfeel.lua"

local failures, checks = 0, 0
local function check(cond, msg)
  checks = checks + 1
  if not cond then
    failures = failures + 1
    print("FAIL: " .. msg)
  end
end

-- File text, or "" when it is missing, so a missing file fails a check
-- instead of crashing the run.
local function slurp(path)
  return bridge.read_file(path) or ""
end

local function exists(path)
  local f = io.open(path, "r")
  if f then
    f:close()
    return true
  end
  return false
end

local function deep_equal(a, b, path)
  path = path or "$"
  if type(a) ~= type(b) then
    return false, path .. ": " .. type(a) .. " vs " .. type(b)
  end
  if type(a) ~= "table" then
    if a == b then
      return true
    end
    return false, path .. ": " .. tostring(a) .. " vs " .. tostring(b)
  end
  for k, v in pairs(a) do
    local ok, why = deep_equal(v, b[k], path .. "." .. tostring(k))
    if not ok then
      return false, why
    end
  end
  for k in pairs(b) do
    if a[k] == nil then
      return false, path .. "." .. tostring(k) .. ": missing on left"
    end
  end
  return true
end

---------------------------------------------------------------------------
-- 1. JSON
---------------------------------------------------------------------------
do
  local doc = {
    name = "x",
    n = 0.2,
    i = 3,
    neg = -1.5,
    s = 'quote " backslash \\ newline \n tab \t',
    t = true,
    f = false,
    list = { 1, "two", { three = 3 } },
    empty_obj = {},
    empty_arr = json.array({}),
    nested = { a = { b = { c = "deep" } } },
  }
  local text = json.encode(doc)
  local back = json.decode(text)
  local ok, why = deep_equal(bridge.plain(doc), bridge.plain(back))
  check(ok, "json round trip: " .. tostring(why))
  check(text:find('"empty_arr": %[%]'), "empty array encodes as []")
  check(text:find('"empty_obj": {}'), "empty object encodes as {}")
  check(json.encode({ b = 1, a = 2 }):find('"a": 2,\n  "b": 1'), "object keys are sorted")
  check(json.encode({ 0.6 }):find("0.6") and json.encode({ 2 }) == "[\n  2\n]", "numbers: floats stay short, integers have no decimal")
  local bad_ok, err = pcall(json.decode, '{"a": [1, 2}')
  check(not bad_ok and tostring(err):find("line 1 col"), "decode error reports position: " .. tostring(err))
  check(json.decode('"\\u00e9"') == "é", "unicode escape decodes to UTF-8")
end

---------------------------------------------------------------------------
-- 2. load_file reads the shipped layouts through the recording stub
---------------------------------------------------------------------------
local quad_spec, ultra_spec
do
  local entries, err = bridge.load_file(root .. "/layouts/quad.lua")
  check(entries and #entries == 1 and entries[1].name == "quad", "quad.lua loads: " .. tostring(err))
  quad_spec = entries and entries[1].spec
  check(quad_spec and quad_spec.fill[8] == "left" and quad_spec.columns[2].rows[2].columns[2].name == "br", "quad spec content intact")

  entries, err = bridge.load_file(root .. "/layouts/ultrawide.lua")
  check(entries and entries[1].name == "ultrawide", "ultrawide.lua loads: " .. tostring(err))
  ultra_spec = entries and entries[1].spec

  local bad, berr = bridge.load_file(root .. "/does-not-exist.lua")
  check(bad == nil and berr, "missing file reports an error")
end

---------------------------------------------------------------------------
-- 3. serialize -> load round trip, and JSON round trip
---------------------------------------------------------------------------
do
  for _, case in ipairs({ { "quad", quad_spec }, { "ultrawide", ultra_spec } }) do
    local name, spec = case[1], case[2]
    local lua_src = bridge.serialize(name, spec)
    local path = tmp .. "/rt-" .. name .. ".lua"
    local f = assert(io.open(path, "w"))
    f:write(lua_src)
    f:close()
    local back = bridge.load_file(path)
    check(back and back[1].name == name, name .. ": serialized file loads")
    local ok, why = deep_equal(spec, back and back[1].spec)
    check(ok, name .. ": serialize/load round trip: " .. tostring(why))

    local text = bridge.to_json(name, spec)
    local jname, jspec = bridge.from_json(text)
    check(jname == name, name .. ": from_json name")
    ok, why = deep_equal(spec, jspec)
    check(ok, name .. ": JSON round trip: " .. tostring(why))
    -- The compiled result must be identical too (what actually places windows).
    local c1, c2 = hypertile.compile(spec), hypertile.compile(jspec)
    ok, why = deep_equal(c1, c2)
    check(ok, name .. ": compiled specs identical after JSON: " .. tostring(why))
  end

  -- Readable output: leaves on one line, containers expanded, rules ordered.
  local src = bridge.serialize("demo", {
    columns = { { name = "a", w = 0.3 }, { w = 0.7, rows = { { name = "b" }, { name = "c", h = 2 } } } },
    fill = { "b", "c", "a" },
    rules = { { slot = "a", class = "^foo$" } },
    capacity = { a = 1 },
    empty = "keep",
  })
  check(src:find('{ name = "a", w = 0.3 },', 1, true), "leaf serialized on one line")
  check(src:find('{ class = "^foo$", slot = "a" }', 1, true), "rule keys ordered class before slot")
  check(src:find('fill = { "b", "c", "a" },', 1, true), "flat string list on one line")
  check(src:find('local hypertile = require("hypr.hypertile")', 1, true), "file requires the engine by config module name")
end

---------------------------------------------------------------------------
-- 4. validate / from_json rejects bad input with useful messages
---------------------------------------------------------------------------
do
  local ok, err = bridge.validate("bad name!", quad_spec)
  check(not ok and err:find("invalid layout name"), "name with spaces/punctuation rejected")
  ok, err = bridge.validate("dup", { columns = { { name = "a" }, { name = "a" } } })
  check(not ok and err:find("duplicate"), "duplicate slots rejected: " .. tostring(err))
  ok, err = bridge.validate("x", { columns = { { name = "a" } }, fill = { "zzz" } })
  check(not ok and err:find("unknown slot"), "unknown fill slot rejected: " .. tostring(err))
  local n, e = bridge.from_json("not json")
  check(n == nil and e:find("json:"), "from_json reports parse errors")
  n, e = bridge.from_json('{"spec": {}}')
  check(n == nil and e:find("expected"), "from_json requires name and spec")
end

---------------------------------------------------------------------------
-- 5. save / list / load / remove against a temp layouts dir
---------------------------------------------------------------------------
do
  local path, err = bridge.save("quad", quad_spec)
  check(path == tmp .. "/layouts/quad.lua", "save writes to layouts dir: " .. tostring(err))
  path, err = bridge.save("ultrawide", ultra_spec)
  check(path ~= nil, "save second layout: " .. tostring(err))
  local list = bridge.list()
  check(#list == 2 and list[1].name == "quad" and list[2].name == "ultrawide", "list returns both, sorted by file name")
  local spec = bridge.load("quad")
  local ok, why = deep_equal(spec, quad_spec)
  check(ok, "load returns the saved spec: " .. tostring(why))

  -- A broken file is reported, not fatal.
  local f = assert(io.open(tmp .. "/layouts/broken.lua", "w"))
  f:write("this is not lua (")
  f:close()
  list = bridge.list()
  local broken
  for _, e in ipairs(list) do
    if e.name == "broken" then
      broken = e
    end
  end
  check(broken and broken.error, "broken layout file listed with an error")
  check(#list == 3, "other layouts still listed alongside the broken one")

  local removed = bridge.remove("broken")
  check(removed and not bridge.load("broken"), "remove deletes the file")
  local none, nerr = bridge.remove("broken")
  check(none == nil and nerr, "removing a missing layout reports an error")
  check(bridge.save("bad name", quad_spec) == nil, "save refuses invalid names")
end

---------------------------------------------------------------------------
-- 6. Compositor calls use a fake hyprctl so the protocol is exercised
---------------------------------------------------------------------------
do
  local original_dir = bridge.paths.layouts_dir
  bridge.paths.layouts_dir = tmp .. "/transfer-layouts"
  local spec = bridge.plain(quad_spec)
  spec.layout_id = "original-layout"
  spec.columns[1].id = "original-zone"
  spec.rounding, spec.in_cycle = 12, false
  spec.gaps = { inner = 4, outer = 8 }
  assert(bridge.save("shared", spec))
  local original = slurp(bridge.layout_path("shared"))
  local text = assert(bridge.export_layout("shared"))
  local name, decoded = bridge.from_json(text)
  check(name == "shared" and deep_equal(decoded, spec), "export preserves every spec field")
  local export_path = tmp .. "/Jim's exported layout.json"
  check(bridge.export_layout("shared", export_path) == export_path, "export supports spaces and quotes in paths")
  check(slurp(export_path) == text, "file and stdout exports match")
  check(not bridge.export_layout("shared", export_path), "export refuses to overwrite by default")
  check(bridge.export_layout("shared", export_path, true), "explicit export overwrite succeeds")
  check(not bridge.export_layout("missing", export_path, true) and slurp(export_path) == text,
    "missing layout export leaves the destination untouched")
  check(not bridge.export_layout("shared", tmp .. "/missing/dir/out.json"), "export reports unwritable destinations")
  local imported, path = bridge.import_layout(text)
  check(imported == "shared-2" and path == bridge.layout_path("shared-2"), "import adds a suffix on collision")
  local back = assert(bridge.load(imported))
  spec.layout_id, spec.columns[1].id = nil, nil
  check(deep_equal(back, spec), "import preserves geometry and settings but clears scene identities")
  check(slurp(bridge.layout_path("shared")) == original, "import does not change the original")
  check(bridge.import_layout(text) == "shared-3", "repeated import picks another unused suffix")
  check(bridge.import_layout(text, "custom") == "custom", "import supports a chosen name")
  check(not bridge.import_layout(text, "../escape"), "import refuses path traversal in a chosen name")
  local broken = assert(io.open(bridge.layout_path("broken"), "w")); broken:write("not Lua"); broken:close()
  check(bridge.import_layout(text, "broken") == "broken-2", "import preserves broken existing files")
  -- A registered name can differ from the filename; both must be reserved.
  local alias = assert(io.open(bridge.layout_path("alias"), "w")); alias:write(bridge.serialize("registered", spec)); alias:close()
  check(bridge.import_layout(text, "registered") == "registered-2", "import reserves registered names as well as filenames")
  local before = #bridge.list()
  for _, bad in ipairs({"not JSON", "[]", '{"name":"../escape","spec":{"name":"a"}}',
      '{"name":"invalid","spec":{"columns":[{"name":"a"}],"fill":["missing"]}}',
      '{"name":"overflow","spec":{"name":"a","w":1e999}}',
      '{"name":"keyword","spec":{"name":"a","end":true}}',
      'os.execute("touch ' .. tmp .. '/executed")'}) do
    check(not bridge.import_layout(bad), "invalid import is rejected")
  end
  check(#bridge.list() == before and not exists(tmp .. "/executed"), "invalid imports neither persist nor execute input")
  -- Exclusive writes also refuse symlinks, including ones with missing targets.
  os.execute("ln -s '" .. tmp .. "/missing-target' '" .. bridge.layout_path("linked") .. "'")
  check(not bridge.import_layout(text, "linked") and not exists(tmp .. "/missing-target"), "import cannot clobber a dangling symlink")
  bridge.paths.layouts_dir = original_dir
end

do
  -- A fake hyprctl that runs `eval dofile(...)` chunks under plain lua with
  -- a stub `hl`, so query()/preview()/apply() are tested end to end.
  local fake = tmp .. "/fake-hyprctl"
  local f = assert(io.open(fake, "w"))
  f:write(([[#!/usr/bin/env bash
log="%s/hyprctl.log"
echo "$*" >> "$log"
case "$1" in
  eval)
    code="$2"
    file="${code#dofile(\"}"; file="${file%%\")}"
    if grep -q HYPERTILE_FAKE_FAIL "$file"; then echo "error: forced failure"; exit 1; fi
    lua -e '
      hl = {
        get_active_workspace = function() return { id = 3, name = "3", tiled_layout = "lua:quad" } end,
        get_active_monitor = function() return { name = "DP-1", x = 0, y = 0, width = 5120, height = 2880, scale = 2, reserved = { top = 26, right = 0, bottom = 0, left = 0 } } end,
        get_config = function(k)
          if k == "general.gaps_out" then return { top = 10, right = 10, bottom = 10, left = 10 } end
          if k == "general.gaps_in" then return { top = 5, right = 5, bottom = 5, left = 5 } end
          if k == "general.border_size" then return 2 end
          if k == "general.layout" then return "scrolling" end
          if k == "decoration.rounding" then return 6 end
        end,
        get_windows = function() return { { class = "chromium", title = "Docs\ttab", workspace = { id = 1 }, address = "0x1", floating = false }, { class = "ghostty", title = "sh", workspace = { id = 3 }, address = "0x2", floating = true } } end,
        timer = function(cb, opts) local f = io.open("%s/dispatch.log", "a"); f:write("timer ", tostring(opts.timeout), " ", tostring(opts.type), "\n"); f:close(); if opts.type ~= "repeat" then cb() end; return { set_enabled = function() end } end,
        get_workspace = function(id) return { id = id, tiled_layout = "lua:quad" } end,
        get_workspaces = function() return { { name = "special:qconsole", special = true, monitor = { name = "DP-1" }, tiled_layout = "lua:quad", windows = 1, active = false }, { id = -99, name = "special:scratchpad", monitor = { name = "DP-1" }, tiled_layout = "dwindle", windows = 1, active = false }, { id = 3, name = "3", monitor = { name = "DP-1" }, tiled_layout = "lua:quad", windows = 2, active = true }, { id = 1, name = "1", monitor = { name = "DP-1" }, tiled_layout = "dwindle", windows = 1, active = false } } end,
        workspace_rule = function(spec)
          local function g(v) if type(v) == "table" then return "css" .. tostring(v.top) end return tostring(v) end
          local f = io.open("%s/rule.log", "a"); f:write(spec.workspace, " ", spec.layout, " in=", g(spec.gaps_in), " out=", g(spec.gaps_out), " border=", g(spec.border_size), "\n"); f:close()
        end,
        window_rule = function(spec)
          local f = io.open("%s/rule.log", "a"); f:write("window ", tostring(spec.match.workspace), " float=", tostring(spec.match.float), " rounding=", tostring(spec.rounding), "\n"); f:close()
        end,
        layout = { register = function() end },
        dispatch = function(d) local f = io.open("%s/dispatch.log", "a"); f:write(tostring(d), "\n"); f:close() end,
        dsp = { window = { resize = function(opts) return "resize x=" .. opts.x .. " relative=" .. tostring(opts.relative) end }, layout = function(msg) return "layout " .. msg end },
      }
      o = { workspace_mode = function(spec)
        local f = io.open("%s/omarchy.log", "a"); f:write(spec.workspace, " ", spec.mode, "\n"); f:close()
      end }
      package.preload["hypr.hypertile"] = function() return dofile("%s/hypertile.lua") end
      package.loaded["hypr.hypertile-modes"] = dofile("%s/hypertile-modes.lua")
      package.loaded["hypr.hypertile-modes"].attach("%s/omarchy-state")
      '"$code"'
    ' && echo ok
    ;;
  reload) echo ok ;;
  configerrors) echo "" ;;
esac
]]):format(tmp, tmp, tmp, tmp, tmp, tmp, root, root, tmp))
  f:close()
  os.execute("mkdir -p '" .. tmp .. "/omarchy-state/omarchy/workspace-layouts'")
  local floating = assert(io.open(tmp .. "/omarchy-state/omarchy/workspace-layouts/1.lua", "w"))
  floating:write('o.workspace_mode({ workspace = "1", mode = "floating" })\n')
  floating:close()
  os.execute("chmod +x '" .. fake .. "'")
  bridge.hyprctl_bin = fake
  local fake_shell = tmp .. "/fake-shell"
  local sf = assert(io.open(fake_shell, "w"))
  sf:write("#!/usr/bin/env bash\necho \"$*\" >> '" .. tmp .. "/shell.log'\n")
  sf:write('if [[ "$1 $2" == "hypertile cycle" ]]; then echo "${TEST_OVERLAY_REPLY:-unhandled}"; fi\n')
  sf:close()
  os.execute("chmod +x '" .. fake_shell .. "'")
  bridge.shell_bin = fake_shell

  local active, err = bridge.active_workspace()
  check(active and active.id == 3 and active.layout == "lua:quad" and active.floating == false, "active_workspace parses the compositor answer: " .. tostring(err))

  local ok, perr = bridge.preview("quad", quad_spec, 3)
  check(ok, "preview evaluates without error: " .. tostring(perr))
  local rules = slurp(tmp .. "/rule.log")
  check(rules:find("3 lua:quad in=css5 out=css10 border=2"), "preview rule falls back to global gaps/border: " .. rules)
  local gapped = bridge.plain(quad_spec); gapped.gaps = { inner = 0, outer = 24 }; gapped.border = 0
  check(bridge.preview("quad", gapped, 3), "preview with gaps")
  rules = slurp(tmp .. "/rule.log")
  check(rules:find("3 lua:quad in=0 out=24 border=0"), "preview rule carries the layout's gutters: " .. rules)
  local src = bridge.rule_source("7", "lua:x", { gaps = { inner = 3 } })
  check(src:find('gaps_in = 3') and src:find('gaps_out = hl.get_config%("general.gaps_out"%)'), "rule_source mixes literal and global fields: " .. src)
  local rsrc = bridge.rule_source(2, "lua:x", { rounding = 14 })
  check(rsrc:find("rounding = 14 })", 1, true), "a layout's rounding rides on the window rule: " .. rsrc)
  check(src:find('hl.window_rule({ name = "hypertile-workspace-7", match = { workspace = "7", float = false }, rounding = hl.get_config("decoration.rounding") })', 1, true), "rule_source names the rounding rule per workspace so re-applies replace it: " .. src)
  check(not exists(tmp .. "/dispatch.log"), "preview writes the rule only: no resize, no timer (the compositor re-places windows itself)")

  local failed, ferr = bridge.eval_file("-- HYPERTILE_FAKE_FAIL\nreturn 1")
  check(failed == nil and tostring(ferr):find("forced failure", 1, true), "eval_file returns nil, err when hyprctl fails: " .. tostring(ferr))

  local geo, gerr = bridge.geometry()
  check(geo ~= nil, "geometry() answers: " .. tostring(gerr))
  check(geo and geo.monitor.width == 2560 and geo.monitor.height == 1440, "geometry divides by scale (logical size)")
  check(geo and geo.area.x == 10 and geo.area.y == 36 and geo.area.w == 2540 and geo.area.h == 1394,
    "geometry area = monitor minus reserved minus gaps: " .. (geo and (geo.area.x .. "," .. geo.area.y .. " " .. geo.area.w .. "x" .. geo.area.h) or "nil"))
  check(geo and geo.workspace.id == 3 and geo.workspace.layout == "lua:quad" and geo.workspace.floating == false, "geometry carries the workspace")
  check(geo and geo.gaps_in == 5 and geo.border_size == 2, "geometry reports global inner gap and border")

  local layout, id = bridge.apply("ultrawide")
  check(layout == "lua:ultrawide" and id == "3", "apply defaults to the active workspace and adds lua: prefix")
  check(slurp(tmp .. "/omarchy.log") == "3 lua:ultrawide\n", "a persisted apply is Omarchy's mode for the workspace: " .. slurp(tmp .. "/omarchy.log"))
  check(slurp(tmp .. "/shell.log") == "", "no Omarchy file, no word to Omarchy's bar")
  check(not exists(tmp .. "/dispatch.log"), "apply writes the rule only: no resize, no timer, no re-apply")
  check(bridge.heal() == "3", "heal defaults to the active workspace")
  local healed = slurp(tmp .. "/dispatch.log")
  -- The fake registers no layout, so heal falls back to the plain nudge; the
  -- source itself must carry the jiggle logic.
  check(healed:find("resize x=0"), "heal nudges: " .. healed)
  local hsrc = bridge.heal_source(8)
  check(hsrc:find("__st.jiggle = 8", 1, true) and hsrc:find("timeout = 120", 1, true) and hsrc:find("__st.jiggle = false", 1, true), "heal_source jiggles workspace 8 on, then off after 120ms")
  local persisted = slurp(tmp .. "/workspace-rules/3.lua")
  check(persisted:find('workspace = "3", layout = "lua:ultrawide", gaps_in = hl.get_config', 1, true), "apply persists a workspace_rule with gutters: " .. persisted)
  os.execute("mkdir -p '" .. tmp .. "/workspace-layouts'")
  local legacy = assert(io.open(tmp .. "/workspace-layouts/3.lua", "w")); legacy:write('hl.workspace_rule({ workspace = "3", layout = "dwindle" })\n'); legacy:close()
  bridge.apply("ultrawide", 3)
  check(not exists(tmp .. "/workspace-layouts/3.lua"), "apply removes Omarchy's file for the workspace so it cannot override ours at reload")
  local told = slurp(tmp .. "/shell.log")
  check(told:find("omarchy.workspaces refresh", 1, true) and told:find("omarchy.dock refresh", 1, true),
    "Omarchy's bar and dock reread the mode after apply removes its file: " .. told)
  bridge.save("gappy", gapped)
  bridge.apply("gappy", 4)
  local persisted4 = slurp(tmp .. "/workspace-rules/4.lua")
  check(persisted4:find("gaps_in = 0, gaps_out = 24, border_size = 0", 1, true), "apply of a saved layout carries its gaps: " .. persisted4)
  bridge.remove("gappy")
  local live, live_id = bridge.apply("quad", 5, { persist = false })
  check(live == "lua:quad" and live_id == "5" and not exists(tmp .. "/workspace-rules/5.lua"), "apply with persist = false writes no rule file")
  check(not slurp(tmp .. "/omarchy.log"):find("5 ", 1, true), "apply with persist = false leaves Omarchy's mode alone")

  -- Unknown layouts and unsafe names never reach the compositor or the disk.
  local missing, merr = bridge.apply("typo", 9)
  check(missing == nil and tostring(merr):find("no layout named typo", 1, true) and not exists(tmp .. "/workspace-rules/9.lua"), "apply of an unknown layout fails without writing a rule: " .. tostring(merr))
  local badws, bwerr = bridge.apply("quad", "../x")
  check(badws == nil and tostring(bwerr):find("invalid workspace id", 1, true), "apply refuses a non-numeric workspace id: " .. tostring(bwerr))
  local badrm, brerr = bridge.remove("../x")
  check(badrm == nil and tostring(brerr):find("invalid layout name", 1, true), "remove refuses a name with path characters: " .. tostring(brerr))
  local badrn, brnerr = bridge.rename("quad", "../x")
  check(badrn == nil and tostring(brnerr):find("invalid layout name", 1, true), "rename refuses a name with path characters: " .. tostring(brnerr))
  local badpath, bperr = bridge.layout_path("a/b")
  check(badpath == nil and tostring(bperr):find("invalid layout name", 1, true), "layout_path refuses a name with a slash")

  -- Loadable Lua can still describe a layout the compositor cannot register.
  for _, case in ipairs({
    { spec = { columns = { { name = "a" }, { name = "a" } } }, error = "duplicate" },
    { spec = { name = "a", empty = "invalid" }, error = "empty" },
    { spec = { name = "a", border = "thin" }, error = "border" },
    { spec = { name = "a", gaps = { inner = "small" } }, error = "gaps.inner" },
    { spec = { name = "a", rounding = "round" }, error = "rounding" },
  }) do
    local file = assert(io.open(tmp .. "/layouts/invalid.lua", "w"))
    file:write(bridge.serialize("invalid", case.spec)); file:close()
    local entry
    for _, item in ipairs(bridge.list()) do if item.name == "invalid" then entry = item end end
    check(entry and entry.error and entry.error:find(case.error, 1, true) and not entry.spec,
      "invalid layout is listed with its compilation error: " .. case.error)
    local before_rules = slurp(tmp .. "/rule.log")
    local result, err = bridge.apply("invalid", 9)
    check(not result and tostring(err):find(case.error, 1, true) and slurp(tmp .. "/rule.log") == before_rules
      and not exists(tmp .. "/workspace-rules/9.lua"), "invalid apply changes no live or persisted rule")
    check(not table.concat(bridge.cycle_names(), ","):find("invalid", 1, true), "invalid layout stays out of cycle")
  end
  os.remove(tmp .. "/layouts/invalid.lua")

  -- The name the shell shows, and the SUPER+L cycle.
  check(bridge.display_name("lua:columns") == "columns" and bridge.display_name("dwindle") == "Dwindle" and bridge.display_name("") == "", "display_name strips lua: and capitalises built-ins")
  local names = { "a", "b" }
  check(bridge.cycle_target("lua:a", names) == "lua:b" and bridge.cycle_target("lua:b", names) == "dwindle" and bridge.cycle_target("dwindle", names) == "lua:a", "cycle_target walks layouts then dwindle and wraps")
  check(bridge.cycle_target("lua:a", names, true) == "dwindle" and bridge.cycle_target("dwindle", names, true) == "lua:b", "cycle_target --reverse walks back")
  check(bridge.cycle_target("scrolling", names) == "lua:a" and bridge.cycle_target("scrolling", names, true) == "dwindle", "a layout outside the cycle starts it over")

  -- A burst of presses builds one request; only the last press applies it.
  bridge.paths.runtime = tmp .. "/runtime"
  local on_disk = bridge.cycle_names()
  local t1, s1 = bridge.cycle_request("3", "dwindle", false)
  local t2, s2 = bridge.cycle_request("3", "dwindle", false)
  check(t1 == bridge.cycle_target("dwindle", on_disk) and s1 == 1, "the first press targets the next layout: " .. tostring(t1))
  check(t2 == bridge.cycle_target(t1, on_disk) and s2 == 2, "the second press steps on from the pending target: " .. tostring(t2))
  local rules_before = slurp(tmp .. "/rule.log")
  check(bridge.cycle_commit("3", 1) == false and slurp(tmp .. "/rule.log") == rules_before, "a superseded press applies nothing")
  local applied = bridge.cycle_commit("3", 2)
  check(applied == t2 and slurp(tmp .. "/rule.log"):sub(#rules_before + 1):find("3 " .. t2, 1, true), "the last press applies its target: " .. tostring(applied))
  check(bridge.cycle_pending("3") == nil and bridge.cycle_commit("3", 2) == false, "the request is cleared once applied")

  -- The word to the shell: OSD only when asked, the bar refresh always.
  os.remove(tmp .. "/shell.log")
  bridge.notify_shell("lua:quad", true)
  bridge.notify_shell("dwindle", false)
  local shell_log = slurp(tmp .. "/shell.log")
  check(shell_log:find('osd show {"duration": 1200, "icon": "\u{F0575}", "message": "quad"}', 1, true) or shell_log:find('"message": "quad"', 1, true), "notify_shell flashes the display name in the OSD: " .. shell_log)
  check(not shell_log:find('"message": "Dwindle"', 1, true), "notify_shell keeps quiet without osd")
  check(select(2, shell_log:gsub("hypertile%-bar refresh", "")) == 2, "notify_shell refreshes the bar widget on every switch: " .. shell_log)

  local wins = bridge.windows()
  check(wins and #wins == 2 and wins[1].class == "chromium" and wins[1].workspace == 1 and wins[2].floating == true, "windows() parses the compositor answer")
  check(wins and wins[1].title == "Docs tab", "windows() flattens tabs in titles: " .. tostring(wins and wins[1].title))
  local wss = bridge.workspaces()
  check(wss and #wss == 2 and wss[1].id == 1 and wss[2].id == 3 and wss[2].active and wss[2].monitor == "DP-1", "workspaces() sorted by id with monitor and active flag")
  check(wss and wss[1].floating == true and wss[1].layout == "dwindle" and wss[2].floating == false,
    "a workspace Omarchy saved as floating reads back floating over its tiled layout")
  local resolve = bridge.workspace_layout_source
  bridge.workspace_layout_source = function() error("live queries must not resolve saved preferences") end
  local live_wss = bridge.workspaces(true)
  check(live_wss and #live_wss == 2 and live_wss[2].layout == "lua:quad" and not live_wss[2].layout_source,
    "live workspace queries bypass saved preferences")
  bridge.workspace_layout_source = resolve
  local real_query = bridge.query
  bridge.query = function()
    return table.concat({
      "nil\tzeta\tDP-1\tlua:quad\tfalse\t1\tfalse",
      "2\t2\tDP-1\tlua:quad\tfalse\t1\ttrue",
      "nil\talpha\tDP-1\tdwindle\tfalse\t0\tfalse",
    }, "\n")
  end
  local named_wss = bridge.workspaces()
  bridge.query = real_query
  check(named_wss and #named_wss == 3
    and named_wss[1].selector == "2" and named_wss[2].selector == "name:alpha" and named_wss[3].selector == "name:zeta",
    "named workspaces without numeric id sort alphabetically after numbered ones")

  -- default layout: read and replace general.layout in a temp looknfeel.lua
  local lf = assert(io.open(bridge.looknfeel_path, "w"))
  lf:write('-- comment\nhl.config({\n  general = {\n    layout = "lua:quad",\n    gaps_in = 5,\n  },\n})\n')
  lf:close()
  check(bridge.default_layout() == "lua:quad", "default_layout reads general.layout")
  check(bridge.set_default_layout("ultrawide") == "lua:ultrawide", "set_default_layout adds the lua: prefix")
  check(bridge.default_layout() == "lua:ultrawide", "set_default_layout replaced the value in place")
  local after = slurp(bridge.looknfeel_path)
  check(after:find("gaps_in = 5", 1, true) and after:find("-- comment", 1, true), "everything else in looknfeel.lua is untouched")
  check(slurp(bridge.looknfeel_path .. ".bak"):find('layout = "lua:quad"', 1, true), "set_default_layout keeps the previous text as .bak")
  check(bridge.set_default_layout("dwindle") == "dwindle", "built-in layout names pass through")

  for _, literal in ipairs({ '"lua:quad"', "'lua:quad'", "[=[lua:quad]=]" }) do
    local text = [==[-- general = { layout = "comment" }
local note = "general = { layout = 'string' }"
--[=[ general = { layout = "long-comment" } ]=]
hl.config({ general = { snap = { enabled = true, layout = "nested" },
  note = "} -- escaped \" brace", another = [=[{ layout = "long-string" }]=],
  -- layout = "ignored"
  layout = ]==] .. literal .. [==[, gaps_in = 5 }, decoration = { rounding = 4 } })
]==]
    local file = assert(io.open(bridge.looknfeel_path, "w")); file:write(text); file:close()
    check(bridge.default_layout() == "lua:quad", "nested general table locates the actual layout literal")
    check(bridge.set_default_layout("dwindle") == "dwindle", "nested default can be changed")
    local prefix, suffix = text:match("^(.*\n  layout = ).-(, gaps_in.*)$")
    check(slurp(bridge.looknfeel_path) == prefix .. '"dwindle"' .. suffix,
      "updating default preserves nested fields, comments and strings exactly")
  end
  for _, inherited in ipairs({
    '-- general = { layout = "dwindle" }\n',
    'hl.config({ general = { gaps_in = 5 } })\n',
    '',
  }) do
    local file = assert(io.open(bridge.looknfeel_path, "w")); file:write(inherited); file:close()
    check(bridge.default_layout() == "scrolling", "missing override resolves effective inherited layout")
    check(bridge.set_default_layout("quad") == "lua:quad", "can create the first layout override")
    local saved = slurp(bridge.looknfeel_path)
    check(saved:sub(1, #inherited) == inherited, "adding override preserves existing source")
    check(slurp(bridge.looknfeel_path .. ".bak") == inherited, "first override backs up original source")
    local effective = { gaps_in = 5 }
    local config = assert(load(saved, "=looknfeel", "t", { hl = { config = function(settings)
      for k, v in pairs(settings.general) do effective[k] = v end
    end } }))
    config()
    check(effective.layout == "lua:quad" and effective.gaps_in == 5, "added override executes without losing other settings")
    check(bridge.default_layout() == "lua:quad", "new override reads back")
    bridge.set_default_layout("dwindle")
    check(select(2, slurp(bridge.looknfeel_path):gsub("Default layout saved by Hypertile", "")) == 1,
      "subsequent changes replace the added override")
  end
  do
    local file = assert(io.open(bridge.looknfeel_path, "w")); file:write('-- inherited\n'); file:close()
    local query = bridge.query
    bridge.query = function() return nil, "compositor unavailable" end
    local value, err = bridge.default_layout()
    check(not value and err == "compositor unavailable", "inherited read reports compositor failure")
    bridge.query = query
  end
  local file = assert(io.open(bridge.looknfeel_path, "w"))
  file:write('general = { snap = { layout = "nested" }, layout = "lua:" .. name }'); file:close()
  check(not bridge.default_layout() and not bridge.set_default_layout("dwindle"), "computed default requires manual editing")
  file = assert(io.open(bridge.looknfeel_path, "w"))
  file:write('general = { snap = { enabled = true }, layout = "dwindle" }'); file:close()

  -- remove honours references: the default is protected, workspace rules
  -- block unless forced, and forcing drops the rules.
  bridge.save("doomed", quad_spec)
  bridge.set_default_layout("doomed")
  local blocked, why = bridge.remove("doomed")
  check(blocked == nil and why:find("default", 1, true), "remove refuses the default layout: " .. tostring(why))
  bridge.set_default_layout("dwindle")
  os.execute("mkdir -p '" .. tmp .. "/workspace-rules'")
  local wf = assert(io.open(tmp .. "/workspace-rules/7.lua", "w"))
  wf:write('hl.workspace_rule({ workspace = "7", layout = "lua:doomed", gaps_in = 2 })\n')
  wf:close()
  local refs = bridge.references("doomed")
  check(#refs.workspaces == 1 and refs.workspaces[1] == "7" and not refs.default, "references lists the workspace rule that uses a layout")
  blocked, why = bridge.remove("doomed")
  check(blocked == nil and why:find("workspace 7", 1, true), "remove refuses a layout a workspace rule uses: " .. tostring(why))
  local gone, dropped = bridge.remove("doomed", true)
  check(gone and dropped[1] == "7" and not exists(tmp .. "/workspace-rules/7.lua") and not bridge.load("doomed"), "forced remove drops the rule and the file")

  -- rename carries workspace rules and the default along.
  bridge.save("old-name", quad_spec)
  bridge.set_default_layout("old-name")
  local wf2 = assert(io.open(tmp .. "/workspace-rules/8.lua", "w"))
  wf2:write('hl.workspace_rule({ workspace = "8", layout = "lua:old-name", gaps_in = 2 })\n')
  wf2:close()
  local rpath, rrefs = bridge.rename("old-name", "new-name")
  check(rpath == tmp .. "/layouts/new-name.lua" and rrefs.default and rrefs.workspaces[1] == "8", "rename writes the new file and reports what followed: " .. tostring(rrefs))
  check(not bridge.load("old-name") and bridge.load("new-name"), "rename removes the old file and the new one loads")
  check(slurp(tmp .. "/workspace-rules/8.lua"):find('layout = "lua:new-name"', 1, true), "rename retargets the workspace rule")
  check(bridge.default_layout() == "lua:new-name", "rename retargets the default")
  local dup, derr = bridge.rename("new-name", "quad")
  check(dup == nil and derr:find("already exists", 1, true), "rename refuses an existing name")
  check(bridge.rename("nope", "x") == nil, "rename of a missing layout fails")
  bridge.set_default_layout("dwindle")
  bridge.remove("new-name", true)
  layout = bridge.apply("dwindle", 5)
  check(layout == "dwindle", "apply passes built-in layouts through unchanged")
  check(bridge.reload() == true, "reload succeeds with no config errors")
end

---------------------------------------------------------------------------
-- 7. CLI smoke test through the real script
---------------------------------------------------------------------------
do
  -- Everything the CLI could touch is pointed into tmp: HOME and the XDG
  -- dirs get fake homes here, the fake hyprctl from section 6 stands in for
  -- the compositor, and the fake shell swallows notifications.
  local home = tmp .. "/home"
  local config_home, state_home = home .. "/.config", home .. "/.local/state"
  os.execute("mkdir -p '" .. config_home .. "/hypr' '" .. state_home .. "/omarchy/workspace-layouts'")
  local lf = assert(io.open(config_home .. "/hypr/looknfeel.lua", "w"))
  lf:write('hl.config({\n  general = {\n    layout = "dwindle",\n  },\n})\n')
  lf:close()
  -- `env` adds or overrides variables; the cycle debounce is off unless a
  -- test turns it on.
  local function command(args, env, cli)
    cli = cli or "bin/hypertile-ctl"
    return string.format(
      "(cd '%s' && HOME='%s' XDG_CONFIG_HOME='%s' XDG_STATE_HOME='%s' XDG_RUNTIME_DIR='%s/runtime' HYPERTILE_SRC='%s'"
        .. " HYPERTILE_LAYOUTS_DIR='%s/layouts' HYPERTILE_RULES_DIR='%s/workspace-rules'"
        .. " HYPERTILE_HYPRCTL_BIN='%s/fake-hyprctl' HYPERTILE_SHELL_BIN='%s/fake-shell' HYPERTILE_CYCLE_DEBOUNCE_MS=0 %s lua '%s' %s)",
      root, home, config_home, state_home, tmp, root, tmp, tmp, tmp, tmp, env or "", cli:gsub("'", "'\\''"), args
    )
  end
  local function run(args, stdin, env, cli)
    local cmd = command(args, env, cli)
    if stdin then
      cmd = "printf '%s' '" .. stdin:gsub("'", "'\\''") .. "' | " .. cmd
    else
      cmd = cmd .. " < /dev/null"
    end
    local p = io.popen(cmd .. " 2>&1; echo \"exit=$?\"")
    local out = p:read("a")
    p:close()
    local code = tonumber(out:match("exit=(%d+)%s*$"))
    return out:gsub("exit=%d+%s*$", ""), code
  end

  local out, code = run("dump quad")
  local live_out, live_code = run("workspaces --json --live")
  local live_list = live_code == 0 and json.decode(live_out).workspaces
  check(live_list and #live_list == 2 and live_list[2].layout == "lua:quad" and live_list[2].active
    and not live_list[2].layout_source, "CLI live workspaces include bar fields without source resolution")
  check(live_list and live_list[1].floating == true and live_list[2].floating == false, "CLI live workspaces say which float")
  local text_list = run("workspaces")
  check(text_list:find("1\tDP-1\tdwindle\t1 windows\tfloating", 1, true) and not text_list:find("quad\t2 windows\tfloating", 1, true),
    "CLI workspaces marks the floating one: " .. text_list)
  check(code == 0 and out:find('"name": "quad"'), "cli dump prints JSON: " .. out:sub(1, 80))
  local _, vcode = run("validate -", out)
  check(vcode == 0, "cli validate accepts dump output")
  local bad_out, bad_code = run("validate -", '{"name": "q", "spec": {"columns": [{"name": "a"}], "fill": ["nope"]}}')
  check(bad_code ~= 0 and bad_out:find("unknown slot"), "cli validate rejects bad spec: " .. bad_out)
  local demo = '{"name": "demo", "spec": {"columns": [{"name": "a", "w": 1}, {"name": "b", "w": 2}], "fill": ["b", "a"]}}'
  local sout, scode = run("save - --no-reload", demo)
  check(scode == 0 and sout:find("layouts/demo.lua"), "cli save writes the file: " .. sout)
  local exported, export_code = run("export demo -")
  check(export_code == 0 and bridge.from_json(exported) == "demo", "cli export produces a reusable JSON document")
  local imported, import_code = run("import - --name from-cli --no-reload --json", exported)
  local result = import_code == 0 and json.decode(imported)
  check(result and result.name == "from-cli" and exists(result.path), "cli import from stdin reports the saved name and path")
  local bad_import, bad_import_code = run("import - --no-reload", "invalid")
  check(bad_import_code ~= 0 and bad_import:find("json:"), "cli import reports invalid files")
  local export_path = tmp .. "/layout export.json"
  local _, file_export_code = run("export demo '" .. export_path .. "'")
  local _, conflict_code = run("export demo '" .. export_path .. "'")
  local file_import, file_import_code = run("import '" .. export_path .. "' --no-reload --json")
  check(file_export_code == 0 and conflict_code ~= 0, "cli file export protects existing files")
  check(file_import_code == 0 and json.decode(file_import).name == "demo-2", "cli file import resolves duplicate names")
  local failed_reload, failed_reload_code = run("import - --name reload-failed --json", exported,
    "HYPERTILE_HYPRCTL_BIN=/bin/false")
  check(failed_reload_code ~= 0 and failed_reload:find('"name": "reload-failed"', 1, true)
    and failed_reload:find("reload reported errors") and exists(bridge.layout_path("reload-failed")),
    "cli reports persistence separately from a failed reload")
  os.remove(bridge.layout_path("from-cli"))
  os.remove(bridge.layout_path("demo-2"))
  os.remove(bridge.layout_path("reload-failed"))
  local lout = run("list")
  check(lout:find("demo") and lout:find("quad"), "cli list shows saved layouts")
  local jout = run("list --json")
  check(jout:find('"fill"') and jout:find('"name": "demo"'), "cli list --json includes specs")
  local pout = run("path demo")
  check(pout:find("layouts/demo.lua"), "cli path prints the file path")
  local fsout, fscode = run("floating-size --json")
  check(fscode == 0 and json.decode(fsout).saved == nil, "cli floating-size reports no saved size")
  os.execute("mkdir -p '" .. state_home .. "/hypertile'")
  local ff = assert(io.open(state_home .. "/hypertile/floating-size.json", "w"))
  ff:write('{"width": 0.5, "height": 0.7}\n'); ff:close()
  fsout = run("floating-size")
  check(fsout:find("50% × 70% of the screen", 1, true), "cli floating-size reads the saved size: " .. fsout)
  local _, fsbad = run("floating-size bigger")
  check(fsbad == 2, "cli floating-size rejects an unknown action")
  os.remove(state_home .. "/hypertile/floating-size.json")
  os.remove(tmp .. "/shell.log")
  local nofile, nofilecode = run("remove missing --no-reload")
  check(nofilecode ~= 0 and exists(state_home .. "/hypertile/displays/capture.lock"), "first layout mutation creates the shared display lock before any confirmed settings")
  local aout, acode = run("apply demo --workspace 3")
  check(acode == 0 and aout:find("workspace 3 -> lua:demo", 1, true), "cli apply reports the switch: " .. aout)
  local alog = slurp(tmp .. "/shell.log")
  check(alog:find('"message": "demo"', 1, true) and alog:find("hypertile-bar refresh", 1, true), "cli apply on the active workspace flashes the OSD and refreshes the bar: " .. alog)
  os.remove(tmp .. "/shell.log")
  run("apply demo --workspace 1")
  alog = slurp(tmp .. "/shell.log")
  check(not alog:find("osd", 1, true) and alog:find("hypertile-bar refresh", 1, true), "cli apply elsewhere only refreshes the bar: " .. alog)
  local nout, ncode = run("apply demo --workspace 6 --no-persist --quiet")
  check(ncode == 0 and nout:find("(not persisted)", 1, true) and not exists(tmp .. "/workspace-rules/6.lua"), "cli apply --no-persist leaves the rules directory alone: " .. nout)
  -- Bad input is refused before anything is written or removed.
  local omarchy_file = state_home .. "/omarchy/workspace-layouts/9.lua"
  local of = assert(io.open(omarchy_file, "w")); of:write('hl.workspace_rule({ workspace = "9", layout = "dwindle" })\n'); of:close()
  local tout, tcode = run("apply typo --workspace 9")
  check(tcode ~= 0 and tout:find("no layout named typo", 1, true), "cli apply of an unknown layout fails: " .. tout)
  check(not exists(tmp .. "/workspace-rules/9.lua") and exists(omarchy_file), "cli apply of an unknown layout writes no rule and removes nothing")
  local wout, wcode = run("apply quad --workspace ../x")
  check(wcode ~= 0 and wout:find("invalid workspace id", 1, true), "cli apply refuses a non-numeric workspace: " .. wout)
  local xout, xcode = run("remove ../x --no-reload")
  check(xcode ~= 0 and xout:find("invalid layout name", 1, true), "cli remove refuses a name with path characters: " .. xout)
  local vout, vcode2 = run("apply quad --workspace")
  check(vcode2 ~= 0 and vout:find("--workspace needs a value", 1, true), "cli --workspace without a value is an error: " .. vout)
  local wsout, wscode = run("apply demo --workspace=6 --no-persist --quiet")
  check(wscode == 0 and wsout:find("workspace 6 -> lua:demo", 1, true), "cli --workspace=N form still works: " .. wsout)
  os.remove(tmp .. "/shell.log")
  run("apply demo --quiet")
  alog = slurp(tmp .. "/shell.log")
  check(not alog:find("osd", 1, true), "cli apply --quiet skips the OSD: " .. alog)
  -- The fake's active workspace (3) reports lua:quad whatever was applied,
  -- so both directions step from quad through whatever is on disk.
  for _, reverse in ipairs({ false, true }) do
    local before_rules = slurp(tmp .. "/rule.log")
    local before_saved = slurp(tmp .. "/workspace-rules/3.lua")
    os.remove(tmp .. "/shell.log")
    local result, exit_code = run("cycle" .. (reverse and " --reverse" or ""), nil,
      "TEST_OVERLAY_REPLY=handled HYPERTILE_CYCLE_DEBOUNCE_MS=200")
    check(exit_code == 0 and result:find("overlay preview", 1, true), "open overlay handles cycle: " .. result)
    check(slurp(tmp .. "/shell.log") == "hypertile cycle 3 " .. (reverse and "-1" or "1") .. "\n",
      "cycle passes workspace and direction to overlay once")
    check(slurp(tmp .. "/rule.log") == before_rules and slurp(tmp .. "/workspace-rules/3.lua") == before_saved
      and not exists(tmp .. "/runtime/hypertile/cycle-3.json"), "handled preview never starts a persisted compositor cycle")
  end
  local on_disk = bridge.cycle_names()
  run("save - --no-reload", '{"name": "aside", "spec": {"columns": [{"name": "a"}], "in_cycle": false}}')
  local names_after = bridge.cycle_names()
  local aside_listed = false
  for _, n in ipairs(names_after) do if n == "aside" then aside_listed = true end end
  check(not aside_listed and #names_after == #on_disk, "a layout saved with in_cycle = false stays out of the cycle")
  check(slurp(tmp .. "/layouts/aside.lua"):find("in_cycle = false", 1, true), "in_cycle is written to the layout file")
  run("remove aside --no-reload")
  local cout, ccode = run("cycle")
  check(ccode == 0 and cout:find("workspace 3 -> " .. bridge.cycle_target("lua:quad", on_disk), 1, true), "cli cycle applies the next layout in the cycle: " .. cout)
  local rvout = run("cycle --reverse")
  check(rvout:find("workspace 3 -> " .. bridge.cycle_target("lua:quad", on_disk, true), 1, true), "cli cycle --reverse applies the previous one: " .. rvout)

  -- Two presses inside the debounce window: one switch, to the second target.
  -- Workspace-rule lines for workspace 3 (window-rule lines start with "window").
  local function rule_lines(text)
    local n = 0
    for _ in ("\n" .. text):gmatch("\n3 ") do n = n + 1 end
    return n
  end
  -- The window has to outlast two CLI start-ups, which take tens of ms each.
  local before = slurp(tmp .. "/rule.log")
  local p1 = run("cycle --quiet", nil, "HYPERTILE_CYCLE_DEBOUNCE_MS=400")
  local p2 = run("cycle --quiet", nil, "HYPERTILE_CYCLE_DEBOUNCE_MS=400")
  local second = bridge.cycle_target(bridge.cycle_target("lua:quad", on_disk), on_disk)
  check(p1:find("(pending)", 1, true) and p2:find("-> " .. second .. " (pending)", 1, true) and slurp(tmp .. "/rule.log") == before,
    "debounced presses report their target as pending and apply nothing yet: " .. p2)
  os.execute("sleep 1")
  local after = slurp(tmp .. "/rule.log")
  local added = after:sub(#before + 1)
  check(rule_lines(added) == 1 and added:find("3 " .. second, 1, true), "the burst becomes one switch to the layout landed on: " .. added)
  check(not exists(tmp .. "/runtime/hypertile/cycle-3.json"), "the pending request is cleared once applied")
  local now = run("cycle --now --quiet", nil, "HYPERTILE_CYCLE_DEBOUNCE_MS=400")
  check(now:find("workspace 3 -> ", 1, true) and not now:find("pending", 1, true), "cycle --now switches at once: " .. now)

  local odd_cli = tmp .. "/Jim's CLI with spaces"
  local copy = assert(io.open(odd_cli, "w")); copy:write(slurp(root .. "/bin/hypertile-ctl")); copy:close()
  local odd_layouts = tmp .. "/layouts with spaces"
  os.execute("ln -s '" .. tmp .. "/layouts' '" .. odd_layouts .. "'")
  before = slurp(tmp .. "/rule.log")
  local quoted_out, quoted_code = run("cycle --quiet", nil,
    "HYPERTILE_CYCLE_DEBOUNCE_MS=100 HYPERTILE_LAYOUTS_DIR='" .. odd_layouts .. "'", odd_cli)
  os.execute("sleep 1")
  added = slurp(tmp .. "/rule.log"):sub(#before + 1)
  check(quoted_code == 0 and quoted_out:find("pending", 1, true) and rule_lines(added) == 1,
    "deferred cycle works when CLI path contains spaces and apostrophes: " .. quoted_out)

  -- Start every process before waiting; the lock must preserve every press.
  -- Queue the deferred work without timers, then run all committers together.
  -- This tests contention without depending on how fast the CI runner is.
  os.execute("mkdir -p '" .. tmp .. "/cycle-tools'")
  local scheduler = assert(io.open(tmp .. "/cycle-tools/setsid", "w"))
  scheduler:write('#!/bin/sh\nexit 0\n'); scheduler:close()
  os.execute("chmod +x '" .. tmp .. "/cycle-tools/setsid'")
  before = slurp(tmp .. "/rule.log")
  local burst = {}
  for i = 1, 8 do
    burst[#burst + 1] = command("cycle --quiet", "HYPERTILE_CYCLE_DEBOUNCE_MS=200 PATH='" .. tmp .. "/cycle-tools':\"$PATH\"")
      .. " > '" .. tmp .. "/burst-" .. i .. "' 2>&1 < /dev/null &"
  end
  burst[#burst + 1] = "wait"
  os.execute(table.concat(burst, "\n"))
  local expected = "lua:quad"
  for _ = 1, 8 do expected = bridge.cycle_target(expected, on_disk) end
  local pending = bridge.cycle_pending("3")
  check(pending and pending.seq == 8 and pending.target == expected, "concurrent burst records every step in valid JSON")
  for i = 1, 8 do check(slurp(tmp .. "/burst-" .. i):find("pending", 1, true), "concurrent cycle " .. i .. " succeeds") end
  local committers = {}
  for i = 1, 8 do
    committers[#committers + 1] = command("cycle-commit 3 " .. i)
      .. " > '" .. tmp .. "/commit-" .. i .. "' 2>&1 < /dev/null &"
  end
  committers[#committers + 1] = "wait"
  os.execute(table.concat(committers, "\n"))
  added = slurp(tmp .. "/rule.log"):sub(#before + 1)
  check(rule_lines(added) == 1 and added:find("3 " .. expected, 1, true), "concurrent burst commits only the final target")
  check(not exists(tmp .. "/runtime/hypertile/cycle-3.json"), "concurrent commit clears pending file")
  -- Point the rules the applies above wrote elsewhere so demo can go.
  run("apply dwindle --workspace 1 --quiet")
  run("apply dwindle --workspace 3 --quiet")
  local rout, rcode = run("remove demo --no-reload")
  check(rcode == 0 and rout:find("removed"), "cli remove deletes: " .. rout)
  local hout, hcode = run("help")
  check(hcode == 0 and hout:find("preview") and hout:find("dwindle|scrolling|master", 1, true), "cli help prints usage with the built-in layouts")
  check(not hout:find("discard", 1, true) and not hout:find("relayout", 1, true), "cli help no longer lists removed commands")
  local _, dcode = run("relayout")
  check(dcode == 2, "cli relayout is gone")
  local _, ucode = run("bogus")
  check(ucode == 2, "cli unknown command exits 2")
end

-- Monitor defaults are references, while inherited cached rules are not
-- explicit choices. Active scene ownership survives policy-driven movement.
do
  local function put(path, text) local f = assert(io.open(path, "w")); f:write(text); f:close() end
  local previous_query = bridge.query
  local previous_identity = bridge.current_display_id
  bridge.current_display_id = function() return "wide" end
  bridge.query = function() return "1\t1\tDP-1\tlua:columns\tfalse\t0\ttrue" end
  put(bridge.paths.displays_path, json.encode({ version = 1, displays = {
    { id = "wide", connector = "DP-1", default_layout = "lua:columns" }
  }, workspaces = {} }))
  os.execute("mkdir -p '" .. bridge.paths.rules_dir .. "'")
  put(bridge.paths.rules_dir .. "/1.lua", 'hl.workspace_rule({ workspace = "1", layout = "lua:quad" })')
  local source = bridge.workspace_layout_source("1")
  check(source.layout_source == "explicit" and source.effective_layout == "lua:quad", "legacy layout remains explicit")
  put(bridge.paths.rules_dir .. "/1.lua", '-- hypertile: monitor-default\nhl.workspace_rule({ workspace = "1", layout = "lua:quad" })')
  source = bridge.workspace_layout_source("1")
  check(source.layout_source == "monitor" and source.effective_layout == "lua:columns", "inherited cache is not an override")
  bridge.current_display_id = function() return "replacement-display" end
  source = bridge.workspace_layout_source("1")
  check(source.layout_source == "global", "replacement hardware on the same connector does not inherit another display default")
  bridge.current_display_id = function() return "wide" end
  source = bridge.workspace_layout_source("1", false, { id = 1, name = "1", monitor = "HDMI-A-2" })
  check(source.layout_source == "monitor" and source.effective_layout == "lua:columns", "stable identity follows a changed connector")
  os.remove(bridge.paths.rules_dir .. "/1.lua")
  os.execute("mkdir -p '" .. bridge.paths.workspace_state_dir .. "'")
  put(bridge.paths.workspace_state_dir .. "/1.lua", 'o.workspace_mode({ workspace = "1", mode = "floating" })\n')
  source = bridge.workspace_layout_source("1")
  check(source.layout_source == "omarchy" and source.effective_layout == "lua:columns", "Omarchy's saved mode is the workspace's own choice")
  source = bridge.workspace_layout_source("1", true)
  check(source.layout_source == "monitor", "inheriting skips Omarchy's mode")
  os.remove(bridge.paths.workspace_state_dir .. "/1.lua")
  local refs = bridge.references("columns")
  check(#refs.monitors == 1 and refs.monitors[1] == "DP-1", "monitor default participates in references")
  put(bridge.paths.scene_state_path, json.encode({ scenes = { ["1"] = { phase = "ready", document = { layout = "quad" } } } }))
  source = bridge.workspace_layout_source("1")
  check(source.layout_source == "scene" and source.effective_layout == "lua:quad", "scene owns effective layout")
  local ok, err = bridge.apply("monitor-default", "1")
  check(not ok and err:find("active scene", 1, true), "inheritance cannot silently replace active scene")
  os.remove(bridge.paths.scene_state_path)
  local pending_path = bridge.paths.displays_path:gsub("confirmed%.json$", "pending.json")
  put(pending_path, '{}')
  local applied, aerr = bridge.apply("dwindle", "1")
  check(not applied and aerr:find("display preview", 1, true), "pending display preview blocks layout apply")
  local previewed, perr = bridge.preview("draft", {}, "1")
  check(not previewed and perr:find("display preview", 1, true), "pending display preview blocks layout editor preview")
  local cycled, cerr = bridge.cycle_request("1", "dwindle", false)
  check(not cycled and cerr:find("display preview", 1, true), "pending display preview blocks cycle requests")
  os.remove(pending_path)
  os.remove(bridge.paths.displays_path)
  bridge.query = previous_query
  bridge.current_display_id = previous_identity
end

print(string.format("%d checks, %d failures", checks, failures))
os.execute("rm -rf '" .. tmp .. "'")
os.exit(failures == 0 and 0 or 1)
