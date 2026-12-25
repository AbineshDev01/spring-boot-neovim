-- One test run as the test console sees it: its modules ("parts"), their log
-- files and the test tree read from them.
--
-- Every run logs into its own <root>/.java-analyzer/test/logs/<time>/<module>,
-- so the runs in the console's history keep their output.

local Model = require("config.spring_run.test_model")

local M = {}

M.KEEP = 10 -- runs kept, on disk and in the console

local ID = "^%d+%-(%d%d)(%d%d)(%d%d)%-%d+$" -- 20250131-140322-123

local function logs_dir(root)
  return root .. "/.java-analyzer/test/logs"
end

-- Names of the runs on disk, newest first.
local function recorded(root)
  local ids = {}
  for name in vim.fs.dir(logs_dir(root)) do
    if name:match(ID) then
      table.insert(ids, name)
    end
  end
  table.sort(ids, function(a, b)
    return a > b
  end)
  return ids
end

--- Sets up the log directories of a new run and drops the oldest ones.
function M.prepare_logs(root, parts)
  local seconds, micros = vim.uv.gettimeofday()
  local dir = logs_dir(root) .. "/" .. os.date("%Y%m%d-%H%M%S", seconds) .. string.format("-%03d", micros / 1000)
  for _, part in ipairs(parts) do
    part.log_dir = dir .. "/" .. part.module:gsub("[^%w%-_.]", "_")
    vim.fn.mkdir(part.log_dir, "p")
  end
  for _, id in ipairs(vim.list_slice(recorded(root), M.KEEP + 1)) do
    vim.fn.delete(logs_dir(root) .. "/" .. id, "rf")
  end
  return dir
end

--- opts: { label, pos_id, log_dir, parts }, plus anything to override.
function M.new(opts)
  local parts = opts.parts or {}
  local hour, minute, second = vim.fs.basename(opts.log_dir):match(ID)
  return vim.tbl_extend("force", {
    parts = parts,
    model = Model.new(parts),
    time = hour and (hour .. ":" .. minute .. ":" .. second) or os.date("%H:%M:%S"),
    source_roots = {},
    folded = {},
    selected = 0,
    building = false,
    over = false,
  }, opts)
end

--- Feeds what the test processes logged since the last call into the tree.
function M.read_events(run)
  for _, part in ipairs(run.parts) do
    local fd = vim.uv.fs_open(part.log_dir .. "/events.log", "r", 438)
    if fd then
      part.read = part.read or 0
      local size = vim.uv.fs_fstat(fd).size
      if size > part.read then
        local data = vim.uv.fs_read(fd, size - part.read, part.read) or ""
        part.read = part.read + #data
        run.model:feed(part, data)
      end
      vim.uv.fs_close(fd)
    end
  end
end

--- The file with a module's output: console.log, or the raw process output if
--- it never got to the tests (javac's messages, a JVM that did not start).
function M.output_path(part)
  if part.over and part.output and #part.rows == 0 then
    return part.output
  end
  return part.log_dir .. "/console.log"
end

--- The last run recorded in the project, or nil.
function M.restore(root)
  for _, id in ipairs(recorded(root)) do
    local dir = logs_dir(root) .. "/" .. id
    local parts = {}
    for module in vim.fs.dir(dir) do
      if vim.uv.fs_stat(dir .. "/" .. module .. "/events.log") then
        table.insert(parts, { module = module, log_dir = dir .. "/" .. module, over = true })
      end
    end
    if #parts > 0 then
      local run = M.new({ label = "Last test run", log_dir = dir, parts = parts, over = true })
      run.model.over = true
      M.read_events(run)
      for _, part in ipairs(parts) do
        vim.list_extend(run.source_roots, vim.fn.readfile(part.log_dir .. "/source-roots"))
        run.code = math.max(run.code or 0, part.code or 0)
      end
      return run
    end
  end
end

return M
