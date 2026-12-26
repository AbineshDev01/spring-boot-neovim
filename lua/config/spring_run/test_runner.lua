-- The java command that runs JUnit tests for the neotest adapter.
--
-- The JUnit Platform has no offline CLI runner in ~/.m2 (no
-- junit-platform-console-standalone), but every project's test classpath has
-- junit-platform-engine and Maven injects junit-platform-launcher when *it*
-- runs tests. We ship a tiny bootstrap class (test_bootstrap.lua) that is
-- compiled against the launcher jar from ~/.m2 — same platform version as the
-- project — and prints machine-readable results:
--
--   NEOTEST|<status>|<class binary name>|<method>(<types>)|<log file>|<detail>

local build = require("config.spring_run.build")

local nio = require("nio")

local M = {}

local BOOTSTRAP = require("config.spring_run.test_bootstrap")
local MAIN_CLASS = "JavaAnalyzerTestBootstrap"

-- Compares dotted version strings numerically: "1.11.4" > "1.9.3".
local function newer_version(a, b)
  local pa, pb = vim.split(a, ".", { plain = true }), vim.split(b, ".", { plain = true })
  for i = 1, math.max(#pa, #pb) do
    local na, nb = tonumber(pa[i]) or 0, tonumber(pb[i]) or 0
    if na ~= nb then
      return na > nb
    end
  end
  return false
end

-- The junit-platform-launcher jar to compile/run the bootstrap against:
-- prefer the launcher already on the test classpath (some projects declare
-- it for IDE launches), else the ~/.m2 copy matching the project's platform
-- version, else the highest ~/.m2 version.
function M.launcher_jar(test_classpaths)
  local engine_version
  for _, path in ipairs(test_classpaths or {}) do
    local v = path:match("junit%-platform%-engine%-(%d+%.%d+%.%d+)%.jar$")
    if v then
      engine_version = v
    end
    if path:match("junit%-platform%-launcher%-%d+%.%d+%.%d+%.jar$") then
      return path, "classpath"
    end
  end
  local base = vim.fn.expand("~/.m2/repository/org/junit/platform/junit-platform-launcher")
  local best
  for _, dir in ipairs(vim.fn.glob(base .. "/*", false, true)) do
    local v = dir:match("/(%d+%.%d+%.%d+)$")
    if v and vim.uv.fs_stat(dir .. "/junit-platform-launcher-" .. v .. ".jar") then
      if v == engine_version then
        return dir .. "/junit-platform-launcher-" .. v .. ".jar", "m2:" .. v
      end
      if not best or newer_version(v, best.version) then
        best = { version = v, path = dir .. "/junit-platform-launcher-" .. v .. ".jar" }
      end
    end
  end
  if best then
    return best.path, "m2:" .. best.version
  end
  return nil, nil
end

-- The junit-platform-engine/commons/apiguardian jars from the test classpath
-- (DiscoverySelectors lives in engine; the launcher's signatures reference
-- commons and apiguardian types, so compiling the bootstrap needs them too).
local function classpath_jar(test_classpaths, pattern)
  for _, path in ipairs(test_classpaths or {}) do
    if path:match(pattern) then
      return path
    end
  end
  return nil
end

local function exec(info, tool)
  if info.jdkHome and info.jdkHome ~= "" then
    return info.jdkHome .. "/bin/" .. tool
  end
  return tool
end

local system = nio.wrap(function(command, callback)
  vim.system(command, { text = true }, vim.schedule_wrap(callback))
end, 2)

-- Compiles the bootstrap into `dir`, once per launcher, JDK and version of its
-- source. Returns the class directory, or nil and javac's output.
local function ensure_bootstrap(dir, info, launcher, engine)
  local javac = exec(info, "javac")
  local classes = dir .. "/" .. vim.fn.sha256(BOOTSTRAP .. launcher .. javac):sub(1, 16)
  if vim.uv.fs_stat(classes) then
    return classes
  end
  local classpath = { launcher, engine }
  for _, pattern in ipairs({ "junit%-platform%-commons", "apiguardian%-api" }) do
    local jar = classpath_jar(info.classPaths, pattern .. "%-%d[%w.]*%.jar$")
    if jar then
      table.insert(classpath, jar)
    end
  end
  -- renamed when complete, so a killed javac leaves nothing half-done behind
  local work = classes .. "." .. vim.uv.hrtime()
  vim.fn.mkdir(work, "p")
  local source = work .. "/" .. MAIN_CLASS .. ".java"
  vim.fn.writefile(vim.split(BOOTSTRAP, "\n"), source)
  local result = system({ javac, "-encoding", "UTF-8", "-cp", table.concat(classpath, ":"), "-d", work, source })
  if result.code ~= 0 then
    vim.fn.delete(work, "rf")
    return nil, vim.split(vim.trim(result.stdout .. result.stderr), "\n")
  end
  vim.uv.fs_rename(work, classes)
  return classes
end

--- What running `selectors` (strings like "--select-class=demo.Foo" /
--- "--select-method=demo.Foo#bar") in a compiled module takes: { java,
--- main_class, class_paths, args, command }, or nil and lines saying what went
--- wrong. `info` is the scope="test" projectClasspath response. Async.
function M.prepare(root, info, selectors, log_dir)
  local launcher = M.launcher_jar(info.classPaths)
  local engine = classpath_jar(info.classPaths, "junit%-platform%-engine%-%d+%.%d+%.%d+%.jar$")
  if not launcher or not engine then
    return nil,
      {
        "junit-platform-launcher/engine jar not found"
          .. (
            launcher == nil and " in ~/.m2 (run the project's tests with Maven once so the jars are downloaded)" or ""
          ),
      }
  end
  local bootstrap, problems = ensure_bootstrap(root .. "/.java-analyzer/test/bootstrap", info, launcher, engine)
  if not bootstrap then
    return nil, problems
  end

  local class_paths = vim.list_extend({ bootstrap, launcher }, info.classPaths)
  local args = vim.list_extend(vim.deepcopy(selectors), { "--log-dir=" .. log_dir })
  -- all quoted: '#' starts a comment inside java @argfiles, and every method
  -- selector contains Class#method
  local argfile = log_dir .. "/run.args"
  vim.fn.writefile(
    vim.list_extend(
      { "-cp " .. build.quote_arg(table.concat(class_paths, ":")), MAIN_CLASS },
      vim.tbl_map(build.quote_arg, args)
    ),
    argfile
  )
  local java = exec(info, "java")
  return {
    java = java,
    main_class = MAIN_CLASS,
    class_paths = class_paths,
    args = args,
    command = vim.list_extend({ java }, vim.list_extend(require("config.spring_run.coverage").arguments(info), { "@" .. argfile })),
  }
end

return M
