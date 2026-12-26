-- .env files, and which variables belong in one.

local M = {}

local SECRET_WORDS = { "password", "passwd", "pwd", "secret", "token", "key", "credential" }

--- Whether a variable should not be readable on screen: by its name, or
--- because the value embeds credentials (JDBC URLs, scheme://user:pass@host).
function M.is_secret(key, value)
  if value == "" then
    return false
  end
  key, value = key:lower(), value:lower()
  for _, word in ipairs(SECRET_WORDS) do
    if key:find(word, 1, true) or value:find(word .. "[\"']?%s*[=:]%s*[\"']?[^%s&;\"']") then
      return true
    end
  end
  return value:find("://[^%s/:@]*:[^%s/@]+@") ~= nil or value:find("^jdbc:oracle:[^@]*/[^@]+@") ~= nil
end

--- Writes `text` so that a crash leaves the old or the new file, readable by
--- the user only. Returns an error message on failure.
function M.write_private(path, text)
  path = vim.uv.fs_realpath(path) or path -- keep a symlink a symlink
  local fd, temp = vim.uv.fs_mkstemp(path .. ".XXXXXX") -- created with mode 0600
  if not fd then
    return temp
  end
  local written, err = vim.uv.fs_write(fd, text)
  if written and written ~= #text then
    err = "short write to " .. path
  end
  if not err then
    err = select(2, vim.uv.fs_fsync(fd))
  end
  vim.uv.fs_close(fd)
  if not err then
    err = select(2, vim.uv.fs_rename(temp, path))
  end
  if err then
    vim.uv.fs_unlink(temp)
  end
  return err
end

--- The content of a file; nil if there is none, nil and a message if it
--- cannot be read.
function M.read_text(path)
  if not vim.uv.fs_stat(path) then
    return nil
  end
  local file, err = io.open(path, "rb")
  if not file then
    return nil, err
  end
  local text, read_err = file:read("*a")
  file:close()
  return text, read_err
end

local function split(text)
  return vim.split(text:gsub("^\239\187\191", ""), "\r?\n")
end

local function key_of(line)
  local rest = line:match("^%s*export%s+(.*)$") or line
  return rest:match("^%s*([%w_][%w_.%-]*)%s*=%s*(.-)%s*$")
end

-- nil for a value we cannot make sense of (such as an unclosed quote).
local function parse_value(raw)
  local quote = raw:match("^[\"']")
  if not quote then
    return raw:find("^#") and "" or (raw:gsub("%s+#.*$", ""))
  end
  local i = 2
  while i <= #raw do
    local char = raw:sub(i, i)
    if char == "\\" and quote == '"' then
      i = i + 1
    elseif char == quote then
      break
    end
    i = i + 1
  end
  local rest = raw:sub(i + 1)
  if i > #raw or not (rest == "" or rest:find("^%s*#")) then
    return nil
  end
  local value = raw:sub(2, i - 1)
  if quote == '"' then
    value = value:gsub('\\([nr\\"$`])', function(char)
      return ({ n = "\n", r = "\r" })[char] or char
    end)
  end
  return value
end

--- Parses KEY=VALUE lines. Returns the variables and the numbers of the lines
--- that are not understood.
function M.parse(text)
  local env, bad = {}, {}
  for number, line in ipairs(split(text)) do
    if line:find("%S") and not line:find("^%s*#") then
      local key, raw = key_of(line)
      local value = key and parse_value(raw)
      if value then
        env[key] = value
      else
        table.insert(bad, number)
      end
    end
  end
  return env, bad
end

--- The variables of the file at `path`; whatever is wrong with it is a
--- warning, unless `quiet`.
function M.load(path, quiet)
  local text, err = M.read_text(path)
  if quiet then
    return (M.parse(text or ""))
  elseif not text then
    vim.notify(err or ("Env file not found: " .. path), vim.log.levels.WARN)
    return {}
  end
  local env, bad = M.parse(text)
  if #bad > 0 then
    vim.notify(("%s: ignored line %s (expected KEY=VALUE)"):format(path, table.concat(bad, ", ")), vim.log.levels.WARN)
  end
  return env
end

local function format_value(value)
  if value:find("^[%w_./:@%%+,=-]*$") then
    return value
  elseif not value:find("['\r\n]") then
    return "'" .. value .. "'"
  end
  value = value:gsub('[\\"$`]', "\\%0"):gsub("\n", "\\n"):gsub("\r", "\\r")
  return '"' .. value .. '"'
end

--- Sets `variables` in the file at `path`, leaving its other lines alone.
--- Returns an error message, in which case nothing was written.
function M.update(path, variables)
  local text, read_err = M.read_text(path)
  if read_err then
    return read_err
  end
  text = text or ""
  local _, bad = M.parse(text)
  if #bad > 0 then
    -- could be a multi-line value, which replacing single lines would break
    return ("%s: line %d is not KEY=VALUE, fix it first"):format(path, bad[1])
  end
  local lines = split(text)
  if lines[#lines] == "" then
    table.remove(lines)
  end
  local missing = vim.deepcopy(variables)
  for i, line in ipairs(lines) do
    local key = key_of(line)
    if key and variables[key] then
      lines[i] = (line:match("^%s*export%s+") or "") .. key .. "=" .. format_value(variables[key])
      missing[key] = nil
    end
  end
  local keys = vim.tbl_keys(missing)
  table.sort(keys)
  for _, key in ipairs(keys) do
    table.insert(lines, key .. "=" .. format_value(missing[key]))
  end
  local eol = text:find("\r\n", 1, true) and "\r\n" or "\n"
  local updated = table.concat(lines, eol) .. eol
  -- the caller deletes its copy, so the values must really be readable again
  local result = M.parse(updated)
  for key, value in pairs(variables) do
    if result[key] ~= value then
      return key .. " cannot be stored in an env file"
    end
  end
  return M.write_private(path, updated)
end

--- Whether git would pick up `path`: in the work tree of `root`, not ignored.
function M.is_exposed(root, path)
  local ok, process = pcall(vim.system, { "git", "-C", root, "check-ignore", "-q", "--", path })
  return ok and process:wait().code == 1
end

--- Adds `path` to <root>/.gitignore. Returns an error message on failure.
function M.ignore(root, path)
  local gitignore = root .. "/.gitignore"
  local text, err = M.read_text(gitignore)
  if err then
    return err
  end
  local file, open_err = io.open(gitignore, "ab")
  if not file then
    return open_err
  end
  local separator = (text or "") ~= "" and text:sub(-1) ~= "\n" and "\n" or ""
  local written, write_err = file:write(separator, "/", vim.fs.relpath(root, path), "\n")
  file:close()
  if not written then
    return write_err
  elseif M.is_exposed(root, path) then
    return path .. " is tracked by git; run `git rm --cached` on it first"
  end
end

return M
