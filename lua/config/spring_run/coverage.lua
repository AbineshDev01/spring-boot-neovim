-- Runs tests with JaCoCo and colors the line numbers: covered, partly
-- covered, not covered.

local M = {}

local VERSION = "0.8.14"
local JARS = {
  agent = { "org.jacoco.agent", "runtime", "3fb76eea65f81bd9415202bab34b6571728841dff1ab8e6bbe81adc2e299face" },
  cli = { "org.jacoco.cli", "nodeps", "811c7f8c6b358c5d68a8973cfa867f6892be7a671b697a4b13c4b447e6daf75c" },
}
local ns = vim.api.nvim_create_namespace("java-coverage")
local active -- { exec, infos } while a run with coverage goes on
local files = {} -- [path] = { covered, missed, lines = { [line] = state } }

vim.api.nvim_set_hl(0, "JavaCovered", { link = "DiagnosticOk", default = true })
vim.api.nvim_set_hl(0, "JavaPartlyCovered", { link = "DiagnosticWarn", default = true })
vim.api.nvim_set_hl(0, "JavaNotCovered", { link = "DiagnosticError", default = true })

local function jar_path(name)
  local artifact, classifier = JARS[name][1], JARS[name][2]
  return ("%s/jacoco/%s-%s-%s.jar"):format(vim.fn.stdpath("data"), artifact, VERSION, classifier)
end

-- Makes sure that JaCoCo is there; downloads it once, after asking.
local function ensure(callback)
  local missing = vim.tbl_filter(function(name)
    return not vim.uv.fs_stat(jar_path(name))
  end, vim.tbl_keys(JARS))
  if #missing == 0 then
    return callback()
  end
  if vim.fn.confirm("Coverage needs JaCoCo " .. VERSION .. " (1 MB from Maven Central).", "&Download\n&Cancel", 2) ~= 1 then
    return
  end
  local function fetch()
    local name = table.remove(missing)
    if not name then
      return callback()
    end
    local path = jar_path(name)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local url = ("https://repo1.maven.org/maven2/org/jacoco/%s/%s/%s"):format(JARS[name][1], VERSION, vim.fs.basename(path))
    vim.system({ "curl", "-fsSL", "-o", path .. ".part", url }, {}, vim.schedule_wrap(function(result)
      local input = io.open(path .. ".part", "rb")
      local sum = input and vim.fn.sha256(vim.fn.readblob(path .. ".part")) or ""
      if input then
        input:close()
      end
      if result.code ~= 0 or sum ~= JARS[name][3] then
        os.remove(path .. ".part")
        vim.notify("Could not download JaCoCo from " .. url, vim.log.levels.ERROR)
        return
      end
      vim.uv.fs_rename(path .. ".part", path)
      fetch()
    end))
  end
  fetch()
end

--- JVM arguments for a test run of the module `info` describes.
function M.arguments(info)
  if not active then
    return {}
  end
  table.insert(active.infos, info)
  return { ("-javaagent:%s=destfile=%s,append=true"):format(jar_path("agent"), active.exec) }
end

--- Reads a JaCoCo XML report: [package/File.java] = file, as in `files`.
function M.parse(xml)
  local result = {}
  for package, body in xml:gmatch('<package name="([^"]*)">(.-)</package>') do
    for name, lines in body:gmatch('<sourcefile name="([^"]*)">(.-)</sourcefile>') do
      local file = { covered = 0, missed = 0, lines = {} }
      for nr, mi, ci, mb in lines:gmatch('<line nr="(%d+)" mi="(%d+)" ci="(%d+)" mb="(%d+)"') do
        local state = ci == "0" and "missed" or (mi ~= "0" or mb ~= "0") and "partly" or "covered"
        file.lines[tonumber(nr)] = state
        local counter = state == "missed" and "missed" or "covered"
        file[counter] = file[counter] + 1
      end
      result[(package ~= "" and package .. "/" or "") .. name] = file
    end
  end
  return result
end

local GROUPS = { covered = "JavaCovered", partly = "JavaPartlyCovered", missed = "JavaNotCovered" }

