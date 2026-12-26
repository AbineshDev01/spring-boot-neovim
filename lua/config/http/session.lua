-- What requests share. Only the names of the picked environments outlive
-- Neovim.

local M = {
  asked = {}, -- [name] = value the user typed
  globals = {}, -- [name] = value a script or a login set
  headers = {}, -- [name] = value scripts add to all requests
  script_env = {}, -- [name] = value of {{$env.name}} scripts have seen
  confirmed_env = {}, -- [host and names] = true: may get them
}

local SECRET = { "token", "password", "passphrase", "secret", "key", "credential", "jwt", "session", "authorization" }
local envs -- [directory] = environment picked there

local function envs_path()
  return vim.fn.stdpath("state") .. "/http-environments.json"
end

local function load()
  if not envs then
    local input = io.open(envs_path(), "r")
    local ok, saved = pcall(vim.json.decode, input and input:read("*a") or "{}")
    if input then
      input:close()
    end
    envs = ok and type(saved) == "table" and saved or {}
  end
  return envs
end

--- The environment picked for the requests in `dir`, or nil.
function M.env(dir)
  return load()[dir]
end

function M.set_env(dir, name)
  envs = nil -- another Neovim may have changed the file
  load()[dir] = name
  for known in pairs(envs) do
    if not vim.uv.fs_stat(known) then
      envs[known] = nil
    end
  end
  local out = io.open(envs_path(), "w")
  if out then
    out:write(vim.json.encode(next(envs) and envs or vim.empty_dict()))
    out:close()
  end
end

function M.is_secret(name)
  return vim.iter(SECRET):any(function(word)
    return name:lower():find(word, 1, true) ~= nil
  end)
end

function M.forget()
  M.asked, M.globals, M.headers, M.script_env, M.confirmed_env = {}, {}, {}, {}, {}
end

return M
