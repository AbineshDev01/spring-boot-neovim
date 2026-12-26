-- The Run window: one tab per run configuration, IntelliJ-style.
--
-- The header shows the tabs, the state of the current one (building, starting,
-- running on a port, debugging, exit code) and clickable buttons; below it is the
-- process output with colors and clickable stack frames. Hiding the window
-- does not stop anything; wiping a tab's buffer does.

local environment = require("config.spring_run.environment")
local header = require("config.spring_run.run_header")
local output = require("config.spring_run.test_output")
local process = require("config.spring_run.process")
local run_log = require("config.spring_run.run_log")
local store = require("config.spring_run.store")

local M = {}

-- entry: { root, config, buf, log, state, proc, token, started_in, port, url,
--          code, problem, stopping, on_gone }
local entries = {} -- in tab order
local current = nil
local win = nil
local timer = nil

-- probes and others parse arguments the way a launch does
M.split_args = process.split_args

-- -- Header ----------------------------------------------------------------

local function win_valid()
  return win ~= nil and vim.api.nvim_win_is_valid(win)
end

local function render_header()
  if win_valid() and current then
    vim.wo[win].winbar = header.render(entries, current)
  end
end

-- The spinner only needs a timer while something is building or starting.
local function animate()
  render_header()
  local busy = vim.iter(entries):any(header.is_busy)
  if busy and not timer then
    timer = vim.uv.new_timer()
    timer:start(120, 120, vim.schedule_wrap(animate))
  elseif not busy and timer then
    timer:stop()
    timer:close()
    timer = nil
  end
end

local function set_state(entry, state)
  entry.state = state
  animate()
end

-- -- Output ----------------------------------------------------------------

local function write(entry, lines, pinned)
  if #lines == 0 or not vim.api.nvim_buf_is_valid(entry.buf) then
    return
  end
  run_log.write(entry.log, lines, pinned)
  if pinned then
    return
  end
  for _, watcher in ipairs(entry.watchers or {}) do
    vim.list_extend(watcher, lines)
  end
  for _, line in ipairs(lines) do
    local seconds = run_log.startup_time(line)
    if seconds then
      entry.started_in = seconds
      set_state(entry, entry.state == "starting" and "running" or entry.state)
    end
    -- the first one: the management server starts after the main one
    if not entry.port then
      entry.port, entry.url = run_log.endpoint(line)
      if entry.port then
        render_header()
      end
    end
  end
end

-- -- Processes -------------------------------------------------------------

local function find_entry(root, name)
  for _, entry in ipairs(entries) do
    if entry.root == root and entry.config.name == name then
      return entry
    end
  end
end

-- Empties the tab for a process that is about to write to it.
local function reset(entry)
  entry.port, entry.url, entry.started_in = nil, nil, nil
  entry.code, entry.problem, entry.stopping = nil, nil, false
  run_log.clear(entry.log, true)
end

-- Runs `fn` once the entry's process is gone; stops it first if needed.
local function when_gone(entry, fn)
  if not entry.proc then
    fn()
    return
  end
  entry.on_gone = fn
  entry.stopping = true
  entry.proc.stop()
end

--- Prepares the tab of `config` for a new launch: shows it, ends a previous
--- process, then calls `on_ready(entry, is_current)`. `is_current()` turns
--- false when the launch was cancelled or superseded.
function M.begin(root, config, on_ready)
  local entry = find_entry(root, config.name)
  if not entry then
    entry = { root = root, state = "building", token = 0 }
    entry.buf = M.new_buffer(entry, config.name)
    entry.log = run_log.new(entry.buf)
    table.insert(entries, entry)
  end
  entry.config = config
  environment.use_config(root, config.name)
  entry.token = entry.token + 1
  local token = entry.token
  M.show(entry)
  set_state(entry, "building")
  when_gone(entry, function()
    if entry.token ~= token or not vim.api.nvim_buf_is_valid(entry.buf) then
      return
    end
    reset(entry)
    set_state(entry, "building")
    on_ready(entry, function()
      return entry.token == token and vim.api.nvim_buf_is_valid(entry.buf)
    end)
  end)
end

--- The launch did not get as far as a process.
function M.fail(entry, lines, title)
  entry.problem = title or "Build failed"
  write(entry, lines, true)
  run_log.close(entry.log, { { "" }, { entry.problem, "TestConsoleExit" } })
  set_state(entry, "failed")
end

