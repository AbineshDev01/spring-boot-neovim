-- Gutter icons for Spring Boot main classes: ▶ / 🐞 on the class line, like
-- IntelliJ's run gutter. `<leader>jr` runs the main class at the cursor,
-- `<leader>jd` debugs it — using the stored config for that class, or a fresh
-- default one if none exists yet.

local lsp = require("config.spring_run.lsp")
local store = require("config.spring_run.store")

local M = {}

local SIGN_GROUP = "spring-boot-run"
local known = {} -- root -> main classes of the last answer

vim.api.nvim_set_hl(0, "SpringBootMainRun", { link = "DiagnosticOk" })
vim.api.nvim_set_hl(0, "SpringBootMainDebug", { link = "DiagnosticInfo" })
vim.fn.sign_define("SpringBootMainRun", { text = "▶", texthl = "SpringBootMainRun" })
vim.fn.sign_define("SpringBootMainDebug", { text = "🐞", texthl = "SpringBootMainDebug" })

-- The line a run icon belongs on: the `main` method (IntelliJ-style), with
-- the class declaration as a fallback for older servers.
local function icon_line(entry)
  local line = entry.mainMethod and entry.mainMethod.start and entry.mainMethod.start.line
  return line or entry.range.start.line
end

-- (Re)places the icons in a java buffer after the main classes are known.
function M.decorate(bufnr)
  if vim.bo[bufnr].filetype ~= "java" then
    return
  end
  local uri = vim.uri_from_fname(vim.api.nvim_buf_get_name(bufnr))
  local root = lsp.project_root(bufnr)
  lsp.request("java-analyzer/springBootMainClasses", {}, function(err, result)
    if err or not result then
      return
    end
    known[root] = result.mainClasses
    if not vim.api.nvim_buf_is_valid(bufnr) or vim.bo[bufnr].filetype ~= "java" then
      return
    end
    vim.fn.sign_unplace(SIGN_GROUP, { buffer = bufnr })
    for _, entry in ipairs(result.mainClasses) do
      if entry.file == uri then
        vim.fn.sign_place(0, SIGN_GROUP, "SpringBootMainRun", bufnr, { lnum = icon_line(entry) + 1 })
        vim.fn.sign_place(0, SIGN_GROUP, "SpringBootMainDebug", bufnr, { lnum = icon_line(entry) + 1 })
      end
    end
  end, root)
end

-- The discovered main class on the cursor's line, if any.
function M.main_class_at_cursor()
  local bufnr = vim.api.nvim_get_current_buf()
  local uri = vim.uri_from_fname(vim.api.nvim_buf_get_name(bufnr))
  local row = vim.api.nvim_win_get_cursor(0)[1]
  local placed = vim.fn.sign_getplaced(bufnr, { lnum = row, group = SIGN_GROUP })
  if #placed == 0 or #placed[1].signs == 0 then
    return nil
  end
  local root = lsp.project_root(bufnr)
  for _, entry in ipairs(known[root] or {}) do
    if entry.file == uri and icon_line(entry) == row - 1 then
      return entry
    end
  end
  return nil
end

local function run_at_cursor(action)
  local entry = M.main_class_at_cursor()
  if not entry then
    vim.notify("Cursor is not on a Spring Boot main class", vim.log.levels.WARN)
    return
  end
  local root = lsp.project_root()
  local configs, load_err = store.load(root)
  if load_err then
    return
  end
  local config = store.for_main_class(configs, entry.mainClass)
  if not config then
    -- no stored config for this class: run it with defaults
    local simple = entry.mainClass:match("([%w$]+)$") or entry.mainClass
    local name = simple
    local taken = {}
    for _, c in ipairs(configs) do
      taken[c.name] = true
    end
    local i = 2
    while taken[name] do
      name = string.format("%s (%d)", simple, i)
      i = i + 1
    end
    config = store.default(name, entry.mainClass, entry.module)
    table.insert(configs, config)
    if not store.save(root, configs) then
      return
    end
  end
  require("config.spring_run")[action](config.name)
end

-- Called from the plugin spec.
function M.setup()
  vim.api.nvim_create_autocmd("LspAttach", {
    callback = function(args)
      local client = vim.lsp.get_client_by_id(args.data.client_id)
      if not client or client.name ~= "java_analyzer" then
        return
      end
      if vim.bo[args.buf].filetype == "java" then
        M.decorate(args.buf)
        vim.keymap.set("n", "<leader>jr", function()
          run_at_cursor("run")
        end, { buffer = args.buf, desc = "Run Spring Boot main class at cursor" })
        vim.keymap.set("n", "<leader>jd", function()
          run_at_cursor("debug")
        end, { buffer = args.buf, desc = "Debug Spring Boot main class at cursor" })
      end
    end,
  })
  vim.api.nvim_create_autocmd("BufWritePost", {
    pattern = "*.java",
    callback = function(args)
      if #vim.lsp.get_clients({ bufnr = args.buf, name = "java_analyzer" }) > 0 then
        M.decorate(args.buf)
      end
    end,
  })
end

return M
