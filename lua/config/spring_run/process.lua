-- What a tab of the Run window runs: the plain java process, or the same
-- launch under nvim-dap. Both report through
--   { on_lines(lines), on_exit(code, problem), on_restart() -> accepted }
-- and are handled as { stop() } plus, for a plain process, send() / prompt().

local store = require("config.spring_run.store")

local M = {}

-- Splits an argument string on whitespace; "double quotes" keep whitespace
-- and may start mid-argument (-Dtitle="a b").
function M.split_args(text)
  local args, arg, quoted = {}, nil, false
  for char in (text or ""):gmatch(".") do
    if char == '"' then
      quoted = not quoted
      arg = arg or ""
    elseif char:find("%s") and not quoted then
      table.insert(args, arg)
      arg = nil
    else
      arg = (arg or "") .. char
    end
  end
  table.insert(args, arg)
  return args
end

-- Builds the java command line for a config from its classpath info.
function M.command(config, info)
  local java = "java"
  if info.jdkHome and info.jdkHome ~= "" then
    java = info.jdkHome .. "/bin/java"
  end
  local cmd = { java }
  vim.list_extend(cmd, M.split_args(config.vmArgs))
  vim.list_extend(cmd, { "-cp", table.concat(info.classPaths, ":"), config.mainClass })
  return vim.list_extend(cmd, M.split_args(config.args))
end

-- Absolute; relative ones are meant from the project root.
function M.working_directory(root, config)
  local directory = config.workingDirectory or root
  if not directory:find("^[/~]") then
    directory = root .. "/" .. directory
  end
  return vim.fs.normalize(directory)
end

-- The variables to add to Neovim's own environment.
function M.env(root, config, quiet)
  -- the output is a pipe, so Spring Boot would turn its colors off
  local env = { SPRING_OUTPUT_ANSI_ENABLED = vim.env.SPRING_OUTPUT_ANSI_ENABLED or "always" }
  for key, value in pairs(store.env(root, config, quiet)) do
    env[key] = tostring(value)
  end
  if #(config.activeProfiles or {}) > 0 then
    env.SPRING_PROFILES_ACTIVE = table.concat(config.activeProfiles, ",")
  end
  return env
end

local function strip_ansi(text)
  return (text:gsub("\27%[[%d;?]*%a", ""))
end

-- Turns chunks split at newlines into whole lines, per stream.
local function line_reader(on_lines)
  local reader = { partial = {} }
  function reader.feed(stream, data)
    data[1] = (reader.partial[stream] or "") .. data[1]
    reader.partial[stream] = table.remove(data)
    on_lines(data)
  end
  function reader.flush()
    for _, rest in pairs(reader.partial) do
      if rest ~= "" then
        on_lines({ rest })
      end
    end
    reader.partial = {}
  end
  return reader
end

--- Starts java; nil when it cannot be executed.
function M.run(root, config, info, handlers)
  local reader = line_reader(handlers.on_lines)
  local function on_output(stream)
    return function(_, data)
      reader.feed(stream, data)
    end
  end
  local job = vim.fn.jobstart(M.command(config, info), {
    cwd = M.working_directory(root, config),
    env = M.env(root, config),
    on_stdout = on_output("stdout"),
    on_stderr = on_output("stderr"),
    on_exit = function(_, code)
      reader.flush()
      handlers.on_exit(code)
    end,
  })
  if job <= 0 then
    return nil
  end
  return {
    stop = function()
      vim.fn.jobstop(job)
    end,
    -- what the program printed without a newline, e.g. "Name: "
    prompt = function()
      return strip_ansi(reader.partial.stdout or "")
    end,
    send = function(text)
      vim.fn.chansend(job, { text, "" })
      reader.feed("stdout", { text, "" }) -- echo, like a terminal
    end,
  }
end

-- -- Debugging -------------------------------------------------------------

-- Launches by the `runWindow` id in their dap configuration. nvim-dap reuses
-- that configuration for "restart" / "run last", so those find their tab too.
local launches = {}

local function launch_of(session)
  local launch = launches[session.config.runWindow]
  return launch and launch.session == session and launch or nil
end

local function adopt(session)
  local launch = launches[session.config.runWindow]
  if not launch or launch.session or (launch.over and not launch.handlers.on_restart()) then
    return
  end
  launch.session, launch.over = session, false
  launch.code, launch.problem = nil, nil
  launch.reader = line_reader(launch.handlers.on_lines)
  session.on_close["spring-boot-run"] = vim.schedule_wrap(function()
    launch.session, launch.over = nil, true
    launch.reader.flush()
    launch.handlers.on_exit(launch.code, launch.problem)
  end)
end

local function listen(dap)
  local key = "spring-boot-run"
  dap.listeners.on_session[key] = function(_, session)
    if session then
      adopt(session)
    end
  end
  dap.listeners.before.event_output[key] = function(session, body)
    local launch = launch_of(session)
    if launch and body.category ~= "telemetry" then
      launch.reader.feed(body.category or "console", vim.split(body.output, "\n", { plain = true }))
      body.output = strip_ansi(body.output) -- the REPL gets it next and shows codes as text
    end
  end
  dap.listeners.before.event_exited[key] = function(session, body)
    local launch = launch_of(session)
    if launch then
      launch.code = body.exitCode
    end
  end
  dap.listeners.before.launch[key] = function(session, err)
    local launch = launch_of(session)
    if launch and err then
      launch.problem = tostring(err)
    end
  end
end

--- Launches under nvim-dap; nil when no session came up.
function M.debug(root, config, _, handlers)
  local dap = require("dap")
  listen(dap)
  local launch = { handlers = handlers }
  table.insert(launches, launch)
  local args = M.split_args(config.args)
  dap.run({
    type = "java",
    request = "launch",
    name = config.name,
    mainClass = config.mainClass,
    projectRoot = root,
    vmArgs = config.vmArgs ~= "" and config.vmArgs or nil,
    args = #args > 0 and args or nil,
    env = M.env(root, config),
    cwd = M.working_directory(root, config),
    runWindow = #launches,
    -- nvim-dap would take the filetype of the current window, and then show
    -- the source in the Run window when launched from there
  }, { new = true, filetype = "java" })
  if not launch.session then
    return nil
  end
  return {
    stop = function()
      local session = launch.session
      if not session then
        return
      end
      local function disconnect()
        if launch.session == session then
          session:disconnect({ terminateDebuggee = true })
        end
      end
      if launch.stopping == session then
        disconnect() -- asked twice: do not wait any longer
        return
      end
      launch.stopping = session
      -- not dap.terminate(), which hangs up before the JVM is gone: the port
      -- would still be taken, and dap-ui stays open without the exit events
      session:request("terminate", vim.empty_dict(), function() end)
      vim.defer_fn(disconnect, 8000)
    end,
  }
end

return M
