-- Drafts the Flyway migration for changed entities. Hibernate knows best what
-- is missing: the application is started once, in the background, and told to
-- write the statements that would bring the database up to the entities.

local M = {}

local TIMEOUT = 120000
local PREFIX = "--spring.jpa.properties.jakarta.persistence.schema-generation.scripts."

local function arguments(target)
  return table.concat({
    "--spring.jpa.hibernate.ddl-auto=none",
    PREFIX .. "action=update",
    PREFIX .. "create-target=" .. target,
    "--spring.jpa.properties.hibernate.hbm2ddl.delimiter=;",
    -- next to the application that may be running
    "--server.port=0",
    "--management.server.port=0",
  }, " ")
end

--- The name of the next migration after `names`, in their style.
function M.next_name(names)
  local best, digits = 0, 1
  for _, name in ipairs(names) do
    local version = name:match("^V(%d+)[%d._]*__")
    if version and tonumber(version) >= best then
      best, digits = tonumber(version), #version
    end
  end
  if digits >= 8 then
    return os.date("V%Y%m%d%H%M%S"):sub(1, digits + 1) .. "__entity_changes.sql"
  end
  return ("V%0" .. digits .. "d__entity_changes.sql"):format(best + 1)
end

-- Where the migrations of the module with `source_roots` are.
local function directory(source_roots)
  local resources = vim.fs.dirname(source_roots[1]) .. "/resources"
  for _, root in ipairs(source_roots) do
    local base = vim.fs.dirname(root) .. "/resources"
    if vim.uv.fs_stat(base) then
      resources = base
      break
    end
  end
  local found = vim.fs.find(function(name)
    return name:find("^V.+__.+%.sql$") ~= nil
  end, { path = resources, type = "file", limit = 1 })[1]
  return found and vim.fs.dirname(found) or resources .. "/db/migration"
end

local function show(source_roots, statements, liquibase)
  if liquibase then
    vim.cmd("enew")
    vim.bo.filetype = "sql"
    vim.api.nvim_buf_set_lines(0, 0, -1, false, statements)
    vim.notify("These statements are missing: put them into a Liquibase change set")
    return
  end
  local dir = directory(source_roots)
  local names = {}
  for name in vim.fs.dir(dir) do
    table.insert(names, name)
  end
  vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/" .. M.next_name(names)))
  local lines = {
    "-- Draft from the entities: read it before saving. Hibernate only adds; dropped or",
    "-- renamed columns and changed types are not in here.",
  }
  vim.api.nvim_buf_set_lines(0, 0, -1, false, vim.list_extend(lines, statements))
  vim.notify("New migration, not saved yet")
end

local function start(root, config)
  vim.notify("Starting " .. config.name .. " once in the background to compare entities and database…")
  local fail = function(problem)
    vim.notify("No migration drafted: " .. problem, vim.log.levels.ERROR)
  end
  require("config.spring_run").compile(root, config, { quiet = true }, function(info, problems)
    if not info then
      return fail(problems and problems[1] or "the build failed")
    end
    local function has(jar)
      return vim.iter(info.classPaths):any(function(path)
        return vim.fs.basename(path):find("^" .. jar) ~= nil
      end)
    end
    if not has("hibernate%-core") then
      return fail("this application does not use JPA with Hibernate")
    end
    local target = vim.fn.tempname() .. ".sql"
    local once = vim.deepcopy(config)
    once.args = vim.trim((once.args or "") .. " " .. arguments(target))
    local proc, started, last
    local timer = assert(vim.uv.new_timer())
    proc = require("config.spring_run.process").run(root, once, info, {
      on_lines = function(lines)
        for _, line in ipairs(lines) do
          if line:find("ERROR", 1, true) or line:find("^Caused by") or line:find("^Description:") then
            last = vim.trim(line)
          end
          if not started and require("config.spring_run.run_log").startup_time(line) then
            started = true
            proc.stop()
          end
        end
      end,
      on_exit = function()
        timer:stop()
        timer:close()
        local written = vim.uv.fs_stat(target)
        local statements = written and vim.fn.readfile(target) or {}
        os.remove(target)
        if #statements > 0 then
          show(info.sourceRoots, statements, has("liquibase%-core"))
        elseif started then
          vim.notify("The database has everything the entities need")
        else
          fail(last or "the application did not start")
        end
      end,
    })
    if not proc then
      timer:close()
      return fail("could not start java")
    end
    timer:start(TIMEOUT, 0, vim.schedule_wrap(function()
      last = "the application did not start within two minutes"
      proc.stop()
    end))
  end)
end

function M.draft()
  local root = require("config.spring_run.lsp").project_root()
  local store = require("config.spring_run.store")
  local configs = store.load(root)
  if #configs == 0 then
    vim.notify("Create a run configuration first (:SpringBootNew)", vim.log.levels.INFO)
    return
  end
  local config = require("config.spring_run.environment").config(root)
  if config then
    return start(root, config)
  end
  vim.ui.select(configs, {
    prompt = "Compare the database of",
    format_item = function(item)
      return item.name
    end,
  }, function(choice)
    if choice then
      start(root, choice)
    end
  end)
end

return M
