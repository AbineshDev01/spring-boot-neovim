-- `import other.http` and `run` lines: requests of other files.

local file = require("config.http.file")

local M = {}

local MAX_DEPTH = 5

-- "x.http (@a=1, @b=2)" -> "x.http", { a = "1", b = "2" }
local function split(text)
  local target, list = text:match("^(.-)%s*%((@.*)%)%s*$")
  local values = {}
  for part in (", " .. (list or "")):gsub(",%s*@", "\0"):gmatch("%z([^%z]+)") do
    local name, value = part:match("^([%w_.-]+)%s*=%s*(.-)%s*$")
    if name then
      values[name] = value
    end
  end
  return vim.trim(target or text), values
end

local function read(path)
  local ok, lines = pcall(vim.fn.readfile, path)
  return ok and lines or nil
end

local function absolute(path, dir)
  return vim.fs.normalize(vim.startswith(path, "/") and path or vim.fs.joinpath(dir, path))
end

--- The requests a `run` line stands for: { { ctx, request } }, or nil and what
--- is wrong. `get` knows the variables of the file with that line.
function M.resolve(ctx, entry, get)
  local depth = (ctx.depth or 0) + 1
  if depth > MAX_DEPTH then
    return nil, "These files run each other: " .. entry.run
  end
  local target, values = split(entry.run)
  target = file.expand(target, get, {})
  for name, value in pairs(values) do
    values[name] = file.expand(value, get, {})
  end
  local function within(lines, path)
    return vim.tbl_extend("force", ctx, {
      lines = lines,
      dir = vim.fs.dirname(path),
      depth = depth,
      overrides = vim.tbl_extend("force", ctx.overrides or {}, values),
    })
  end
  local found = {}
  local name = target:match("^#%s*(.+)$")
  if not name then
    local path = absolute(target, ctx.dir)
    local lines = read(path)
    if not lines then
      return nil, "Cannot read " .. path
    end
    local inner = within(lines, path)
    for _, request in ipairs(file.requests(lines)) do
      table.insert(found, { inner, request })
    end
    return #found > 0 and found or nil, "No requests in " .. path
  end
  local places = { { ctx.lines, ctx.dir .. "/-" } }
  for _, import in ipairs(file.imports(ctx.lines)) do
    local path = absolute(file.expand(import, get, {}), ctx.dir)
    local lines = read(path)
    if not lines then
      return nil, "Cannot read " .. path
    end
    table.insert(places, { lines, path })
  end
  for _, place in ipairs(places) do
    for _, request in ipairs(file.requests(place[1])) do
      if request.name == name and not request.run then
        return { { within(place[1], place[2]), request } }
      end
    end
  end
  return nil, ("No request is named %s, here or in the imported files"):format(name)
end

return M
