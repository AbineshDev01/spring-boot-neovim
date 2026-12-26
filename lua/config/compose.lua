-- The Docker Compose services of the project: start, stop, logs.

local M = {}

local FILES = { "compose.yaml", "compose.yml", "docker-compose.yaml", "docker-compose.yml" }
local ns = vim.api.nvim_create_namespace("compose")
local ui -- { buf, win, file, services }

local function compose(file, args)
  return vim.list_extend({ "docker", "compose", "-f", file }, args)
end

local function run(file, args, callback)
  local ok = pcall(vim.system, compose(file, args), { text = true, cwd = vim.fs.dirname(file) }, vim.schedule_wrap(callback))
  if not ok then
    vim.notify("docker is not installed", vim.log.levels.ERROR)
  end
end

local function problem(result)
  local lines = vim.split(vim.trim(result.stderr or ""), "\n")
  return lines[#lines] ~= "" and lines[#lines] or "docker compose failed"
end

--- Services by name from `config --services` and `ps --format json`, which is
--- one object per line, or an array in older versions.
function M.parse(names, ps)
  local services, by_name = {}, {}
  for name in names:gmatch("[^\r\n]+") do
    by_name[name] = { name = name, state = "not created", status = "", ports = {} }
    table.insert(services, by_name[name])
  end
  local entries = {}
  if ps:find("^%s*%[") then
    entries = vim.json.decode(ps)
  else
    for line in ps:gmatch("[^\r\n]+") do
      local ok, entry = pcall(vim.json.decode, line)
      if ok then
        table.insert(entries, entry)
      end
    end
  end
  for _, entry in ipairs(entries) do
    local service = by_name[entry.Service]
    if service then
      service.state, service.status = entry.State, entry.Status or ""
      service.health = entry.Health
      for _, port in ipairs(type(entry.Publishers) == "table" and entry.Publishers or {}) do
        local text = port.PublishedPort .. "→" .. port.TargetPort
        if port.PublishedPort ~= 0 and not vim.tbl_contains(service.ports, text) then
          table.insert(service.ports, text)
        end
      end
    end
  end
  table.sort(services, function(a, b)
    return a.name < b.name
  end)
  return services
end

local function render()
  if not ui or not vim.api.nvim_buf_is_valid(ui.buf) then
    return
  end
  local lines, groups = {}, {}
  for i, service in ipairs(ui.services) do
    local running = service.state == "running"
    local note = service.busy or (service.status ~= "" and service.status or service.state)
    lines[i] = (" %s %-22s %-34s %s"):format(running and "●" or "○", service.name, note, table.concat(service.ports, " "))
    groups[i] = service.busy and "DiagnosticInfo"
      or running and (service.health == "unhealthy" and "DiagnosticError" or "DiagnosticOk")
      or service.state == "exited" and not service.status:find("%(0%)") and "DiagnosticError"
      or "Comment"
  end
  vim.bo[ui.buf].modifiable = true
  vim.api.nvim_buf_set_lines(ui.buf, 0, -1, false, #lines > 0 and lines or { " Reading " .. vim.fs.basename(ui.file) .. "…" })
  vim.bo[ui.buf].modifiable = false
  for i, group in ipairs(groups) do
    vim.api.nvim_buf_set_extmark(ui.buf, ns, i - 1, 1, { end_col = 4, hl_group = group })
  end
end

local function refresh()
  local mine = ui
  if not mine then
    return
  end
  run(mine.file, { "config", "--services" }, function(names)
    if ui ~= mine then
      return
    elseif names.code ~= 0 then
      vim.notify(problem(names), vim.log.levels.ERROR)
      return
    end
    run(mine.file, { "ps", "-a", "--format", "json" }, function(ps)
      if ui ~= mine then
        return
      elseif ps.code ~= 0 then
        vim.notify(problem(ps), vim.log.levels.WARN)
      end
      mine.services = M.parse(names.stdout, ps.code == 0 and ps.stdout or "")
      render()
    end)
  end)
end

local function act(args, busy, all)
  return function()
    local service = ui.services[vim.api.nvim_win_get_cursor(0)[1]]
    if not service then
      return
    end
    for _, other in ipairs(ui.services) do
      other.busy = (all or other == service) and busy or other.busy
    end
    render()
    local mine = ui
    run(ui.file, vim.list_extend(vim.deepcopy(args), all and {} or { service.name }), function(result)
      if result.code ~= 0 then
        vim.notify(problem(result), vim.log.levels.ERROR)
      end
      if ui == mine then
        refresh()
      end
    end)
  end
end

local function logs()
  local service = ui.services[vim.api.nvim_win_get_cursor(0)[1]]
  if not service then
    return
  end
  local cmd = compose(ui.file, { "logs", "-f", "--tail", "500", "--no-log-prefix", service.name })
  vim.api.nvim_win_close(ui.win, true)
  vim.cmd("botright 15new")
  local buf = vim.api.nvim_get_current_buf()
  local job = vim.fn.jobstart(cmd, { term = true })
  vim.api.nvim_buf_set_name(buf, "compose://" .. service.name .. "#" .. job)
  vim.bo[buf].bufhidden = "wipe"
  vim.keymap.set("n", "q", "<cmd>bwipeout!<cr>", { buffer = buf, nowait = true })
  vim.cmd("normal! G")
end

--- Opens the window for the compose file of the project.
function M.open()
  local root = require("config.spring_run.lsp").project_root()
  local name = vim.api.nvim_buf_get_name(0)
  local from = vim.bo.buftype == "" and name ~= "" and vim.fs.dirname(name) or root
  local file = vim.fs.find(FILES, { path = from, upward = true })[1] or vim.fs.find(FILES, { path = root, limit = 1 })[1]
  if not file then
    vim.notify("No compose.yaml in this project", vim.log.levels.INFO)
    return
  end
  local form = require("config.spring_run.form")
  local width, height = math.min(100, vim.o.columns - 6), math.min(14, vim.o.lines - 8)
  local pane
  pane = form.pane({
    focus = true,
    filetype = "compose-services",
    row = math.floor((vim.o.lines - height) / 2) - 1,
    col = math.floor((vim.o.columns - width) / 2),
    width = width,
    height = height,
    title = " " .. vim.fs.basename(file) .. " ",
    footer = " u start  s stop  r restart  │  U start all  S stop all  │  l logs  e edit file  R refresh  q close ",
    on_closed = function()
      if ui and ui.win == pane.win then
        ui = nil
      end
    end,
  })
  ui = { buf = pane.buf, win = pane.win, file = file, services = {} }
  local function close()
    vim.api.nvim_win_close(pane.win, true)
  end
  form.map(pane.buf, {
    u = act({ "up", "-d" }, "starting…"),
    s = act({ "stop" }, "stopping…"),
    r = act({ "restart" }, "restarting…"),
    U = act({ "up", "-d" }, "starting…", true),
    S = act({ "stop" }, "stopping…", true),
    l = logs,
    ["<CR>"] = logs,
    R = refresh,
    e = function()
      close()
      vim.cmd("edit " .. vim.fn.fnameescape(file))
    end,
    q = close,
    ["<Esc>"] = close,
  })
  render()
  refresh()
end

return M
