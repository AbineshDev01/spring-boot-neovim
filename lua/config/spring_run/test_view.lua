-- The left-hand pane of the test console (tree rows with status icons and
-- durations) and the headers of both panes. Stateless: test_console.lua owns
-- the run, the windows and the filters.

local Model = require("config.spring_run.test_model")

local M = {}

local ns = vim.api.nvim_create_namespace("java-analyzer-test-tree")
local ALL = 0 -- row id of the whole run
M.ALL = ALL

local SPINNER = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
local ICONS = {
  passed = { "\u{f058}", "TestConsolePassed" },
  failed = { "\u{f057}", "TestConsoleFailed" },
  skipped = { "\u{f05e}", "TestConsoleMuted" },
  pending = { "\u{f10c}", "TestConsoleMuted" },
}

function M.set_highlights()
  local function fg(name)
    return vim.api.nvim_get_hl(0, { name = name, link = false }).fg
  end
  local groups = {
    TestConsolePassed = { link = "DiagnosticOk" },
    TestConsoleFailed = { link = "DiagnosticWarn" },
    TestConsoleMuted = { link = "Comment" },
    TestConsoleTab = { fg = fg("Normal"), bold = true },
    TestConsoleHeadFailedText = { link = "DiagnosticError" },
    TestConsoleButton = { link = "Function" },
    TestConsoleOff = { link = "NonText" },
    TestConsoleExit = { fg = fg("Comment"), italic = true },
    TestConsoleLink = { fg = fg("Comment"), underline = true },
    TestConsoleOwnLink = { fg = fg("Function"), underline = true },
  }
  -- the output header is underlined in the color of the result
  for status, color in pairs({ Passed = "DiagnosticOk", Failed = "DiagnosticError", Muted = "Comment" }) do
    groups["TestConsoleHead" .. status] = { fg = fg(color), sp = fg(color), underline = true }
    groups["TestConsoleHeadRest" .. status] = { fg = fg("Comment"), sp = fg(color), underline = true }
  end
  groups.TestConsoleHeadIcon = { fg = fg("DiagnosticWarn"), sp = fg("DiagnosticError"), underline = true }
  for name, hl in pairs(groups) do
    hl.default = true
    vim.api.nvim_set_hl(0, name, hl)
  end
end

