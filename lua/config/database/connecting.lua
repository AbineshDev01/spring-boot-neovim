-- What it takes to connect a data source: its settings with everything filled
-- in, and what to say when it did not work.

local sources = require("config.database.sources")
local types = require("config.database.types")

local M = {}

-- Takes user and password out of a url that is not JDBC; there they win over
-- the ones configured separately, as they do for Spring.
local function split_credentials(options)
  local scheme, credentials, rest = options.url:match("^(%a[%w+]*://)([^/]*)@(.*)$")
  if not scheme then
    return
  end
  local user, password = credentials:match("^([^:]*):(.*)$")
  if not user and scheme:find("^redis") then
    password = credentials
  end
  options.url = scheme .. rest
  options.encoded_password = password
  options.user = vim.uri_decode(user or not password and credentials or "")
  options.user = options.user ~= "" and options.user or nil
  options.password = password and vim.uri_decode(password)
end

--- Fills in the placeholders of a source and asks for what is missing. Returns
--- the connect options, or nil and why not ("" when the user cancelled).
function M.options(ctx, source)
  if source.unlinked then
    return nil, ("%s: %s is not in the project's configuration"):format(source.name, source.link.prefix)
  elseif not source.url then
    return nil, source.name .. " has no url yet, e in the database window edits it"
  end
  for _, field in ipairs({ "url", "user" }) do
    if source.missing[field] then
      local text = "%s: %s is not set (used in its %s). e in the database window asks for it"
      return nil, text:format(source.name, source.missing[field], field)
    end
  end
  local options = { cwd = source.cwd, driver = source.driver, url = source.url, user = source.user }
  if sources.in_memory(options.url) then
    return nil,
      ("%s is an in-memory database: it only exists inside the running application, and connecting from here "):format(
        source.name
      ) .. "would show a new, empty one. Use a file (jdbc:h2:file:./data/app) or H2's TCP server to look into it."
  end
  local file = sources.missing_file(options.url, source.cwd)
  if file and vim.fn.confirm(file .. " does not exist. Create an empty database?", "&Create\n&Cancel", 2) ~= 1 then
    return nil, ""
  end
  options.password = source.password
  if not types.of(options.url).sql then
    split_credentials(options)
  end
  local asks = source.ask_password or ctx.ask[source.name] or source.missing.password
  if asks and not options.encoded_password then
    options.password = ctx.passwords[source.name]
    if not options.password then
      local prompt = ("Password of %s for %s: "):format(options.user or "the default user", source.name)
      local typed = vim.fn.inputsecret({ prompt = prompt, cancelreturn = vim.NIL })
      if typed == vim.NIL then
        return nil, ""
      end
      options.password = typed
    end
    ctx.passwords[source.name] = options.password
  end
  options.read_only = source.read_only or sources.is_production(source)
  return options
end

--- What to tell the user when connecting failed: without secrets.
function M.error(source, options, message)
  for _, secret in ipairs({ source.url, options.url, options.password or "", options.encoded_password or "" }) do
    if secret ~= "" then
      message = message:gsub(vim.pesc(secret), function()
        return (secret == options.url or secret == source.url) and sources.shown_url(secret) or "***"
      end)
    end
  end
  message = message:gsub("; SQL statement:.*$", "")
  if message:find("already in use", 1, true) then
    message = message .. "\nThe application has the file open. Adding ;AUTO_SERVER=TRUE to its url lets both in."
  end
  return ("Cannot connect to %s: %s"):format(source.name, message)
end

return M
