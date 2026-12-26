-- Compiling the module's sources before a run, with javac.
--
-- The classpath, output directories, source roots, JDK and encoding all come
-- from the server's java-analyzer/projectClasspath response — the same numbers
-- the debugger uses. The file list is written into an @argfile so the command
-- line never gets too long, and paths with spaces survive the quoting.
--
-- A module compiles as a whole into a scratch directory and only a successful
-- compile replaces the classes in its output directory. What went into it is
-- recorded under <root>/.java-analyzer/build, to skip javac when nothing
-- changed.

local M = {}

local function javac_exec(info)
  if info.jdkHome and info.jdkHome ~= "" then
    return info.jdkHome .. "/bin/javac"
  end
  return "javac"
end

-- Quotes one argfile token so paths with spaces survive.
local function quote_arg(arg)
  return '"' .. arg:gsub([[\]], [[\\]]):gsub('"', [[\"]]) .. '"'
end

M.quote_arg = quote_arg

-- All .java files under the given roots, sorted for reproducible argfiles.
local function source_files(roots)
  local files = {}
  for _, root in ipairs(roots or {}) do
    local found = vim.fn.globpath(root, "**/*.java", false, true)
    for _, file in ipairs(found) do
      table.insert(files, file)
    end
  end
  table.sort(files)
  return files
end

-- JDK 23+ stopped running annotation processors found on the class path
-- (Lombok!), which breaks compilation of Lombok projects; `-proc:full`
-- restores the old behavior. Older javac rejects the flag, so ask the version
-- once per compiler and remember it.
local proc_full_cache = {}
local function wants_proc_full(javac)
  if proc_full_cache[javac] == nil then
    local major
    local ok, result = pcall(function()
      return vim.system({ javac, "-version" }, { text = true }):wait()
    end)
    if ok and result then
      major = (result.stdout .. " " .. (result.stderr or "")):match("javac (%d+)")
    end
    proc_full_cache[javac] = major ~= nil and tonumber(major) >= 23 or false
  end
  return proc_full_cache[javac]
end

-- Copies the resources belonging to `roots` (src/main/java -> its sibling
-- src/main/resources) into `output_dir` when they changed, like Maven's
-- process-resources. Maven also fills in @placeholders@ in application*
-- files, which we cannot: such a file keeps the copy Maven made, if any.
-- Returns two sets of names: all resources found, and the ones copied now.
function M.copy_resources(roots, output_dir)
  local present, copied = {}, {}
  for _, root in ipairs(roots or {}) do
    -- a directory that does not exist (generated sources) iterates as empty
    local base = vim.fs.dirname(vim.fs.normalize(root)) .. "/resources"
    for name, kind in vim.fs.dir(base, { depth = math.huge }) do
      local from, to = base .. "/" .. name, output_dir .. "/" .. name
      local source, target = vim.uv.fs_stat(from), vim.uv.fs_stat(to)
      if kind ~= "directory" and source and source.type == "file" then
        present[name] = true
        local changed = not target or target.size ~= source.size or target.mtime.sec < source.mtime.sec
        if changed and target and vim.fs.basename(name):find("^application") then
          local file = io.open(from, "r")
          local text = file and file:read("*a") or ""
          if file then
            file:close()
          end
          changed = not text:find("@[%w_][%w_.%-]*@")
        end
        if changed then
          vim.fn.mkdir(vim.fs.dirname(to), "p")
          copied[name] = vim.uv.fs_copyfile(from, to)
        end
      end
    end
  end
  return present, copied
end

-- Parses javac diagnostics into quickfix entries.
--   /path/File.java:12: error: cannot find symbol
function M.parse_errors(lines)
  local items = {}
  for _, line in ipairs(lines) do
    local file, lnum, kind, msg = line:match("^(.-):(%d+): (%a+): (.*)$")
    if file and lnum then
      table.insert(items, {
        filename = file,
        lnum = tonumber(lnum) or 1,
        col = 1,
        text = kind .. ": " .. msg,
        type = kind == "error" and "E" or "W",
      })
    elseif line:match("^error: ") or line:match("^warning: ") then
      table.insert(items, { lnum = 1, col = 1, text = line, type = "E" })
    end
  end
  return items
end

-- The javac argument list (as argfile lines) for compiling `roots` into
-- `output_dir`; `info` is a projectClasspath response. The test runner builds
-- the same argfiles for test compiles. Also returns the source files.
function M.build_args(info, roots, output_dir)
  local files = source_files(roots or {})
  if #files == 0 then
    return nil
  end
  -- Spring reads the names of parameters; its Maven parent sets this too
  local args = { "-parameters" }
  if wants_proc_full(javac_exec(info)) then
    -- run annotation processors from the class path (Lombok & friends)
    table.insert(args, "-proc:full")
  end
  if info.encoding and info.encoding ~= "" then
    table.insert(args, "-encoding " .. quote_arg(info.encoding))
  end
  if info.languageLevel then
    table.insert(args, "--release " .. info.languageLevel)
  end
  table.insert(args, "-classpath " .. quote_arg(table.concat(info.classPaths or {}, ":")))
  table.insert(args, "-d " .. quote_arg(output_dir))
  for _, file in ipairs(files) do
    table.insert(args, quote_arg(file))
  end
  return args, files
end

-- Changes whenever the file does; "-" when there is none.
local function file_key(path)
  local stat = vim.uv.fs_stat(path)
  return stat and string.format("%d:%d.%d", stat.size, stat.mtime.sec, stat.mtime.nsec) or "-"
end

local function class_files(dir)
  local names = {}
  for name in vim.fs.dir(dir, { depth = math.huge }) do
    if name:find("%.class$") then
      table.insert(names, name)
    end
  end
  table.sort(names)
  return names
end

-- Notices any change to the classes in `dir`, e.g. by a Maven build.
local function classes_key(dir)
  local keys = {}
  for _, name in ipairs(class_files(dir)) do
    table.insert(keys, name .. " " .. file_key(dir .. "/" .. name))
  end
  return vim.fn.sha256(table.concat(keys, "\n"))
end

-- The classes in `dir` that came from a .java file, and whether there are
-- others (Kotlin, Groovy...), which javac cannot bring back.
local function java_classes(dir)
  local names, others = {}, false
  for _, name in ipairs(class_files(dir)) do
    local file = io.open(dir .. "/" .. name, "rb")
    local bytes = file and file:read("*a") or ""
    if file then
      file:close()
    end
    -- the SourceFile attribute: a UTF-8 constant (tag 1, two length bytes)
    if bytes:find("\1%z.[%w_$\128-\255-]+%.java") then
      table.insert(names, name)
    else
      others = true
    end
  end
  return names, others
end

-- Everything that decides what javac produces, as one hash.
local function inputs_key(info, args_text, files)
  local keys = { args_text, info.jdkHome or "", tostring(info.jdkVersion) }
  for _, file in ipairs(files) do
    table.insert(keys, file_key(file))
  end
  -- class directories cover the modules compiled before this one
  for _, path in ipairs(info.classPaths) do
    table.insert(keys, vim.fn.isdirectory(path) == 1 and classes_key(path) or file_key(path))
  end
  for _, root in ipairs(info.sourceRoots) do
    for _, config in ipairs(vim.fs.find("lombok.config", { path = root, upward = true, limit = math.huge })) do
      table.insert(keys, config .. " " .. file_key(config))
    end
  end
  return vim.fn.sha256(table.concat(keys, "\n"))
end

local function same_content(a, b)
  local one, other = vim.uv.fs_stat(a), vim.uv.fs_stat(b)
  if not one or not other or one.size ~= other.size then
    return false
  end
  local first, second = assert(io.open(a, "rb")), assert(io.open(b, "rb"))
  local same = first:read("*a") == second:read("*a")
  first:close()
  second:close()
  return same
end

-- Moves a finished compile from `scratch` to `output_dir`. Classes of deleted
-- sources go away, unless `keep_others`. Returns an error message on failure.
local function publish(scratch, output_dir, keep_others)
  for name, kind in vim.fs.dir(scratch, { depth = math.huge }) do
    if kind ~= "directory" then
      local to = output_dir .. "/" .. name
      vim.fn.mkdir(vim.fs.dirname(to), "p")
      -- DevTools and the debugger reload the classes whose files are new
      local ok, err = same_content(scratch .. "/" .. name, to), nil
      if not ok then
        ok, err = vim.uv.fs_copyfile(scratch .. "/" .. name, to)
      end
      if not ok then
        return "Could not write " .. to .. ": " .. err
      end
    end
  end
  for _, name in ipairs(keep_others and {} or java_classes(output_dir)) do
    if not vim.uv.fs_stat(scratch .. "/" .. name) then
      vim.uv.fs_unlink(output_dir .. "/" .. name)
    end
  end
end

-- Copies the resources and removes those we copied earlier whose source is
-- gone. `ours` maps the names we copied to their file_key back then: a file
-- somebody else wrote since is not ours anymore.
local function sync_resources(roots, output_dir, ours)
  local present, copied = M.copy_resources(roots, output_dir)
  for name in pairs(copied) do
    ours[name] = file_key(output_dir .. "/" .. name)
  end
  for name, key in pairs(ours) do
    if not present[name] then
      if file_key(output_dir .. "/" .. name) == key then
        vim.uv.fs_unlink(output_dir .. "/" .. name)
      end
      ours[name] = nil
    end
  end
end

local function report_failure(info, output, quiet)
  local items = M.parse_errors(output)
  if #items > 0 then
    vim.fn.setqflist({}, " ", { title = "javac (" .. (info.module or "?") .. ")", items = items })
    if not quiet then
      vim.cmd("copen")
      vim.notify("Build failed: " .. #items .. " problem(s)", vim.log.levels.ERROR)
    end
  elseif not quiet then
    for _, line in ipairs(output) do
      vim.notify("javac: " .. line, vim.log.levels.ERROR)
    end
  end
end

-- Compiles `info.sourceRoots` into `output_dir` unless that is up to date, and
-- calls `on_done(ok, output_lines)`. Errors land in the quickfix list, which
-- opens unless `quiet` (the caller shows the output itself). `shared`: the
-- directory also holds classes of other source roots.
local function build(root, info, output_dir, shared, quiet, on_done)
  local build_dir = root .. "/.java-analyzer/build"
  vim.fn.mkdir(build_dir, "p")
  -- two modules can have the same name
  local tag = vim.fn.substitute(info.module or "module", "[^%w%-_.]", "_", "g")
    .. "-"
    .. vim.fn.sha256(output_dir):sub(1, 8)
  local state_file = build_dir .. "/" .. tag .. ".json"
  local read, state = pcall(function()
    return vim.json.decode(table.concat(vim.fn.readfile(state_file), "\n"))
  end)
  if not read or type(state) ~= "table" then
    state = {}
  end

  local function finish()
    vim.fn.mkdir(output_dir, "p")
    state.resources = state.resources or {}
    sync_resources(info.sourceRoots, output_dir, state.resources)
    state.classes = classes_key(output_dir)
    vim.fn.writefile({ vim.json.encode(state) }, state_file)
    on_done(true)
  end

  -- Without its own old classes on the class path, a source using a deleted
  -- class fails to compile. Kotlin classes next to them are still needed.
  local _, others = java_classes(output_dir)
  if not shared and not others then
    info = vim.tbl_extend("force", info, {
      classPaths = vim.tbl_filter(function(path)
        return path ~= output_dir
      end, info.classPaths),
    })
  end
  local scratch = vim.fn.tempname()
  local args, files = M.build_args(info, info.sourceRoots, scratch .. "/classes")
  if not args then
    -- no sources (left): only clean up what an earlier compile put there
    if state.inputs and not shared then
      publish(scratch, output_dir)
    end
    state.inputs = nil
    finish()
    return
  end
  -- processors would otherwise write generated sources next to the classes
  table.insert(args, 1, "-s " .. quote_arg(scratch .. "/sources"))
  local inputs = inputs_key(info, table.concat(args, "\n"):gsub(vim.pesc(scratch), ""), files)
  if state.inputs == inputs and state.classes == classes_key(output_dir) then
    finish()
    return
  end

  vim.fn.mkdir(scratch .. "/classes", "p")
  vim.fn.mkdir(scratch .. "/sources", "p")
  -- in scratch too: a concurrent compile of this module must not overwrite it
  -- before javac has read it
  local argfile = scratch .. "/" .. tag .. ".args"
  vim.fn.writefile(args, argfile)
  if not quiet then
    vim.notify(string.format("Compiling %d files (module %s)...", #files, info.module or "?"), vim.log.levels.INFO)
  end
  local function done(result)
    local output = vim.split(result.stdout .. "\n" .. result.stderr, "\n", { trimempty = true })
    local failure = result.code == 0 and publish(scratch .. "/classes", output_dir, shared)
    vim.fn.delete(scratch, "rf")
    if result.code == 0 and not failure then
      state.inputs = inputs
      finish()
      return
    end
    if failure then
      table.insert(output, failure)
    end
    report_failure(info, output, quiet)
    on_done(false, output)
  end
  local started = pcall(vim.system, { javac_exec(info), "@" .. argfile }, { text = true }, vim.schedule_wrap(done))
  if not started then
    done({ code = -1, stdout = "", stderr = "Could not start javac (" .. javac_exec(info) .. ")" })
  end
end

local function compile(root, uri, scope, opts, on_done)
  local lsp = require("config.spring_run.lsp")
  local quiet = opts and opts.quiet
  local main_infos = {}

  local function run(steps, index)
    local step = steps[index]
    -- asked anew for each step: the server leaves out class directories that
    -- did not exist before the previous steps
    lsp.classpath(step.uri, function(info)
      local output_dir = info and info.outputDirs[1]
      if not output_dir then
        on_done(nil, { "java-analyzer has no " .. (info and "output directory" or "classpath") .. " for " .. step.uri })
        return
      end
      for key, value in pairs(info) do
        if value == vim.NIL then
          info[key] = nil -- no encoding, JDK... known
        end
      end
      for i = #info.outputDirs, 1, -1 do
        if not vim.tbl_contains(info.classPaths, info.outputDirs[i]) then
          table.insert(info.classPaths, 1, info.outputDirs[i])
        end
      end
      local part, shared = info, false
      if step.scope == "test" then
        -- its main sources were an earlier step
        local main = main_infos[info.projectRoot]
        part = vim.tbl_extend("force", info, {
          sourceRoots = vim.tbl_filter(function(source_root)
            return not vim.tbl_contains(main.sourceRoots, source_root)
          end, info.sourceRoots),
        })
        shared = vim.tbl_contains(main.outputDirs, output_dir)
      else
        main_infos[info.projectRoot] = info
      end
      build(root, part, output_dir, shared, quiet, function(ok, output)
        if not ok then
          on_done(nil, output)
        elseif steps[index + 1] then
          run(steps, index + 1)
        else
          on_done(info)
        end
      end)
    end, step.scope, root)
  end

  lsp.classpath(uri, function(info)
    if not info then
      on_done(nil, { "java-analyzer has no classpath for " .. uri })
      return
    end
    local steps = {}
    for _, step in ipairs(info.buildOrder or {}) do
      table.insert(steps, { uri = vim.uri_from_fname(step.projectRoot), scope = step.scope })
    end
    if #steps == 0 then -- a server without buildOrder
      steps = { { uri = uri, scope = "runtime" }, scope == "test" and { uri = uri, scope = "test" } or nil }
    end
    run(steps, 1)
  end, scope, root)
end

local queue, active = {}, nil

local function next_compile()
  local job = not active and table.remove(queue, 1)
  if not job then
    return
  end
  active = job
  local function finish(...)
    if active == job then
      active = nil
      vim.schedule(next_compile)
      job.on_done(...)
    end
  end
  -- a server that dies takes its pending answers with it
  vim.defer_fn(function()
    finish(nil, { "The build did not finish within 10 minutes" })
  end, 600000)
  compile(job.root, job.uri, job.scope, job.opts, finish)
end

-- Compiles everything needed to run (`scope` "runtime") or test ("test") the
-- module containing `uri`, workspace modules it depends on included.
-- `on_done(info)` with its projectClasspath response, or `on_done(nil, lines)`
-- with what went wrong. opts: { quiet }. One at a time:
-- a build must not replace classes another one's javac is reading.
function M.compile(root, uri, scope, opts, on_done)
  table.insert(queue, { root = root, uri = uri, scope = scope, opts = opts, on_done = on_done })
  next_compile()
end

return M
