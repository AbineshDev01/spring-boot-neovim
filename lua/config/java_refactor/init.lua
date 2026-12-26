-- "Refactor this": the refactorings java-analyzer can do at the cursor, each
-- with a form where it needs one, and always with a preview.

local dialog = require("config.java_refactor.dialog")
local lsp = require("config.spring_run.lsp")
local preview = require("config.java_refactor.preview")
local prompts = require("config.spring_run.prompts")

local M = {}

local PREFIX = "java-analyzer/"
local ns = vim.api.nvim_create_namespace("java-refactor-position")

-- The place the menu was opened at, also after the text around it changed.
local function position(ctx)
  local row, col = unpack(vim.api.nvim_buf_get_extmark_by_id(ctx.buf, ns, ctx.mark, {}))
  local params = vim.deepcopy(ctx.position)
  if row then
    local line = vim.api.nvim_buf_get_lines(ctx.buf, row, row + 1, false)[1] or ""
    params.position = { line = row, character = vim.str_utfindex(line, ctx.encoding, col, false) }
  end
  return params
end

-- Requests the edit, previews it, and applies it when accepted. `done()` is
-- called once applied.
local function run(ctx, label, method, params, done)
  local shown
  local function ask(notice)
    vim.cmd("checktime") -- what git or another editor wrote comes first
    local err, result = lsp.await(PREFIX .. method, vim.tbl_extend("force", position(ctx), params), ctx.root)
    if err then
      return
    end
    local messages = vim.tbl_map(function(problem)
      return preview.problem(ctx.root, problem)
    end, result.problems or {})
    if not result.edit or result.edit == vim.NIL then
      vim.notify(#messages > 0 and table.concat(messages, "\n") or "Nothing to change", vim.log.levels.WARN)
      return
    end
    local changes = preview.changes(result.edit, ctx.encoding)
    if notice and vim.deep_equal(changes, shown) then
      preview.apply(result.edit, ctx.encoding, changes, label)
      vim.notify(("%s: %d %s changed"):format(label, #changes, #changes == 1 and "file" or "files"))
      if done then
        done()
      end
      return
    elseif notice then
      vim.notify("The code changed meanwhile: this is the new preview", vim.log.levels.WARN)
    end
    shown = changes
    preview.show({
      root = ctx.root,
      label = label,
      changes = changes,
      problems = result.problems,
      -- asked again, so that nothing is applied to code that has changed
      accept = function()
        coroutine.wrap(ask)(true)
      end,
    })
  end
  ask()
end

local function text_row(state, field, label, placeholder)
  return {
    label = label,
    value = state[field] or "",
    placeholder = placeholder,
    edit = function()
      local value = prompts.input({ prompt = label .. ": ", default = state[field] or "" })
      if value then
        state[field] = vim.trim(value)
      end
    end,
  }
end

local function choice_row(state, field, label, choices)
  return {
    label = label,
    value = state[field],
    edit = function()
      state[field] = prompts.select(choices, { prompt = label .. ":" }) or state[field]
    end,
  }
end

-- Rows to tick members. With `abstract`, a ticked method may become abstract
-- instead of moving: ticking goes on → abstract → off.
local function member_rows(members, abstract)
  return vim.tbl_map(function(member)
    return {
      label = member.on and "  [x]" or "  [ ]",
      value = member.label,
      note = member.on and member.abstract and "declared abstract, the code stays" or nil,
      group = member.on and "DiagnosticOk" or "Comment",
      edit = function()
        if member.on and abstract and member.abstractable and not member.abstract then
          member.abstract = true
        else
          member.on, member.abstract = not member.on, false
        end
      end,
    }
  end, members)
end

local function header(label)
  return { label = label, value = "", placeholder = "" }
end

local function ticked(members, map)
  local result = {}
  for _, member in ipairs(members) do
    if member.on then
      table.insert(result, map(member))
    end
  end
  if #result == 0 then
    vim.notify("Nothing is selected", vim.log.levels.WARN)
    return nil
  end
  return result
end

local function by_id(member)
  return member.id
end

-- Opens a form; `submit(finish)` starts the refactoring.
local function open(title, rows, submit, add)
  local form
  form = dialog.open({
    title = title,
    rows = rows,
    add = add,
    submit = function()
      submit(form.close)
    end,
  })
end

-- -- The refactorings ------------------------------------------------------

local forms = {}

function forms.changeSignature(ctx, info)
  local state = {
    modifier = info.modifier == "" and "package-private" or info.modifier,
    returnType = info.returnType,
    methodName = info.methodName,
  }
  local parameters = vim.deepcopy(info.parameters)
  local exceptions = vim.deepcopy(info.exceptions)
  local function ask_parameter(parameter)
    local entered = prompts.input({
      prompt = "Type and name: ",
      default = parameter and (parameter.type .. " " .. parameter.name) or "",
    })
    local type_name, name = vim.trim(entered or ""):match("^(.*[%s>%].])([%a_$][%w_$]*)$")
    if type_name then
      return vim.trim(type_name), name
    elseif entered and entered ~= "" then
      vim.notify("Expected a type and a name, for example: String city", vim.log.levels.WARN)
    end
  end
  local function rows()
    local list = { choice_row(state, "modifier", "Visibility", { "public", "protected", "package-private", "private" }) }
    if not info.isConstructor then
      table.insert(list, text_row(state, "returnType", "Return type"))
      table.insert(list, text_row(state, "methodName", "Name"))
    end
    table.insert(list, header(#parameters > 0 and "Parameters" or "No parameters"))
    for i, parameter in ipairs(parameters) do
      table.insert(list, {
        label = "  " .. i,
        value = parameter.type .. " " .. parameter.name,
        note = parameter.defaultValue and ("calls pass " .. parameter.defaultValue) or nil,
        group = "Identifier",
        edit = function()
          local type_name, name = ask_parameter(parameter)
          if type_name then
            parameter.type, parameter.name = type_name, name
          end
        end,
        remove = function()
          table.remove(parameters, i)
        end,
        move = function(step)
          if parameters[i + step] then
            parameters[i], parameters[i + step] = parameters[i + step], parameters[i]
            return step
          end
        end,
      })
    end
    table.insert(list, {
      label = "Throws",
      value = table.concat(exceptions, ", "),
      placeholder = "—",
      edit = function()
        local entered = prompts.input({ prompt = "Throws: ", default = table.concat(exceptions, ", ") })
        if entered then
          exceptions = vim.split(vim.trim(entered), "%s*,%s*", { trimempty = true })
        end
      end,
    })
    return list
  end
  open("Change Signature", rows, function(done)
    run(ctx, "Change signature of " .. info.methodName, "changeSignature", {
      isConstructor = info.isConstructor,
      modifier = state.modifier == "package-private" and "" or state.modifier,
      returnType = state.returnType,
      methodName = state.methodName,
      parameters = parameters,
      exceptions = exceptions,
    }, done)
  end, function()
    local type_name, name = ask_parameter()
    local default = type_name and prompts.input({ prompt = "Value at the existing calls: " })
    if default then
      table.insert(parameters, { type = type_name, name = name, defaultValue = vim.trim(default) ~= "" and default or nil })
    end
  end)
end

function forms.extractInterface(ctx, info)
  local state = { name = info.interfaceName }
  local members = vim.tbl_map(function(member)
    local label = ("%s(%s): %s"):format(member.name, table.concat(member.parameters ~= vim.NIL and member.parameters or {}, ", "), member.typeName)
    return { id = member.handleIdentifier, label = label, on = true }
  end, info.members)
  open("Extract Interface", function()
    return vim.list_extend({ text_row(state, "name", "Name"), header("Methods") }, member_rows(members))
  end, function(done)
    local chosen = ticked(members, by_id)
    if chosen then
      run(ctx, "Extract interface " .. state.name, "extractInterface", { name = state.name, members = chosen }, done)
    end
  end)
end

local function hierarchy_members(info)
  return vim.tbl_map(function(member)
    return { id = member.id, label = member.label, on = member.selected, abstractable = member.abstractable }
  end, info.members)
end

function forms.extractSuperclass(ctx, info)
  local state = { name = info.suggestedName }
  local members = hierarchy_members(info)
  open("Extract Superclass of " .. info.className, function()
    return vim.list_extend({ text_row(state, "name", "Name"), header("Members") }, member_rows(members, true))
  end, function(done)
    local chosen = ticked(members, by_id)
    if chosen then
      local abstract = vim.tbl_map(by_id, vim.tbl_filter(function(member)
        return member.on and member.abstract
      end, members))
      run(ctx, "Extract superclass " .. state.name, "extractSuperclass", {
        name = state.name,
        members = chosen,
        abstractMembers = abstract,
      }, done)
    end
  end)
end

local function hierarchy(ctx, info, title, method, target)
  local members = hierarchy_members(info)
  open(title .. " of " .. info.className, function()
    local rows = {}
    if target then
      table.insert(rows, {
        label = "To",
        value = target.qualifiedName,
        edit = function()
          target = prompts.select(info.targets, {
            prompt = "To:",
            format_item = function(item)
              return item.qualifiedName
            end,
          }) or target
        end,
      })
    end
    table.insert(rows, header("Members"))
    return vim.list_extend(rows, member_rows(members, true))
  end, function(done)
    local chosen = ticked(members, function(member)
      return { id = member.id, makeAbstract = member.abstract or false }
    end)
    if chosen then
      run(ctx, title, method, { target = target and target.id, members = chosen }, done)
    end
  end)
end

function forms.pullUp(ctx, info)
  hierarchy(ctx, info, "Pull Members Up", "pullUp", info.targets[1])
end

function forms.pushDown(ctx, info)
  hierarchy(ctx, info, "Push Members Down", "pushDown")
end

function forms.introduceParameterObject(ctx, info)
  local state = { className = info.suggestedClassName, kind = "record", parameterName = info.suggestedParameterName }
  local members = {}
  for _, parameter in ipairs(info.parameters) do
    if not vim.endswith(parameter.type, "...") then
      table.insert(members, { id = parameter.name, label = parameter.type .. " " .. parameter.name, on = true })
    end
  end
  open("Introduce Parameter Object", function()
    return vim.list_extend({
      text_row(state, "className", "Class name"),
      choice_row(state, "kind", "Kind", { "record", "class" }),
      text_row(state, "parameterName", "Parameter name"),
      header("Parameters"),
    }, member_rows(members))
  end, function(done)
    local chosen = ticked(members, by_id)
    if chosen then
      local params = vim.tbl_extend("force", state, { parameters = chosen })
      run(ctx, "Introduce " .. state.className, "introduceParameterObject", params, done)
    end
  end)
end

function forms.invertBoolean(ctx, info)
  local name = prompts.input({ prompt = "Inverted name: ", default = info.suggestedName })
  if name and vim.trim(name) ~= "" then
    run(ctx, "Invert " .. info.name, "invertBoolean", { newName = vim.trim(name) })
  end
end

forms.move = function(ctx, info)
  require("config.java_refactor.move").open(ctx, info, run)
end

-- -- The menu --------------------------------------------------------------

local function some(field)
  return function(info)
    return info[field] and #info[field] > 0
  end
end

-- in the order of the menu
local REFACTORINGS = {
  { "changeSignature", "Change signature…" },
  { "move", "Move…" },
  { "extractInterface", "Extract interface…", some("members") },
  { "extractSuperclass", "Extract superclass…", some("members") },
  { "pullUp", "Pull members up…", function(info)
    return #info.targets > 0 and #info.members > 0
  end },
  { "pushDown", "Push members down…", some("members") },
  { "introduceParameterObject", "Introduce parameter object…", some("parameters") },
  { "invertBoolean", "Invert boolean…" },
}

-- What is possible at the cursor: `callback({ [name] = info })`.
local function gather(client, position, callback)
  local infos, waiting = {}, #REFACTORINGS
  local function answered()
    waiting = waiting - 1
    if waiting == 0 then
      callback(infos)
    end
  end
  for _, refactoring in ipairs(REFACTORINGS) do
    local name, _, usable = unpack(refactoring)
    client:request(PREFIX .. name .. "Info", position, function(err, info)
      if not err and info and (not usable or usable(info)) then
        infos[name] = info
      end
      answered()
    end)
  end
end

--- Opens the menu for the cursor; with `name`, that refactoring right away.
function M.open(name)
  local buf = vim.api.nvim_get_current_buf()
  local client = vim.lsp.get_clients({ bufnr = buf, name = "java_analyzer" })[1]
  if not client then
    vim.notify("java-analyzer is not attached to this buffer", vim.log.levels.WARN)
    return
  end
  local cursor = vim.api.nvim_win_get_cursor(0)
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  local ctx = {
    buf = buf,
    mark = vim.api.nvim_buf_set_extmark(buf, ns, cursor[1] - 1, cursor[2], {}),
    root = client.root_dir or lsp.project_root(buf),
    encoding = client.offset_encoding,
    position = vim.lsp.util.make_position_params(0, client.offset_encoding),
  }
  gather(client, ctx.position, function(infos)
    local items = {}
    for _, refactoring in ipairs(REFACTORINGS) do
      if infos[refactoring[1]] then
        table.insert(items, {
          label = refactoring[2],
          run = function()
            forms[refactoring[1]](ctx, infos[refactoring[1]])
          end,
        })
      end
    end
    if name then
      if infos[name] then
        coroutine.wrap(forms[name])(ctx, infos[name])
      else
        vim.notify("Not possible here: " .. name, vim.log.levels.WARN)
      end
      return
    end
    table.insert(items, 1, { label = "Rename…", run = vim.lsp.buf.rename })
    table.insert(items, {
      label = "Extract variable or method, inline, convert…",
      run = function()
        vim.lsp.buf.code_action({ context = { only = { "refactor" }, diagnostics = {} } })
      end,
    })
    if preview.undoable() then
      table.insert(items, { label = "Undo: " .. preview.undoable(), run = preview.undo })
    end
    vim.ui.select(items, {
      prompt = "Refactor",
      format_item = function(item)
        return item.label
      end,
    }, function(item)
      if item then
        coroutine.wrap(item.run)()
      end
    end)
  end)
end

--- Names for the command line.
function M.names()
  return vim.tbl_map(function(refactoring)
    return refactoring[1]
  end, REFACTORINGS)
end

return M