local function on_exit(entry, code, problem)
  entry.proc, entry.code, entry.problem = nil, code, problem
  local trailer = problem or code and "Process finished with exit code " .. code or "Debug session ended"
  if vim.api.nvim_buf_is_valid(entry.buf) then
    run_log.close(entry.log, { { "" }, { trailer, "TestConsoleExit" } })
  end
  local state = "failed"
  if entry.stopping or not (code or problem) then
    state = "stopped"
  elseif code == 0 and not problem then
    state = "finished"
  end
  set_state(entry, state)
  if state == "failed" and not (win_valid() and current == entry) then
    vim.notify(entry.config.name .. ": " .. trailer, vim.log.levels.WARN)
  end
  local on_gone = entry.on_gone
  entry.on_gone = nil
  if on_gone then
    on_gone()
  end
end

--- Starts the process, under the debugger with `debug`; `info` is the
--- module's projectClasspath response.
function M.start(entry, info, debug)
  local config = entry.config
  entry.log.view.source_roots = info.sourceRoots
  local shown = process.command(config, info)
  for i, arg in ipairs(shown) do
    if arg == "-cp" then
      shown[i + 1] = string.format("<%d classpath entries>", #info.classPaths)
      break
    end
  end
  local intro = { (debug and "Debugging: " or "") .. table.concat(shown, " "), "" }
  write(entry, intro, true)

  local cwd = process.working_directory(entry.root, config)
  if vim.fn.isdirectory(cwd) == 0 then
    M.fail(entry, { "Working directory does not exist: " .. cwd }, "Not started")
    return
  end

  local proc
  local handlers = {
    on_lines = function(lines)
      write(entry, lines)
    end,
    on_exit = function(code, problem)
      on_exit(entry, code, problem)
    end,
    -- nvim-dap launched the same configuration again by itself
    on_restart = function()
      if entry.proc or header.is_busy(entry) or not vim.api.nvim_buf_is_valid(entry.buf) then
        return false
      end
      reset(entry)
      write(entry, intro, true)
      entry.proc = proc
      set_state(entry, "debugging")
      return true
    end,
  }
  proc = process[debug and "debug" or "run"](entry.root, config, info, handlers)
  if not proc then
    M.fail(entry, { "Could not start " .. (debug and "the debugger" or shown[1]) }, "Not started")
    return
  end
  entry.proc = proc
  set_state(entry, debug and "debugging" or "starting")
end

-- -- Actions (on the current tab) ------------------------------------------

local function relaunch(how)
  return function()
    local entry = current
    if not entry then
      return
    end
    local name = entry.config.name
    if not store.find(store.load(entry.root), name) then
      vim.notify(
        string.format("The run configuration %s was deleted; its tab only shows the last output", name),
        vim.log.levels.WARN
      )
      return
    end
    require("config.spring_run")[how](name, entry.root)
  end
end

M.rerun = relaunch("run")
M.debug = relaunch("debug")

function M.stop()
  if not current then
    return
  end
  if current.proc then
    when_gone(current, function() end)
  elseif current.state == "building" then
    current.token = current.token + 1
    set_state(current, "stopped")
  end
end

function M.browse()
  if current and current.url then
    vim.ui.open(current.url)
  end
end

function M.edit()
  if current then
    require("config.spring_run.dialog").open(current.root, current.config.name)
  end
end

function M.clear()
  if current then
    run_log.clear(current.log)
  end
end

--- Asks for the minimum level, or a text, that output has to have to be shown.
function M.filter()
  local entry = current
  if not entry then
    return
  end
  local function apply(level, text)
    run_log.set_filter(entry.log, level, text)
    render_header()
  end
  local filter = entry.log.filter
  vim.ui.select({ "All output", "INFO and above", "WARN and above", "ERROR only", "Text…" }, {
    prompt = "Show:",
  }, function(choice)
    if choice == "Text…" then
      vim.ui.input({ prompt = "Only log entries containing: ", default = filter.text }, function(text)
        if text then
          apply(filter.level, text)
        end
      end)
    elseif choice == "All output" then
      apply()
    elseif choice then
      apply(choice:match("^%u+"), filter.text)
    end
  end)
end

--- Sends a line to the standard input of the process.
function M.input()
  local entry = current
  local proc = entry and entry.proc
  if not (proc and proc.send) then
    vim.notify(proc and "No input while debugging: the debugger gives the program none" or "Nothing is running here")
    return
  end
  local prompt = proc.prompt()
  vim.ui.input({ prompt = prompt ~= "" and prompt or "Input: " }, function(text)
    if text and entry.proc == proc then
      proc.send(text)
    end
  end)
end

function M.select_tab(index)
  if entries[index] then
    M.show(entries[index])
  end
end

local function cycle(step)
  return function()
    for i, entry in ipairs(entries) do
      if entry == current then
        M.select_tab((i - 1 + step) % #entries + 1)
        return
      end
    end
  end
end

for _, action in ipairs({ "rerun", "stop", "debug", "browse", "edit", "clear" }) do
  M["click_" .. action] = function()
    vim.schedule(M[action])
  end
end

function M.click_tab(index)
  vim.schedule(function()
    M.select_tab(index)
  end)
end

-- -- Window ----------------------------------------------------------------

function M.hide()
  if win_valid() then
    pcall(vim.api.nvim_win_close, win, true)
  end
  win = nil
end

local function jump()
  output.goto_line(current.log.view, vim.api.nvim_get_current_line())
end

local function buffer_name(root, name)
  return "java-analyzer-run://" .. root .. "/" .. name
end

function M.new_buffer(entry, name)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf, buffer_name(entry.root, name))
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].modifiable = false
  vim.bo[buf].filetype = "spring-boot-run"
  for _, map in ipairs({
    { "r", M.rerun, "Rebuild and rerun" },
    { "s", M.stop, "Stop" },
    { "d", M.debug, "Debug" },
    { "o", M.browse, "Open in the browser" },
    { "e", M.edit, "Edit configuration" },
    { "c", M.clear, "Clear the output" },
    { "f", M.filter, "Filter by level or text" },
    { "a", M.input, "Send a line to the program's input" },
    { "q", M.hide, "Hide the run window" },
    { "<Tab>", cycle(1), "Next tab" },
    { "<S-Tab>", cycle(-1), "Previous tab" },
    { "<CR>", jump, "Go to the stack frame" },
    { "gf", jump, "Go to the stack frame" },
    { "<2-LeftMouse>", jump, "Go to the stack frame" },
  }) do
    vim.keymap.set("n", map[1], map[2], { buffer = buf, silent = true, nowait = true, desc = map[3] })
  end
  vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = buf,
    callback = function()
      if entry.proc then
        entry.proc.stop()
      end
      entry.state = "stopped"
      entries = vim.tbl_filter(function(other)
        return other ~= entry
      end, entries)
      current = current == entry and entries[1] or current
    end,
  })
  return buf
