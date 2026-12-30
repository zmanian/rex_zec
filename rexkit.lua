-- RexKit for blocks written in Lua. Version 9.
-- https://github.com/ZBGC/rexkit/blob/main/docs/lua-kit.md (MIT license)
--
-- Copy this file beside your block. It adds what Rex's own functions don't have: programs that
-- keep running and feed the block, slow work, pictures, and actions that blocks can find in each other.
--
-- It runs in three places: in the block's plugin, in the configuration file, which has to start
-- the background work, and with `rex do`, as that background work.
---@diagnostic disable

local kit = { version = 9 }
local MODULE, SHARED = ...
MODULE = MODULE or ""
local ACTION = "rexkit_live_" .. MODULE:gsub("%.rexkit$", ""):gsub("[^%w_]", "_")
local WINDOWS = package.config:sub(1, 1) == "\\"
local THIS_FILE = debug.getinfo(1, "S").source:gsub("^@", "")
-- The configuration's directory, which has the directories of all blocks.
local ROOT = type(SHARED) == "table" and SHARED.root
  or THIS_FILE:sub(1, -#(MODULE:gsub("%.", "/") .. ".lua") - 2)

-- `rexkit` keeps one kit that all blocks share. If it's later than this copy, the block gets that one, so
-- that one update is enough for every block. This copy is for when it's missing, older, or broken.
-- Every version from 5 on does it like this, so a later one still has to work when it's called this way:
-- with the name of the block's own copy, and a table with `root` and the `version` of that copy.
if type(SHARED) ~= "table" and MODULE:find("%.rexkit$") and MODULE ~= "rexkit.rexkit" then
  local path = ROOT .. "/rexkit/rexkit.lua"
  local file = io.open(path, "rb")
  local text = file and file:read("*a") or ""
  if file then file:close() end
  if (tonumber(text:match("local kit = { version = (%d+)")) or 0) > kit.version then
    local loaded, shared = pcall(loadstring(text, "@" .. path), MODULE, { root = ROOT, version = kit.version })
    if loaded and type(shared) == "table" then return shared end
  end
end

-- Seconds between two signs of life, and until a helper without them counts as gone.
local BEAT, GONE = 10, 35
-- The same for the runtime, which has only one process for all blocks.
local RUNTIME_BEAT, RUNTIME_GONE = 2, 7
-- Seconds until the runtime stops when no block needs it.
local IDLE = 20
-- The most text to hand over at once. A program that prints more loses the oldest.
local MOST = 200000

---------------------------------------------------------------------------------------------------
-- In the background: `rex do rexkit.lua --args JOB`

local function find_session(block_id)
  local sessions = rex.call("session.list", {})
  for _, session in ipairs(sessions and sessions.sessions or {}) do
    -- A script hears only from sessions that it has attached to. A block needs no attaching.
    if rex.args then rex.call("session.attach", { session_id = session.session_id }) end
    local listed = rex.call("session.list_blocks", { session_id = session.session_id })
    for _, block in ipairs(listed and listed.blocks or {}) do
      if block.block_id == block_id then return session.session_id, listed.blocks end
    end
  end
end

-- Stops a program, and what it started. `kill` alone leaves the children of a detached one.
local function stop_program(program, detached)
  if detached and WINDOWS then
    rex.exec.start({ "taskkill", "/T", "/F", "/PID", tostring(program.pid) }, { detach = true })
  elseif detached then
    local group = "kill -TERM -" .. program.pid .. " 2>/dev/null"
    rex.exec.start({ "/bin/sh", "-c", group }, { detach = true })
  else
    program:kill()
  end
end

-- Runs one source for one block, and calls `done` once it isn't needed any more. Nothing here waits
-- for a program, because that would hold up every other job.
local function run(job, id, shared, watch, done)
  local source, session = job.source, nil
  local timers, program, over = {}, nil, false
  local file, path -- what `kit.work` got so far
  local options = { cwd = source.cwd, env = {}, stdin = source.stdin or nil }
  -- Rex stops what a callback started when the callback ends, unless it's detached.
  options.detach = shared or source.every ~= nil
  for key, value in pairs(source.env or {}) do options.env[key] = value end
  if not options.env.PATH and rex.exec.login_path then
    options.env.PATH = rex.exec.login_path()
  end

  local function every(seconds, task) timers[#timers + 1] = rex.every(seconds, task) end
  local function finish()
    if over then return end
    over = true
    for _, timer in ipairs(timers) do timer:cancel() end
    if program and program:running() then
      stop_program(program, options.detach)
      watch("del", program.pid)
    end
    if file then file:close() end
    if path then os.remove(path) end
    done()
  end

  local function call(data)
    return session and rex.call("block.method", {
      session_id = session,
      block_id = job.block,
      method = "rexkit_live",
      args = { token = job.token, data = rex.json.encode(data), helper = id },
    })
  end
  -- Stops when the block is closed, or has another helper in place of this one.
  local function give(data)
    if over then return end
    local reply = call(data)
    if not reply then
      session = find_session(job.block) -- its window may have moved to another session
      reply = call(data)
    end
    if not reply or (reply.result or reply).stop then finish() end
  end

  -- Starts the program once. `ended` gets its exit code, and what it wrote to stderr.
  local function launch(on_text, ended)
    local pending, errors, began = "", "", rex.time.monotonic()
    options.stdout = function(text)
      if file then file:write(text) end
      if on_text or not file then pending = (pending .. text):sub(-MOST) end
    end
    options.stderr = function(text) errors = (errors .. text):sub(-2000) end
    local err
    program, err = rex.exec.start(source.command, options)
    if not program then return ended(-1, tostring(err), "") end
    local mine, timer, late = program, nil, false
    watch("add", mine.pid)
    -- Several lines at once, because each call makes the block draw.
    timer = rex.every(source.pace or 0.1, function()
      local running = mine:running()
      if on_text then
        local whole, rest = pending:match("^(.*\n)(.*)$")
        if not running then whole, rest = pending, "" end
        if whole and whole ~= "" then
          pending = rest
          on_text(whole)
        end
      end
      if not running then
        timer:cancel()
        watch("del", mine.pid)
        local result = mine:wait(2)
        ended(result and result.code or -1, errors, pending, late)
      elseif rex.time.monotonic() - began > (source.timeout or source.every and 60 or math.huge) then
        late = true
        stop_program(mine, options.detach)
      end
    end)
    timers[#timers + 1] = timer
  end

  give({}) -- claims the job
  if over then return finish end
  every(shared and RUNTIME_BEAT or BEAT, function() give({}) end)
  if source.command and source.every then
    local last
    local function look()
      if program and program:running() then return end
      launch(nil, function(code, errors, text)
        if last == code .. text then return end
        last = code .. text
        give({ text = text, code = code, error = code ~= 0 and errors or nil })
      end)
    end
    look()
    every(source.every, look)
  elseif source.work then
    -- Through a file, because a block takes at most 1 MiB at once, and only text.
    path = os.tmpname()
    local err
    file, err = io.open(path, "wb")
    if not file then
      give({ ended = -1, error = tostring(err) })
      finish()
      return finish
    end
    launch(source.progress and function(text) give({ text = text }) end, function(code, errors, _, late)
      file:close()
      file = nil
      if late then code, errors = -1, "it took longer than " .. source.timeout .. " seconds" end
      if code ~= 0 and errors == "" then errors = "it ended with code " .. code end
      give({ ended = code, error = code ~= 0 and errors or nil, path = path })
      finish()
    end)
  elseif source.command then
    launch(function(text) give({ text = text }) end, function(code, errors)
      give({ ended = code, error = errors ~= "" and errors or nil })
      finish()
    end)
  end
  return finish, give, function(text) if program then program:write(text) end end
end

-- Rex doesn't stop detached programs, so this does once its input ends: when the runtime stops, also
-- if it crashed or Rex is gone. It gets a line for each program that starts or ends.
local WATCHDOG = [[
trap '' HUP INT TERM
all=
while read -r what pid; do
  rest=
  for one in $all; do [ "$one" = "$pid" ] || rest="$rest $one"; done
  all=$rest
  [ "$what" = add ] && all="$all $pid"
done
for one in $all; do kill -TERM "-$one" 2>/dev/null || kill -TERM "$one" 2>/dev/null; done
]]

local WATCHDOG_WINDOWS = [[
$all = @{}
while ($null -ne ($line = [Console]::In.ReadLine())) {
  $what, $id = $line.Trim() -split ' '
  if ($what -eq 'add') { $all[$id] = 1 } else { $all.Remove($id) }
}
foreach ($id in $all.Keys) { taskkill /T /F /PID $id 2>$null | Out-Null }
]]

-- What a script hears has to be said while it loads, so the shared helper listens to all of these.
local EVENTS = {
  "window_created", "window_closed", "window_label_changed", "active_window_changed",
  "block_created", "block_closed", "block_owner_changed", "session_label_changed",
  "session_view_changed", "client_connected", "client_disconnected", "client_connection_changed",
  "creator_changed", "terminal.child_exited", "terminal.pwd_changed", "terminal.title_changed",
  "terminal.bell", "terminal.process_changed", "terminal.ports_changed", "terminal.size_changed",
  "terminal.selection_copied", "terminal.url_clicked", "terminal.desktop_notification",
  "terminal.progress_report", "terminal.clipboard_written", "terminal.program_status_changed",
  "terminal.program_status_removed", "terminal.program_resume_changed", "session_created",
  "session_destroyed", "client_joined", "client_left", "client_changed", "keymap_changed",
  "hosts_changed", "tailscale_status_changed",
}

-- A helper for one block's source.
local function work_alone(job)
  -- A block that is just being made isn't in the list yet.
  for _ = 1, 50 do
    if find_session(job.block) then break end
    rex.sleep(0.1)
  end
  local id = "own-" .. job.token
  local stop, give, write
  for _, event in ipairs(job.source.events or {}) do
    rex.on(event, function(ctx, ev)
      if give then
        give({ event = event, fields = ev, block_id = ctx.block_id, session_id = ctx.session_id })
      end
    end)
  end
  rex.on("block_event", function(ctx, ev)
    local fields = ev.payload or ev.data or ev
    if ctx.block_id ~= job.block or fields.token ~= job.token then return end
    if ev.name == "rexkit_write" and write then write(fields.text) end
    if ev.name == "rexkit_stop" and stop then stop() end
  end)
  stop, give, write = run(job, id, false, function() end, function() rex.stop(0) end)
end

-- Follows every coding agent, and any other program that reports its status to Rex. It looks at
-- everything once, and then only at what changed.
local URGENCY = { blocked = 5, error = 4, working = 3, done = 2, idle = 1 }
local function follow_agents()
  local agents = {}
  local self = { agents = agents, changed = true }

  function self.forget(block_id)
    if agents[block_id] then agents[block_id], self.changed = nil, true end
  end

  function self.look(session_id, block_id, label)
    local function ask(method, args)
      local reply = rex.call("block.method", {
        session_id = session_id, block_id = block_id, method = method, args = args or {},
      })
      return reply and (reply.result or reply) or {}
    end
    -- A program can report several, such as one for each subagent. The most urgent one counts.
    local top, root
    for _, record in ipairs(ask("program_status").records or {}) do
      if not record.id then root = record end
      if not top or (URGENCY[record.state] or 0) > (URGENCY[top.state] or 0) then top = record end
    end
    if not top then return self.forget(block_id) end
    root = root or top
    local old = agents[block_id]
    local process = ask("process").foreground or {}
    agents[block_id] = {
      block_id = block_id,
      session_id = session_id,
      label = label or (old and old.label),
      app = root.effective_app or root.app or top.effective_app or top.app,
      state = top.state,
      kind = top.kind,
      message = top.msg or root.msg,
      directory = process.cwd,
      title = ask("title").title,
      since = old and old.state == top.state and old.since or rex.time.now(),
    }
    self.changed = true
  end

  function self.look_everywhere(sessions)
    local open = {}
    for _, session in ipairs(sessions) do
      local listed = rex.call("session.list_blocks", { session_id = session.session_id })
      for _, block in ipairs(listed and listed.blocks or {}) do
        if block.creator_name == "com.superlogical.terminal" then
          open[block.block_id] = true
          self.look(session.session_id, block.block_id, block.label)
        end
      end
    end
    for block_id in pairs(agents) do
      if not open[block_id] then self.forget(block_id) end
    end
  end

  -- Those that need you come first, and then the latest.
  function self.list()
    local list = {}
    for _, agent in pairs(agents) do list[#list + 1] = agent end
    table.sort(list, function(a, b)
      local x, y = URGENCY[a.state] or 0, URGENCY[b.state] or 0
      if x ~= y then return x > y end
      if a.since ~= b.since then return a.since > b.since end
      return a.block_id < b.block_id
    end)
    return list
  end
  return self
end

-- The runtime: one helper for the sources of every block, also of different plugins.
local function serve()
  local id = "runtime-" .. rex.time.now()
  local watchdog
  local function watch(what, pid)
    if not (watchdog and watchdog:running()) then
      local command = WINDOWS and { "powershell", "-NoProfile", "-Command", WATCHDOG_WINDOWS }
        or { "/bin/sh", "-c", WATCHDOG }
      watchdog = rex.exec.start(command, { detach = true, stdin = true })
    end
    if watchdog then watchdog:write(what .. " " .. pid .. "\n") end
  end
  local jobs, attached, idle, known = {}, {}, rex.time.monotonic(), {}
  local agents, looked, sessions = nil, 0, {}
  local function wants_agents()
    for _, job in pairs(jobs) do if job.agents then return true end end
  end
  -- Tells the blocks that want to know, or only `one`.
  local function tell_agents(one)
    local list = agents.list()
    for _, job in pairs(jobs) do
      if job.agents and job.give and (not one or job == one) then job.give({ agents = list }) end
    end
  end
  local function attach()
    local listed = rex.call("session.list", {})
    if not listed then -- Rex is gone
      for _, job in pairs(jobs) do if job.stop then job.stop() end end
      rex.stop(0)
    end
    sessions = listed.sessions or {}
    for _, session in ipairs(sessions) do
      if not attached[session.session_id] then
        attached[session.session_id] = true
        rex.call("session.attach", { session_id = session.session_id })
      end
    end
  end
  for _, event in ipairs(EVENTS) do
    known[event] = pcall(rex.on, event, function(ctx, ev)
      if agents and event == "block_closed" then agents.forget(ev.block_id)
      elseif agents and event:find("^terminal%.program_status") then
        agents.look(ctx.session_id, ctx.block_id)
      end
      for _, job in pairs(jobs) do
        if job.give and job.events[event] then
          job.give({ event = event, fields = ev, block_id = ctx.block_id, session_id = ctx.session_id })
        end
        if event == "block_closed" and job.block == ev.block_id and job.stop then job.stop() end
      end
    end)
  end
  rex.on("block_event", function(ctx, ev)
    local fields = ev.payload or ev.data or ev
    if ev.name == "rexkit_write" then
      local job = jobs[fields.token]
      if job and job.block == ctx.block_id and job.write then job.write(fields.text) end
    elseif ev.name == "rexkit_stop" then
      local job = jobs[fields.token]
      if job and job.block == ctx.block_id and job.stop then job.stop() end
    elseif ev.name == "rexkit_want" and not jobs[fields.token] then
      local wanted = rex.json.decode(fields.job)
      if not wanted or wanted.block ~= ctx.block_id then return end
      local job = { block = wanted.block, events = {}, agents = wanted.source.agents }
      for _, event in ipairs(wanted.source.events or {}) do
        if not known[event] then return end -- the block then starts a helper of its own
        job.events[event] = true
      end
      jobs[fields.token] = job
      job.stop, job.give, job.write = run(wanted, id, true, watch, function()
        jobs[fields.token] = nil
        idle = rex.time.monotonic()
      end)
      if job.agents and jobs[fields.token] then
        if not agents then
          agents, looked = follow_agents(), rex.time.monotonic()
          attach()
          agents.look_everywhere(sessions)
        end
        tell_agents(job)
      end
    end
  end)
  -- Several changes at once, such as from an agent and its subagents.
  rex.every(0.15, function()
    if not (agents and agents.changed) then return end
    agents.changed = false
    tell_agents()
  end)
  rex.after(0, attach)
  rex.every(1, function()
    attach()
    -- For what an event didn't say, such as another folder or title.
    if agents and not wants_agents() then agents = nil
    elseif agents and rex.time.monotonic() - looked > 15 then
      looked = rex.time.monotonic()
      agents.look_everywhere(sessions)
    end
    if not next(jobs) and rex.time.monotonic() - idle > IDLE then rex.stop(0) end
  end)
end

if rex.args and rex.args.rexkit_job then
  work_alone(rex.args.rexkit_job)
  return
elseif rex.args and rex.args.rexkit_runtime then
  serve()
  return
end

---------------------------------------------------------------------------------------------------
-- In the configuration file

local RUNTIME = "rexkit_runtime"

-- Where Rex's program is. The app starts its server without saying so, but what runs this is Rex too.
local function rex_program()
  local set, dir = os.getenv("REX_BIN"), os.getenv("REX_BIN_DIR")
  if set then return set end
  if dir then return dir .. package.config:sub(1, 1) .. (WINDOWS and "rex.exe" or "rex") end
  if WINDOWS then return "rex.exe" end
  local ask = "readlink /proc/$PPID/exe 2>/dev/null || ps -o comm= -p $PPID"
  local parent = rex.exec({ "/bin/sh", "-c", ask }, { timeout = 5 })
  return parent and parent.stdout:match("^(/[^\n]*/rex)\n") or "rex"
end

local function start_helper(args)
  local started, err = rex.exec.start(
    { rex_program(), "do", "--all", "--autostart=false", THIS_FILE, "--args", rex.json.encode(args) },
    { detach = true }
  )
  if not started then error(err .. ". Set REX_BIN to the path of Rex's program", 0) end
  return started
end

-- The blocks that can open a type of file, with the best one first: a list of { flavor, title }. Not for
-- `draw`.
function kit.openers(mime)
  local found = {}
  local listed = rex.call("block_creator.list", {})
  for _, creator in ipairs(listed and listed.creators or {}) do
    for _, flavor in ipairs(creator.flavors or {}) do
      local best
      for _, claim in ipairs(flavor.open or {}) do
        for _, claimed in ipairs(claim.types or {}) do
          local exact = claimed == mime and 4 or claimed == mime:match("^[^/]+") .. "/*" and 2
            or claimed == "*/*" and 0
          if exact then best = math.max(best or 0, exact + (claim.rank == "fallback" and 0 or 1)) end
        end
      end
      if best then
        found[#found + 1] = { flavor = flavor.flavor, title = flavor.title or flavor.flavor, best = best }
      end
    end
  end
  table.sort(found, function(a, b)
    if a.best ~= b.best then return a.best > b.best end
    return a.flavor < b.flavor
  end)
  for _, one in ipairs(found) do one.best = nil end
  return found
end

-- Call this once from your plugin's init.lua, after `rex.plugin`: only the configuration can
-- start a program that keeps running.
function kit.setup()
  rex.action{
    name = ACTION,
    title = "RexKit: Work in the Background for " .. MODULE:gsub("%.rexkit$", ""),
    description = "A block does this itself when it needs live data.",
    args = { job = "string" },
    run = function(_, args) start_helper({ rexkit_job = rex.json.decode(args.job) }) end,
  }
end

-- Rex can open files in a block, drag them, and show pictures in it, but its Lua functions can't ask for
-- that yet. `rexkit plugin-proxy` (Rust) runs the plugin as Rex does, and adds those claims to the
-- handshake line and Kitty graphics sequences to the screen stream. Anything it doesn't expect goes
-- through as it is.
local function find_rexkit()
  local set = os.getenv("REXKIT_BIN")
  if set and set ~= "" then return set end
  local look = 'command -v rexkit 2>/dev/null || '
    .. 'for p in "$HOME/.local/bin/rexkit" "$HOME/.cargo/bin/rexkit" '
    .. '"/opt/homebrew/bin/rexkit" "/usr/local/bin/rexkit"; do '
    .. '[ -x "$p" ] && echo "$p" && exit 0; done; exit 1'
  local found = rex.exec({ "/bin/sh", "-c", look }, { timeout = 5 })
  return found and found.code == 0 and found.stdout:match("^(/[^\n]+)") or nil
end

-- Like `rex.plugin`, for a block with `opens`, `drops`, `drags`, `kit.image`, `kit.play` or `kit.canvas`. Where that isn't possible,
-- such as on Windows or in a version of Rex that works differently, the block loads as always, without
-- them. Returns whether it is possible.
function kit.plugin(options)
  local root = ROOT
  local file = root .. "/" .. (options.module or ""):gsub("%.", "/") .. ".lua"
  local source, can, program, proxy = io.open(file, "rb"), false, nil, nil
  if source and not WINDOWS then
    proxy = find_rexkit()
    if proxy then
      -- The whole path, because a plugin has another PATH.
      local look = 'command -v "$1" && "$1" __internal lua-plugin --help'
      local found = rex.exec({ "/bin/sh", "-c", look, "rexkit", rex_program() }, { timeout = 5 })
      local help = found and found.code == 0 and found.stdout or ""
      program = help:match("^(/[^\n]+)")
      can = program and help:find("--root ", 1, true) and help:find("--file ", 1, true)
        and help:find("--endpoint ", 1, true)
    end
  end
  if source and can then
    local mine, sum, images = {}, 0, ""
    for key, value in pairs(options) do mine[key] = value end
    -- Rex starts the plugin again when this changes. It follows Lua files only for `module`.
    for _, path in ipairs{ file, THIS_FILE } do
      local changed = io.open(path, "rb")
      local text = changed and changed:read("*a") or ""
      if changed then changed:close() end
      if path == file and (text:find("kit%.image%(") or text:find("kit%.play%(") or text:find("kit%.canvas%(")) then
        images = "1"
      end
      for i = 1, #text do sum = (sum * 31 + text:byte(i)) % 4294967291 end
    end
    mine.module, mine.env = nil, { REXKIT_SOURCE = tostring(sum) }
    for key, value in pairs(options.env or {}) do mine.env[key] = value end
    mine.command = { proxy, "plugin-proxy", program, root, file, images }
    options = mine
  end
  if source then source:close() end
  rex.plugin(options)
  return can and true or false
end

-- Offers one helper to every block with this kit, in place of one for each source. Call it once in
-- the whole configuration.
function kit.setup_runtime()
  local helper
  rex.action{
    name = RUNTIME,
    title = "RexKit: Start the Runtime",
    description = "Blocks do this themselves when they need live data.",
    run = function()
      if not (helper and helper:running()) then helper = start_helper({ rexkit_runtime = true }) end
    end,
  }
  rex.action{
    name = "rexkit_open_with",
    title = "Open With…",
    description = "Choose which block opens the file that is selected in the file browser.",
    run = function(ctx)
      local at = { session_id = ctx.session_id, block_id = ctx.block_id, method = "selected", args = {} }
      local reply = rex.call("block.method", at)
      local item = reply and ((reply.result or reply).items or {})[1]
      if not item then error("select a file in Rex's file browser first", 0) end
      local choices = {}
      for i, one in ipairs(kit.openers(item.mime or "application/octet-stream")) do
        choices[i] = { id = one.flavor, title = one.title, subtitle = one.flavor }
      end
      local flavor = rex.ui.pick{ title = "Open " .. item.name .. " with", items = choices }
      if not flavor then return end
      local kind = item.kind == "directory" and "directory" or "file"
      local _, err = rex.call("session.open_items", {
        session_id = ctx.session_id, opener = ctx.block_id, with = flavor,
        items = { { kind = kind, path = item.path, name = item.name } },
      })
      if err then error(tostring(err), 0) end
    end,
  }
end

---------------------------------------------------------------------------------------------------
-- In the block

-- Text that is the same for the same table. JSON's order of keys can change.
local function describe(value)
  if type(value) ~= "table" then return type(value) .. ":" .. tostring(value) end
  local parts = {}
  for key, item in pairs(value) do
    parts[#parts + 1] = tostring(key) .. "=" .. describe(item)
  end
  table.sort(parts)
  return "{" .. table.concat(parts, ",") .. "}"
end

local function whole_path(path)
  return path:find("^/") or path:find("^%a:[/\\]") or path:find("^\\\\")
end

local count = 0
local NEEDS_RUNTIME = "this needs the RexKit runtime. Install it with: rexkit runtime"
local function start(self, key, source, text, needed)
  count = count + 1
  local token = string.format("%s-%d-%d", key, count, math.floor(rex.time.now() * 1000))
  local job = rex.json.encode({ block = self.id, token = token, source = source })
  local live = { token = token, text = text, seen = rex.time.monotonic() }
  self.cache.rexkit_live[key] = live
  local function alone()
    local _, err = rex.call("client.action", { action = ACTION, args = { job = job } })
    return err and tostring(err)
  end
  -- The runtime if there is one, or else a helper for only this source.
  local _, missing = rex.call("client.action", { action = RUNTIME, args = {} })
  self.cache.rexkit_missing = missing and needed or nil
  if missing then return needed and NEEDS_RUNTIME or alone() end
  local tries = 0
  local function ask()
    if live.helper or self.cache.rexkit_live[key] ~= live then return end
    tries = tries + 1
    if tries > 20 then
      if needed then live.ended = rex.time.monotonic() else alone() end
      return
    end
    self:emit("rexkit_want", { token = token, job = job })
    self:after(0.25, ask)
  end
  self:after(0, ask)
end

-- Hands over the result of `kit.work`, once.
local function finish_work(self, key, result)
  local work = (self.cache.rexkit_work or {})[key]
  if not work then return end
  self.cache.rexkit_work[key] = nil
  if self.cache.rexkit_live then self.cache.rexkit_live[key] = nil end
  -- Later, so that the helper needn't wait for what the block does with it.
  if work.done then self:after(0, function() work.done(self, result) end) end
end

-- Starts what should run and doesn't, and forgets what shouldn't run. Its helper then stops.
local function keep_live(self, spec)
  local declared, sources = spec.live, {}
  if type(declared) == "function" then declared = declared(self) end
  for key, source in pairs(declared or {}) do sources[key] = source end
  local works = self.cache.rexkit_work or {}
  for key, work in pairs(works) do sources[key] = work.source end
  local all = self.cache.rexkit_live or {}
  self.cache.rexkit_live = all
  for key in pairs(all) do
    if not sources[key] then all[key] = nil end
  end
  local now = rex.time.monotonic()
  -- Nobody could report while the computer slept, so that doesn't count as silence.
  local paused = now - (self.cache.rexkit_looked or now) > 5
  self.cache.rexkit_looked = now
  for key, source in pairs(sources) do
    local live, text = all[key], describe(source)
    local restart = source.restart == nil and 5 or source.restart
    if live and paused then live.seen = now end
    local gone = live and live.shared and RUNTIME_GONE or GONE
    local due = live and live.ended and restart and now >= live.ended + restart
    if works[key] and live and now > live.seen + gone then
      -- Not again, because it may have done half of its work.
      finish_work(self, key, { code = -1, error = "the background work stopped" })
    elseif not live or live.text ~= text or due or (not live.ended and now > live.seen + gone) then
      local failed = start(self, key, source, text, source.agents or spec.requires_runtime)
      if failed then
        all[key].ended = now
        local hint = "can't start background work: " .. failed
        if works[key] then
          finish_work(self, key, { code = -1, error = hint })
        elseif spec.on_live then
          spec.on_live(self, key, { ended = -1, error = hint })
        end
      end
    end
  end
end

-- Looks at `live` again now. Call it after a change to what `live` returns.
function kit.refresh(self)
  if self.cache.rexkit_refresh then self.cache.rexkit_refresh() end
end

-- Writes to a live program that has `stdin = true`.
function kit.write(self, key, text)
  local live = (self.cache.rexkit_live or {})[key]
  if live and not live.ended then
    self:emit("rexkit_write", { token = live.token, text = text })
  end
end

-- Runs slow work outside the block, and calls `done(self, result)` once it ends, however long it takes
-- and however much it prints. `result` has `text`, `code`, and `error` if it failed. `job` has either
-- `command`, a program with its arguments, or `lua`, Lua code as text, which gets `args` as `rex.args`. It
-- can also have `cwd`, `env`, `timeout` in seconds, and `progress(self, text)` for what it prints
-- meanwhile.
-- Returns a table with `cancel()`, after which `done` isn't called, and `running()`. Not for `draw`.
function kit.work(self, job, done)
  if not self.cache.rexkit_refresh then error("kit.work needs a block made with kit.block", 2) end
  local command = job.command
  if job.lua then
    command = { rex_program(), "do", "--autostart=false", "-e", job.lua }
    if next(job.args or {}) then
      command[6], command[7] = "--args", rex.json.encode(job.args)
    end
  end
  if type(command) ~= "table" then error("kit.work needs `command` or `lua`", 2) end
  count = count + 1
  local key = "rexkit work " .. count
  local works = self.cache.rexkit_work or {}
  self.cache.rexkit_work = works
  works[key] = {
    done = done,
    progress = job.progress,
    source = {
      work = true, restart = false, command = command, cwd = job.cwd, env = job.env,
      timeout = job.timeout, progress = job.progress ~= nil,
    },
  }
  kit.refresh(self)
  return {
    running = function() return works[key] ~= nil end,
    cancel = function()
      local live = works[key] and (self.cache.rexkit_live or {})[key]
      works[key] = nil
      if live then
        self.cache.rexkit_live[key] = nil
        self:emit("rexkit_stop", { token = live.token })
      end
    end,
  }
end

-- Shows a picture in Rex's viewer beside the block, or several to step through. The next call uses the
-- same pane. Each path has to be whole, or start with `~`. `options` can have `side` ("right", "left",
-- "above", "below"), `ratio` for the picture's share of the space, `index` of the first one to show, and
-- `focus`. Returns the pane's block ID, or nil and an error message. Not for `draw`.
function kit.show_image(self, images, options)
  options = options or {}
  if type(images) == "string" then images = { images } end
  local items, index = {}, options.index or 1
  for i, path in ipairs(images) do
    local home = os.getenv("HOME") or os.getenv("USERPROFILE")
    if home and path:find("^~[/\\]") then path = home .. path:sub(2) end
    if not whole_path(path) then return nil, "this needs the whole path: " .. path end
    items[i] = { kind = "file", path = path, name = path:match("[^/\\]+$") }
  end
  if not items[index] then return nil, "there is no picture to show" end
  local file, missing = io.open(items[index].path, "rb")
  if not file then return nil, tostring(missing) end
  file:close()

  local session_id, blocks = find_session(self.id)
  if not session_id then return nil, "the block isn't in a session" end
  local function show(block_id)
    return rex.call("block.method", {
      session_id = session_id, block_id = block_id, method = "open",
      args = { items = items, index = index - 1 },
    })
  end
  for _, block in ipairs(blocks) do
    if block.block_id == self.cache.rexkit_viewer and show(block.block_id) then
      if options.focus then
        rex.call("session.focus_block", { session_id = session_id, block_id = block.block_id })
      end
      return block.block_id
    end
  end

  local side, ratio = options.side or "right", options.ratio or 0.5
  local before = side == "left" or side == "above"
  local made, err = rex.call("session.new_split", {
    session_id = session_id,
    anchor_id = self.id,
    direction = (side == "above" or side == "below") and "vertical" or "horizontal",
    side = before and "before" or "after",
    ratio = before and ratio or 1 - ratio,
    focus = options.focus or false,
    layout = { block = {
      flavor = "com.superlogical.viewer.file", options = { path = items[index].path },
    } },
  })
  if not made then return nil, tostring(err) end
  local viewer = made.block_ids[1]
  self.cache.rexkit_viewer = viewer
  if #items > 1 then
    local ok, problem = show(viewer)
    if not ok then return nil, tostring(problem) end
  end
  return viewer
end

-- Opens files beside the block, as Rex's file browser does: in the block that takes their type, or in
-- the one that `options.with` names, such as one of the `kit.openers`. `options` can also have `index`, the
-- one to show first, and `direction`, "horizontal" or "vertical". Returns the new pane's block ID and its
-- flavor, or nil and an error message. Not for `draw`.
function kit.open(self, paths, options)
  options = options or {}
  if type(paths) == "string" then paths = { paths } end
  local items = {}
  for i, path in ipairs(paths) do
    local home = os.getenv("HOME") or os.getenv("USERPROFILE")
    if home and path:find("^~[/\\]") then path = home .. path:sub(2) end
    local file, missing = rex.fs.stat(path)
    if not file then return nil, tostring(missing) end
    items[i] = { kind = file.kind == "directory" and "directory" or "file", path = path }
  end
  local reply, err = rex.call("session.open_items", {
    session_id = find_session(self.id), opener = self.id, items = items, with = options.with,
    index = (options.index or 1) - 1, direction = options.direction,
  })
  if not reply then return nil, tostring(err) end
  return reply.block_id, reply.flavor
end

-- The marks by which the kitty graphics protocol numbers rows and columns.
local MARKS = {}
for code in (
  "0305 030D 030E 0310 0312 033D 033E 033F 0346 034A 034B 034C 0350 0351 0352 0357 "
  .. "035B 0363 0364 0365 0366 0367 0368 0369 036A 036B 036C 036D 036E 036F 0483 0484 "
  .. "0485 0486 0487 0592 0593 0594 0595 0597 0598 0599 059C 059D 059E 059F 05A0 05A1 "
  .. "05A8 05A9 05AB 05AC 05AF 05C4 0610 0611 0612 0613 0614 0615 0616 0617 0657 0658 "
  .. "0659 065A 065B 065D 065E 06D6 06D7 06D8 06D9 06DA 06DB 06DC 06DF 06E0 06E1 06E2 "
  .. "06E4 06E7 06E8 06EB 06EC 0730 0732 0733 0735 0736 073A 073D 073F 0740 0741 0743 "
  .. "0745 0747 0749 074A 07EB 07EC 07ED 07EE 07EF 07F0 07F1 07F3 0816 0817 0818 0819 "
  .. "081B 081C 081D 081E 081F 0820 0821 0822 0823 0825 0826 0827 0829 082A 082B 082C "
  .. "082D 0951 0953 0954 0F82 0F83 0F86 0F87 135D 135E 135F 17DD 193A 1A17 1A75 1A76 "
  .. "1A77 1A78 1A79 1A7A 1A7B 1A7C 1B6B 1B6D 1B6E 1B6F 1B70 1B71 1B72 1B73 1CD0 1CD1 "
):gmatch("%x+") do MARKS[#MARKS + 1] = utf8.char(tonumber(code, 16)) end

-- The size of a cell in pixels, once Rex has said it.
local function cell(self)
  local size = self.cache.rexkit_cell
  if not size or rex.time.monotonic() - size.asked > 5 then
    self.cache.rexkit_cell = { wide = size and size.wide or 14, tall = size and size.tall or 28, asked = rex.time.monotonic() }
    self:after(0, function()
      local session_id = self.cache.rexkit_session or find_session(self.id)
      self.cache.rexkit_session = session_id
      local reply = session_id and rex.call("block.method", {
        session_id = session_id, block_id = self.id, method = "size", args = {},
      })
      reply = reply and (reply.result or reply)
      if not reply then self.cache.rexkit_session = nil return end
      local now = self.cache.rexkit_cell
      if (reply.cell_width_px or 0) > 0 and (reply.cell_height_px or 0) > 0
        and (now.wide ~= reply.cell_width_px or now.tall ~= reply.cell_height_px) then
        now.wide, now.tall = reply.cell_width_px, reply.cell_height_px
        self:redraw()
      end
    end)
  end
  return self.cache.rexkit_cell
end

-- The columns and rows for a picture of that shape in that space.
local function fit(self, wide, tall, width, height)
  local size = cell(self)
  local shape = wide / tall * size.tall / size.wide
  local columns = math.max(1, math.min(width, math.floor(height * shape + 0.5)))
  return columns, math.max(1, math.min(height, math.floor(columns / shape + 0.5)))
end

local function picture_id(...)
  local id, name = 0, table.concat({ ... }, " ")
  for i = 1, #name do id = (id * 31 + name:byte(i)) % 16777213 end
  return id + 1
end

-- Says what to send for a picture, and returns the text that stands for it: a line for each row.
local cells_of = {}
local function place(self, id, png, columns, rows, old, group, back)
  local wanted, problem = io.open(os.getenv("REXKIT_IMAGES") .. "/" .. id, "wb")
  if not wanted then return nil, tostring(problem) end
  wanted:write(columns, " ", rows, " ", old or 0, " ", group or "-", " ", self.cache.rexkit_behind or 0, " ", png)
  wanted:close()
  local lines, style = {}, rex.tui.style{ fg = string.format("#%06x", id), bg = back }
  for row = 1, rows do
    local name = columns .. " " .. row
    if not cells_of[name] then
      local cells = {}
      for column = 1, columns do cells[column] = "\239\191\189" .. MARKS[row] .. MARKS[column] end
      cells_of[name] = table.concat(cells)
    end
    lines[row] = style(cells_of[name])
  end
  return lines
end

-- The width and height that a PNG file says it has.
local function png_size(path)
  local data = io.open(path, "rb")
  local head = data and data:read(24) or ""
  if data then data:close() end
  if #head == 24 and head:sub(1, 4) == "\137PNG" then return string.unpack(">I4I4", head, 17) end
end

-- Where in the block, and how much space there is.
local function space(frame, at)
  at = at or {}
  local x, y = at.x or 1, at.y or 1
  return x, y, math.min(at.width or frame.width - x + 1, #MARKS), math.min(at.height or frame.height - y + 1, #MARKS)
end
local NO_PICTURES = "this Rex can't show pictures in a block"

-- Gets a picture ready for `kit.image`: a file that says what to send, and the text that stands for it.
local prepare
-- Makes a PNG of another kind of picture, and goes on with that.
local function convert(self, path, picture)
  local out = os.tmpname()
  local script = "if command -v sips >/dev/null; then sips -s format png -Z 2000 \"$1\" --out \"$2\" >/dev/null; "
    .. "else convert \"$1[0]\" -resize '2000x2000>' \"png:$2\"; fi"
  local command = { "/bin/sh", "-c", script, "rexkit", path, out }
  kit.work(self, { command = command, timeout = 60 }, function(_, result)
    picture.converting = nil
    if result.error then picture.error = result.error else picture.png = out end
    prepare(self, path, picture)
  end)
end

function prepare(self, path, picture)
  picture.checked = rex.time.monotonic()
  local before = tostring(picture.lines) .. tostring(picture.error)
  local function done(problem)
    if problem then picture.error, picture.lines = problem, nil end
    if tostring(picture.lines) .. tostring(picture.error) ~= before then self:redraw() end
  end
  local file, missing = rex.fs.stat(path)
  if not file then return done(tostring(missing)) end
  local version = tostring(file.size) .. " " .. tostring(file.mtime)
  if picture.version ~= version then
    picture.version, picture.old, picture.png, picture.wide, picture.key = version, picture.id, nil, nil, nil
    picture.error = nil
    local data = io.open(path, "rb")
    local start = data and data:read(8)
    if data then data:close() end
    if start == "\137PNG\r\n\26\n" then
      picture.png = path
    else
      picture.converting = true
      convert(self, path, picture)
    end
  end
  if picture.converting or not picture.png then return done() end
  if not picture.wide then
    picture.wide, picture.tall = png_size(picture.png)
    if not picture.wide then return done("it isn't a picture") end
  end
  local columns, rows = fit(self, picture.wide, picture.tall, picture.width, picture.height)
  local key = columns .. " " .. rows
  if picture.key ~= key then
    local id = picture_id(self.id, path, picture.version)
    local lines, problem = place(self, id, picture.png, columns, rows, picture.old)
    if not lines then return done(problem) end
    picture.key, picture.id, picture.columns, picture.rows, picture.lines = key, id, columns, rows, lines
  end
  done()
end

-- Draws a picture inside the block, in `draw`. `at` has `x`, `y`, `width` and `height` in cells, or the whole
-- frame without it. The picture keeps its shape. Returns the columns and rows that it takes, or nil and
-- why not, such as "loading". This needs `kit.plugin` in init.lua.
function kit.image(self, frame, path, at)
  if not os.getenv("REXKIT_IMAGES") then return nil, NO_PICTURES end
  local x, y, width, height = space(frame, at)
  if width < 1 or height < 1 then return nil, "there is no space" end
  local all = self.cache.rexkit_images or {}
  self.cache.rexkit_images = all
  local picture = all[path] or { checked = 0 }
  all[path] = picture
  -- Not here, because `draw` can't use the disk. Now and then again, in case the file has changed.
  if picture.width ~= width or picture.height ~= height or rex.time.monotonic() - picture.checked > 2 then
    picture.width, picture.height, picture.checked = width, height, rex.time.monotonic()
    self:after(0, function() prepare(self, path, picture) end)
  end
  if picture.error then return nil, picture.error end
  if not picture.lines then return nil, "loading" end
  for row, line in ipairs(picture.lines) do
    if row <= height then frame:print(x, y + row - 1, line) end
  end
  return picture.columns, math.min(picture.rows, height)
end

-- Takes the frames out of a GIF, or another animated picture, or a video. It prints the seconds of each one.
local FRAMES = [==[
path=$1 out=$2 most=$3 fps=$4 from=$5 seconds=$6
if [ -x /usr/bin/osascript ] && /usr/bin/osascript -l JavaScript -e '
ObjC.import("Foundation"); ObjC.import("ImageIO"); ObjC.import("CoreMedia");
function run(a) {
  const [path, out, most, fps, from, seconds] = [a[0], a[1], +a[2], +a[3], +a[4], +a[5]];
  const url = $.NSURL.fileURLWithPath(path), stdout = $.NSFileHandle.fileHandleWithStandardOutput;
  let n = 0;
  function save(image, time) {
    const to = $.CGImageDestinationCreateWithURL($.NSURL.fileURLWithPath(out + n++ + ".png"), $("public.png"), 1, $());
    $.CGImageDestinationAddImage(to, image, $());
    if (!$.CGImageDestinationFinalize(to)) throw new Error("no space for the frames");
    stdout.writeData($(time.toFixed(3) + "\n").dataUsingEncoding(4));
  }
  const source = $.CGImageSourceCreateWithURL(url, $());
  const count = $.CGImageSourceGetCount(source);
  if (count > 0) {
    const small = $({ kCGImageSourceThumbnailMaxPixelSize: most, kCGImageSourceCreateThumbnailFromImageAlways: true });
    let at = 0, held = 0, first = -1;
    for (let i = 0; i < count && at < from + seconds; i++) {
      const all = ObjC.deepUnwrap(ObjC.castRefToObject($.CGImageSourceCopyPropertiesAtIndex(source, i, $()))) || {};
      const its = all["{GIF}"] || all["{PNG}"] || all["{WebP}"] || all["{HEICS}"] || {};
      let time = its.UnclampedDelayTime || its.DelayTime || 0;
      if (time < 0.015) time = 0.1;
      at += time;
      if (at <= from) continue;
      if (first < 0) first = i;
      held += time;
      if (held < 0.999 / fps && i < count - 1) continue;
      save($.CGImageSourceCreateThumbnailAtIndex(source, first, small), held);
      held = 0; first = -1;
    }
    return;
  }
  $.NSBundle.bundleWithPath("/System/Library/Frameworks/AVFoundation.framework").load;
  ObjC.import("AVFoundation");
  const video = $.NSClassFromString("AVURLAsset").URLAssetWithURLOptions(url, $());
  const end = Math.min(from + seconds, $.CMTimeGetSeconds(video.duration));
  const reader = $.NSClassFromString("AVAssetImageGenerator").assetImageGeneratorWithAsset(video);
  reader.appliesPreferredTrackTransform = true;
  reader.maximumSize = { width: most, height: most };
  reader.requestedTimeToleranceBefore = reader.requestedTimeToleranceAfter = $.CMTimeMake(1, 60);
  for (let i = 0; from + i / fps < end; i++) {
    const image = reader.copyCGImageAtTimeActualTimeError($.CMTimeMakeWithSeconds(from + i / fps, 600), $(), $());
    if (image) save(image, 1 / fps);
  }
  if (!n) throw new Error("no frames");
}' "$path" "$out" "$most" "$fps" "$from" "$seconds" 2>/dev/null; then exit 0; fi
command -v ffmpeg >/dev/null || { echo "can't read it. ffmpeg would help: it knows more kinds of video" >&2; exit 1; }
ffmpeg -nostdin -v error -ss "$from" -t "$seconds" -i "$path" -start_number 0 \
  -vf "fps=$fps,scale='min($most,iw)':-2" "${out}%d.png" || exit 1
i=0; while [ -f "$out$i.png" ]; do awk "BEGIN { print 1 / $fps }"; i=$((i + 1)); done
]==]

-- Plays a GIF or a video inside the block, in `draw`, without its sound. It takes `at` and returns the same as
-- `kit.image`. `at` can also have `fps` (12 unless you say so), `from` and `seconds` for the part to play (the
-- first 10 seconds), `paused`, and `once = true` to stop at the end. It needs macOS, or `ffmpeg`.
function kit.play(self, frame, path, at)
  if not os.getenv("REXKIT_IMAGES") then return nil, NO_PICTURES end
  at = at or {}
  local x, y, width, height = space(frame, at)
  if width < 1 or height < 1 then return nil, "there is no space" end
  local fps, from, seconds = math.min(at.fps or 12, 30), at.from or 0, at.seconds or 10
  local name = table.concat({ path, fps, from, seconds }, " ")
  local clips = self.cache.rexkit_clips or {}
  self.cache.rexkit_clips = clips
  local clip, now = clips[name], rex.time.monotonic()
  if not clip then
    clip = { times = {}, length = 0, at = 0, looked = now, shown = {} }
    clips[name] = clip
    clip.id = picture_id(self.id, "clip", name)
    clip.files = os.getenv("REXKIT_IMAGES") .. "/clip" .. clip.id .. "-"
    local function take(_, text)
      for time in text:gmatch("[%d.]+") do
        clip.times[#clip.times + 1] = tonumber(time)
        clip.length = clip.length + tonumber(time)
      end
      self:redraw()
    end
    self:after(0, function()
      -- Not more than the block can show, because each frame has to reach the screen in time.
      local most = math.min(960, math.max(width * cell(self).wide, height * cell(self).tall))
      kit.work(self, {
        command = { "/bin/sh", "-c", FRAMES, "rexkit", path, clip.files, tostring(math.floor(most)), tostring(fps),
          tostring(from), tostring(seconds) },
        timeout = 300, progress = take,
      }, function(_, result)
        clip.ready = true
        if #clip.times == 0 then clip.error = result.error or "it has no frames" end
        self:redraw()
      end)
    end)
  end
  if clip.error then return nil, clip.error end
  if #clip.times == 0 then return nil, "loading" end

  -- The time goes on only while it's on the screen.
  if not at.paused then clip.at = clip.at + math.min(now - clip.looked, 1) end
  clip.looked = now
  local whole = clip.ready and not at.once
  if clip.at >= clip.length then clip.at = whole and clip.at % clip.length or clip.length end
  local index, left = 1, clip.at
  while index < #clip.times and left >= clip.times[index] do
    left, index = left - clip.times[index], index + 1
  end
  local moves = #clip.times > 1 and not at.paused and not (at.once and clip.ready and clip.at >= clip.length)
  if moves and not clip.timer then
    clip.timer = self:after(math.max(0.01, clip.times[index] - left), function()
      clip.timer = nil
      self:redraw()
    end)
  end

  local png = clip.files .. index - 1 .. ".png"
  if not clip.wide then
    clip.wide, clip.tall = png_size(png)
    if not clip.wide then return nil, "loading" end
  end
  local columns, rows = fit(self, clip.wide, clip.tall, width, height)
  local key = index .. " " .. columns .. " " .. rows
  if not clip.shown[key] then
    clip.shown[key] = place(self, (clip.id + index) % 16777214 + 1, png, columns, rows, 0, "clip" .. clip.id)
  end
  if not clip.shown[key] then return nil, "it can't be shown" end
  for row, line in ipairs(clip.shown[key]) do frame:print(x, y + row - 1, line) end
  return columns, rows
end

local function xml(text)
  return (tostring(text):gsub("[%z\1-\8\11\12\14-\31]", ""):gsub("[&<>\"']", {
    ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;", ['"'] = "&quot;", ["'"] = "&#39;",
  }))
end
local function attributes(list)
  local text = {}
  for _, one in ipairs(list) do
    if one[2] ~= nil then text[#text + 1] = one[1] .. '="' .. xml(one[2]) .. '"' end
  end
  return table.concat(text, " ")
end

-- What macOS makes a picture with takes neither italics nor most weights. So this gets the shapes of the
-- letters from the system: for each one its width and its outline, in thousandths of the font's size.
local LETTERS = [==[
ObjC.import("AppKit");
function run(a) {
  const manager = $.NSFontManager.sharedFontManager, out = [];
  for (let k = 0; k + 3 < a.length; k += 4) {
    const [family, weight, italic, letters] = [a[k], +a[k + 1], a[k + 2] == "1", Array.from(a[k + 3])];
    const heavy = [0, 2, 3, 3, 5, 6, 8, 9, 11, 12][Math.round(weight / 100)] || 5;
    let font = null, unit = 1;
    for (const name of family.split(",").map((one) => one.trim())) {
      // The system's font has another cut for small text.
      const small = name == "system text", system = small || name == "system";
      if (small) unit = 1000 / 16;
      font = system ? $.NSFont.systemFontOfSizeWeight(1000 / unit, [0, -0.8, -0.6, -0.4, 0, 0.23, 0.3, 0.4, 0.56, 0.62][Math.round(weight / 100)] || 0)
        : manager.fontWithFamilyTraitsWeightSize(name, italic ? 1 : 0, heavy, 1000);
      if (!font.isNil()) break;
    }
    if (font.isNil()) font = $.NSFont.systemFontOfSize(1000);
    if (italic) font = manager.convertFontToHaveTrait(font, 1);
    out.push("font\t" + a.slice(k, k + 3).join("\t"));
    for (const letter of letters) {
      const storage = $.NSTextStorage.alloc.init, layout = $.NSLayoutManager.alloc.init;
      storage.replaceCharactersInRangeWithString($.NSMakeRange(0, 0), letter);
      storage.addAttributeValueRange("NSFont", font, $.NSMakeRange(0, storage.length));
      storage.fixAttributesInRange($.NSMakeRange(0, storage.length));
      layout.addTextContainer($.NSTextContainer.alloc.init); storage.addLayoutManager(layout);
      const its = storage.attributeAtIndexEffectiveRange("NSFont", 0, $()), glyph = layout.CGGlyphAtIndex(0);
      const path = $.NSBezierPath.bezierPath;
      path.moveToPoint($.NSMakePoint(0, 0));
      path.appendBezierPathWithCGGlyphInFont(glyph, its);
      let d = "";
      for (const line of ObjC.unwrap(path.description).split("\n")) {
        const to = line.match(/^\s*([-\d. ]*)\s*(moveto|lineto|curveto|closepath)/);
        if (to) d += { moveto: "M", lineto: "L", curveto: "C", closepath: "Z" }[to[2]] + to[1].trim().split(/\s+/).map((n) => n && Math.round(+n * unit)).join(" ");
      }
      out.push(letter + "\t" + Math.round(its.advancementForCGGlyph(glyph).width * unit) + "\t" + d);
    }
  }
  return out.join("\n");
}
]==]
local MAC = io.open("/usr/bin/osascript", "rb")
if MAC then MAC:close() end
local FIRST = ""
for code = 32, 126 do FIRST = FIRST .. string.char(code) end
local letters_of, letters_wanted, letter_count = {}, {}, 0

local function split_letters(text)
  local list = {}
  for letter in text:gmatch("[%z\1-\127\194-\244][\128-\191]*") do list[#list + 1] = letter end
  return list
end

-- The letters of a font, by what `Canvas:text` was asked for.
local function font_of(o)
  local weight = tonumber(o.weight) or o.weight == "bold" and 700 or 400
  local name = o.font or (o.size or 14) < 20 and "system text" or "system"
  local key = table.concat({ name, weight, o.italic and 1 or 0 }, "\t")
  if not letters_of[key] then letters_of[key], letters_wanted[key] = {}, { FIRST } end
  return letters_of[key], key
end

-- How wide the text is, and which letters are missing. Without the system's help, it's a guess.
local function measure(list, o)
  local size, width, ready = o.size or 14, 0, true
  if not MAC then return #list * size * 0.55, true end
  local font, key = font_of(o)
  for _, letter in ipairs(list) do
    local shape = font[letter]
    if not shape then
      ready = false
      local wanted = letters_wanted[key] or {}
      letters_wanted[key] = wanted
      if not wanted[letter] then
        wanted[letter] = true
        wanted[#wanted + 1] = letter
      end
    end
    width = width + (shape and shape.width or 550) * size / 1000
  end
  return width, ready
end

local function get_letters()
  local command = { "/usr/bin/osascript", "-l", "JavaScript", "-e", LETTERS }
  local asked = letters_wanted
  letters_wanted = {}
  for key, letters in pairs(asked) do
    local font, weight, italic = key:match("^(.*)\t(.-)\t(.-)$")
    command[#command + 1], command[#command + 2] = font, weight
    command[#command + 1], command[#command + 2] = italic, table.concat(letters)
  end
  if #command == 5 then return end
  local result, failed = rex.exec(command, { timeout = 10 })
  local font
  for line in (result and result.stdout or ""):gmatch("[^\n]+") do
    local key = line:match("^font\t(.*)$")
    local letter, width, path = line:match("^(.-)\t(%-?%d+)\t(.*)$")
    if key then font = letters_of[key]
    elseif letter and font then
      letter_count = letter_count + 1
      font[letter] = { width = tonumber(width), path = path, id = "g" .. letter_count }
    end
  end
  -- Not again, if it didn't work.
  for key, letters in pairs(asked) do
    for _, letter in ipairs(split_letters(table.concat(letters))) do
      letters_of[key][letter] = letters_of[key][letter] or { width = 550 }
    end
  end
  return not result and tostring(failed) or result.code ~= 0 and result.stderr or nil
end

-- Turns what a canvas has into a picture. Fast enough to do it here, in a callback.
local PAINT = [[
if command -v sips >/dev/null; then sips -s format png "$1" --out "$2" >/dev/null
elif command -v rsvg-convert >/dev/null; then rsvg-convert "$1" -o "$2"
elif command -v convert >/dev/null; then convert -background none "$1" "png:$2"
else echo "this needs rsvg-convert or ImageMagick" >&2; exit 1; fi]]
local function paint(self, page)
  page.waits = nil
  if next(letters_wanted) then
    local problem = get_letters()
    if problem then rex.log("warn", "RexKit can't read the fonts: " .. problem) end
    self:redraw()
    return
  end
  if page.svg == page.want then return end
  local want, began = page.want, rex.time.monotonic()
  page.turn = (page.turn or 0) % 1000 + 1
  local files = os.getenv("REXKIT_IMAGES") .. "/page" .. page.id .. "-"
  local source, png = files .. "0.svg", files .. page.turn % 3 .. ".png"
  local file, problem = io.open(source, "wb")
  if file then
    file:write(want)
    file:close()
    local result, failed = rex.exec({ "/bin/sh", "-c", PAINT, "rexkit", source, png }, { timeout = 10 })
    problem = not result and tostring(failed) or result.code ~= 0 and result.stderr or not png_size(png) and "it can't be drawn"
  end
  page.svg, page.error = want, problem or nil
  if not problem then
    if page.last then os.remove(os.getenv("REXKIT_IMAGES") .. "/" .. page.last) end
    page.last = page.showing
    page.showing = (page.id + page.turn) % 16777214 + 1
    page.lines, page.error = place(self, page.showing, png, page.columns, page.rows, 0, "page" .. page.id, page.back)
  end
  page.took, page.painted = rex.time.monotonic() - began, rex.time.monotonic()
  self:redraw()
end

-- Makes a picture as large as the block. What doesn't fit its shape is cut off, not squeezed.
local FILL = [[
if [ "$1" = - ]; then /bin/sh -c "$6" rexkit "$2" "$3"; exit; fi
command -v sips >/dev/null || { convert "$1[0]" -resize "$4x$5^" -gravity center -extent "$4x$5" "png:$3"; exit; }
set -- "$1" "$3" "$4" "$5" $(sips -g pixelWidth -g pixelHeight "$1" | awk '/pixel/ { print $2 }')
[ -n "$6" ] || { echo "it isn't a picture" >&2; exit 1; }
if [ $(($5 * $4)) -gt $(($6 * $3)) ]; then size="--resampleHeight $4"; else size="--resampleWidth $3"; fi
sips -s format png $size "$1" --out "$2" >/dev/null && sips -c "$4" "$3" "$2" >/dev/null]]

-- Puts a picture behind the whole block, in `draw`, before anything else: a file, or SVG as text, which is
-- stretched to the block. The text of the block and its canvases are on top, and let it through where they
-- have no fill. nil takes it away. It's behind the next picture or canvas that changes, so it needs one.
-- Returns whether it's there, and if not, why.
function kit.background(self, frame, picture)
  if not os.getenv("REXKIT_IMAGES") then return false, NO_PICTURES end
  if not picture then self.cache.rexkit_behind, self.cache.rexkit_back = nil, nil return true end
  local size = cell(self)
  local columns, rows = frame.width, frame.height -- `frame` is only for now
  local wide, tall = columns * size.wide, rows * size.tall
  local key = table.concat({ wide, tall, columns, picture }, " ")
  local back = self.cache.rexkit_back
  if back and back.key == key then return back.ready or false, back.error or "loading" end
  back = { key = key }
  self.cache.rexkit_back = back
  self:after(0.05, function()
    if self.cache.rexkit_back ~= back then return end -- the size still changes
    local id = picture_id(self.id, "back", key)
    local files = os.getenv("REXKIT_IMAGES") .. "/back" .. id
    local drawn = picture:find("^%s*<svg") ~= nil
    if drawn then
      local file = io.open(files .. ".svg", "wb")
      if file then file:write(picture) file:close() end
    end
    local result, failed = rex.exec({ "/bin/sh", "-c", FILL, "rexkit", drawn and "-" or picture, files .. ".svg", files .. ".png",
      tostring(wide), tostring(tall), PAINT }, { timeout = 10 })
    if not result or result.code ~= 0 or not png_size(files .. ".png") then
      back.error = result and result.stderr or tostring(failed)
    else
      local file = io.open(os.getenv("REXKIT_IMAGES") .. "/" .. id, "wb")
      if file then file:write(columns, " ", rows, " ", files, ".png") file:close() end
      back.ready, self.cache.rexkit_behind = true, id
    end
    self:redraw()
  end)
  return false, "loading"
end

local Canvas = {}
Canvas.__index = Canvas

-- `o` can have `fill`, `radius`, `stroke`, `stroke_width` and `opacity`.
function Canvas:rect(x, y, width, height, o)
  o = o or {}
  if x <= 0 and y <= 0 and x + width >= self.width and y + height >= self.height and not self.block.cache.rexkit_behind
    and not o.radius and not o.opacity and (o.fill or ""):find("^#%x%x%x%x%x%x$") then
    -- The cells below get it too. Rex can go on with their color in the space around the block.
    self.back = o.fill
  end
  return self:svg("<rect " .. attributes{ { "x", x }, { "y", y }, { "width", math.max(0, width) }, { "height", math.max(0, height) },
    { "rx", o.radius }, { "fill", o.fill or "none" }, { "stroke", o.stroke }, { "stroke-width", o.stroke_width },
    { "opacity", o.opacity } } .. "/>")
end

function Canvas:circle(x, y, radius, o)
  return self:rect(x - radius, y - radius, radius * 2, radius * 2, {
    radius = radius, fill = o and o.fill, stroke = o and o.stroke, stroke_width = o and o.stroke_width, opacity = o and o.opacity,
  })
end

-- `y` is the line that the letters stand on. `o` can have `font`, or several with commas between them, `size`,
-- `weight` (100 to 900), `italic`, `fill`, `align` ("left", "center", "right"), `opacity`, and `width`, after
-- which the text is cut off. Without a `font`, it's the system's own.
function Canvas:text(x, y, text, o)
  o = o or {}
  local size, fill, list = o.size or 14, o.fill or "#000000", split_letters(tostring(text))
  local width, ready = measure(list, o)
  self.unready = self.unready or not ready
  if o.width and width > o.width then
    list[#list + 1] = "…"
    while #list > 1 and width > o.width do
      table.remove(list, #list - 1)
      width, ready = measure(list, o)
      self.unready = self.unready or not ready
    end
  end
  local font = MAC and font_of(o)
  if not font then
    return self:svg("<text " .. attributes{ { "x", x }, { "y", y }, { "font-family", o.font or "sans-serif" }, { "font-size", size },
      { "font-weight", o.weight }, { "font-style", o.italic and "italic" or nil }, { "fill", fill },
      { "text-anchor", ({ center = "middle", right = "end" })[o.align] }, { "opacity", o.opacity } }
      .. ">" .. xml(table.concat(list)) .. "</text>")
  end
  local parts, at = {}, 0
  for _, letter in ipairs(list) do
    local shape = font[letter] or {}
    if #(shape.path or "") > 6 then
      if not self.shapes[shape.id] then
        self.shapes[shape.id] = true
        self.shapes[#self.shapes + 1] = '<path id="' .. shape.id .. '" d="' .. shape.path .. '"/>'
      end
      parts[#parts + 1] = '<use xlink:href="#' .. shape.id .. '" x="' .. at .. '"/>'
    elseif #letter > 2 and shape.path then
      -- An emoji has no outline.
      parts[#parts + 1] = '<text transform="translate(' .. at .. ' 0) scale(1 -1)" font-size="1000">' .. letter .. "</text>"
    end
    at = at + (shape.width or 550)
  end
  local start = x - (o.align == "center" and width / 2 or o.align == "right" and width or 0)
  return self:svg(string.format('<g transform="translate(%.2f %.2f) scale(%.5f %.5f)" ', start, y, size / 1000, -size / 1000)
    .. attributes{ { "fill", fill }, { "opacity", o.opacity } } .. ">" .. table.concat(parts) .. "</g>")
end

-- How wide a text will be, with the same `o`. It's a guess until the font has been read.
function Canvas:measure(text, o)
  local width, ready = measure(split_letters(tostring(text)), o or {})
  self.unready = self.unready or not ready
  return width
end

-- Adds SVG as it is, for all that has no function here: gradients, paths, turned text.
function Canvas:svg(text)
  self.parts[#self.parts + 1] = text
  return self
end

-- A place that can be clicked. It shows nothing itself. `run(self, x, y)` gets the block, and where on the
-- canvas the click was, to within a cell.
function Canvas:button(x, y, width, height, run)
  self.buttons[#self.buttons + 1] = { x = x, y = y, width = width, height = height, run = run }
  return self
end

-- Puts it on the screen. Returns the columns and rows, or nil and why not, such as "loading".
function Canvas:show()
  local page, block = self.page, self.block
  local size = cell(block)
  page.want = "<!-- " .. (block.cache.rexkit_behind or 0) .. " -->" .. string.format('<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" '
    .. 'width="%d" height="%d" viewBox="0 0 %g %g">', self.columns * size.wide, self.rows * size.tall, self.width, self.height)
    .. "<defs>" .. table.concat(self.shapes) .. "</defs>" .. table.concat(self.parts, "\n") .. "</svg>"
  page.buttons, page.canvas, page.back = self.buttons, self, self.back
  if page.columns ~= self.columns or page.rows ~= self.rows then page.lines = nil end
  page.columns, page.rows = self.columns, self.rows
  page.seen = rex.time.monotonic()
  if (page.svg ~= page.want or self.unready) and not page.waits then
    -- With a rest, so that a canvas that always changes leaves time for the keys.
    local rest = page.painted and page.painted + math.max(0.03, page.took) - page.seen or 0
    page.waits = block:after(math.max(0, rest), function() paint(block, page) end)
  end
  if not page.lines then return nil, page.error or "loading" end
  for row, line in ipairs(page.lines) do self.frame:print(self.x, self.y + row - 1, line) end
  return self.columns, self.rows
end

-- A place in the block to draw on freely, in `draw`: any font and size, round corners, colors, buttons. Its
-- `width` and `height` are in points. A cell is 8 points wide, and usually 16 tall. `at` is as for
-- `kit.image`, and with several canvases in one block, each needs its own `name`. Draw with `rect`,
-- `circle`, `text`, `svg` and `button`, then call `show`. For the buttons, the block needs
-- `on = { mouse = kit.click }`.
function kit.canvas(self, frame, at)
  at = at or {}
  local x, y, columns, rows = space(frame, at)
  local size, name = cell(self), at.name or "canvas"
  local pages = self.cache.rexkit_pages or {}
  self.cache.rexkit_pages = pages
  pages[name] = pages[name] or { id = picture_id(self.id, "page", name) }
  local canvas = setmetatable({
    block = self, frame = frame, page = pages[name], x = x, y = y, columns = math.max(0, columns), rows = math.max(0, rows),
    parts = {}, buttons = {}, shapes = {},
  }, Canvas)
  canvas.width, canvas.height = canvas.columns * 8, canvas.rows * 8 * size.tall / size.wide
  if not os.getenv("REXKIT_IMAGES") then canvas.show = function() return nil, NO_PICTURES end end
  if columns < 1 or rows < 1 then canvas.show = function() return nil, "there is no space" end end
  return canvas
end

-- Runs the button of a canvas that was clicked. Returns whether there was one.
function kit.click(self, event)
  if event.kind ~= "press" then return false end
  local newest = 0
  for _, page in pairs(self.cache.rexkit_pages or {}) do newest = math.max(newest, page.seen or 0) end
  for _, page in pairs(self.cache.rexkit_pages or {}) do
    local canvas = page.canvas
    -- Not one that the block no longer draws.
    if canvas and newest - page.seen < 0.5 then
      local x = (event.x - canvas.x + 0.5) * 8
      local y = (event.y - canvas.y + 0.5) * canvas.height / canvas.rows
      for i = #page.buttons, 1, -1 do
        local one = page.buttons[i]
        if x >= one.x and x < one.x + one.width and y >= one.y and y < one.y + one.height then
          one.run(self, x, y)
          return true
        end
      end
    end
  end
  return false
end

-- The blocks in this session that take `topic`, or all actions without one. Not for `draw`.
-- Returns a list of { block_id, session_id, label, flavor, topic, title }.
function kit.receivers(self, topic)
  local found = {}
  local session_id, blocks = find_session(self.id)
  for _, block in ipairs(blocks or {}) do
    if block.block_id ~= self.id and block.creator_name ~= "com.superlogical.terminal" then
      local reply = rex.call("block.method", {
        session_id = session_id,
        block_id = block.block_id,
        method = "block_actions",
        args = {},
      })
      reply = reply and (reply.result or reply)
      for _, action in ipairs(reply and reply.actions or {}) do
        if not topic or action.topic == topic then
          found[#found + 1] = {
            block_id = block.block_id,
            session_id = session_id,
            label = block.label,
            flavor = block.flavor,
            topic = action.topic,
            title = action.title,
          }
        end
      end
    end
  end
  return found
end

-- Sends `data` to one of the `kit.receivers`. Returns true, or nil and an error message.
function kit.send(self, receiver, data)
  local reply, err = rex.call("block.method", {
    session_id = receiver.session_id,
    block_id = receiver.block_id,
    method = "block_message",
    args = { topic = receiver.topic, data = rex.json.encode(data), from = self.id },
  })
  if reply then return true end
  return nil, err
end

-- Asks one of the `kit.receivers`, and returns its answer, or nil and an error message. Not for `draw`,
-- and not for `run` in `accepts`: two blocks that ask each other there wait for nothing.
function kit.ask(self, receiver, data)
  local reply, err = rex.call("block.method", {
    session_id = receiver.session_id,
    block_id = receiver.block_id,
    method = "block_message",
    args = { topic = receiver.topic, data = rex.json.encode(data or rex.json.null), from = self.id },
  })
  if not reply then return nil, tostring(err) end
  local answer = (reply.result or reply).answer
  if type(answer) ~= "string" then return nil, "it has no answer" end
  local ok, value = pcall(rex.json.decode, answer)
  if not ok or value == nil then return nil, "its answer isn't JSON" end
  return value
end

---------------------------------------------------------------------------------------------------
-- Sound

-- The kit's own sounds: notes with a pitch, when they start and how long they ring, in seconds.
local SOUNDS = {
  done = { { 659, 0, 0.35 }, { 988, 0.12, 0.6 } },
  error = { { 311, 0, 0.3 }, { 220, 0.16, 0.55 } },
  message = { { 880, 0, 0.3 } },
  attention = { { 784, 0, 0.25 }, { 784, 0.2, 0.25 }, { 1047, 0.4, 0.6 } },
}
local LONGEST = 10 -- seconds, also for a file
local PHONE = "com.superlogical.rex.speaker" -- what macOS calls Rex Speaker
local made_sounds, last_sound = {}, {}

-- A sound of the kit as a WAV file. It's made once for each plugin.
local function make_sound(name)
  if made_sounds[name] and rex.fs.stat(made_sounds[name]) then return made_sounds[name] end
  local rate, total = 22050, 0
  for _, note in ipairs(SOUNDS[name]) do total = math.max(total, note[2] + note[3]) end
  local samples = {}
  for i = 0, math.floor(total * rate) - 1 do
    local at, value = i / rate, 0
    for _, note in ipairs(SOUNDS[name]) do
      local t = at - note[2]
      if t >= 0 and t < note[3] then
        -- A soft start and end, so that it doesn't click.
        local loud = math.min(1, t / 0.008) * math.exp(-5 * t / note[3]) * math.min(1, (note[3] - t) / 0.03)
        local turn = 2 * math.pi * note[1] * t
        value = value + loud * (math.sin(turn) + 0.25 * math.sin(2 * turn))
      end
    end
    local sample = math.floor(math.max(-1, math.min(1, value * 0.4)) * 32767)
    if sample < 0 then sample = sample + 65536 end
    samples[#samples + 1] = string.char(sample % 256, math.floor(sample / 256))
  end
  local data = table.concat(samples)
  local function number(value, bytes)
    local text = ""
    for _ = 1, bytes do
      text, value = text .. string.char(value % 256), math.floor(value / 256)
    end
    return text
  end
  local path = os.tmpname()
  local file, err = io.open(path, "wb")
  if not file then return nil, tostring(err) end
  file:write("RIFF", number(36 + #data, 4), "WAVEfmt ", number(16, 4), number(1, 2), number(1, 2),
    number(rate, 4), number(rate * 2, 4), number(2, 2), number(16, 2), "data", number(#data, 4), data)
  file:close()
  made_sounds[name] = path
  return path
end

-- Whether a phone, or another device, plays what this computer sends to Rex Speaker now.
local function phone_listens()
  local sessions = rex.call("session.list", {})
  for _, session in ipairs(sessions and sessions.sessions or {}) do
    local listed = rex.call("session.list_blocks", { session_id = session.session_id })
    for _, block in ipairs(listed and listed.blocks or {}) do
      if block.flavor == "com.superlogical.audio.speaker" then
        local reply = rex.call("block.method", {
          session_id = session.session_id, block_id = block.block_id, method = "status", args = {},
        })
        local status = reply and (reply.result or reply) or {}
        if status.ready and type(status.source) == "table" and status.source.streaming then return true end
      end
    end
  end
  return false
end

-- Plays through Rex Speaker, and leaves the Mac's own output as it is.
local PLAY_ON_PHONE = [[
ObjC.import("AppKit");
function run(a) {
  const sound = $.NSSound.alloc.initWithContentsOfFileByReference(a[0], true);
  if (sound.isNil()) return;
  sound.playbackDeviceIdentifier = a[1];
  sound.play;
  delay(Math.min(sound.duration + 0.5, +a[2]));
}]]
-- On Linux, Rex makes Rex Speaker the default output while a phone listens.
local PLAY_ON_LINUX = [[
for one in pw-play paplay aplay; do
  if command -v $one >/dev/null; then exec timeout "$2" $one "$1"; fi
done]]
local PLAY_ON_WINDOWS = "$p = New-Object System.Media.SoundPlayer $env:REXKIT_SOUND; $p.Load(); $p.Play(); "
  .. "Start-Sleep -Seconds " .. LONGEST

local linux_can_play
local function sound_command(path, phone)
  if WINDOWS then return { "powershell", "-NoProfile", "-NonInteractive", "-Command", PLAY_ON_WINDOWS } end
  if rex.fs.stat("/usr/bin/afplay") then
    if not phone then return { "/usr/bin/afplay", "-t", tostring(LONGEST), path } end
    return { "/usr/bin/osascript", "-l", "JavaScript", "-e", PLAY_ON_PHONE, path, PHONE, tostring(LONGEST) }
  end
  if linux_can_play == nil then
    local found = rex.exec({ "/bin/sh", "-c", "command -v pw-play || command -v paplay || command -v aplay" }, { timeout = 3 })
    linux_can_play = found ~= nil and found.code == 0
  end
  if not linux_can_play then return nil, "this needs pw-play, paplay or aplay" end
  return { "/bin/sh", "-c", PLAY_ON_LINUX, "rexkit", path, tostring(LONGEST) }
end

-- Plays a short sound: "done", "error", "message" or "attention", or the whole path of a sound file. It comes
-- out of a phone that listens through Rex, or else out of the computer that the block runs on. Returns
-- "phone" or "computer", or nil and why it's silent. The user can turn it off for all blocks with
-- `rexkit sound off`, and for one with its option `sound = false`. Not for `draw`.
function kit.sound(self, sound)
  if self.options and self.options.sound == false or rex.fs.stat(ROOT .. "/rexkit/quiet") then
    return nil, "sound is off"
  end
  sound = sound or "done"
  local now = rex.time.monotonic()
  -- Several at once are only louder.
  if now - (last_sound[sound] or -1) < 0.3 then return nil, "it's already playing" end
  local path, err = sound, nil
  if SOUNDS[sound] then
    path, err = make_sound(sound)
    if not path then return nil, err end
  else
    local home = os.getenv("HOME") or os.getenv("USERPROFILE")
    if home and path:find("^~[/\\]") then path = home .. path:sub(2) end
    if not whole_path(path) then return nil, "there is no sound " .. sound .. ". A file needs its whole path" end
    if not rex.fs.stat(path) then return nil, "there is no file " .. path end
  end
  local phone = not WINDOWS and phone_listens()
  local command, problem = sound_command(path, phone)
  -- `rexkit check` and `try` are silent, but say the same.
  if os.getenv("REXKIT_SILENT") then return phone and "phone" or "computer" end
  if not command then return nil, problem end
  last_sound[sound] = now
  local started, failed = rex.exec.start(command, { detach = true, env = { REXKIT_SOUND = path } })
  if not started then return nil, tostring(failed) end
  return phone and "phone" or "computer"
end

-- What an agent's terminal shows now, as text.
function kit.screen(agent)
  local reply = rex.call("block.method", {
    session_id = agent.session_id,
    block_id = agent.block_id,
    method = "format",
    args = { format = "text", area = { from = { tag = "active", x = 0, y = 0 } } },
  })
  return reply and (reply.result or reply).content
end

-- Goes to an agent's terminal. Returns true, or nil and an error message.
function kit.go_to(agent)
  local reply, err = rex.call("session.focus_block", {
    session_id = agent.session_id, block_id = agent.block_id,
  })
  if reply then return true end
  return nil, err
end

-- Sends an agent a message, as if you had typed it. Returns true, or nil and an error message. It
-- refuses while the agent waits for an answer: enter could approve a command that nobody has read.
function kit.reply(agent, text)
  local at = { session_id = agent.session_id, block_id = agent.block_id }
  local status = rex.call("block.method", {
    session_id = at.session_id, block_id = at.block_id, method = "program_status", args = {},
  })
  local records = status and (status.result or status).records or {}
  if not records[1] then return nil, "the agent is gone" end
  for _, record in ipairs(records) do
    if record.state == "blocked" then return nil, "it waits for an answer in its own terminal" end
  end
  local reply, err = rex.call("block.method", {
    session_id = at.session_id, block_id = at.block_id, method = "input",
    args = { parts = { { paste = text }, { key = "enter" } } },
  })
  if reply then return true end
  return nil, err
end

-- Declares a block, like `rex.block_type`, with these fields too:
--   live     What feeds it: a table of sources, or a function(self) that returns one.
--   on_live  function(self, key, data), called with what they say.
--   accepts  What other blocks can send it: { [topic] = { title, run = function(self, data, from) } }
--            What `run` returns is the answer for a block that used `kit.ask`.
--   opens    File types that open in this block, such as { "text/csv", "image/*" }.
--   drops    What can be dropped on it, such as { "file", "directory", "text/plain" }.
--   on_open  function(self, items, at), called with both. `at` is the cell of a drop. `opens` and `drops`
--            need `kit.plugin` in init.lua, and work with one block in a plugin.
--   drags    function(self, at), called when the user drags from a cell. Returns the paths to drag, or nil.
--   requires_runtime  true if it's no use without the runtime. `rexkit` then installs that too.
function kit.block(spec)
  local block, methods = {}, {}
  for key, value in pairs(spec) do block[key] = value end
  for key, value in pairs(spec.methods or {}) do methods[key] = value end
  block.methods, block.live, block.on_live, block.accepts = methods, nil, nil, nil
  block.requires_runtime, block.opens, block.drops, block.on_open, block.drags = nil, nil, nil, nil, nil

  -- The timer runs while there is something to look after.
  local function begin(self)
    if not self.cache.rexkit_refresh then
      local function look()
        if spec.live or next(self.cache.rexkit_work or {}) then
          self.cache.rexkit_timer = self.cache.rexkit_timer or self:every(1, look)
        elseif self.cache.rexkit_timer then
          self.cache.rexkit_timer:stop()
          self.cache.rexkit_timer = nil
        end
        keep_live(self, spec)
      end
      self.cache.rexkit_refresh = function() self:after(0, look) end
      if spec.live then self.cache.rexkit_refresh() end
    end
  end
  -- In both, because Rex doesn't call `create` for a block that it restores.
  block.create = function(self, ...)
    begin(self)
    if spec.create then return spec.create(self, ...) end
  end
  block.draw = spec.draw and function(self, frame)
    begin(self)
    if self.cache.rexkit_missing and spec.requires_runtime then
      frame:print(1, 1, "This block needs the RexKit runtime.")
      frame:print(1, 2, "Install it with: rexkit runtime")
      return
    end
    return spec.draw(self, frame)
  end
  block.events = {}
  for key, value in pairs(spec.events or {}) do block.events[key] = value end
  block.events.rexkit_write = { token = "string", text = "string" }
  block.events.rexkit_want = { token = "string", job = "string" }
  block.events.rexkit_stop = { token = "string" }
  methods.rexkit_live = {
    description = "RexKit's background work reports here.",
    args = { token = "string", data = "string", helper = "string?" },
    run = function(self, args)
      for key, live in pairs(self.cache.rexkit_live or {}) do
        if live.token == args.token then
          -- Only the first helper that takes the job keeps it.
          live.helper = live.helper or args.helper
          live.shared = (args.helper or ""):find("^runtime") ~= nil
          if live.helper ~= args.helper then return { stop = true } end
          live.seen = rex.time.monotonic()
          local data = rex.json.decode(args.data) or {}
          if data.ended then live.ended = live.seen end
          local work = (self.cache.rexkit_work or {})[key]
          if work and data.ended then
            local file = data.path and io.open(data.path, "rb")
            local text = file and file:read("*a") or ""
            if file then file:close() end
            finish_work(self, key, { text = text, code = data.ended, error = data.error })
          elseif work then
            if data.text and work.progress then work.progress(self, data.text) end
          elseif next(data) and spec.on_live then
            spec.on_live(self, key, data)
          end
          return { stop = false }
        end
      end
      return { stop = true }
    end,
  }

  -- `kit.plugin` reads the descriptions.
  local function opener(title, list, output)
    return {
      description = title .. " (RexKit): " .. table.concat(list, ", ") .. "; from RexKit.",
      args = { items = "any?", index = "integer?", at = "any?" },
      run = function(self, args)
        local items, at = {}, args.at
        for i, item in ipairs(args.items or {}) do
          if item.path or item.data then items[#items + 1] = item end
          if args.index == i - 1 then items.index = #items end
        end
        if #items == 0 then error("this block only takes files from the computer that it runs on", 0) end
        items.index = items.index or 1
        -- From 1, as in the block's other events.
        at = at and { x = at.x + 1, y = at.y + 1 } or nil
        if spec.on_open(self, items, at) == false then return output end
        self:redraw()
        return {}
      end,
    }
  end
  if spec.opens then methods.open = opener("Rex opens", spec.opens, { declined = true }) end
  if spec.drops then methods.drop = opener("Rex drops", spec.drops, {}) end

  if spec.drags then
    -- A block that takes the mouse has no text selection, which would start in place of a drag.
    block.on = { mouse = function() end }
    for key, value in pairs(spec.on or {}) do block.on[key] = value end
    methods.drag = {
      description = "Rex drags (RexKit): file; from RexKit.",
      args = { at = "any?" },
      run = function(self, args)
        local at = args.at or { x = 0, y = 0 }
        local paths = spec.drags(self, { x = at.x + 1, y = at.y + 1 }) or {}
        if type(paths) == "string" then paths = { paths } end
        local items = {}
        for i, path in ipairs(paths) do
          local file = rex.fs.stat(path)
          if not file then error("can't drag " .. path .. ": it isn't there", 0) end
          items[i] = {
            kind = file.kind == "directory" and "directory" or "file", path = path,
            name = path:match("[^/\\]+$"), size = file.kind ~= "directory" and file.size or nil,
          }
        end
        return #items > 0 and { items = items } or {}
      end,
    }
  end

  if spec.accepts then
    methods.block_actions = {
      description = "List what other blocks can send to this one.",
      args = {},
      run = function()
        local actions = {}
        for topic, action in pairs(spec.accepts) do
          actions[#actions + 1] = { topic = topic, title = action.title }
        end
        table.sort(actions, function(a, b) return a.topic < b.topic end)
        return { actions = actions }
      end,
    }
    methods.block_message = {
      description = "Take a message from another block.",
      args = { topic = "string", data = "string", from = "string?" },
      run = function(self, args)
        local action = spec.accepts[args.topic]
        if not action then error("this block doesn't take " .. args.topic, 0) end
        local data = rex.json.decode(args.data)
        if data == nil or data == rex.json.null then data = {} end
        local answer = action.run(self, data, args.from)
        -- As text, because Lua has one empty table for both [] and {}.
        return { ok = true, answer = answer ~= nil and rex.json.encode(answer) or nil }
      end,
    }
  end
  rex.block_type(block)
end

return kit
