-- gRPC calls through grpcurl, which is downloaded once after asking.

local exec = require("config.http.exec")

local M = {}

local VERSION = "1.9.4"
local ARCHIVES = { -- { file, SHA-256 }
  ["linux-x86_64"] = { "linux_x86_64.tar.gz", "97e13d58d2733a0e62cd2571d1d5f0c02823f0d25282f08bddedf1ad9c5d1736" },
  ["linux-arm64"] = { "linux_arm64.tar.gz", "ad66227d90631da5428b4a5ccf28d63846f0f15649d8b2367df044a59edbb617" },
  ["darwin-x86_64"] = { "osx_x86_64.tar.gz", "0c1b24a82097862027af6abe88f362db73e4846859a3ceda2dd466e4dc971a06" },
  ["darwin-arm64"] = { "osx_arm64.tar.gz", "e0df111350acf8ee38f453f4e97e0474cfe1a987ee0c368ebe5383e6a4bccf25" },
  ["windows-x86_64"] = { "windows_x86_64.zip", "412dbe98dc6f3fddfbdc15db061768495d3b4c6ee24de998c83c36f79857680d" },
  ["windows-arm64"] = { "windows_arm64.zip", "f42f6646bc259989cc8e8b7ecb3b987456ea24dd103361bcabb61534f2c77189" },
}

local CODES = {
  [0] = "OK", "Canceled", "Unknown", "InvalidArgument", "DeadlineExceeded", "NotFound", "AlreadyExists", "PermissionDenied",
  "ResourceExhausted", "FailedPrecondition", "Aborted", "OutOfRange", "Unimplemented", "Internal", "Unavailable", "DataLoss",
  "Unauthenticated",
}

local function platform()
  local uname = vim.uv.os_uname()
  local system = uname.sysname:lower()
  system = system:find("windows") and "windows" or system:find("mingw") and "windows" or system
  local machine = uname.machine:lower()
  machine = (machine == "aarch64" or machine == "arm64") and "arm64" or (machine == "x86_64" or machine == "amd64") and "x86_64" or machine
  return system .. "-" .. machine, system
end

-- `callback(path)`, or `callback(nil, problem)`.
local function ensure(callback)
  if vim.fn.executable("grpcurl") == 1 then
    return callback("grpcurl")
  end
  local name, system = platform()
  local dir = ("%s/grpcurl/%s"):format(vim.fn.stdpath("data"), VERSION)
  local program = dir .. (system == "windows" and "/grpcurl.exe" or "/grpcurl")
  if vim.uv.fs_stat(program) then
    return callback(program)
  end
  local archive = ARCHIVES[name]
  if not archive then
    return callback(nil, "gRPC needs grpcurl in the PATH")
  end
  if vim.fn.confirm(("gRPC needs grpcurl %s (about 10 MB from GitHub)."):format(VERSION), "&Download\n&Cancel", 2) ~= 1 then
    return callback(nil, "gRPC needs grpcurl")
  end
  vim.notify("Downloading grpcurl…")
  vim.fn.mkdir(dir, "p")
  local path = dir .. "/" .. archive[1]
  local url = ("https://github.com/fullstorydev/grpcurl/releases/download/v%s/grpcurl_%s_%s"):format(VERSION, VERSION, archive[1])
  vim.system({ "curl", "-fsSL", "-o", path, url }, {}, vim.schedule_wrap(function(result)
    if result.code ~= 0 or vim.fn.sha256(vim.fn.readblob(path)) ~= archive[2] then
      os.remove(path)
      return callback(nil, "Could not download grpcurl from " .. url)
    end
    vim.system({ "tar", "-xf", path, "-C", dir, vim.fs.basename(program) }, {}, vim.schedule_wrap(function(unpacked)
      os.remove(path)
      if unpacked.code ~= 0 then
        os.remove(program)
        return callback(nil, "Could not unpack grpcurl: " .. (unpacked.stderr or ""))
      end
      callback(program)
    end))
  end))
end

-- Arguments for the .proto files of the project around `dir`; servers without
-- reflection need them.
local function protos(dir)
  local root = vim.fs.root(dir, ".git") or vim.fs.root(dir, { "pom.xml", "build.gradle", "build.gradle.kts" }) or dir
  local arguments = {}
  local folders = vim.fs.find("proto", { path = root, type = "directory", limit = 50 })
  for _, folder in ipairs(folders) do
    if folder:find("/src/main/proto$") then
      vim.list_extend(arguments, { "-import-path", folder })
      for name, kind in vim.fs.dir(folder, { depth = 20 }) do
        if kind == "file" and name:find("%.proto$") then
          vim.list_extend(arguments, { "-proto", name })
        end
      end
    end
  end
  return arguments
