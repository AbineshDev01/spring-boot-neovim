-- Gutter icons for what Spring connects: beans and where they are injected,
-- methods and the advice around them, events and their listeners.
-- `go()` follows the connections of the cursor line.

local M = {}

local ns = vim.api.nvim_create_namespace("spring-gutter")
-- below diagnostics and the run icons: those win the line
local PRIORITY = 5
local BEAN, ADVICE, EVENT = "\u{f06c}", "\u{f0e7}", "\u{f0f3}"

-- What the marker leads to, by its direction.
local KINDS = {
  toBean = { icon = BEAN, hl = "SpringGutterTo", what = "bean" },
  toInjectionPoint = { icon = BEAN, hl = "SpringGutterFrom", what = "injected into" },
  toAdvice = { icon = ADVICE, hl = "SpringGutterTo", what = "advice" },
  toAdvised = { icon = ADVICE, hl = "SpringGutterFrom", what = "advises" },
  toListener = { icon = EVENT, hl = "SpringGutterTo", what = "listener" },
  toPublisher = { icon = EVENT, hl = "SpringGutterFrom", what = "published by" },
}
local SOURCES = { "springBeanMarkers", "springAopMarkers", "springEventMarkers" }

-- [buf] = { [source] = markers }
local markers = {}
local generation = {} -- [buf]: only the answer to the latest request counts
local stale = {} -- [buf]: changed while not shown

local function client_of(buf)
  return vim.lsp.get_clients({ bufnr = buf, name = "java_analyzer" })[1]
end

local function draw(buf)
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  local last = vim.api.nvim_buf_line_count(buf)
  for i, source in ipairs(SOURCES) do
    for _, marker in ipairs(markers[buf][source] or {}) do
      local kind = KINDS[marker.direction]
      local line = marker.range.start.line
      if kind and line < last then
        -- the mark moves with the text until the next answer
        marker.mark = vim.api.nvim_buf_set_extmark(buf, ns, line, 0, {
          sign_text = kind.icon,
          sign_hl_group = kind.hl,
          priority = PRIORITY - i,
        })
      end
    end
  end
end

function M.refresh(buf)
  local client = client_of(buf)
  if not client then
    return
  end
  stale[buf] = nil
  generation[buf] = (generation[buf] or 0) + 1
  local mine, waiting, found = generation[buf], #SOURCES, {}
  local params = { textDocument = vim.lsp.util.make_text_document_params(buf) }
  local function answered()
    waiting = waiting - 1
    if waiting == 0 and generation[buf] == mine and vim.api.nvim_buf_is_valid(buf) then
      markers[buf] = found
      draw(buf)
    end
  end
  for _, source in ipairs(SOURCES) do
    client:request("java-analyzer/" .. source, params, function(err, result)
      -- an error keeps what is shown: the server is busy with a newer change
      found[source] = not err and result and result.markers or (markers[buf] or {})[source]
      answered()
    end, buf)
  end
end

-- The markers of the cursor line; those under the cursor if there are any.
local function at_cursor(buf)
  local row, col = unpack(vim.api.nvim_win_get_cursor(0))
  local on_line, under = {}, {}
  for _, source in ipairs(SOURCES) do
    for _, marker in ipairs((markers[buf] or {})[source] or {}) do
      local at = marker.mark and vim.api.nvim_buf_get_extmark_by_id(buf, ns, marker.mark, {})[1]
      if at == row - 1 then
        table.insert(on_line, marker)
        local range = marker.range
        if range.start.character <= col and col < range["end"].character then
          table.insert(under, marker)
        end
      end
    end
  end
  return #under > 0 and under or on_line
end

local function place(location)
  return ("%s:%d"):format(vim.fs.basename(vim.uri_to_fname(location.uri)), location.range.start.line + 1)
end

local function choose(items, client)
  if #items == 0 then
    vim.notify("Nothing in Spring is linked to this line", vim.log.levels.INFO)
    return
  end
  local function jump(item)
    if item then
      vim.lsp.util.show_document(item.target.location, client.offset_encoding, { focus = true })
    end
  end
  if #items == 1 then
    return jump(items[1])
  end
  vim.ui.select(items, {
    prompt = "Go to",
    format_item = function(item)
      local kind = item.target.adviceKind and item.target.adviceKind .. " advice" or item.what
      return ("%s  %s  %s"):format(kind, item.target.label, place(item.target.location))
    end,
  }, jump)
end

--- Follows what Spring connects to the cursor line.
function M.go()
  local buf = vim.api.nvim_get_current_buf()
  local client = client_of(buf)
  if not client then
    vim.notify("java-analyzer is not attached to this buffer", vim.log.levels.WARN)
    return
  end
  local found, items, waiting = at_cursor(buf), {}, 1
  local function add(marker, targets)
    for _, target in ipairs(targets) do
      local what = KINDS[marker.direction].what
      if target.resolution == "candidate" then
        what = "possible " .. what
      end
      table.insert(items, { what = what, target = target })
    end
  end
  local function done()
    waiting = waiting - 1
    if waiting == 0 then
      choose(items, client)
    end
  end
  for _, marker in ipairs(found) do
    if marker.direction == "toAdvised" then
      -- there may be thousands, so they are only listed now
      waiting = waiting + 1
      client:request("java-analyzer/springAopAdvised", {
        textDocument = vim.lsp.util.make_text_document_params(buf),
        position = marker.range.start,
      }, function(err, result)
        add(marker, not err and result and result.targets or {})
        done()
      end, buf)
    else
      add(marker, marker.targets)
    end
  end
  done()
end

local timer
-- The server says that connections may have changed anywhere.
local function changed()
  timer = timer or assert(vim.uv.new_timer())
  timer:start(150, 0, vim.schedule_wrap(function()
    for _, client in ipairs(vim.lsp.get_clients({ name = "java_analyzer" })) do
      for buf in pairs(client.attached_buffers) do
        if vim.bo[buf].filetype == "java" then
          if #vim.fn.win_findbuf(buf) > 0 then
            M.refresh(buf)
          else
            stale[buf] = true
          end
        end
      end
    end
  end))
end

--- Called from the plugin spec.
function M.setup()
  vim.api.nvim_set_hl(0, "SpringGutterTo", { link = "DiagnosticOk", default = true })
  vim.api.nvim_set_hl(0, "SpringGutterFrom", { link = "DiagnosticHint", default = true })
  for _, source in ipairs(SOURCES) do
    vim.lsp.handlers["java-analyzer/" .. source .. "Changed"] = changed
  end
  local group = vim.api.nvim_create_augroup("spring-gutter", {})
  vim.api.nvim_create_autocmd("LspAttach", {
    group = group,
    callback = function(args)
      local client = vim.lsp.get_client_by_id(args.data.client_id)
      if client and client.name == "java_analyzer" and vim.bo[args.buf].filetype == "java" then
        M.refresh(args.buf)
      end
    end,
  })
  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = group,
    pattern = "*.java",
    callback = function(args)
      if stale[args.buf] then
        M.refresh(args.buf)
      end
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    callback = function(args)
      markers[args.buf], stale[args.buf], generation[args.buf] = nil, nil, nil
    end,
  })
end

return M
