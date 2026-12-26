-- Earlier responses of a project. They stay on disk, readable only for the
-- user and without tokens: one file each in stdpath("state")/http-history.
-- `vim.g.http_history = false` keeps them in memory only.

local session = require("config.http.session")

local M = {}

local MAX = 50
local MAX_BODY = 1024 * 1024
local memory = {} -- [directory] = entries, when nothing may be written
local KEPT = { "status", "reason", "headers", "body", "ms", "redirects", "error", "failed", "notes", "summary" }

local function directory(dir)
  local root = vim.fs.root(dir, ".git") or vim.fs.root(dir, { "pom.xml", "build.gradle", "build.gradle.kts" }) or dir
  return ("%s/http-history/%s"):format(vim.fn.stdpath("state"), vim.fn.sha256(vim.fs.normalize(root)):sub(1, 24))
end

--- `text` without passwords and tokens in the addresses it contains.
function M.mask(text)
  return (text:gsub("://[^/%s@\"',<>]*@", "://"):gsub("([?&#]([^=&#%s\"'<>]+)=)[^&#%s\"'<>]*", function(start, name)
    if session.is_secret(name) or name == "code" then
      return start .. "***"
    end
  end))
end

-- What may be kept of a response. `holds_token`: it answered a login.
-- `secrets`: values to leave out, a server may repeat them.
local function clean(response, holds_token, secrets)
  local function hide(text)
    for _, secret in ipairs(secrets) do
      text = text:gsub(vim.pesc(secret), "***")
    end
    return text
  end
  local kept = {}
  for _, name in ipairs(KEPT) do
    kept[name] = response[name]
  end
  kept.headers = vim.tbl_map(function(line)
    return line:lower():find("^set%-cookie:") and "Set-Cookie: (not saved)" or hide(M.mask(line))
  end, response.headers)
  kept.redirects = vim.tbl_map(M.mask, response.redirects or {})
  kept.notes = vim.tbl_map(hide, not holds_token and response.notes or {})
  if holds_token then
    kept.body = "(not saved: the response of a login)"
  elseif #(response.body or "") > MAX_BODY then
    kept.body = ("(not saved: %d KB)"):format(#response.body / 1024)
  else
    kept.body = hide(M.mask(response.body or ""))
  end
  return kept
end

local function names(path)
  local found = {}
  for name in vim.fs.dir(path) do
    if name:find("^%d+%.mpack$") then
      table.insert(found, name)
    end
  end
  table.sort(found, function(a, b)
    return a > b
  end)
  return found
end

--- Keeps a response to a request of a file in `dir`. Returns a function that
--- writes it again after it changed.
function M.add(dir, title, response, holds_token, secrets)
  local path = directory(dir)
  local entry = { title = M.mask(title), at = os.time() }
  if vim.g.http_history == false then
    entry.response = response
    memory[path] = memory[path] or {}
    table.insert(memory[path], 1, entry)
    memory[path][MAX + 1] = nil
    return function() end
  end
  vim.fn.mkdir(path, "p", 448) -- 0700
  local seconds, micro = vim.uv.gettimeofday()
  local target = ("%s/%d%06d.mpack"):format(path, seconds, micro)
  local function write()
    entry.response = clean(response, holds_token, secrets or {})
    local ok, data = pcall(vim.mpack.encode, entry)
    local fd = ok and vim.uv.fs_open(target, "w", 384) -- 0600
    if fd then
      vim.uv.fs_write(fd, data)
      vim.uv.fs_close(fd)
    end
  end
  write()
  for i, name in ipairs(names(path)) do
    if i > MAX then
      os.remove(path .. "/" .. name)
    end
  end
  return function()
    if vim.uv.fs_stat(target) then -- it may be forgotten by now
      write()
    end
  end
end

--- The entries of the project around `dir`, the newest first:
--- { title, at = seconds, response }.
function M.list(dir)
  local path = directory(dir)
  local found = vim.list_slice(memory[path] or {})
  if vim.g.http_history ~= false then
    for _, name in ipairs(names(path)) do
      local input = io.open(path .. "/" .. name, "rb")
      local ok, entry = pcall(vim.mpack.decode, input and input:read("*a") or "")
      if input then
        input:close()
      end
      if ok and type(entry) == "table" and type(entry.response) == "table" then
        table.insert(found, entry)
      end
    end
  end
  return found
end

--- Deletes the entries of the project around `dir`.
function M.forget(dir)
  local path = directory(dir)
  memory[path] = nil
  for _, name in ipairs(names(path)) do
    os.remove(path .. "/" .. name)
  end
end

return M