end

--- Shows a tab (default: the last one shown) without taking the focus.
--- Returns false when nothing was run yet.
function M.show(entry)
  entry = entry or current
  if not entry then
    return false
  end
  current = entry
  require("config.spring_run.test_view").set_highlights()
  -- one tool window at the bottom, not two
  require("config.spring_run.test_console").close()
  require("config.database.grid").hide()
  if win_valid() and vim.api.nvim_win_get_tabpage(win) == vim.api.nvim_get_current_tabpage() then
    vim.api.nvim_win_set_buf(win, entry.buf)
    output.decorate(win) -- window options do not survive a buffer switch
  else
    M.hide()
    win = output.open_window(entry.buf, { split = "below", win = -1 })
  end
  vim.api.nvim_win_set_cursor(win, { vim.api.nvim_buf_line_count(entry.buf), 0 })
  render_header()
  return true
end

--- The port the configuration `name` listens on; nil unless it is running.
function M.port(root, name)
  for _, entry in ipairs(entries) do
    if entry.root == root and entry.config.name == name and entry.proc then
      return entry.port
    end
  end
end

--- Collects the output of the application on `port` from now on. The returned
--- function ends that and returns the lines; nil when none runs there.
function M.output_since(port)
  for _, entry in ipairs(entries) do
    if entry.proc and tostring(entry.port) == tostring(port) then
      local lines = {}
      entry.watchers = entry.watchers or {}
      table.insert(entry.watchers, lines)
      return function()
        entry.watchers = vim.tbl_filter(function(other)
          return other ~= lines
        end, entry.watchers)
        return vim.tbl_map(function(line)
          return (line:gsub("\27%[[%d;]*m", ""))
        end, lines)
      end
    end
  end
end

--- The running applications: { root, config, port, url, debug, state }.
function M.running()
  return vim.tbl_filter(function(entry)
    return entry.proc ~= nil
  end, entries)
end

--- The dialog renamed a configuration: its tab goes with it.
function M.renamed(root, old, new)
  local entry = find_entry(root, old)
  if not entry then
    return
  end
  -- left over from a deleted configuration of that name
  local leftover = find_entry(root, new)
  if leftover then
    vim.api.nvim_buf_delete(leftover.buf, { force = true })
  end
  entry.config = vim.tbl_extend("force", entry.config, { name = new })
  vim.api.nvim_buf_set_name(entry.buf, buffer_name(root, new))
  -- Neovim keeps the old name in a new, empty buffer; it would be in the way
  -- of the next configuration called that
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_get_name(buf) == buffer_name(root, old) then
      vim.api.nvim_buf_delete(buf, { force = true })
    end
  end
  render_header()
end

--- :SpringBootConsole — brings the run window back and focuses it.
function M.open()
  if M.show() then
    vim.api.nvim_set_current_win(win)
  else
    vim.notify("Nothing was run yet — start one with :SpringBootRun", vim.log.levels.INFO)
  end
end

return M
