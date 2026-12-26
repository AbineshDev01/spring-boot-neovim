-- Reload on save: compiles the running application again and lets it take the
-- new classes over. Under the debugger the JVM replaces them (method bodies
-- only); otherwise Spring Boot DevTools restarts the application.

local panel = require("config.spring_run.panel")

local M = {}

local enabled = true
local busy = {} -- [entry] = "running" or "again"
local told = {} -- [root] = true once the user knows that DevTools is missing

local function has_devtools(info)
  return vim.iter(info.classPaths):any(function(path)
    return path:find("spring-boot-devtools", 1, true) ~= nil
  end)
end

local function hot_swap(entry)
  local dap = require("dap")
  for _, session in pairs(dap.sessions()) do
    if session.config.name == entry.config.name and session.config.projectRoot == entry.root then
      session:request("redefineClasses", vim.empty_dict(), function(err, result)
        if err then
          vim.notify("Not reloaded: " .. (err.message or vim.inspect(err)), vim.log.levels.WARN)
          return
        end
        local done, failed = 0, {}
        for _, class in ipairs(result and result.classes or {}) do
          if class.status == "redefined" then
            done = done + 1
          else
            table.insert(failed, class.name)
          end
        end
        if #failed > 0 then
          local names = table.concat(vim.list_slice(failed, 1, 3), ", ")
          vim.notify(("%s changed more than method bodies: debug again to see it"):format(names), vim.log.levels.WARN)
        elseif done > 0 then
          vim.notify(("Reloaded %d %s"):format(done, done == 1 and "class" or "classes"))
        end
      end)
      return
    end
  end
end

local function reload(entry)
  if busy[entry] then
    busy[entry] = "again"
    return
  end
  busy[entry] = "running"
  local proc = entry.proc
  require("config.spring_run").compile(entry.root, entry.config, { quiet = true }, function(info, problems)
    local again = busy[entry] == "again"
    busy[entry] = nil
    if entry.proc ~= proc then
      return -- stopped or started again meanwhile
    elseif again then
      return reload(entry)
    elseif not info then
      vim.notify("Not reloaded: " .. (problems and problems[1] or "the build failed"), vim.log.levels.WARN)
    elseif entry.state == "debugging" then
      hot_swap(entry)
    end
    -- DevTools watches the class directories by itself
  end)
end

-- Whether saving should compile: only if somebody takes the classes over.
local function wanted(entry, callback)
  if entry.state == "debugging" then
    return callback()
  elseif entry.state ~= "running" and entry.state ~= "starting" then
    return
  end
  local lsp = require("config.spring_run.lsp")
  lsp.main_classes(function(classes)
    for _, class in ipairs(classes) do
      if class.mainClass == entry.config.mainClass then
        return lsp.classpath(class.file, function(info)
          if info and has_devtools(info) then
            callback()
          elseif info and not told[entry.root] then
            told[entry.root] = true
            vim.notify("Saved changes need a rerun. With spring-boot-devtools in the pom (<leader>js) saving restarts the application.")
          end
        end, "runtime", entry.root)
      end
    end
  end)
end

function M.saved(path)
  if not enabled then
    return
  end
  for _, entry in ipairs(panel.running()) do
    if vim.fs.relpath(entry.root, path) and not path:find("/src/test/", 1, true) then
      wanted(entry, function()
        reload(entry)
      end)
    end
  end
end

function M.toggle()
  enabled = not enabled
  vim.notify("Reload on save is " .. (enabled and "on" or "off"))
end

function M.setup()
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = vim.api.nvim_create_augroup("spring-reload", {}),
    pattern = { "*.java", "*/src/main/resources/*" },
    callback = function(args)
      -- without a run window nothing runs
      if package.loaded["config.spring_run.panel"] then
        M.saved(vim.fs.normalize(vim.fn.fnamemodify(args.file, ":p")))
      end
    end,
  })
end

return M
