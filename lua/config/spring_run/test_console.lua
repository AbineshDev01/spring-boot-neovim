-- The test console: IntelliJ's test runner tool window for neotest runs.
--
--   test tree with status and duration │ output of the selected node
--
-- It opens when a test run starts (without taking the focus) and follows it
-- live; :SpringBootTestConsole reopens it, [ and ] switch to earlier runs.
-- Everything shown comes from two files the bootstrap writes per module (see
-- test_session.lua): events.log (the tree) and console.log (the output).

local lsp = require("config.spring_run.lsp")
local output = require("config.spring_run.test_output")
local session = require("config.spring_run.test_session")
local view = require("config.spring_run.test_view")

local M = {}

local run = nil -- the run on display
local history = {} -- the session's runs, oldest first
local ui = {} -- tree_buf, out_buf, tree_win, out_win, view, rows
local show = { passed = true, skipped = true, by_duration = false }
local timer = nil

local function valid_win(win)
  return win and vim.api.nvim_win_is_valid(win)
end

-- -- Output of the selected node -------------------------------------------

local function plural(n, word)
  return n .. " " .. word .. (n == 1 and "" or "s")
end

local function trailer()
  local lines = {}
  local total = run.total
  if total.total > 0 then
    local text = plural(total.total - total.pending, "test") .. " completed"
    for _, item in ipairs({ { total.failed, "failed" }, { total.skipped, "skipped" } }) do
      if item[1] > 0 then
        text = text .. ", " .. item[1] .. " " .. item[2]
      end
    end
    table.insert(lines, { text })
  end
  if run.code then
    table.insert(lines, { "" })
    table.insert(lines, { "Process finished with exit code " .. run.code, "TestConsoleExit" })
  end
  return lines
end

-- Shows the output of `parts` one after the other, as far as it exists.
local function follow_parts(parts)
  while true do
    local part = parts[ui.view.part]
    if not part then
      return
    end
    ui.view.path = session.output_path(part)
    output.update(ui.view)
    if not part.over or ui.view.part == #parts then
      return
    end
    ui.view.part, ui.view.offset = ui.view.part + 1, 0
  end
end

