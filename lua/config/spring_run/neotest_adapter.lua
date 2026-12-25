-- neotest adapter for Maven JUnit projects, backed by java-analyzer.
--
-- Positions come from the server (test_positions.lua); running builds the
-- modules with build.compile and starts JUnit in a JVM of its own, plain or
-- under nvim-dap (test_process.lua). Test runs inherit the environment
-- variables and active profiles of the module's stored run configuration,
-- IntelliJ-style.
--
-- Registered as a neotest adapter from the spring-boot-run plugin spec; the
-- standard LazyVim test keymaps apply (<leader>tr, tt, tT, td, tS, to).

local lsp = require("config.spring_run.lsp")
local positions = require("config.spring_run.test_positions")
local process = require("config.spring_run.test_process")
local session = require("config.spring_run.test_session")
local store = require("config.spring_run.store")
local test_console = require("config.spring_run.test_console")

local nio = require("nio")

local M = { name = "java-analyzer" }

-- -- Interface: root / is_test_file / filter_dir --------------------------

M.root = function(dir)
  return lsp.project_root(dir)
end

M.is_test_file = function(file_path)
  return file_path:match("%.java$") ~= nil and file_path:match("/src/test/java/") ~= nil
end

M.filter_dir = function(name)
  return name ~= "target" and name ~= ".git" and name ~= "node_modules"
end

M.discover_positions = positions.discover

-- -- Bootstrap output -> neotest results ----------------------------------

local RANK = { skipped = 1, passed = 2, failed = 3 }

local function worse(a, b)
  return RANK[a] > RANK[b]
end

-- Records one NEOTEST line (format: test_runner.lua) in `results`. A position
-- can report several times, as a parameterized or overloaded method: the worst
-- outcome counts, with its log. Returns the position's id, and whether the line
-- was a result at all.
local function record(results, part, line)
  local status, class, method, log, detail = line:match("^NEOTEST|(%l+)|([^|]+)|([^|]+)|([^|]*)|(.*)$")
  local pos = status and part.positions[class .. "|" .. method:match("^[^(]+")]
  if not pos then
    return nil, status ~= nil
  end
  if not results[pos.id] or worse(status, results[pos.id].status) then
    results[pos.id] = {
      status = status,
      output = log ~= "" and (part.log_dir .. "/" .. log) or nil,
      errors = status == "failed"
          and {
            { message = detail ~= "" and detail or "test failed — see output with <leader>to", line = pos.range[1] },
          }
        or nil,
    }
  end
  return pos.id, true
end

-- -- Interface: build_spec ------------------------------------------------

-- What the test console calls this run, IntelliJ-style: Class.method, Class
-- or the directory.
local function run_label(pos)
  local class = pos.class and pos.class:match("([^.]+)$")
  if pos.type == "test" then
    return class .. "." .. pos.method
  end
  return class or (pos.name:gsub("%.java$", ""))
end

local function test_env(part)
  local config = store.for_tests(store.load(part.root), part.module)
  if not config then
    return {}
  end
  local env = vim.tbl_map(tostring, store.env(part.root, config))
  if #config.activeProfiles > 0 then
    env.SPRING_PROFILES_ACTIVE = table.concat(config.activeProfiles, ",")
  end
  return env
end

M.build_spec = function(args)
  nio.scheduler()
  local pos = args.tree:data()
  local parts, partial = positions.parts(args.tree, args.extra_args)
  if #parts == 0 then
    -- let neotest break the tree down instead of erroring — e.g.
    -- src/test/java helpers with a main() but no tests
    if pos.type ~= "dir" then
      vim.notify("java-analyzer: no tests in " .. pos.path, vim.log.levels.INFO)
    end
    return nil
  end
  for _, part in ipairs(parts) do
    part.root = lsp.project_root(part.file)
    part.env = test_env(part)
  end

  local root = lsp.project_root(pos.path)
  local run = test_console.begin({
    root = root,
    label = run_label(pos),
    pos_id = pos.id,
    log_dir = session.prepare_logs(root, parts),
    parts = parts,
  })
  -- so the summary, signs and diagnostics update per test instead of only when
  -- the run finishes
  local reported = {}
  local running = process.new(run, args.strategy, function(part, line)
    local id = record(reported, part, line)
    return id and { [id] = reported[id] }
  end, function(code)
    test_console.finish(run, code)
  end)
  return {
    strategy = running.strategy,
    stream = running.stream,
    context = { run = run, partial = partial },
  }
end

-- -- Interface: results ---------------------------------------------------

-- pos id -> last result, so that rerunning only the failed tests keeps the
-- results of the others
local last_results = {}

local function read_lines(path)
  return path and vim.fn.filereadable(path) == 1 and vim.fn.readfile(path) or {}
end

-- Adds the results of one module. Returns what to report for its tests that
-- have none.
local function part_results(results, part)
  local log = part.log_dir .. "/console.log"
  local lines = read_lines(vim.uv.fs_stat(log) and log or part.output)
  local ran, problem = false, nil
  for _, line in ipairs(lines) do
    local _, is_result = record(results, part, line)
    ran = ran or is_result
    if line:match("^NEOTEST|CONTAINER%-FAILED") or line:match("^NEOTEST|ERROR") then
      problem = line
    end
  end
  if ran then
    local message = "no result reported for this test"
    return { status = "failed", short = message, errors = { { message = message } } }
  end
  -- no `errors`: neotest would replace javac's quickfix list with them
  local short = problem or ("test run produced no results (exit code " .. (part.code or "none") .. ")")
  return { status = "failed", short = short }
end

M.results = function(spec, result, tree)
  nio.scheduler()
  local run = spec.context.run
  local results, missing = {}, {}
  for _, part in ipairs(run.parts) do
    local missed = part_results(results, part)
    for _, pos in pairs(part.positions) do
      missing[pos.id] = missed
    end
    if part.code == 3 and #require("config.spring_run.build").parse_errors(read_lines(part.output)) > 0 then
      vim.cmd("copen") -- the build filled it
    end
  end

  -- every test position needs a result; then parents aggregate their
  -- children (iter_nodes is pre-order, so reversed it is post-order)
  local nodes = {}
  for _, node in tree:iter_nodes() do
    table.insert(nodes, node)
  end
  for i = #nodes, 1, -1 do
    local node = nodes[i]
    local p = node:data()
    if p.type ~= "test" then
      local status = "skipped"
      for _, child in ipairs(node:children()) do
        local r = results[child:data().id]
        if r and worse(r.status, status) then
          status = r.status
        end
      end
      results[p.id] = { status = status }
    elseif not results[p.id] and (spec.context.partial or run.stopped) then
      -- not part of this run: keep what we know
      results[p.id] = last_results[p.id] or { status = "skipped" }
    elseif not results[p.id] then
      results[p.id] = vim.deepcopy(missing[p.id])
      for _, item in ipairs(results[p.id].errors or {}) do
        item.line = p.range[1]
      end
    end
    local entry = results[p.id]
    if not (entry.output and vim.uv.fs_stat(entry.output)) then
      entry.output = result.output
    end
  end
  for id, entry in pairs(results) do
    last_results[id] = entry
  end
  return results
end

return M
