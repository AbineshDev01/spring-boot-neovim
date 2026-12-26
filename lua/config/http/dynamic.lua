-- Variables with a value of their own: {{$uuid}}, {{$random.…}}, {{$env.…}}.

local faker = require("config.http.faker")

local M = {}

local LETTERS = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"

local function random_text(from, length)
  local out = {}
  for i = 1, math.min(tonumber(length) or 10, 10000) do
    local at = math.random(#from)
    out[i] = from:sub(at, at)
  end
  return table.concat(out)
end

local function random(path, arguments)
  math.randomseed(vim.uv.hrtime() % 2 ^ 31)
  local first, second = arguments:match("^%s*(-?[%d.]*)%s*,?%s*(-?[%d.]*)")
  if path == "uuid" then
    return faker.value("internet.uuid")
  elseif path == "integer" or path == "float" then
    local low, high = tonumber(first) or 0, tonumber(second) or 1000
    if low >= high then
      return nil
    end
    -- the upper end is not included, as in IntelliJ
    return path == "float" and tostring(low + math.random() * (high - low)) or tostring(math.random(low, high - 1))
  elseif path == "alphabetic" then
    return random_text(LETTERS, first)
  elseif path == "alphanumeric" then
    return random_text(LETTERS .. "0123456789_", first)
  elseif path == "hexadecimal" then
    return random_text("0123456789abcdef", first)
  elseif path == "email" then
    return faker.value("internet.emailAddress")
  end
  -- $random.locale.name.fullName("fr", 12): 12 gives the same value each time
  local locale, seed = arguments:match("^%s*[\"']([%w_-]+)[\"']%s*,?%s*(%d*)")
  if tonumber(seed) then
    math.randomseed(tonumber(seed))
  end
  return faker.value(path, locale)
end

--- The value of one of IntelliJ's dynamic variables, or nil. `used` gets the
--- values that come from the environment of the user.
function M.value(name, dir, used)
  local from_env = name:match("^%$env%.([%w_]+)$")
  if from_env then
    local value = vim.env[from_env]
    used[from_env] = value
    return value
  elseif name == "$projectRoot" or name == "$historyFolder" then
    local root = vim.fs.root(dir, ".git") or vim.fs.root(dir, { "pom.xml", "build.gradle", "build.gradle.kts" }) or dir
    return name == "$projectRoot" and root or root .. "/.idea/httpRequests"
  elseif name == "$uuid" then
    return random("uuid", "")
  elseif name == "$timestamp" then
    return tostring(os.time())
  elseif name == "$isoTimestamp" then
    return os.date("!%Y-%m-%dT%H:%M:%SZ")
  elseif name == "$randomInt" then
    return random("integer", "0, 1001")
  end
  local path, arguments = name:match("^%$random%.([%w.]+)%(?([^)]*)%)?$")
  return path and random(path, arguments)
end

return M
