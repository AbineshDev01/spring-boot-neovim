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

return M
