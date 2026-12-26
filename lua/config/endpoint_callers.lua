-- "Who calls this endpoint": the requests in tests, clients, .http files and
-- front-end sources that go to the endpoint at the cursor.

local match = require("config.endpoint_callers_match")

local M = {}

local LIMIT = 500
local running -- the search that is under way
local turn = 0

local function say(text)
  vim.notify(text, vim.log.levels.INFO)
end

local function name_of(endpoint)
  local methods = #endpoint.methods > 0 and table.concat(endpoint.methods, ",") or "ANY"
  return methods .. " " .. (endpoint.basePath or "") .. endpoint.path
end

local function read(path)
  local input = io.open(path, "r")
  local text = input and input:read("*a") or ""
  if input then
    input:close()
  end
  return text
end

local function jump(use)
  vim.cmd("normal! m'")
  vim.cmd("edit " .. vim.fn.fnameescape(use.path))
  local row = math.min(use.row, vim.api.nvim_buf_line_count(0))
  vim.api.nvim_win_set_cursor(0, { row, math.max(0, use.column - 1) })
  vim.cmd("normal! zz")
end

local function choose(endpoint, uses)
  if #uses == 0 then
    return say("No calls of " .. name_of(endpoint) .. " found")
  elseif #uses == 1 then
    return jump(uses[1])
  end
  vim.ui.select(uses, {
    prompt = ("Calls of %s%s"):format(name_of(endpoint), #uses >= LIMIT and (" (first %d)"):format(LIMIT) or ""),
    format_item = function(use)
      return ("%s:%d  %s %s  %s"):format(use.file, use.row, use.method or "?", use.url, use.text)
    end,
  }, function(use)
    if use then
      jump(use)
    end
  end)
end

local function uses_in(root, file, endpoint, all, piece, uses)
  local path = vim.fs.joinpath(root, file)
  local text = read(path)
  local own = vim.uv.fs_realpath(path) == vim.uv.fs_realpath(vim.uri_to_fname(endpoint.location.uri))
  local lines, seen = vim.split(text, "\r?\n"), {}
  match.scan(file, text, piece, own, function(row, column, url, method)
    local segments = match.segments(url)
    if #uses < LIMIT and not seen[row] and segments and match.calls(endpoint, all, segments, method) then
      seen[row] = true
      table.insert(uses, {
        path = path, file = file, row = row, column = column or 1, method = method, url = url,
        text = vim.trim(lines[row] or ""):sub(1, 120),
      })
    end
  end)
end

local function command(piece)
  local cmd = { "rg", "-l", "-F", "--no-messages", "--no-config", "--sort", "path", "--max-filesize", "2M" }
  vim.list_extend(cmd, { "-g", "*.{java,kt,kts,js,mjs,cjs,ts,mts,tsx,jsx,vue,svelte,html,http,rest}" })
  for _, directory in ipairs({ "node_modules", "target", "build", "dist" }) do
    vim.list_extend(cmd, { "-g", "!**/" .. directory .. "/**" })
  end
  -- the path of an interface may be split over its annotations
  return vim.list_extend(cmd, { "-e", piece, "-e", "@FeignClient", "-e", "Exchange(", "./" })
end

local function search(root, endpoint, all)
  local piece = match.fixed(endpoint.path) or match.fixed((endpoint.basePath or "") .. endpoint.path)
  if not piece then
    return say(name_of(endpoint) .. " has no fixed part to search for")
  elseif vim.fn.executable("rg") == 0 then
    return vim.notify("ripgrep (rg) is needed to search for calls", vim.log.levels.WARN)
  end
  if running then
    running:kill("sigterm")
  end
  turn = turn + 1
  local mine = turn
  running = vim.system(command(piece), { text = true, cwd = root }, vim.schedule_wrap(function(result)
    if mine ~= turn then
      return
    end
    running = nil
    if result.code > 1 and result.stdout == "" then
      return vim.notify("The search for calls failed: " .. vim.trim(result.stderr or ""), vim.log.levels.WARN)
    end
    local files, uses = vim.split(result.stdout, "\n", { trimempty = true }), {}
    local at = 1
    local function some()
      if mine ~= turn then
        return
      end
      for _ = 1, 20 do
        if not files[at] or #uses >= LIMIT then
          return choose(endpoint, uses)
        end
        uses_in(root, (files[at]:gsub("^%./", "")), endpoint, all, piece, uses)
        at = at + 1
      end
      vim.schedule(some)
    end
    some()
  end))
end

--- Shows the calls of the endpoint at the cursor of a controller.
function M.show()
  local buf = vim.api.nvim_get_current_buf()
  if vim.bo[buf].filetype ~= "java" then
    return say("Put the cursor on a controller method")
  end
  local row = vim.api.nvim_win_get_cursor(0)[1] - 1
  local file = vim.uv.fs_realpath(vim.api.nvim_buf_get_name(buf))
  require("config.http.endpoints").all(buf, function(all, root)
    local here = vim.tbl_filter(function(endpoint)
      return endpoint.range.start.line <= row and row <= endpoint.range["end"].line
        and vim.uv.fs_realpath(vim.uri_to_fname(endpoint.location.uri)) == file
    end, all)
    if #here == 0 then
      say(#all == 0 and "No endpoints known (is the language server ready?)" or "No endpoint at the cursor")
    elseif #here == 1 then
      search(root, here[1], all)
    else
      vim.ui.select(here, { prompt = "Calls of", format_item = name_of }, function(endpoint)
        if endpoint then
          search(root, endpoint, all)
        end
      end)
    end
  end)
end

return M
