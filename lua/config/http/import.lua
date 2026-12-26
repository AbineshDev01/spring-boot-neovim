-- :HttpImport: requests from Postman collections and environments, and from
-- OpenAPI descriptions, out of a file or from an address.

local lsp = require("config.spring_run.lsp")
local openapi = require("config.http.openapi")
local postman = require("config.http.postman")

local M = {}

-- <root>/http/<name>.http, with a number when there is one already.
local function free_path(root, name)
  local stem = root .. "/http/" .. (vim.trim(name):gsub("[^%w._-]+", "-"):gsub("^[-.]+", ""):gsub("-+$", ""))
  local path, n = stem .. ".http", 0
  while vim.uv.fs_stat(path) do
    n = n + 1
    path = stem .. "-" .. n .. ".http"
  end
  return path
end

-- Adds an environment at the start of a file, which else stays as it is.
-- Returns what is wrong, or nil.
local function add_environment(path, name, values)
  local input = io.open(path, "r")
  local old = input and input:read("*a") or "{}"
  if input then
    input:close()
  end
  local ok, all = pcall(vim.json.decode, old)
  if not ok or type(all) ~= "table" then
    return "Cannot parse " .. path
  elseif all[name] ~= nil then
    return ("%s has an environment %s already"):format(vim.fs.basename(path), name)
  end
  local fields = vim.tbl_map(function(pair)
    return ("    %s: %s"):format(vim.json.encode(pair[1]), vim.json.encode(pair[2]))
  end, values)
  local entry = ("\n  %s: {\n%s\n  }%s"):format(vim.json.encode(name), table.concat(fields, ",\n"), next(all) and "," or "\n")
  local at = old:find("{", 1, true)
  -- only for the user: it may hold passwords
  local fd = vim.uv.fs_open(path, "w", path:find("private") and 384 or 420)
  if not fd then
    return "Cannot write " .. path
  end
  vim.uv.fs_write(fd, old:sub(1, at) .. entry .. (next(all) and old:sub(at + 1) or "}\n"))
  vim.uv.fs_close(fd)
end

local function import_environment(root, doc)
  local found = postman.environment(doc)
  local dir = root .. "/http"
  -- next to the ones that are used already
  local known = vim.fs.find("http-client.env.json", { path = dir, upward = true, stop = vim.fs.dirname(root) })[1]
  dir = known and vim.fs.dirname(known) or dir
  vim.fn.mkdir(dir, "p")
  local problem = add_environment(dir .. "/http-client.env.json", found.name, found.public)
  if not problem and #found.private > 0 then
    local private = dir .. "/http-client.private.env.json"
    problem = add_environment(private, found.name, found.private)
    local ignored = vim.system({ "git", "check-ignore", "-q", private }, { cwd = dir }):wait().code
    if ignored == 1 then
      vim.notify("Its secrets are in http-client.private.env.json, which git does not ignore yet: add it to .gitignore", vim.log.levels.WARN)
    end
  end
  if problem then
    vim.notify(problem, vim.log.levels.ERROR)
  else
    vim.notify(("Added the environment %s; <leader>jv in a .http file picks it"):format(found.name))
  end
end

local function import(root, text, source)
  local doc, problem
  local json, decoded = pcall(vim.json.decode, text, { luanil = { object = true, array = true } })
  if json and postman.is_environment(decoded) then
    return import_environment(root, decoded)
  end
  local result
  if json and postman.is_collection(decoded) then
    result = postman.convert(decoded)
  else
    doc, problem = require("config.http.yaml").parse(text)
    if doc and openapi.is(doc) then
      result = openapi.convert(doc, source)
    end
  end
  if not result then
    vim.notify(problem and "Cannot read this file: " .. problem or "This is neither a Postman collection or environment nor an OpenAPI description", vim.log.levels.ERROR)
    return
  end
  vim.cmd("edit " .. vim.fn.fnameescape(free_path(root, result.name)))
  vim.api.nvim_buf_set_lines(0, 0, -1, false, result.lines)
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  local left_out = (result.scripts or 0) > 0 and ("; %d scripts were left out"):format(result.scripts) or ""
  vim.notify(("%d requests%s. :w keeps the file"):format(result.count, left_out))
end

--- Imports `source`, a file or an http address; asks for one without it.
function M.run(source)
  if not source or source == "" then
    vim.ui.input({ prompt = "Postman or OpenAPI file, or its address: ", completion = "file" }, function(answer)
      if answer and answer ~= "" then
        M.run(answer)
      end
    end)
    return
  end
  local root = lsp.project_root()
  if source:find("^https?://") then
    local exec = require("config.http.exec")
    local request = { method = "GET", url = source, headers = {}, options = { ["no-cookie-jar"] = true, timeout = "30" } }
    exec.run(request, nil, function() end, function(response)
      if response.error or tonumber(response.status) >= 300 then
        vim.notify(("Cannot load %s: %s"):format(source, response.error or "HTTP " .. response.status), vim.log.levels.ERROR)
      else
        import(root, response.body, source)
      end
    end)
    return
  end
  local path = vim.fs.normalize(source)
  local input = io.open(path, "rb")
  local text = input and input:read("*a")
  if input then
    input:close()
  end
  if not text then
    vim.notify("Cannot read " .. path, vim.log.levels.ERROR)
    return
  end
  import(root, text)
end

return M
