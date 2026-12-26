-- The files under <root>/.java-analyzer, which ignores itself in git.

local env_file = require("config.spring_run.env_file")

local M = {}

--- The path of `name` in <root>/.java-analyzer; its directory exists then.
function M.path(root, name)
  local path = root .. "/.java-analyzer/" .. name
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local gitignore = root .. "/.java-analyzer/.gitignore"
  if not vim.uv.fs_stat(gitignore) then
    env_file.write_private(gitignore, "*\n")
  end
  return path
end

--- Writes `text`, atomically. Reports a failure and returns whether it worked.
function M.write(path, text)
  local err = env_file.write_private(path, text)
  if err then
    vim.notify("Not saved: " .. err, vim.log.levels.ERROR)
  end
  return not err
end

--- The decoded list in a JSON file: {} when there is none, nil and a message
--- when it is broken.
function M.read_list(path)
  local text, err = env_file.read_text(path)
  if err then
    return nil, "Cannot read " .. err
  elseif not (text and text:find("%S")) then
    return {}
  end
  local ok, list = pcall(vim.json.decode, text, { luanil = { object = true } })
  if not ok or type(list) ~= "table" or not vim.islist(list) then
    return nil, ("Cannot parse %s: %s"):format(path, ok and "expected a list" or list)
  end
  return list
end

return M