local function render_output()
  local model = run.model
  local node = model.nodes[run.selected]
  local parts = run.parts
  -- the only class stands for the whole run, like a lone test does
  local whole = node == nil or (#model.top == 1 and node.id == model.top[1])
  if node then
    parts = { node.part }
  end
  local slice = not whole and node ~= node.part.node -- of its module's output
  -- a failed build changes the path, which starts the view over
  local key = run.selected .. table.concat(vim.tbl_map(session.output_path, parts))
  if not ui.view or ui.view.key ~= key or ui.view.run ~= run then
    ui.view = output.show(ui.out_buf, {
      path = parts[1] and session.output_path(parts[1]) or "",
      start = slice and node.start or 0,
      source_roots = run.source_roots,
    })
    ui.view.key, ui.view.run, ui.view.part = key, run, 1
  end
  if not slice then
    follow_parts(parts)
    if whole and run.over then
      output.close(ui.view, trailer())
    end
  elseif node.start then
    ui.view.offset = math.max(ui.view.offset, node.start)
    output.update(ui.view, node.stop)
    if node.stop or run.over then
      local lines = run.over and run.total.total == 1 and trailer() or {}
      if node.diff then
        table.insert(lines, 1, { "D compares expected and actual", "TestConsoleExit" })
      end
      output.close(ui.view, lines)
    end
  elseif node.reason and node.reason ~= "" then
    output.close(ui.view, { { "Ignored: " .. node.reason, "TestConsoleExit" } })
  end
end

-- -- Refresh loop ----------------------------------------------------------

function M.is_open()
  return valid_win(ui.tree_win) and valid_win(ui.out_win)
end

local function refresh()
  if not run then
    return
  end
  session.read_events(run)
  if M.is_open() then
    local position = ""
    for i, item in ipairs(history) do
      if item == run and #history > 1 then
        position = i .. "/" .. #history
      end
    end
    view.render_tree(run, ui, show)
    view.render_headers(run, ui, show, position)
    render_output()
  end
end

local function stop_timer()
  if timer then
    timer:stop()
    timer:close()
    timer = nil
  end
end

local function start_timer()
  stop_timer()
  timer = vim.uv.new_timer()
  timer:start(
    0,
    150,
    vim.schedule_wrap(function()
      if timer then
        refresh()
      end
    end)
  )
end

-- IntelliJ's "select first failed test when finished", unless the user
-- already picked something.
local function select_first_failed()
  if run.touched or not ui.rows then
    return
  end
  for _, row in ipairs(ui.rows) do
    local node = run.model.nodes[row.id]
    if row.sum.status == "failed" and node and (node.is_test or #node.children == 0) then
      run.selected = row.id
      return
    end
  end
end

-- Everything there is to show for a finished run, first failure selected.
local function settle()
  refresh()
  if run.over then
    select_first_failed()
    refresh()
  end
end

-- `step` -1 goes to the run before the one on display, 1 to the one after.
local function switch_run(step)
  return function()
    for i, item in ipairs(history) do
      if item == run and history[i + step] then
        run = history[i + step]
        settle()
        if run.over then
          stop_timer()
        else
          start_timer()
        end
        return
      end
    end
  end
end

-- -- Actions ---------------------------------------------------------------

local function neotest_run(args)
  if not run.over then
    vim.notify("The tests are still running — s stops them", vim.log.levels.INFO)
  elseif not run.pos_id then
    vim.notify("This run is from an earlier session — start it from the test file", vim.log.levels.INFO)
  else
    require("neotest").run.run(vim.tbl_extend("force", { run.pos_id }, args or {}))
  end
end

function M.rerun()
  neotest_run()
end

function M.rerun_failed()
  local selectors, seen = {}, {}
  local memo = {}
  run.model:total(memo)
  for id, node in pairs(run.model.nodes) do
    local selector = string.format("--rerun=%s|%s#%s(%s)", node.part.module, node.class, node.method, node.types)
    if node.method ~= "" and memo[id] and memo[id].failed > 0 and not seen[selector] then
      seen[selector] = true
      table.insert(selectors, selector)
    end
  end
  if #selectors == 0 then
    vim.notify("No failed tests to rerun", vim.log.levels.INFO)
    return
  end
  table.sort(selectors)
  neotest_run({ extra_args = selectors })
end

function M.stop()
  if not run.over and run.pos_id then
    require("neotest").run.stop(run.pos_id)
  end
end

function M.toggle_passed()
  show.passed = not show.passed
  refresh()
end

function M.toggle_skipped()
  show.skipped = not show.skipped
  refresh()
end

function M.toggle_sort()
  show.by_duration = not show.by_duration
  refresh()
end

function M.show_diff()
  local node = run.model.nodes[run.selected]
  if node and node.diff then
    require("config.spring_run.test_diff").open(node.diff)
  else
    vim.notify("Select a failed test with an expected and an actual value", vim.log.levels.INFO)
  end
end

-- winbar buttons call these with (minwid, clicks, button, modifiers)
for _, action in ipairs({ "rerun", "rerun_failed", "stop", "toggle_passed", "toggle_skipped" }) do
  M["click_" .. action] = function()
    vim.schedule(M[action])
  end
end

function M.close()
  for _, win in ipairs({ ui.tree_win or -1, ui.out_win or -1 }) do
    if valid_win(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
  end
  ui.tree_win, ui.out_win = nil, nil
end

local function row_at_cursor()
  return ui.rows and ui.rows[vim.api.nvim_win_get_cursor(0)[1]]
end

local function jump_to_test()
  local row = row_at_cursor()
  local node = row and run.model.nodes[row.id]
  local sources = node and node.part.sources or {}
  local source = node and (sources[node.class .. "|" .. node.method] or sources[node.class])
  if source then
    output.open_source(source.path, source.line)
    return
  end
  -- a run restored from disk has no positions: go to the class's file
  for _, root in ipairs(node and run.source_roots or {}) do
    local path = root .. "/" .. node.class:gsub("%$.*", ""):gsub("%.", "/") .. ".java"
    if vim.uv.fs_stat(path) then
      output.open_source(path, 1)
      vim.fn.search("\\<" .. (node.method ~= "" and node.method or node.class:match("([^.$]+)$")) .. "\\>")
      return
    end
  end
end

local function jump_to_frame()
  output.goto_line(ui.view, vim.api.nvim_get_current_line())
end

local function set_folded(folded)
  return function()
    local row = row_at_cursor()
    if row and row.folded ~= nil then
      if folded == nil then
        run.folded[row.id] = not row.folded
      else
        run.folded[row.id] = folded
      end
      refresh()
    end
  end
end

-- -- Windows ---------------------------------------------------------------

local function new_buffer(name, filetype, maps)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf, "java-analyzer-tests://" .. name)
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].modifiable = false
  vim.bo[buf].filetype = filetype
  local shared = {
    { "r", M.rerun, "Rerun" },
    { "R", M.rerun_failed, "Rerun failed tests" },
    { "s", M.stop, "Stop" },
    { "p", M.toggle_passed, "Show passed" },
    { "i", M.toggle_skipped, "Show ignored" },
    { "t", M.toggle_sort, "Sort by duration" },
    { "D", M.show_diff, "Compare expected and actual" },
    { "[", switch_run(-1), "Previous test run" },
    { "]", switch_run(1), "Next test run" },
    { "q", M.close, "Close the test console" },
  }
  for _, map in ipairs(vim.list_extend(shared, maps)) do
    vim.keymap.set("n", map[1], map[2], { buffer = buf, silent = true, nowait = true, desc = map[3] })
  end
  return buf
end

local function ensure_buffers()
  if not (ui.tree_buf and vim.api.nvim_buf_is_valid(ui.tree_buf)) then
    ui.tree_buf = new_buffer("tree", "java-test-tree", {
      { "<CR>", jump_to_test, "Go to the test" },
      { "<2-LeftMouse>", jump_to_test, "Go to the test" },
      { "za", set_folded(nil), "Toggle node" },
      { "h", set_folded(true), "Collapse node" },
      { "l", set_folded(false), "Expand node" },
    })
    vim.api.nvim_create_autocmd("CursorMoved", {
      buffer = ui.tree_buf,
      callback = function()
        local row = row_at_cursor()
        if run and row and row.id ~= run.selected and M.is_open() then
          run.selected, run.touched = row.id, true
          render_output()
        end
      end,
    })
  end
  if not (ui.out_buf and vim.api.nvim_buf_is_valid(ui.out_buf)) then
    ui.out_buf = new_buffer("output", "java-test-output", {
      { "<CR>", jump_to_frame, "Go to the stack frame" },
      { "gf", jump_to_frame, "Go to the stack frame" },
      { "<2-LeftMouse>", jump_to_frame, "Go to the stack frame" },
    })
    ui.view = nil
  end
end

-- Opens both panes below everything else, in the current tab page.
local function show_windows()
  view.set_highlights()
  local tab = vim.api.nvim_get_current_tabpage()
  if M.is_open() and vim.api.nvim_win_get_tabpage(ui.tree_win) == tab then
    return
  end
  M.close()
  ensure_buffers()
  require("config.spring_run.panel").hide() -- one tool window at the bottom
  require("config.database.grid").hide()
  ui.out_win = output.open_window(ui.out_buf, { split = "below", win = -1 })
  ui.tree_win = output.open_window(ui.tree_buf, {
    split = "left",
    win = ui.out_win,
    width = math.max(30, math.floor(vim.o.columns / 3)),
  })
  vim.wo[ui.tree_win][0].cursorline = true
  for _, win in ipairs({ ui.tree_win, ui.out_win }) do
    -- the panes are one tool window: closing either closes both
    vim.api.nvim_create_autocmd("WinClosed", {
      pattern = tostring(win),
      once = true,
      callback = function()
        vim.schedule(function()
          if win == ui.tree_win or win == ui.out_win then
            M.close()
          end
        end)
      end,
    })
  end
end

-- -- Interface -------------------------------------------------------------

--- A test run is starting; opts as for test_session.new. Returns the run, which
--- finish() wants back.
function M.begin(opts)
  local started = session.new(opts)
  vim.schedule(function()
    run = started
    table.insert(history, run)
    if #history > session.KEEP then
      table.remove(history, 1)
    end
    show_windows()
    start_timer()
  end)
  return started
end

--- `finished` is over, with this exit code.
function M.finish(finished, code)
  vim.schedule(function()
    finished.over, finished.model.over = true, true
    finished.code = code
    if finished == run then -- else another one is on display
      stop_timer()
      settle()
    end
  end)
end

--- :SpringBootTestConsole — shows the current run, or the last one recorded
--- in this project when none was started in this session.
function M.open()
  if not run then
    run = session.restore(lsp.project_root())
    if not run then
      vim.notify("No test run yet — start one with <leader>tr / <leader>tt", vim.log.levels.INFO)
      return
    end
    history = { run }
  end
  show_windows()
  settle()
  vim.api.nvim_set_current_win(ui.tree_win)
end

return M
