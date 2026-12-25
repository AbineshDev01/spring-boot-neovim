-- lua/config/java_runtimes.lua
--
-- Lets :JdkSet override java-analyzer's automatic JDK selection for this session.
--
-- Auto-detects JDKs under /usr/lib/jvm (Arch layout: java-21-openjdk,
-- java-26-openjdk, ...). Add anything installed elsewhere to
-- M.extra_runtimes below.

local M = {}

-- M.extra_runtimes = {
--   ["17"] = "/opt/jdk-17",
--   ["26"] = os.getenv("HOME") .. "/.sdkman/candidates/java/26-open",
-- }
M.extra_runtimes = {}

-- nil = java-analyzer selects the JDK for each workspace
M.default = nil

local function scan_jvm_dir()
  local found = {}
  local jvm_dir = "/usr/lib/jvm"
  if vim.fn.isdirectory(jvm_dir) == 0 then
    return found
  end
  for _, entry in ipairs(vim.fn.readdir(jvm_dir)) do
    local version = entry:match("java%-(%d+)%-openjdk")
    if version then
      found[version] = jvm_dir .. "/" .. entry
    end
  end
  return found
end

function M.discover()
  local runtimes = scan_jvm_dir()
  for version, path in pairs(M.extra_runtimes) do
    runtimes[version] = path
  end
  return runtimes
end

function M.set_default(version)
  local discovered = M.discover()
  if not discovered[version] then
    vim.notify(
      "java_runtimes: JDK " .. version .. " not found. Available: " .. table.concat(vim.tbl_keys(discovered), ", "),
      vim.log.levels.ERROR
    )
    return
  end
  M.default = version
  local restart = vim.fn.has("nvim-0.12") == 1 and ":lsp restart java_analyzer" or ":LspRestart java_analyzer"
  vim.notify("java_runtimes: JDK set to " .. version .. ". Run " .. restart .. " to apply.", vim.log.levels.INFO)
end

vim.api.nvim_create_user_command("JdkSet", function(opts)
  M.set_default(opts.args)
end, {
  nargs = 1,
  desc = "Set the JDK version used by java-analyzer (e.g. :JdkSet 21)",
  complete = function()
    return vim.tbl_keys(M.discover())
  end,
})

vim.api.nvim_create_user_command("JdkList", function()
  local discovered = M.discover()
  if vim.tbl_isempty(discovered) then
    print("No JDKs discovered under /usr/lib/jvm or in extra_runtimes.")
    return
  end
  for version, path in pairs(discovered) do
    local marker = (version == M.default) and " (selected)" or ""
    print("JDK " .. version .. marker .. " -> " .. path)
  end
end, { desc = "List discovered JDKs and show the selected override" })

return M
