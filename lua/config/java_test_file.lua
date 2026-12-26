-- Goes from a class to its test and back; creates the test if there is none.

local lsp = require("config.spring_run.lsp")

local M = {}

local SUFFIXES = { "Test", "Tests", "IT", "IntegrationTest" }

local function find(path)
  local dir, name = vim.fs.dirname(path), vim.fs.basename(path):gsub("%.java$", "")
  local found = {}
  if path:find("/src/test/java/", 1, true) then
    local main = dir:gsub("/src/test/java", "/src/main/java", 1)
    for _, suffix in ipairs({ "IntegrationTest", "Tests", "Test", "IT" }) do
      if vim.endswith(name, suffix) then
        table.insert(found, main .. "/" .. name:sub(1, -#suffix - 1) .. ".java")
      end
    end
  else
    local test = (dir .. "/"):gsub("/src/main/java/", "/src/test/java/", 1)
    for _, suffix in ipairs(SUFFIXES) do
      table.insert(found, test .. name .. suffix .. ".java")
    end
  end
  return vim.tbl_filter(vim.uv.fs_stat, found), found
end

--- What the test needs to know about the class in `lines`.
function M.describe(lines)
  local text = table.concat(lines, "\n")
  local class = { fields = {}, imports = {} }
  class.package = text:match("\n?%s*package%s+([%w_.]+)%s*;")
  local before, kind, name = text:match("^(.-)%f[%w](%a+)%s+([%u][%w_]*)[^;{]*{")
  -- `before` may end in the middle of the modifiers; annotations are in it
  class.name = text:match("%f[%w]class%s+([%w_]+)") or text:match("%f[%w]interface%s+([%w_]+)") or text:match("%f[%w]record%s+([%w_]+)") or name
  class.is_interface = kind == "interface" or text:find("%f[%w]interface%s+" .. (class.name or "")) ~= nil
  before = text:match("^(.-)%f[%w]class%s") or before or ""
  if before:find("@RestController") or before:find("@Controller") then
    class.slice = "web"
  elseif text:find("extends%s+%w*Repository%s*<") then
    class.slice = "jpa"
  end
  for import in text:gmatch("import%s+([%w_.]+)%s*;") do
    class.imports[import:match("[%w_]+$")] = import
  end
  for modifiers, type_name, field in text:gmatch("\n%s+([%a ]-)%s*([%u][%w_<>?, ]*)%s+([%l][%w_]*)%s*;") do
    if modifiers:find("private") and modifiers:find("final") and not modifiers:find("static") then
      table.insert(class.fields, { type = type_name, name = field })
    end
  end
  return class
end

--- The lines of a new test; `has(pattern)` looks for a jar.
function M.template(class, test_name, has)
  local imports, body, annotations = { "org.junit.jupiter.api.Test" }, {}, {}
  local statics = {}
  local variable = class.name:sub(1, 1):lower() .. class.name:sub(2)
  local function mocks(annotation)
    for _, field in ipairs(class.fields) do
      vim.list_extend(body, { "    @" .. annotation, ("    private %s %s;"):format(field.type, field.name), "" })
      for word in field.type:gmatch("[%w_]+") do
        table.insert(imports, class.imports[word])
      end
    end
  end
  if class.slice == "web" and (has("spring%-boot%-test%-autoconfigure") or has("spring%-boot%-webmvc%-test")) and has("spring%-webmvc") then
    local boot4 = has("spring%-boot%-webmvc%-test")
    table.insert(imports, boot4 and "org.springframework.boot.webmvc.test.autoconfigure.WebMvcTest"
      or "org.springframework.boot.test.autoconfigure.web.servlet.WebMvcTest")
    vim.list_extend(imports, { "org.springframework.beans.factory.annotation.Autowired", "org.springframework.test.web.servlet.MockMvc" })
    annotations = { ("@WebMvcTest(%s.class)"):format(class.name) }
    vim.list_extend(body, { "    @Autowired", "    private MockMvc mvc;", "" })
    if #class.fields > 0 then
      local new = has("spring%-test%-6%.[2-9]") or has("spring%-test%-[7-9]")
      table.insert(imports, new and "org.springframework.test.context.bean.override.mockito.MockitoBean"
        or "org.springframework.boot.test.mock.mockito.MockBean")
      mocks(new and "MockitoBean" or "MockBean")
    end
    statics = {
      "org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get",
      "org.springframework.test.web.servlet.result.MockMvcResultMatchers.status",
    }
    vim.list_extend(body, { "    @Test", "    void responds() throws Exception {", '        mvc.perform(get("/")).andExpect(status().isOk());', "    }" })
  elseif class.slice == "jpa" and (has("spring%-boot%-data%-jpa%-test") or has("spring%-boot%-test%-autoconfigure")) then
    vim.list_extend(imports, {
      has("spring%-boot%-data%-jpa%-test") and "org.springframework.boot.data.jpa.test.autoconfigure.DataJpaTest"
        or "org.springframework.boot.test.autoconfigure.orm.jpa.DataJpaTest",
      "org.springframework.beans.factory.annotation.Autowired",
    })
    annotations, statics = { "@DataJpaTest" }, { "org.junit.jupiter.api.Assertions.assertEquals" }
    vim.list_extend(body, {
      "    @Autowired", ("    private %s %s;"):format(class.name, variable), "",
      "    @Test", "    void isEmpty() {", ("        assertEquals(0, %s.count());"):format(variable), "    }",
    })
  else
    if #class.fields > 0 and has("mockito%-junit%-jupiter") then
      vim.list_extend(imports, {
        "org.junit.jupiter.api.extension.ExtendWith", "org.mockito.InjectMocks", "org.mockito.Mock", "org.mockito.junit.jupiter.MockitoExtension",
      })
      annotations = { "@ExtendWith(MockitoExtension.class)" }
      mocks("Mock")
      vim.list_extend(body, { "    @InjectMocks", ("    private %s %s;"):format(class.name, variable), "" })
    end
    vim.list_extend(body, { "    @Test", "    void works() {", "    }" })
  end
  local lines = class.package and { "package " .. class.package .. ";", "" } or {}
  for _, name in ipairs(vim.fn.sort(statics)) do
    table.insert(lines, ("import static %s;"):format(name))
  end
  if #statics > 0 then
    table.insert(lines, "")
  end
  for _, name in ipairs(vim.fn.uniq(vim.fn.sort(imports))) do
    table.insert(lines, ("import %s;"):format(name))
  end
  table.insert(lines, "")
  vim.list_extend(lines, annotations)
  table.insert(lines, ("class %s {"):format(test_name))
  vim.list_extend(lines, body)
  table.insert(lines, "}")
  return lines
end

local function create(buf, path)
  local class = M.describe(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
  if not class.name then
    vim.notify("There is no class here", vim.log.levels.WARN)
    return
  end
  lsp.classpath(vim.uri_from_bufnr(buf), function(info)
    local function has(pattern)
      return vim.iter(info and info.classPaths or {}):any(function(jar)
        return vim.fs.basename(jar):find("^" .. pattern) ~= nil
      end)
    end
    local lines = M.template(class, vim.fs.basename(path):gsub("%.java$", ""), has)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    vim.cmd("edit " .. vim.fn.fnameescape(path))
    vim.api.nvim_buf_set_lines(0, 0, -1, false, lines)
    vim.fn.search("void \\zs")
    vim.notify("New test, not saved yet")
  end, "test")
end

function M.go()
  local buf = vim.api.nvim_get_current_buf()
  local path = vim.fs.normalize(vim.api.nvim_buf_get_name(buf))
  local found, possible = find(path)
  local function open(file)
    if file then
      vim.cmd("edit " .. vim.fn.fnameescape(file))
    end
  end
  if #found > 1 then
    vim.ui.select(found, { prompt = "Go to", format_item = vim.fs.basename }, open)
  elseif found[1] then
    open(found[1])
  elseif not path:find("/src/main/java/", 1, true) then
    vim.notify("No class for this test was found by its name", vim.log.levels.INFO)
  else
    vim.ui.select({ "Create " .. vim.fs.basename(possible[1]), "Cancel" }, { prompt = "There is no test" }, function(_, index)
      if index == 1 then
        create(buf, possible[1])
      end
    end)
  end
end

return M
