-- The Java language server: a pinned spring-analyzer release, downloaded the
-- first time a Java project is opened. $SPRING_ANALYZER points to another
-- binary, e.g. your own build.

local M = {}

local VERSION = "v0.4.0"
local RELEASES = "https://github.com/AbineshDev01/spring-analyzer/releases"

local dir = vim.fs.joinpath(vim.fn.stdpath("data"), "spring-analyzer", VERSION)
M.path = vim.env.SPRING_ANALYZER or dir .. "/spring-analyzer"

local waiting = nil -- callbacks of the download in progress
local failed = false

local function asset()
  local uname = vim.uv.os_uname()
  local os = ({ Linux = "linux", Darwin = "macos" })[uname.sysname]
  local arch = ({ x86_64 = "x86_64", aarch64 = "aarch64", arm64 = "aarch64" })[uname.machine]
  if os == "macos" and arch == "aarch64" then
    return nil -- not in the release
  end
  return os and arch and ("spring-analyzer-%s-%s.gz"):format(os, arch)
end

-- Verified against the published checksum; only a complete file ends up at
-- M.path.
local SCRIPT = [[
set -e
mkdir -p "$DIR"
work=$(mktemp -d "$DIR/download.XXXXXX")
trap 'rm -rf "$work"' EXIT
cd "$work"
curl -fsSL --connect-timeout 15 -O "$URL/$ASSET" -O "$URL/$ASSET.sha256"
if command -v sha256sum >/dev/null; then sha256sum -c "$ASSET.sha256" >/dev/null
else shasum -a 256 -c "$ASSET.sha256" >/dev/null; fi
gunzip -c "$ASSET" > server
chmod +x server
mv server "$DIR/spring-analyzer"
]]

--- Calls `on_ready` once the server can be started; never if it cannot be.
function M.ensure(on_ready)
  if vim.fn.executable(M.path) == 1 then
    on_ready()
    return
  elseif waiting then
    table.insert(waiting, on_ready)
    return
  elseif failed then
    return -- reported already; restarting Neovim tries again
  end
  local name = asset()
  if vim.env.SPRING_ANALYZER or not name then
    failed = true
    local reason = vim.env.SPRING_ANALYZER and "$SPRING_ANALYZER is not executable: " .. M.path
      or "There is no spring-analyzer build for this system; build it and set $SPRING_ANALYZER"
    vim.notify(reason, vim.log.levels.ERROR)
    return
  end
  waiting = { on_ready }
  vim.notify("Downloading spring-analyzer " .. VERSION .. " (once)…")
  vim.system({ "sh", "-c", SCRIPT }, {
    env = { DIR = dir, ASSET = name, URL = RELEASES .. "/download/" .. VERSION },
    text = true,
  }, vim.schedule_wrap(function(result)
    local callbacks = waiting or {}
    waiting = nil
    if result.code ~= 0 then
      failed = true
      vim.notify("Could not download spring-analyzer: " .. vim.trim(result.stderr), vim.log.levels.ERROR)
      return
    end
    vim.notify("spring-analyzer is ready")
    for _, callback in ipairs(callbacks) do
      callback()
    end
  end))
end

return M
