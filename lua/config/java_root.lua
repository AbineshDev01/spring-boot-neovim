-- Which project a Java buffer belongs to; the LSP client and the Spring Boot
-- runner have to agree on it.

local M = {}

local MARKERS = {
  "java-analyzer.toml",
  { "settings.gradle", "settings.gradle.kts" },
  { "pom.xml", "build.gradle", "build.gradle.kts" },
}

-- Whether the pom in `parent` lists `dir` as one of its <module>s.
local function has_module(parent, dir)
  local file = io.open(parent .. "/pom.xml", "r")
  if not file then
    return false
  end
  local pom = file:read("*a"):gsub("<!%-%-.-%-%->", "")
  file:close()
  for module in pom:gmatch("<module>%s*(.-)%s*</module>") do
    local path = vim.fs.normalize(vim.fs.joinpath(parent, (module:gsub("/?pom%.xml$", ""))))
    if vim.fs.abspath(path) == dir then
      return true
    end
  end
  return false
end

-- The topmost Maven project that builds `dir`: siblings are only visible from
-- there.
local function reactor(dir)
  local top = dir
  for parent in vim.fs.parents(dir) do
    if has_module(parent, top) then
      top = parent
    end
  end
  return top
end

--- The project root of a buffer or path; nil when it is in none.
function M.find(source)
  local name = type(source) == "number" and vim.api.nvim_buf_get_name(source) or source
  local cache = vim.fs.joinpath(vim.env.XDG_CACHE_HOME or vim.fs.normalize("~/.cache"), "java-analyzer")
  if vim.startswith(name, cache .. "/") then
    -- library sources belong to the project they were opened from
    local previous = vim.fn.bufnr("#")
    local client = previous > 0 and vim.lsp.get_clients({ name = "java_analyzer", bufnr = previous })[1]
      or vim.lsp.get_clients({ name = "java_analyzer" })[1]
    if client then
      return client.root_dir
    end
  end
  local root = vim.fs.root(source, MARKERS)
  if root and vim.uv.fs_stat(root .. "/pom.xml") and not vim.uv.fs_stat(root .. "/java-analyzer.toml") then
    root = reactor(root)
  end
  return root
end

return M
