-- The whole address of an endpoint, shown behind its mapping annotation: what
-- the class, the method and the context path say together.
-- `vim.g.spring_endpoint_paths = false` turns it off.

local M = {}

local namespace = vim.api.nvim_create_namespace("spring-endpoint-paths")
local generation = {} -- [buf] = number of the last question
local waiting = {} -- [buf] = timer

vim.api.nvim_set_hl(0, "SpringEndpointPath", { link = "LspInlayHint", default = true })

local function enabled()
  return vim.g.spring_endpoint_paths ~= false
end

-- The line of the mapping annotation, else that of the method's name.
local function hint_line(lines, endpoint)
  local name = endpoint.location.range.start.line
  for row = endpoint.range.start.line, name do
    local line = lines[row + 1]
    if line and line:find("^%s*@[%w.]*Mapping") then
      return row
    end
  end
  return name
end

local function text_of(endpoint)
  local methods = #endpoint.methods > 0 and table.concat(endpoint.methods, ",") or "ANY"
  return methods .. " " .. (endpoint.basePath or "") .. endpoint.path
end

local function draw(buf, endpoints)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local rows = {}
  for _, endpoint in ipairs(endpoints) do
    local row = hint_line(lines, endpoint)
    if lines[row + 1] then
      rows[row] = rows[row] or {}
      local text = text_of(endpoint)
      if not vim.tbl_contains(rows[row], text) then
        table.insert(rows[row], text)
      end
    end
  end
  vim.api.nvim_buf_clear_namespace(buf, namespace, 0, -1)
  for row, texts in pairs(rows) do
    vim.api.nvim_buf_set_extmark(buf, namespace, row, 0, {
      virt_text = { { "  " .. table.concat(texts, "  "), "SpringEndpointPath" } },
      virt_text_pos = "eol",
      hl_mode = "combine",
    })
  end
end

local function has_mappings(buf)
  for _, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    if line:find("Mapping", 1, true) or line:find("@Path", 1, true) or line:find("RouterFunction", 1, true) then
      return true
    end
  end
  return false
end

--- Asks the language server again and draws the addresses of `buf`.
function M.refresh(buf)
  if not vim.api.nvim_buf_is_loaded(buf) or vim.bo[buf].filetype ~= "java" then
    return
  end
  if not enabled() or not has_mappings(buf) then
    vim.api.nvim_buf_clear_namespace(buf, namespace, 0, -1)
    return
  end
  local client = vim.lsp.get_clients({ bufnr = buf, name = "java_analyzer" })[1]
  if not client then
    return
  end
  generation[buf] = (generation[buf] or 0) + 1
  local mine, tick = generation[buf], vim.api.nvim_buf_get_changedtick(buf)
  client:request("java-analyzer/springEndpoints", {
    textDocument = vim.lsp.util.make_text_document_params(buf),
  }, function(err, result)
    -- no message: an older server does not know the question
    if err or not result or generation[buf] ~= mine or not vim.api.nvim_buf_is_loaded(buf) then
      return
    end
    -- the lines only fit the text that was asked about; a change asks again
    if vim.api.nvim_buf_get_changedtick(buf) == tick then
      draw(buf, result.endpoints or {})
    end
  end, buf)
end

local function soon(buf, delay)
  if not waiting[buf] then
    waiting[buf] = assert(vim.uv.new_timer())
  end
  waiting[buf]:start(delay, 0, vim.schedule_wrap(function()
    if vim.api.nvim_buf_is_valid(buf) then
      M.refresh(buf)
    end
  end))
end

function M.toggle()
  vim.g.spring_endpoint_paths = not enabled()
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    M.refresh(buf)
  end
  vim.notify("Endpoint addresses are " .. (enabled() and "shown" or "hidden"))
end

function M.setup()
  local group = vim.api.nvim_create_augroup("spring-endpoint-paths", { clear = true })
  vim.api.nvim_create_autocmd("LspAttach", {
    group = group,
    callback = function(args)
      local client = vim.lsp.get_client_by_id(args.data.client_id)
      if client and client.name == "java_analyzer" and vim.bo[args.buf].filetype == "java" then
        soon(args.buf, 100)
      end
    end,
  })
  -- the prefix may be a constant or a property of another file: also on entering
  vim.api.nvim_create_autocmd({ "BufEnter", "BufWritePost", "TextChanged", "InsertLeave" }, {
    group = group,
    pattern = "*.java",
    callback = function(args)
      soon(args.buf, 400)
    end,
  })
  -- before the project is read there are no endpoints
  vim.api.nvim_create_autocmd("LspProgress", {
    group = group,
    pattern = "end",
    callback = function()
      for _, win in ipairs(vim.api.nvim_list_wins()) do
        local buf = vim.api.nvim_win_get_buf(win)
        if vim.bo[buf].filetype == "java" then
          soon(buf, 400)
        end
      end
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    callback = function(args)
      if waiting[args.buf] then
        waiting[args.buf]:close()
      end
      waiting[args.buf], generation[args.buf] = nil, nil
    end,
  })
end

return M
