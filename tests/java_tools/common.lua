-- What the probes of the Java tools share: checks and scripted prompts.
local T = { root = assert(vim.env.PROBE_ROOT, "run through run.sh"), notes = {}, answers = {}, asked = {} }
vim.g.http_history = false -- probes leave nothing behind
local n, bad = 0, 0
vim.o.columns, vim.o.lines = 180, 50

function T.check(ok, name, extra)
  n = n + 1
  if not ok then bad = bad + 1 end
  print((ok and "PASS " or "FAIL ") .. name .. ((not ok and extra ~= nil) and ("  -- " .. vim.inspect(extra)) or ""))
end

function T.done()
  print("probe done: " .. n .. " checks, " .. bad .. " failed")
  vim.cmd(bad > 0 and "cquit 1" or "qa!")
end

function T.wait(condition, ms) return vim.wait(ms or 20000, condition, 20) end
function T.settle(ms) vim.wait(ms or 200, function() return false end) end
function T.read(path) local f = io.open(T.root .. "/" .. path, "rb") if not f then return nil end local s = f:read("*a") f:close() return s end
function T.keys(k) vim.api.nvim_feedkeys(vim.keycode(k), "xt", false) T.settle(50) end

-- An answer: text (part of the wanted choice), true for the default, false to cancel.
local function answer(prompt)
  assert(#T.answers > 0, "unexpected prompt: " .. prompt)
  return table.remove(T.answers, 1)
end
vim.ui.input = function(opts, callback)
  table.insert(T.asked, opts.prompt)
  local value = answer(opts.prompt)
  vim.schedule(function() callback(value == true and opts.default or value or nil) end)
end
vim.ui.select = function(items, opts, callback)
  local labels = vim.tbl_map(opts.format_item or tostring, items)
  table.insert(T.asked, (opts.prompt or "") .. " " .. table.concat(labels, " | "))
  local value = answer(opts.prompt or "")
  vim.schedule(function()
    for i, label in ipairs(labels) do
      if value and label:find(value, 1, true) then return callback(items[i], i) end
    end
    callback(nil)
  end)
end
vim.notify = function(message) table.insert(T.notes, tostring(message)) end

--- Whether a notification with `text` came since the last call.
function T.noted(text, ms)
  local ok = T.wait(function() return table.concat(T.notes, "\n"):find(text, 1, true) ~= nil end, ms or 8000)
  local all = table.concat(T.notes, "\n")
  T.notes = {}
  return ok, all
end

--- The shown window whose buffer has this filetype.
function T.win(filetype)
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.bo[vim.api.nvim_win_get_buf(win)].filetype == filetype then return win end
  end
end
function T.text(filetype)
  local win = T.win(filetype)
  return win and table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false), "\n") or ""
end

function T.edit(path)
  vim.cmd("edit " .. T.root .. "/" .. path)
  T.wait(function() return #vim.lsp.get_clients({ bufnr = 0, name = "java_analyzer" }) > 0 end)
end
--- Puts the cursor on the first `text` of the buffer.
function T.at(text)
  for i, line in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
    local col = line:find(text, 1, true)
    if col then return vim.api.nvim_win_set_cursor(0, { i, col - 1 }) end
  end
  error("not in the buffer: " .. text)
end

--- Waits until the server has imported the project.
function T.ready()
  return T.wait(function()
    local client = vim.lsp.get_clients({ name = "java_analyzer" })[1]
    if not client then return false end
    local r = client:request_sync("java-analyzer/springBootMainClasses", {}, 15000)
    return r and r.result and #r.result.mainClasses > 0
  end, 180000)
end

return T
