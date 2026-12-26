-- Where a class or member can move to.

local lsp = require("config.spring_run.lsp")
local prompts = require("config.spring_run.prompts")

local M = {}

-- The packages below the source root of `path`, the current one left out.
local function packages(path, lines)
  local current = ""
  for _, line in ipairs(lines) do
    local name = line:match("^%s*package%s+([%w_.]+)%s*;")
    if name then
      current = name
      break
    end
  end
  local dir = vim.fs.dirname(path)
  local suffix = current:gsub("%.", "/")
  if suffix ~= "" and not vim.endswith(dir, "/" .. suffix) then
    return {}, current
  end
  local source_root = suffix == "" and dir or dir:sub(1, #dir - #suffix - 1)
  local found = {}
  for name, kind in vim.fs.dir(source_root, { depth = 30 }) do
    if kind == "directory" then
      local package = name:gsub("/", ".")
      if package ~= current then
        table.insert(found, package)
      end
    end
  end
  table.sort(found)
  return found, current
end

local OTHER = "Other package…"

local function pick_package(path, lines)
  local found, current = packages(path, lines)
  table.insert(found, OTHER)
  local choice = prompts.select(found, { prompt = "Move to package:" })
  if choice == OTHER then
    choice = prompts.input({ prompt = "Package: ", default = current })
    choice = choice and vim.trim(choice)
    for part in vim.gsplit(choice or "", ".", { plain = true }) do
      if choice and choice ~= "" and not part:match("^[%a_][%w_]*$") then
        vim.notify("Not a package name: " .. choice, vim.log.levels.WARN)
        return nil
      end
    end
  end
  return choice ~= "" and choice or nil
end

local TYPES = { [5] = true, [10] = true, [11] = true, [23] = true } -- class, enum, interface, record

-- Lets the user search a class of the project; returns its qualified name.
local function pick_class(root)
  local query = prompts.input({ prompt = "Move to class: " })
  if not query or vim.trim(query) == "" then
    return nil
  end
  query = vim.trim(query)
  if query:find(".", 1, true) then
    return query
  end
  local err, symbols = lsp.await("workspace/symbol", { query = query }, root)
  local classes = {}
  for _, symbol in ipairs(not err and symbols or {}) do
    local path = symbol.location and vim.uri_to_fname(symbol.location.uri)
    if TYPES[symbol.kind] and path and vim.fs.relpath(root, path) then
      local name = symbol.name:match("^[%w_$]+")
      local container = symbol.containerName
      table.insert(classes, container and container ~= "" and container .. "." .. name or name)
    end
  end
  if #classes == 0 then
    vim.notify("No class of this project matches " .. query, vim.log.levels.WARN)
    return nil
  end
  return #classes == 1 and classes[1] or prompts.select(classes, { prompt = "Move to class:" })
end

function M.open(ctx, info, run)
  local path = vim.uri_to_fname(ctx.position.textDocument.uri)
  local lines = vim.api.nvim_buf_get_lines(vim.fn.bufnr(path), 0, -1, false)
  local places = {}
  local function place(label, kind, choose)
    table.insert(places, { label = label, kind = kind, choose = choose })
  end
  if info.topLevel then
    place("Another package…", "package", function()
      return pick_package(path, lines)
    end)
  end
  for _, destination in ipairs(info.destinations) do
    if destination.kind == "newFile" then
      place("Its own file: " .. destination.name .. ".java", "newFile", function()
        return destination.id, destination.name
      end)
    else
      local what = destination.isField and "field" or "parameter"
      local label = ("%s (%s %s)"):format(destination.targetType, what, destination.name)
      place(label, destination.kind, function()
        return destination.id
      end)
    end
  end
  if info.kind ~= "instanceMethod" then
    place("Another class…", "class", function()
      return pick_class(ctx.root)
    end)
  end
  if #places == 0 then
    vim.notify("An instance method moves to the class of a field or parameter, and there is none here", vim.log.levels.WARN)
    return
  end
  local chosen = #places == 1 and places[1]
    or prompts.select(places, {
      prompt = "Move " .. info.label .. " to:",
      format_item = function(item)
        return item.label
      end,
    })
  if not chosen then
    return
  end
  local id, name = chosen.choose()
  if id then
    run(ctx, "Move " .. info.label, "move", {
      kind = info.kind,
      destination = { kind = chosen.kind, id = id, name = name or "" },
    })
  end
end

return M