local function icon(status)
  if status == "running" then
    return SPINNER[math.floor(vim.uv.now() / 120) % #SPINNER + 1], "TestConsoleButton"
  end
  return ICONS[status][1], ICONS[status][2]
end

-- -- Test tree -------------------------------------------------------------

-- Visible rows: { id, depth, text, sum, folded (nil for leaves) }
local function build_rows(run, show)
  local memo = {}
  local total = run.model:total(memo)
  run.total = total
  local rows = {}
  local function ordered(ids)
    if not show.by_duration then
      return ids
    end
    ids = vim.list_slice(ids)
    table.sort(ids, function(a, b)
      if memo[a].ms ~= memo[b].ms then
        return memo[a].ms > memo[b].ms
      end
      return a < b
    end)
    return ids
  end
  local function visit(node, depth)
    local sum = memo[node.id]
    if show[sum.status] == false then
      return
    end
    local parent = #node.children > 0
    local folded = nil
    if parent then
      folded = run.folded[node.id] or false
    end
    table.insert(rows, { id = node.id, depth = depth, text = run.model:label(node), sum = sum, folded = folded })
    if parent and not folded then
      for _, child in ipairs(ordered(node.children)) do
        visit(run.model.nodes[child], depth + 1)
      end
    end
  end
  local roots = run.model:roots()
  if #roots == 0 then
    if run.over and not run.stopped then
      total.status = "failed" -- it never got to the tests
    end
    return { { id = ALL, depth = 0, text = run.label, sum = total } }
  elseif #roots == 1 then
    visit(roots[1], 0)
  else
    local folded = run.folded[ALL] or false
    table.insert(rows, { id = ALL, depth = 0, text = "Test Results", sum = total, folded = folded })
    for _, id in ipairs(folded and {} or ordered(run.model.top)) do
      visit(run.model.nodes[id], 1)
    end
  end
  return rows
end

function M.render_tree(run, ui, show)
  local rows = build_rows(run, show)
  ui.rows = rows
  local lines, marks, selected = {}, {}, nil
  for i, row in ipairs(rows) do
    local fold = row.folded == nil and "  " or (row.folded and "▸ " or "▾ ")
    local prefix = string.rep("  ", row.depth) .. fold
    local symbol, group = icon(row.sum.status)
    lines[i] = prefix .. symbol .. " " .. row.text
    marks[i] = { #prefix, #prefix + #symbol, group }
    if row.id == run.selected then
      selected = i
    end
  end
  vim.bo[ui.tree_buf].modifiable = true
  vim.api.nvim_buf_set_lines(ui.tree_buf, 0, -1, false, lines)
  vim.bo[ui.tree_buf].modifiable = false
  vim.api.nvim_buf_clear_namespace(ui.tree_buf, ns, 0, -1)
  for i, mark in ipairs(marks) do
    vim.api.nvim_buf_set_extmark(ui.tree_buf, ns, i - 1, mark[1], { end_col = mark[2], hl_group = mark[3] })
    local sum = rows[i].sum
    if sum.passed + sum.failed > 0 then
      vim.api.nvim_buf_set_extmark(ui.tree_buf, ns, i - 1, 0, {
        virt_text = { { " " .. Model.duration(sum.ms) .. " ", "TestConsoleMuted" } },
        virt_text_pos = "right_align",
      })
    end
  end
  if #rows > 0 then
    if not selected then -- not decided yet, folded away or filtered out
      selected = 1
      run.selected = rows[1].id
    end
    if vim.api.nvim_win_get_cursor(ui.tree_win)[1] ~= selected then
      vim.api.nvim_win_set_cursor(ui.tree_win, { selected, 0 })
    end
  end
end

-- -- Headers ---------------------------------------------------------------

local function escape(text)
  return (text:gsub("%%", "%%%%"))
end

local function button(action, symbol, enabled)
  return string.format(
    "%%#%s#%%@v:lua.require'config.spring_run.test_console'.click_%s@ %s %%X",
    enabled and "TestConsoleButton" or "TestConsoleOff",
    action,
    symbol
  )
end

--- `position` is "2/5" if there are other runs to switch to, else "".
function M.render_headers(run, ui, show, position)
  local total = run.total
  local symbol, group = icon(total.status)
  local running = not run.over
  vim.wo[ui.tree_win].winbar = table.concat({
    string.format(
      " %%#%s#%s %%*%%<%s %%#TestConsoleMuted#%s %s %%=",
      group,
      symbol,
      escape(run.label),
      run.time,
      position
    ),
    button("rerun", "\u{f01e}", not running),
    button("rerun_failed", "\u{f0e2}", not running and total.failed > 0),
    button("stop", "\u{f04d}", running),
    button("toggle_passed", "\u{f00c}", show.passed),
    button("toggle_skipped", "\u{f05e}", show.skipped),
  })

  local parts = {}
  for _, item in ipairs({ { "failed", "failing" }, { "passed", "passing" }, { "skipped", "ignored" } }) do
    if total[item[1]] > 0 then
      table.insert(parts, total[item[1]] .. " " .. item[2])
    end
  end
  local text, rest = parts[1], table.concat(vim.list_slice(parts, 2), ", ")
  if parts[2] then
    text = text .. ","
  end
  local tint = total.failed > 0 and "Failed" or total.passed > 0 and "Passed" or "Muted"
  if run.building then
    text, tint = "Building…", "Muted"
  elseif #run.model:roots() == 0 then
    text = running and "Starting…"
      or run.stopped and "Stopped"
      or run.code == 3 and "Build failed"
      or "No test results"
    tint = running and "Muted" or "Failed"
  elseif running then
    local done = total.passed + total.failed + total.skipped
    rest = rest .. string.format("  %d of %d", done, total.total)
  elseif total.pending > 0 then
    rest = rest .. "  stopped, " .. total.pending .. " not run"
  end
  if total.ms > 0 then
    rest = rest .. "  " .. Model.duration(total.ms)
  end
  vim.wo[ui.out_win].winbar = string.format(
    "%%#%s# %s %%#TestConsoleHead%s# %s %%#TestConsoleHeadRest%s#%s%%=",
    tint == "Failed" and "TestConsoleHeadIcon" or "TestConsoleHead" .. tint,
    symbol,
    tint,
    text or "Running…",
    tint,
    escape(rest)
  )
end

return M