end

--- The address, and "package.Service/Method" or nil, of a request.
function M.split(url)
  local address, method = url:gsub("^grpcs?://", ""):match("^([^/]+)/?(.*)$")
  return address, method ~= "" and method or nil
end

--- Like exec.run. Without a method the services of the server are listed.
function M.run(request, body, on_part, on_done)
  local response = { headers = {}, body = "", redirects = {} }
  local address, method = M.split(request.url)
  local running, cancelled, started

  local function fail(problem, code)
    response.error, response.code = problem, code
    on_done(response)
  end

  local function call(program, extra)
    local cmd, env = { program }, {}
    if not request.url:find("^grpcs://") then
      table.insert(cmd, "-plaintext")
    elseif exec.is_local(request.url) then
      table.insert(cmd, "-insecure") -- development certificates are self-signed
    elseif request.tls and request.tls.verifyHostCertificate == false then
      table.insert(cmd, "-insecure")
    end
    local tls = request.tls or {}
    if tls.clientCertificate and tls.clientCertificateKey then
      vim.list_extend(cmd, { "-cert", tls.clientCertificate, "-key", tls.clientCertificateKey })
    end
    -- it goes on trying that long, also when nothing listens there
    local patience = request.options["connection-timeout"] or exec.is_local(request.url) and "3" or "10"
    vim.list_extend(cmd, { "-connect-timeout", patience })
    -- others can read a command line, but not the environment
    if #request.headers > 0 then
      table.insert(cmd, "-expand-headers")
    end
    for i, pair in ipairs(request.headers) do
      if pair[1]:lower() ~= "content-type" then
        env["HTTP_CLIENT_VALUE_" .. i] = pair[2]
        vim.list_extend(cmd, { "-H", ("%s: ${HTTP_CLIENT_VALUE_%d}"):format(pair[1], i) })
      end
    end
    if vim.g.http_client_proxy and not exec.is_local(request.url) then
      env.HTTPS_PROXY = vim.g.http_client_proxy
    end
    vim.list_extend(cmd, extra)
    if method then
      vim.list_extend(cmd, { "-emit-defaults", "-d", "@", address, method })
    else
      vim.list_extend(cmd, { address, "list" })
    end
    started = vim.uv.hrtime()
    local parts, scheduled, over, quiet = {}, false, false, false
    local guard
    local function update()
      response.body = table.concat(parts)
      response.ms = (vim.uv.hrtime() - started) / 1e6
    end
    running = vim.system(cmd, {
      stdin = method and (body ~= "" and body or "{}") or nil,
      env = env,
      stdout = function(_, data)
        if data then
          if guard then
            guard.touch()
          end
          table.insert(parts, data)
          if not scheduled then
            scheduled = true
            vim.defer_fn(function()
              scheduled = false
              if not over and not cancelled then
                update()
                on_part(response)
              end
            end, 120)
          end
        end
      end,
    }, vim.schedule_wrap(function(result)
      over = true
      guard.stop()
      update()
      local problem = vim.trim(result.stderr or "")
      if cancelled then
        response.cancelled = true
        return fail("Cancelled")
      elseif quiet then
        return fail(("Nothing arrived for %s s (# @timeout)"):format(request.options.timeout))
      elseif #extra == 0 and problem:find("reflection API", 1, true) then
        local files = protos(request.dir)
        if #files > 0 then
          return call(program, files)
        end
        return fail("This server has no gRPC reflection, and the project has no .proto files in src/main/proto.\nWith one of them the call works.")
      end
      local name = problem:match("Code: (%w+)")
      if result.code ~= 0 and not name then
        return fail(problem, problem:find("^Failed to dial") and 7 or nil)
      end
      for code, known in pairs(CODES) do
        if known == (name or "OK") then
          response.status, response.reason = tostring(code), known
        end
      end
      response.status = response.status or "2"
      response.failed = name ~= nil
      if name then
        response.body = vim.trim(response.body .. "\n" .. (problem:gsub("^ERROR:%s*", "")))
      end
      on_done(response)
    end))
    guard = require("config.http.async").watchdog(request.options.timeout, function()
      quiet = true
      running:kill("sigterm")
    end)
  end

  ensure(function(program, problem)
    if cancelled then
      response.cancelled = true
      return fail("Cancelled")
    elseif not program then
      return fail(problem)
    end
    call(program, {})
  end)
  return function()
    cancelled = true
    if running then
      running:kill("sigterm")
    end
  end
end

return M
