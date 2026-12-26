-- What requests share, only kept until Neovim ends.

local M = {
  asked = {}, -- [name] = value the user typed
  globals = {}, -- [name] = value a script or a login set
  envs = {}, -- [directory] = environment picked there
}

local SECRET = { "token", "password", "secret", "key", "credential", "jwt", "session" }

function M.is_secret(name)
  return vim.iter(SECRET):any(function(word)
    return name:lower():find(word, 1, true) ~= nil
  end)
end

function M.forget()
  M.asked, M.globals = {}, {}
end

return M
