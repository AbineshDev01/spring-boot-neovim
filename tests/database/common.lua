-- What the database probes share: checks, scripted answers to prompts, and
-- access to the windows.
local T = { root = assert(vim.env.PROBE_ROOT, "run through run.sh"), notes = {} }
local n, bad = 0, 0

function T.check(ok, name, extra)
  n = n + 1
  if not ok then bad = bad + 1 end
  print((ok and "PASS " or "FAIL ") .. name .. ((not ok and extra ~= nil) and ("  -- " .. vim.inspect(extra)) or ""))
end

function T.done()
  print("probe done: " .. n .. " checks, " .. bad .. " failed")
  vim.cmd(bad > 0 and "cquit 1" or "qa!")
end

function T.wait(condition, ms)
  return vim.wait(ms or 30000, condition, 10)
end

-- prompts take their answers from these queues
T.inputs, T.choices, T.confirms, T.secrets = {}, {}, {}, {}
T.asked = {}
local function answer(queue, prompt)
  table.insert(T.asked, prompt)
  assert(#queue > 0, "unexpected prompt: " .. prompt)
  local value = table.remove(queue, 1)
  if value == vim.NIL then return nil end -- cancelled
  return value
end
vim.ui.input = function(opts, callback)
  local value = answer(T.inputs, opts.prompt)
  callback(value == true and (opts.default or "") or value)
end
vim.ui.select = function(items, opts, callback)
  local wanted = answer(T.choices, opts.prompt or "")
  for i, item in ipairs(items) do
    if item == wanted or i == wanted then return callback(item, i) end
  end
  callback(nil)
end
vim.fn.confirm = function(message) return answer(T.confirms, message) end
vim.fn.inputsecret = function(opts) return answer(T.secrets, opts.prompt) or vim.NIL end
vim.notify = function(message) table.insert(T.notes, message) end

--- Whether a notification with `text` came since the last call.
function T.noted(text)
  T.wait(function() return table.concat(T.notes, "\n"):find(text, 1, true) ~= nil end, 5000)
  local all = table.concat(T.notes, "\n")
  T.notes = {}
  return all:find(text, 1, true) ~= nil, all
end

function T.buf(name) return vim.fn.bufnr("java-analyzer-database://" .. name) end
function T.lines(name) return T.buf(name) > 0 and vim.api.nvim_buf_get_lines(T.buf(name), 0, -1, false) or {} end
function T.text(name) return table.concat(T.lines(name), "\n") end
function T.win(name) return vim.fn.bufwinid(T.buf(name)) end
function T.winbar(name)
  local win = T.win(name)
  return vim.api.nvim_eval_statusline(vim.wo[win].winbar, { winid = win, use_winbar = true, maxwidth = 400 }).str
end
function T.row(name, pattern)
  for i, line in ipairs(T.lines(name)) do if line:find(pattern) then return i, line end end
end

--- Types `keys` in a tool window, on the first line matching `pattern`, and
--- with `cell` on that text.
function T.press(name, keys, pattern, cell)
  vim.api.nvim_set_current_win(T.win(name))
  if pattern then
    local row, line = T.row(name, pattern)
    assert(row, "no line " .. pattern .. " in\n" .. T.text(name))
    vim.api.nvim_win_set_cursor(0, { row, cell and line:find(cell, 1, true) - 1 or 0 })
  end
  vim.api.nvim_feedkeys(vim.keycode(keys), "xt", false)
end

function T.idle()
  vim.wait(30)
  return T.wait(function()
    local tab = require("config.database.grid").current()
    return not (tab and tab.running)
  end)
end

--- Runs `sql` in the current .sql buffer: all of it, selected.
function T.run(sql)
  local grid = require("config.database.grid")
  local before = grid.current()
  vim.api.nvim_set_current_win(T.sql_win)
  vim.api.nvim_buf_set_lines(0, 0, -1, false, vim.split(sql, "\n"))
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  vim.api.nvim_feedkeys(vim.keycode("VG<CR>"), "xt", false)
  T.wait(function() return grid.current() ~= before end, 3000)
  T.idle()
  return T.text("result")
end

--- Runs without showing anything; for preparing data.
function T.quiet(connection, sql)
  local result
  connection.client:request("run", { sql, 0, 0, 0, 0 }, function(r) result = r end)
  T.wait(function() return result ~= nil end, 60000)
  assert(not result.error, result.error)
  return result
end

--- Every file below a directory whose content has `text`.
function T.files_with(dir, text)
  local found = {}
  for name, kind in vim.fs.dir(dir, { depth = math.huge, hidden = true }) do
    if kind == "file" then
      local file = io.open(dir .. "/" .. name, "rb")
      if file and file:read("*a"):find(text, 1, true) then table.insert(found, name) end
      if file then file:close() end
    end
  end
  return found
end

return T
