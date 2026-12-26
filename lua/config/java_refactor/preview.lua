-- Shows what a workspace edit does as a diff, applies it and can take it back.

local M = {}

local diff = (vim.text and vim.text.diff) or vim.diff
local last -- { label, changes } of the last refactoring, for M.undo

local function loaded(uri)
  local buf = vim.fn.bufnr(vim.uri_to_fname(uri))
  return buf ~= -1 and vim.api.nvim_buf_is_loaded(buf) and buf or nil
end

-- The lines of a file as the editor has it now; nil when there is none.
local function lines_of(uri)
  local buf = loaded(uri)
  if buf then
    return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  end
  local path = vim.uri_to_fname(uri)
  if not vim.uv.fs_stat(path) then
    return nil
  end
  return vim.tbl_map(function(line)
    return (line:gsub("\r$", ""))
  end, vim.fn.readfile(path))
end

local function edited(lines, edits, encoding)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.lsp.util.apply_text_edits(edits, buf, encoding)
  local result = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  vim.api.nvim_buf_delete(buf, { force = true })
  return result
end

--- What `edit` does to each file: { uri, from = uri before a rename, created,
--- old = lines, new = lines }.
function M.changes(edit, encoding)
  local list, by_uri = {}, {}
  local function get(uri)
    if not by_uri[uri] then
      local lines = lines_of(uri) or {}
      by_uri[uri] = { uri = uri, old = lines, new = lines }
      table.insert(list, by_uri[uri])
    end
    return by_uri[uri]
  end
  local parts = edit.documentChanges
  if not parts then
    parts = {}
    for uri, edits in pairs(edit.changes or {}) do
      table.insert(parts, { textDocument = { uri = uri }, edits = edits })
    end
  end
  for _, part in ipairs(parts) do
    if part.kind == "create" then
      get(part.uri).created = true
    elseif part.kind == "rename" then
      local change = get(part.oldUri)
      by_uri[part.oldUri] = nil
      by_uri[part.newUri] = change
      change.from, change.uri = change.from or part.oldUri, part.newUri
    elseif part.textDocument then
      local change = get(part.textDocument.uri)
      change.new = edited(change.new, part.edits, encoding)
    end
  end
  table.sort(list, function(a, b)
    return a.uri < b.uri
  end)
  return list
end

local function relative(root, uri)
  local path = vim.uri_to_fname(uri)
  return vim.fs.relpath(root, path) or path
end

local function text(lines)
  return #lines == 0 and "" or table.concat(lines, "\n") .. "\n"
end

--- "file:line: message" of what the server had to say about a refactoring.
function M.problem(root, problem)
  local at = problem.location ~= vim.NIL and problem.location
  return at and ("%s:%d: %s"):format(relative(root, at.uri), at.range.start.line + 1, problem.message) or problem.message
end

