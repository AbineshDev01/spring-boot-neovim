-- Gutter icons for JUnit tests: ▶ on every @Test method and test class, like
-- IntelliJ's test gutter. Terminal signs cannot be clicked; the keymap
-- equivalent is neotest's <leader>tr (run nearest) on that line — <leader>tt
-- runs the file, <leader>tS stops, <leader>to shows output.

local lsp = require("config.spring_run.lsp")

local M = {}

local SIGN_GROUP = "java-analyzer-test"
local known = {} -- root -> test classes of the last answer

vim.api.nvim_set_hl(0, "SpringBootTestRun", { link = "DiagnosticOk" })
vim.fn.sign_define("SpringBootTestRun", { text = "▶", texthl = "SpringBootTestRun" })

-- (Re)places the icons in a java buffer after the test classes are known.
function M.decorate(bufnr)
  if vim.bo[bufnr].filetype ~= "java" then
    return
  end
  local uri = vim.uri_from_fname(vim.api.nvim_buf_get_name(bufnr))
  local root = lsp.project_root(bufnr)
  lsp.request("java-analyzer/junitTests", {}, function(err, result)
    if err or not result then
      return
    end
    known[root] = result.tests
    if not vim.api.nvim_buf_is_valid(bufnr) or vim.bo[bufnr].filetype ~= "java" then
      return
    end
    vim.fn.sign_unplace(SIGN_GROUP, { buffer = bufnr })
    for _, class in ipairs(result.tests) do
      if class.file == uri then
        -- the class declaration itself, IntelliJ-style
        vim.fn.sign_place(0, SIGN_GROUP, "SpringBootTestRun", bufnr, { lnum = class.line + 1 })
        for _, method in ipairs(class.methods) do
          vim.fn.sign_place(0, SIGN_GROUP, "SpringBootTestRun", bufnr, { lnum = method.line + 1 })
        end
      end
    end
  end, root)
end

-- The test on the cursor's line: { class, method } of the junitTests entry,
-- if any (for pickers or status lookups).
function M.test_at_cursor()
  local bufnr = vim.api.nvim_get_current_buf()
  local uri = vim.uri_from_fname(vim.api.nvim_buf_get_name(bufnr))
  local row = vim.api.nvim_win_get_cursor(0)[1]
  local placed = vim.fn.sign_getplaced(bufnr, { lnum = row, group = SIGN_GROUP })
  if #placed == 0 or #placed[1].signs == 0 then
    return nil
  end
  local root = lsp.project_root(bufnr)
  for _, class in ipairs(known[root] or {}) do
    if class.file == uri then
      if class.line == row - 1 then
        return { class = class.class, method = nil }
      end
      for _, method in ipairs(class.methods) do
        if method.line == row - 1 then
          return { class = class.class, method = method.name }
        end
      end
    end
  end
  return nil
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
