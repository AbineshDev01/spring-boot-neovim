-- Prompts for run configurations. Everything that asks something has to run
-- inside a coroutine and returns nil when cancelled.

local lsp = require("config.spring_run.lsp")

local M = {}

-- Waits for what `ask(callback)` calls back with, which may be right away.
local function await(ask)
  local co, answered, answer = coroutine.running(), false, nil
  ask(function(value)
    if coroutine.running() == co then
      answered, answer = true, value
      return
    end
    local ok, problem = coroutine.resume(co, value)
    if not ok then
      error(debug.traceback(co, problem), 0) -- it would be lost otherwise
    end
  end)
  if answered then
    return answer
  end
  return coroutine.yield()
end

function M.select(items, opts)
  return await(function(callback)
    vim.ui.select(items, opts, callback)
  end)
end

function M.input(opts)
  return await(function(callback)
    vim.ui.input(opts, callback)
  end)
end

--- The discovered Spring Boot main classes of the project at `root`.
function M.main_classes(root)
  local err, result = lsp.await("java-analyzer/springBootMainClasses", {}, root)
  return (not err and result and result.mainClasses) or {}
end

--- Lets the user pick a main class.
function M.main_class(root)
  local entries = M.main_classes(root)
  if #entries == 0 then
    vim.notify("No Spring Boot main classes found (modules depending on spring-boot)", vim.log.levels.WARN)
    return nil
  elseif #entries == 1 then
    return entries[1]
  end
  return M.select(entries, {
    prompt = "Main class:",
    format_item = function(entry)
      return string.format("%s (%s)", entry.mainClass, entry.module)
    end,
  })
end

-- Profile names from application-*.yml / .yaml / .properties next to the main class.
local function discover_profiles(main_entry)
  local module_root = main_entry.file:gsub("file://", ""):gsub("/src/main/java/.*", "")
  local profiles, seen = {}, {}
  for _, pattern in ipairs({ "application-*.yml", "application-*.yaml", "application-*.properties" }) do
    local found = vim.fn.globpath(module_root .. "/src/main/resources", pattern, false, true)
    for _, file in ipairs(found) do
      local profile = vim.fn.fnamemodify(file, ":t"):match("^application%-(.+)%.%a+$")
      if profile and not seen[profile] then
        seen[profile] = true
        table.insert(profiles, profile)
      end
    end
  end
  table.sort(profiles)
  return profiles
end

--- Lets the user toggle profiles; returns the new list. Known ones come from
--- the resources of the module that has `main_class`.
function M.profiles(active, root, main_class)
  active = vim.list_slice(active)
  local known = {}
  for _, entry in ipairs(M.main_classes(root)) do
    if entry.mainClass == main_class then
      known = discover_profiles(entry)
    end
  end
  while true do
    local choices = { "✓ Done", "＋ Enter manually…" }
    for _, profile in ipairs(active) do
      table.insert(choices, "－ " .. profile)
    end
    for _, profile in ipairs(known) do
      if not vim.tbl_contains(active, profile) then
        table.insert(choices, profile)
      end
    end
    local prompt = "Active profiles"
    if #active > 0 then
      prompt = prompt .. " (selected: " .. table.concat(active, ", ") .. ")"
    end
    local choice = M.select(choices, { prompt = prompt })
    if not choice or choice == "✓ Done" then
      return active
    elseif choice == "＋ Enter manually…" then
      local manual = M.input({ prompt = "Profile name: " })
      if manual and manual:match("%S") and not vim.tbl_contains(active, manual) then
        table.insert(active, manual)
      end
    elseif vim.startswith(choice, "－ ") then
      active = vim.tbl_filter(function(profile)
        return "－ " .. profile ~= choice
      end, active)
    else
      table.insert(active, choice)
    end
  end
end

-- Parses one or more KEY=VALUE pairs, separated by commas or semicolons:
-- "A=1,B=2;C=3" -> { A = "1", B = "2", C = "3" }. A separator only starts a
-- new pair when another KEY= follows it, so values containing commas or
-- semicolons ("MSG=hello, world") stay whole.
-- Returns nil when a segment is not a KEY=VALUE pair.
function M.parse_env_pairs(text)
  if not text or not text:match("%S") then
    return {}
  end
  local parsed = {}
  local i = 1
  while i <= #text do
    local key = text:match("^%s*([%w_][%w_.%-]*)%s*=", i)
    if not key then
      return nil
    end
    i = select(2, text:find("^%s*([%w_][%w_.%-]*)%s*=", i)) + 1
    -- the value runs to the end of the text, or to the separator (`,` or
    -- `;`) that starts the next pair
    local value_end, next_start = #text, #text + 1
    local j = i
    while j <= #text do
      local sep = text:find("[,;]", j)
      if not sep then
        break
      end
      local rest = text:sub(sep + 1)
      if rest == "" or rest:match("^%s*[%w_][%w_.%-]*%s*=") then
        value_end = sep - 1
        next_start = sep + 1
        break
      end
      j = sep + 1
    end
    local value = text:sub(i, value_end)
    parsed[key] = value:gsub("^%s+", ""):gsub("%s+$", "")
    i = next_start
  end
  return parsed
end

return M