local function draw(buf)
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  local file = files[vim.fs.normalize(vim.api.nvim_buf_get_name(buf))]
  local last = vim.api.nvim_buf_line_count(buf)
  for line, state in pairs(file and file.lines or {}) do
    if line <= last then
      vim.api.nvim_buf_set_extmark(buf, ns, line - 1, 0, { number_hl_group = GROUPS[state] })
    end
  end
end

local function draw_all()
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].filetype == "java" then
      draw(buf)
    end
  end
end

local function percent(file)
  return math.floor(100 * file.covered / math.max(1, file.covered + file.missed) + 0.5)
end

--- Called by the test runner when a run is over.
function M.finished()
  local run = active
  active = nil
  if not run or not vim.uv.fs_stat(run.exec) then
    return
  end
  local java, roots, dirs = "java", {}, {}
  for _, info in ipairs(run.infos) do
    java = info.jdkHome and info.jdkHome ~= "" and info.jdkHome .. "/bin/java" or java
    vim.list_extend(roots, info.sourceRoots)
    for _, dir in ipairs(info.outputDirs) do
      if not dir:find("test%-classes/?$") and vim.fn.isdirectory(dir) == 1 and not vim.tbl_contains(dirs, dir) then
        table.insert(dirs, dir)
      end
    end
  end
  local report = run.exec .. ".xml"
  local cmd = { java, "-jar", jar_path("cli"), "report", run.exec, "--xml", report, "--quiet" }
  for _, dir in ipairs(dirs) do
    vim.list_extend(cmd, { "--classfiles", dir })
  end
  vim.system(cmd, { text = true }, vim.schedule_wrap(function(result)
    if result.code ~= 0 then
      vim.notify("JaCoCo failed: " .. vim.trim(result.stderr or ""), vim.log.levels.ERROR)
      return
    end
    files = {}
    local covered, missed = 0, 0
    for name, file in pairs(M.parse(table.concat(vim.fn.readfile(report), "\n"))) do
      for _, root in ipairs(roots) do
        local path = vim.fs.normalize(root .. "/" .. name)
        if vim.uv.fs_stat(path) then
          files[path] = file
          covered, missed = covered + file.covered, missed + file.missed
          break
        end
      end
    end
    vim.fn.delete(vim.fs.dirname(run.exec), "rf")
    draw_all()
    vim.notify(("Coverage: %d%% of the lines (<leader>tC lists the files)"):format(percent({ covered = covered, missed = missed })))
  end))
end

--- Runs the tests of this file (or `all`) with coverage.
function M.run(all)
  local path = vim.api.nvim_buf_get_name(0)
  local lsp = require("config.spring_run.lsp")
  local target = all and lsp.project_root() or path
  lsp.tests(function(classes)
    -- without tests nothing would end the run, and the next one would be measured
    if not vim.iter(classes):any(function(class)
      return all or vim.uri_to_fname(class.file) == path
    end) then
      vim.notify("There are no tests in this " .. (all and "project" or "file"), vim.log.levels.INFO)
      return
    end
    ensure(function()
      local dir = vim.fn.tempname()
      vim.fn.mkdir(dir, "p")
      active = { exec = dir .. "/jacoco.exec", infos = {} }
      require("neotest").run.run(target)
    end)
  end)
end

--- Lists the files, the least covered first.
function M.report()
  local items = {}
  for path, file in pairs(files) do
    table.insert(items, { path = path, file = file })
  end
  if #items == 0 then
    vim.notify("No coverage yet: <leader>tc runs the tests of this file with it", vim.log.levels.INFO)
    return
  end
  table.sort(items, function(a, b)
    local x, y = percent(a.file), percent(b.file)
    return x == y and a.path < b.path or x < y
  end)
  vim.ui.select(items, {
    prompt = "Coverage",
    format_item = function(item)
      return ("%3d%%  %s  (%d lines not covered)"):format(percent(item.file), vim.fs.basename(item.path), item.file.missed)
    end,
  }, function(item)
    if item then
      vim.cmd("edit " .. vim.fn.fnameescape(item.path))
    end
  end)
end

function M.clear()
  files = {}
  draw_all()
end

vim.api.nvim_create_autocmd("BufReadPost", {
  group = vim.api.nvim_create_augroup("java-coverage", {}),
  pattern = "*.java",
  callback = function(args)
    draw(args.buf)
  end,
})

return M