--- The preview as lines of a diff.
function M.render(root, changes, problems)
  local lines = {}
  for _, problem in ipairs(problems or {}) do
    table.insert(lines, "! " .. M.problem(root, problem):gsub("\n", " "))
  end
  if #lines > 0 then
    table.insert(lines, "")
  end
  for _, change in ipairs(changes) do
    local name = relative(root, change.uri)
    if change.from then
      table.insert(lines, ("diff %s → %s"):format(relative(root, change.from), name))
    else
      table.insert(lines, "diff " .. name .. (change.created and "  (new file)" or ""))
    end
    local body = diff(text(change.old), text(change.new), { ctxlen = 2 })
    vim.list_extend(lines, vim.split(vim.trim(body) == "" and "" or body:gsub("\n$", ""), "\n"))
    if lines[#lines] ~= "" then
      table.insert(lines, "")
    end
  end
  return lines
end

-- Saves a buffer the refactoring changed, without formatting the whole file.
local function save(buf, new)
  local autoformat = vim.b[buf].autoformat
  vim.b[buf].autoformat = false
  local ok, err = pcall(vim.api.nvim_buf_call, buf, function()
    -- the file of a created or renamed class is there already, as it should be
    vim.cmd(new and "silent write!" or "silent write")
  end)
  vim.b[buf].autoformat = autoformat
  if not ok then
    vim.notify("Not saved: " .. tostring(err), vim.log.levels.ERROR)
  end
end

-- Remembers which buffers have changes of the user's own: those are left
-- unsaved. Returns a function that saves the others.
local function saver(changes)
  local dirty, listed = {}, {}
  for _, change in ipairs(changes) do
    local buf = loaded(change.from or change.uri)
    dirty[change.uri] = buf and vim.bo[buf].modified
    listed[change.uri] = buf and vim.bo[buf].buflisted
  end
  return function()
    for _, change in ipairs(changes) do
      local buf = loaded(change.uri)
      if buf then
        vim.bo[buf].buflisted = listed[change.uri] or false
        if not dirty[change.uri] then
          save(buf, change.created or change.from)
        end
      end
    end
  end
end

--- Applies `edit`, whose effect is `changes`, and saves the files that had no
--- unsaved changes before.
function M.apply(edit, encoding, changes, label)
  for _, change in ipairs(changes) do
    if change.from then
      vim.fn.mkdir(vim.fs.dirname(vim.uri_to_fname(change.uri)), "p")
    end
  end
  local save_all = saver(changes)
  vim.lsp.util.apply_workspace_edit(edit, encoding)
  save_all()
  last = { label = label, changes = changes }
end

--- The label of the refactoring M.undo would take back.
function M.undoable()
  return last and last.label
end

--- Takes the last refactoring back, unless its files changed since.
function M.undo()
  vim.cmd("checktime")
  local undone = last
  if not undone then
    vim.notify("No refactoring to undo", vim.log.levels.INFO)
    return false
  end
  for _, change in ipairs(undone.changes) do
    if not vim.deep_equal(lines_of(change.uri), change.new) then
      vim.notify("Not undone: " .. vim.fs.basename(vim.uri_to_fname(change.uri)) .. " changed since", vim.log.levels.WARN)
      return false
    elseif change.from and vim.uv.fs_stat(vim.uri_to_fname(change.from)) then
      vim.notify("Not undone: " .. vim.uri_to_fname(change.from) .. " exists again", vim.log.levels.WARN)
      return false
    end
  end
  last = nil
  for _, change in ipairs(undone.changes) do
    local path = vim.uri_to_fname(change.uri)
    if change.created then
      local buf = loaded(change.uri)
      if buf then
        vim.api.nvim_buf_delete(buf, { force = true })
      end
      os.remove(path)
    else
      if change.from then
        vim.lsp.util.rename(path, vim.uri_to_fname(change.from))
      end
      local uri = change.from or change.uri
      local buf = vim.fn.bufadd(vim.uri_to_fname(uri))
      vim.fn.bufload(buf)
      local dirty = vim.bo[buf].modified
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, change.old)
      if not dirty then
        save(buf, change.from)
      end
    end
  end
  vim.notify("Undone: " .. undone.label)
  return true
end

--- Shows the changes; `accept()` is called on <CR>, after the window closed.
function M.show(opts)
  local lines = M.render(opts.root, opts.changes, opts.problems)
  local form = require("config.spring_run.form")
  local origin = vim.api.nvim_get_current_win()
  local width, height = math.floor(vim.o.columns * 0.85), math.floor(vim.o.lines * 0.8)
  local count = #opts.changes
  local pane = form.pane({
    focus = true,
    filetype = "diff",
    row = math.floor((vim.o.lines - height) / 2) - 1,
    col = math.floor((vim.o.columns - width) / 2),
    width = width,
    height = height,
    title = (" %s — %d %s "):format(opts.label, count, count == 1 and "file" or "files"),
    footer = " <CR> apply  q back ",
    on_closed = function() end,
  })
  form.set_lines(pane.buf, lines, {})
  for i, line in ipairs(lines) do
    if line:find("^diff ") or line:find("^! ") then
      vim.api.nvim_buf_set_extmark(pane.buf, vim.api.nvim_create_namespace("java-refactor"), i - 1, 0, {
        end_col = #line,
        hl_group = line:find("^! ") and "DiagnosticWarn" or "Title",
      })
    end
  end
  local function close()
    if vim.api.nvim_win_is_valid(pane.win) then
      vim.api.nvim_win_close(pane.win, true)
    end
    if vim.api.nvim_win_is_valid(origin) then
      vim.api.nvim_set_current_win(origin)
    end
  end
  form.map(pane.buf, {
    ["<CR>"] = function()
      close()
      opts.accept()
    end,
    q = close,
    ["<Esc>"] = close,
  })
end

return M
