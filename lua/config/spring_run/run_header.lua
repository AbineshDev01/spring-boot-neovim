-- The winbar of the Run window: tabs, filter, state and clickable buttons.
-- Stateless; panel.lua owns the tabs and handles the clicks.

local run_log = require("config.spring_run.run_log")

local M = {}

local SPINNER = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
local ICONS = {
  running = { "\u{f04b}", "TestConsolePassed" },
  debugging = { "\u{f188}", "TestConsolePassed" },
  finished = { "\u{f058}", "TestConsoleMuted" },
  stopped = { "\u{f04d}", "TestConsoleMuted" },
  failed = { "\u{f057}", "TestConsoleHeadFailedText" },
}

function M.is_busy(entry)
  return entry.state == "building" or entry.state == "starting"
end

local function icon(entry)
  if M.is_busy(entry) then
    return SPINNER[math.floor(vim.uv.now() / 120) % #SPINNER + 1], "TestConsoleButton"
  end
  return ICONS[entry.state][1], ICONS[entry.state][2]
end

local function status_text(entry)
  if entry.state == "building" then
    return "Building…"
  elseif entry.state == "starting" then
    return "Starting…"
  elseif entry.state == "running" or entry.state == "debugging" then
    return (entry.state == "running" and "Running" or "Debugging")
      .. (entry.port and (" on :" .. entry.port) or "")
      .. (entry.started_in and ("  started in " .. entry.started_in .. " s") or "")
  elseif entry.state == "stopped" then
    return "Stopped"
  end
  return entry.code and ("Exit code " .. entry.code) or entry.problem
end

-- `text` as it is, in a statusline expression
local function escape(text)
  return (text:gsub("%%", "%%%%"))
end

local function button(action, symbol, enabled)
  return string.format(
    "%%#%s#%%@v:lua.require'config.spring_run.panel'.click_%s@ %s %%X",
    enabled and "TestConsoleButton" or "TestConsoleOff",
    action,
    symbol
  )
end

function M.render(entries, current)
  local parts = {}
  for i, entry in ipairs(entries) do
    local symbol, group = icon(entry)
    table.insert(parts, string.format(
      "%%%d@v:lua.require'config.spring_run.panel'.click_tab@%%#%s# %s %%#%s#%s %%X%%*",
      i,
      group,
      symbol,
      entry == current and "TestConsoleTab" or "TestConsoleMuted",
      escape(entry.config.name)
    ))
  end
  local filter = run_log.describe_filter(current.log)
  return table.concat(parts, "│")
    .. "%<%="
    .. (filter and "%#DiagnosticWarn#" .. escape(filter) .. "  " or "")
    .. "%#TestConsoleMuted#" .. escape(status_text(current)) .. " "
    .. button("rerun", "\u{f01e}", true)
    .. button("stop", "\u{f04d}", current.proc ~= nil or M.is_busy(current))
    .. button("debug", "\u{f188}", true)
    .. button("browse", "\u{f0ac}", current.url ~= nil and current.proc ~= nil)
    .. button("edit", "\u{f013}", true)
    .. button("clear", "\u{f1f8}", true)
end

return M
