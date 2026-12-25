-- neotest positions of java-analyzer's JUnit tests, and what has to run for one
-- of them.

local lsp = require("config.spring_run.lsp")

local nio = require("nio")

local M = {}

local function await(method, params, root)
  local future = nio.control.future()
  lsp.request(method, params, function(err, result)
    if err then
      future.set_error(err.message or (method .. " failed"))
    else
      future.set(result)
    end
  end, root)
  return future.wait()
end

-- The junitTests entries of one file, keyed by binary name; nested classes
-- (demo.Outer$Inner) are attached under their parent's namespace.
local function classes_in_file(path)
  local uri = vim.uri_from_fname(path)
  local result = await("java-analyzer/junitTests", {}, lsp.project_root(path))
  local classes = {}
  for _, class in ipairs((result and result.tests) or {}) do
    if class.file == uri then
      classes[class.class] = class
    end
  end
  return classes
end

-- Overloads share one position: neotest needs unique ids, and the server
-- reports names only.
local function method_position(path, class, method)
  return {
    id = path .. "::" .. class.class .. "::" .. method.name,
    name = method.name,
    type = "test",
    path = path,
    range = {
      method.line,
      method.range.start.character,
      method.line,
      method.range["end"].character,
    },
    class = class.class,
    module = class.module,
    method = method.name,
  }
end

-- { class_data, child_list_1, ... } for one class; children are methods and
-- @Nested classes.
local function class_list(path, class, classes, by_parent)
  local children, seen = {}, {}
  for _, method in ipairs(class.methods) do
    if not seen[method.name] then
      seen[method.name] = true
      table.insert(children, { method_position(path, class, method) })
    end
  end
  for _, nested in ipairs(by_parent[class.class] or {}) do
    table.insert(children, class_list(path, nested, classes, by_parent))
  end
  local simple = class.class:match("([%w$]+)$") or class.class
  local list = {
    {
      id = path .. "::" .. class.class,
      name = simple,
      type = "namespace",
      path = path,
      range = {
        class.line,
        class.range.start.character,
        class.line,
        class.range["end"].character,
      },
      class = class.class,
      module = class.module,
    },
  }
  vim.list_extend(list, children)
  return list
end

function M.discover(path)
  local classes = classes_in_file(path)
  if vim.tbl_isempty(classes) then
    return nil
  end
  local by_parent = {}
  for _, class in pairs(classes) do
    local parent = class.class:match("^(.+)%$[%w]+$")
    -- attach nested classes under their parent when it is itself a test
    -- class; a parent without own tests hangs directly off the file
    if parent and classes[parent] then
      by_parent[parent] = by_parent[parent] or {}
      table.insert(by_parent[parent], class)
    end
  end
  local top = {}
  for _, class in pairs(classes) do
    local parent = class.class:match("^(.+)%$[%w]+$")
    if parent == nil or classes[parent] == nil then
      table.insert(top, class)
    end
  end
  table.sort(top, function(a, b)
    return a.class < b.class
  end)
  local file_list = {
    {
      id = path,
      name = vim.fn.fnamemodify(path, ":t"),
      type = "file",
      path = path,
    },
  }
  for _, class in ipairs(top) do
    table.insert(file_list, class_list(path, class, classes, by_parent))
  end
  return require("neotest.types.tree").from_list(file_list, function(pos)
    return pos.id
  end)
end

-- What running `tree` takes, one entry per Maven module (each needs its own
-- classpath): { module, dir, file, selectors, positions, sources }.
-- `positions` maps "class|method" to a position, `sources` additionally
-- "class", to { path, line }.
function M.parts(tree, extra_args)
  local chosen = tree:data()
  local parts, by_dir = {}, {}
  for _, node in tree:iter_nodes() do
    local p = node:data()
    if p.class then
      local dir = p.path:match("^(.*)/src/test/java/")
      local part = by_dir[dir]
      if not part then
        part = { module = p.module, dir = dir, file = p.path, selectors = {}, positions = {}, sources = {} }
        by_dir[dir] = part
        table.insert(parts, part)
      end
      local key = p.class
      if p.type == "test" then
        key = p.class .. "|" .. p.method
        part.positions[key] = p
      end
      part.sources[key] = { path = p.path, line = p.range[1] + 1 }
      local parent = node:parent()
      if p.id == chosen.id then
        table.insert(
          part.selectors,
          p.method and "--select-method=" .. p.class .. "#" .. p.method or "--select-class=" .. p.class
        )
      elseif p.type == "namespace" and parent and parent:data().type == "file" then
        -- top-level classes only: selecting a class discovers its @Nested
        -- classes too, so listing them again would run them twice
        table.insert(part.selectors, "--select-class=" .. p.class)
      end
    end
  end

  -- "rerun failed" in the test console narrows the run to some methods
  local narrowed = {}
  for _, arg in ipairs(extra_args or {}) do
    local module, method = arg:match("^%-%-rerun=([^|]*)|(.*)$")
    if module then
      narrowed[module] = narrowed[module] or {}
      table.insert(narrowed[module], "--select-method=" .. method)
    end
  end
  if not next(narrowed) then
    return parts, false
  end
  return vim.tbl_filter(function(part)
    part.selectors = narrowed[part.module]
    return part.selectors ~= nil
  end, parts),
    true
end

return M
