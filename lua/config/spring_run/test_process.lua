-- Runs one neotest run: builds its modules, then runs their tests one module
-- after the other.
--
-- This is a neotest strategy around the real one ("integrated" or "dap"), so
-- that to neotest the whole run is one process and its stop covers the build.

local build = require("config.spring_run.build")
local test_runner = require("config.spring_run.test_runner")

local nio = require("nio")

local M = {}

local STOPPED = 143

local compile = nio.wrap(function(root, file, callback)
  build.compile(root, vim.uri_from_fname(file), "test", { quiet = true }, callback)
end, 3)

-- a stopped build's javac may still be writing when the next one starts
local build_lock = nio.control.semaphore(1)

local function set_state(part, state)
  if part.node then
    part.node.state = state
  end
end

-- Builds one module; sets part.prepared, or part.code and part.output.
local function build_part(run, part, stopped)
  local info, problems
  build_lock.with(function()
    if stopped.is_set() then
      return
    end
    info, problems = compile(part.root, part.file)
    if info then
      vim.list_extend(run.source_roots, info.sourceRoots)
      vim.fn.writefile(info.sourceRoots, part.log_dir .. "/source-roots") -- for a restored run
      part.prepared, problems = test_runner.prepare(run.root, info, part.selectors, part.log_dir)
    end
  end)
  if problems and not part.prepared and not stopped.is_set() then
    part.output = part.log_dir .. "/build.log"
    vim.fn.writefile(problems, part.output)
    part.code, part.over = 3, true
  end
end

local function dap_config(part, env, cwd)
  local prepared = part.prepared
  return {
    type = "java",
    request = "launch",
    name = "Tests of " .. part.module,
    mainClass = prepared.main_class,
    classPaths = prepared.class_paths,
    args = prepared.args,
    javaExec = prepared.java:find("/") and prepared.java or nil,
    projectRoot = part.root,
    env = env,
    cwd = cwd,
  }
end

--- The strategy and stream of a neotest RunSpec for `run` (test_session.lua).
--- strategy_name: neotest's name of the strategy to run the JVMs with.
--- on_line(part, line): neotest results to report right away, or nil.
--- on_done(code): called before neotest asks for the results.
function M.new(run, strategy_name, on_line, on_done)
  local finished, stopped = nio.control.future(), nio.control.future()
  local live = nio.control.queue()
  local current, output_path

  local function test_part(part, spec, context)
    local env = vim.tbl_extend("force", part.env, spec.env or {})
    env = next(env) and env or nil -- an empty table would be a JSON list
    local cwd = spec.cwd or part.dir
    local closed = nio.control.future()
    local strategy = require("neotest.config").strategies[strategy_name] or {}
    if strategy_name == "dap" then
      strategy = vim.tbl_extend("force", dap_config(part, env, cwd), strategy)
      strategy.after = closed.set
    else
      closed.set()
    end
    current = require("neotest.client.strategies." .. strategy_name)({
      command = part.prepared.command,
      env = env,
      cwd = cwd,
      strategy = strategy,
    }, context)
    local lines = require("neotest.lib").files.split_lines(current.output_stream())
    nio.run(function()
      for chunk in lines do
        for _, line in ipairs(chunk) do
          local results = on_line(part, line)
          if results then
            live.put_nowait(results)
          end
        end
      end
    end)
    if stopped.is_set() then
      current.stop()
    end
    part.code = current.result()
    part.output = current.output()
    closed.wait() -- two debug sessions must not overlap
  end

  local function run_all(spec, context)
    nio.scheduler()
    run.building = true
    for _, part in ipairs(run.parts) do
      set_state(part, "running")
      -- a stopped build is abandoned, not cancelled: build.compile has no way
      -- to interrupt javac, and the task has to release the lock
      local built = nio.control.future()
      nio.run(function()
        build_part(run, part, stopped)
      end, function(ok, err)
        if ok then
          built.set()
        else
          built.set_error(err)
        end
      end)
      nio.first({ built.wait, stopped.wait })
      nio.scheduler()
      set_state(part, part.over and "failed" or "pending")
    end
    run.building = false
    for _, part in ipairs(run.parts) do
      if part.prepared and not stopped.is_set() then
        set_state(part, "running")
        test_part(part, spec, context)
        nio.scheduler()
        set_state(part, stopped.is_set() and "pending" or part.code == 0 and "passed" or "failed")
      end
      part.over = true
    end
  end

  local function finish(ok, err)
    if not ok then
      vim.notify("Test run failed: " .. tostring(err), vim.log.levels.ERROR)
    end
    local code, outputs = ok and 0 or 1, {}
    for _, part in ipairs(run.parts) do
      part.over = true
      code = math.max(code, part.code or 0)
      table.insert(outputs, part.output)
    end
    if stopped.is_set() and code == 0 then
      code = STOPPED
    end
    output_path = outputs[1]
    if #outputs ~= 1 then
      output_path = run.log_dir .. "/output.log"
      local file = assert(io.open(output_path, "w"))
      for _, path in ipairs(outputs) do
        file:write(table.concat(vim.fn.readfile(path, "b"), "\n"))
      end
      file:close()
    end
    run.stopped = stopped.is_set()
    on_done(code)
    require("config.spring_run.coverage").finished()
    finished.set(code)
  end

  return {
    strategy = function(spec, context)
      nio.run(function()
        run_all(spec, context)
      end, function(ok, err)
        vim.schedule(function()
          finish(ok, err)
        end)
      end)
      return {
        is_complete = finished.is_set,
        result = finished.wait,
        output = function()
          return output_path
        end,
        -- unused: `stream` below knows which module a line came from
        output_stream = function()
          return function() end
        end,
        stop = function()
          if not stopped.is_set() then
            stopped.set()
            if current and not current.is_complete() then
              current.stop()
            end
          end
        end,
        attach = function()
          if current then
            current.attach()
          end
        end,
      }
    end,
    stream = function()
      return function()
        return nio.first({
          function()
            finished.wait()
          end,
          live.get,
        })
      end
    end,
  }
end

return M
