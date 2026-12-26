-- Waiting for callbacks in a coroutine.

local M = {}

--- Returns what `start(callback)` calls back with, waiting for it.
function M.await(start)
  local co, early = coroutine.running(), nil
  start(function(...)
    if coroutine.status(co) == "running" then
      early = { ... }
    else
      local ok, problem = coroutine.resume(co, ...)
      if not ok then
        error(debug.traceback(co, problem), 0) -- it would be lost otherwise
      end
    end
  end)
  if early then
    return unpack(early)
  end
  return coroutine.yield()
end

--- Calls `on_quiet` when `touch()` was not called for `seconds`; does nothing
--- without seconds. Returns { touch, stop }.
function M.watchdog(seconds, on_quiet)
  seconds = tonumber(seconds)
  if not seconds or seconds <= 0 then
    return { touch = function() end, stop = function() end }
  end
  local timer = vim.uv.new_timer()
  local function touch()
    if not timer:is_closing() then
      timer:start(math.max(1, math.floor(seconds * 1000)), 0, on_quiet)
    end
  end
  touch()
  return {
    touch = touch,
    stop = function()
      if not timer:is_closing() then
        timer:close()
      end
    end,
  }
end

return M
