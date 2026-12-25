-- The test tree behind the test console, built from the events.log of every
-- module in the run (format documented in test_bootstrap.lua). No UI in here.

local Model = {}
Model.__index = Model

-- node ids are only unique within one JVM: each module gets its own range
local ID_RANGE = 1000000

--- `parts` are the modules of the run ({ module, log_dir, ... }). They keep
--- their parsing state here and learn `node`, their row in the tree, if there
--- are several.
function Model.new(parts)
  local self = setmetatable({
    nodes = {}, -- id -> node
    top = {}, -- ids of the top-level rows: classes, or modules
    over = false, -- the processes are gone: nothing pending will run anymore
  }, Model)
  for i, part in ipairs(parts) do
    part.base = i * ID_RANGE
    part.pending = "" -- unterminated tail of the last chunk
    part.rows = self.top -- where the classes go
    if #parts > 1 then
      part.node = {
        id = part.base,
        part = part,
        children = {},
        class = "",
        method = "",
        types = "",
        display = part.module,
        state = "pending",
        ms = 0,
      }
      part.rows = part.node.children
      self.nodes[part.base] = part.node
      table.insert(self.top, part.base)
    end
  end
  return self
end

local function skip(self, node)
  node.state = "skipped"
  for _, id in ipairs(node.children) do
    skip(self, self.nodes[id])
  end
end

local handlers = {
  NODE = function(self, f, part)
    local id = part.base + tonumber(f[2])
    if self.nodes[id] then
      return
    end
    self.nodes[id] = {
      id = id,
      part = part,
      engine = f[3] == "0", -- a JUnit engine, not worth a row
      children = {},
      is_test = f[4] == "test",
      class = f[5],
      method = f[6],
      display = f[7],
      types = f[8] or "",
      state = "pending",
      ms = 0,
    }
    if f[3] ~= "0" then
      local owner = self.nodes[part.base + tonumber(f[3])]
      table.insert(owner.engine and part.rows or owner.children, id)
    end
  end,
  START = function(self, f, part)
    local node = self.nodes[part.base + tonumber(f[2])]
    if node then
      node.state, node.start = "running", tonumber(f[3])
    end
  end,
  FINISH = function(self, f, part)
    local node = self.nodes[part.base + tonumber(f[2])]
    if node then
      node.stop, node.ms = tonumber(f[3]), tonumber(f[5]) or 0
      node.state = f[4] == "aborted" and "skipped" or f[4]
    end
  end,
  SKIP = function(self, f, part)
    local node = self.nodes[part.base + tonumber(f[2])]
    if node then
      skip(self, node)
      node.reason = f[3]
    end
  end,
  DIFF = function(self, f, part)
    self.nodes[part.base + tonumber(f[2])].diff = part.log_dir .. "/" .. f[2]
  end,
  END = function(_, f, part)
    part.code = tonumber(f[2])
  end,
}

-- Applies a chunk of a module's events.log; chunks may end mid-line.
function Model:feed(part, chunk)
  local lines = vim.split(part.pending .. chunk, "\n", { plain = true })
  part.pending = table.remove(lines)
  for _, line in ipairs(lines) do
    local fields = vim.split(line, "\t", { plain = true })
    local handler = handlers[fields[1]]
    if handler then
      handler(self, fields, part)
    end
  end
end

function Model:roots()
  return vim.tbl_map(function(id)
    return self.nodes[id]
  end, self.top)
end

-- Display text: fully qualified for top-level classes, no "()" on methods;
-- a @DisplayName wins.
function Model:label(node)
  if node.method == "" and node.class ~= "" then
    local simple = node.class:match("([^.$]+)$")
    if node.display == simple and not node.class:find("$", 1, true) then
      return node.class
    end
  end
  return (node.display:gsub("%(%)$", ""))
end

local function new_summary()
  return { total = 0, passed = 0, failed = 0, skipped = 0, running = 0, pending = 0, ms = 0 }
end

local function add(into, from)
  for key in pairs(new_summary()) do
    into[key] = into[key] + from[key]
  end
end

local function status_of(summary, running)
  if running then
    return "running"
  elseif summary.failed > 0 then
    return "failed"
  elseif summary.pending > 0 then
    return "pending"
  elseif summary.passed > 0 then
    return "passed"
  end
  return "skipped"
end

-- Rolls the subtree of `node` up into counts, a duration (the sum of its
-- tests, like IntelliJ) and a status. `memo` (id -> summary) receives every
-- node on the way.
function Model:summarize(node, memo)
  local sum = new_summary()
  if node.is_test then
    local state = node.state
    if node.part.over and state == "running" then
      state = "pending" -- killed halfway
    end
    sum.total, sum[state], sum.ms, sum.status = 1, 1, node.ms, state
  else
    for _, id in ipairs(node.children) do
      add(sum, self:summarize(self.nodes[id], memo))
    end
    if node.state == "failed" and sum.failed == 0 then
      -- the container itself broke, e.g. in @BeforeAll
      sum.total, sum.failed, sum.ms = sum.total + 1, 1, sum.ms + node.ms
    end
    sum.status = status_of(sum, node.state == "running" and not node.part.over)
    if #node.children == 0 and node.state == "pending" then
      sum.status = "pending"
    end
  end
  if memo then
    memo[node.id] = sum
  end
  return sum
end

-- Summary of the whole run.
function Model:total(memo)
  local sum = new_summary()
  for _, node in ipairs(self:roots()) do
    add(sum, self:summarize(node, memo))
  end
  sum.status = status_of(sum, not self.over)
  return sum
end

function Model.duration(ms)
  if ms < 1000 then
    return ms .. " ms"
  elseif ms < 60000 then
    local rest = ms % 1000
    return math.floor(ms / 1000) .. " sec" .. (rest > 0 and (" " .. rest .. " ms") or "")
  end
  return string.format("%d min %d sec", math.floor(ms / 60000), math.floor(ms % 60000 / 1000))
end

return Model
