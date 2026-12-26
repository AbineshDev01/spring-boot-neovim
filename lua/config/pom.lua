-- Help with pom.xml: adding Spring Boot starters and finding libraries whose
-- version is not the one a dependency asked for.

local M = {}

-- shown first; the rest by name
local COMMON = {
  "web", "webmvc", "data-jpa", "validation", "security", "actuator", "devtools", "test", "data-redis", "data-mongodb",
  "webflux", "oauth2-resource-server", "oauth2-client", "mail", "cache", "aop", "aspectj", "amqp", "kafka", "docker-compose",
  "testcontainers", "flyway", "liquibase", "thymeleaf", "jdbc", "graphql", "batch", "quartz", "websocket", "configuration-processor",
}

local function pom_of(path)
  return vim.fs.basename(path) == "pom.xml" and path or vim.fs.find("pom.xml", { path = vim.fs.dirname(path), upward = true })[1]
end

-- The Spring Boot version a pom uses, from its parent or BOM, here or above.
local function boot_version(path)
  while path do
    local text = table.concat(vim.fn.readfile(path), "\n")
    local version = text:match("<artifactId>spring%-boot%-starter%-parent</artifactId>%s*<version>([^<]+)</version>")
      or text:match("<artifactId>spring%-boot%-dependencies</artifactId>%s*<version>([^<]+)</version>")
    local property = version and version:match("^%${(.+)}$")
    if property then
      version = text:match("<" .. vim.pesc(property) .. ">%s*([^<%s]+)%s*</")
    end
    if version then
      return version
    end
    path = vim.fs.find("pom.xml", { path = vim.fs.dirname(vim.fs.dirname(path)), upward = true })[1]
  end
end

--- What Spring Boot manages, from its BOM: { group, artifact }.
function M.managed(bom)
  local found = {}
  for block in bom:gmatch("<dependency>(.-)</dependency>") do
    local group, artifact = block:match("<groupId>%s*([^<%s]+)"), block:match("<artifactId>%s*([^<%s]+)")
    if group and artifact and not block:find("<classifier>") and not block:find("<scope>import") then
      table.insert(found, { group = group, artifact = artifact })
    end
  end
  return found
end

local function rank(item)
  local name = item.artifact:match("^spring%-boot%-starter%-(.+)$") or item.artifact:match("^spring%-boot%-(.+)$")
  if item.group ~= "org.springframework.boot" then
    return 3000
  end
  for i, common in ipairs(COMMON) do
    if name == common then
      return i
    end
  end
  return item.artifact:find("^spring%-boot%-starter") and 1000 or 2000
end

--- The text of `lines` with the dependency added after the last one; nil when
--- it is there already or the pom has no place for it.
function M.insert(lines, item)
  local depth, last, open, indent = 0, nil, nil, "    "
  local unit = "    "
  -- comments and exclusions name artifacts that are not there; lines stay
  local function blank(text)
    return (text:gsub("[^\n]", ""))
  end
  local plain = table.concat(lines, "\n"):gsub("<!%-%-.-%-%->", blank):gsub("<exclusions>.-</exclusions>", blank)
  for i, line in ipairs(vim.split(plain, "\n")) do
    local before = depth
    for _, tag in ipairs({ "dependencyManagement", "build", "profiles" }) do
      depth = depth + select(2, line:gsub("<" .. tag .. ">", "")) - select(2, line:gsub("</" .. tag .. ">", ""))
    end
    if before == 0 and depth == 0 then
      if line:find("<artifactId>" .. vim.pesc(item.artifact) .. "</artifactId>", 1) then
        return nil, item.artifact .. " is in this pom already"
      elseif line:find("^%s*<dependencies>") then
        open, indent = i, line:match("^%s*")
        unit = indent ~= "" and indent or unit
      elseif line:find("</dependencies>") and open then
        last = i
        break
      elseif line:find("^</project>") and not open then
        last = i
      end
    end
  end
  if not last then
    return nil, "Found no place for a dependency in this pom"
  end
  local inner = indent .. unit
  local new = { inner .. "<dependency>", inner .. unit .. ("<groupId>%s</groupId>"):format(item.group), inner .. unit .. ("<artifactId>%s</artifactId>"):format(item.artifact) }
  if item.artifact:find("%-test$") or item.artifact == "spring-boot-testcontainers" or item.group:find("testcontainers") then
    table.insert(new, inner .. unit .. "<scope>test</scope>")
  elseif item.artifact == "spring-boot-devtools" or item.artifact == "spring-boot-docker-compose" then
    vim.list_extend(new, { inner .. unit .. "<scope>runtime</scope>", inner .. unit .. "<optional>true</optional>" })
  elseif item.artifact:find("configuration%-processor$") or item.artifact == "lombok" then
    table.insert(new, inner .. unit .. "<optional>true</optional>")
  end
  table.insert(new, inner .. "</dependency>")
  if not open then
    new = vim.list_extend(vim.list_extend({ indent .. "<dependencies>" }, new), { indent .. "</dependencies>" })
  end
  local result = vim.list_slice(lines, 1, last - 1)
  vim.list_extend(result, new)
  return vim.list_extend(result, vim.list_slice(lines, last)), last
end

--- Lets the user pick a starter, or any library Spring Boot knows the version
--- of, and adds it to the pom of this file.
function M.add()
  local path = pom_of(vim.api.nvim_buf_get_name(0))
  if not path then
    vim.notify("No pom.xml above this file", vim.log.levels.WARN)
    return
  end
  local version = boot_version(path)
  local bom = version
    and vim.fn.expand(("~/.m2/repository/org/springframework/boot/spring-boot-dependencies/%s/spring-boot-dependencies-%s.pom"):format(version, version))
  if not bom or not vim.uv.fs_stat(bom) then
    vim.notify(version and "Build the project once with Maven: the list for Spring Boot " .. version .. " is not in ~/.m2" or "This pom does not use Spring Boot", vim.log.levels.WARN)
    return
  end
  local items = M.managed(table.concat(vim.fn.readfile(bom), "\n"))
  table.sort(items, function(a, b)
    local x, y = rank(a), rank(b)
    return x == y and a.artifact < b.artifact or x < y
  end)
  vim.ui.select(items, {
    prompt = "Add dependency (Spring Boot " .. version .. ")",
    format_item = function(item)
      return item.artifact .. "  " .. item.group
    end,
  }, function(item)
    if not item then
      return
    end
    vim.cmd("edit " .. vim.fn.fnameescape(path))
    local lines, at = M.insert(vim.api.nvim_buf_get_lines(0, 0, -1, false), item)
    if not lines then
      vim.notify(at, vim.log.levels.INFO)
      return
    end
    vim.api.nvim_buf_set_lines(0, 0, -1, false, lines)
    vim.api.nvim_win_set_cursor(0, { at, 0 })
    vim.notify("Added " .. item.artifact .. "; save the pom to use it")
  end)
end

--- Libraries of a verbose dependency:tree that some dependency wanted in
--- another version: { artifact, used, wanted = { version, ... } }.
function M.conflicts(output)
  local by_name = {}
  for line in output:gmatch("[^\r\n]+") do
    local name, wanted, used = line:match("%(([%w._-]+:[%w._-]+):[%w._:-]-:([%w._-]+):%w+ %- omitted for conflict with ([%w._-]+)%)")
    if not name then
      -- Spring Boot, or another BOM, decided
      name, used, wanted = line:match("([%w._-]+:[%w._-]+):[%w._:-]-:([%w._-]+):%w+ [(-]+ ?version managed from ([%w._-]+)")
    end
    if name and used ~= wanted then
      local entry = by_name[name] or { artifact = name, used = used, wanted = {} }
      by_name[name] = entry
      if not vim.tbl_contains(entry.wanted, wanted) then
        table.insert(entry.wanted, wanted)
      end
    end
  end
  local list = vim.tbl_values(by_name)
  table.sort(list, function(a, b)
    return a.artifact < b.artifact
  end)
  return list
end

--- Shows the version conflicts of the project; `<CR>` shows who wants what.
function M.show_conflicts()
  local path = pom_of(vim.api.nvim_buf_get_name(0))
  if not path then
    vim.notify("No pom.xml above this file", vim.log.levels.WARN)
    return
  end
  vim.notify("Asking Maven for the dependency tree…")
  local dir = vim.fs.dirname(path)
  local mvn = vim.uv.fs_stat(dir .. "/mvnw") and dir .. "/mvnw" or "mvn"
  local cmd = { mvn, "-o", "-B", "-ntp", "dependency:tree", "-Dverbose" }
  local ok = pcall(vim.system, cmd, { text = true, cwd = dir }, vim.schedule_wrap(function(result)
    if result.code ~= 0 then
      local reason = (result.stdout or ""):match("%[ERROR%]%s*([^\n]+)") or "mvn failed"
      vim.notify(reason .. "\nIf the plugin is missing, run once: mvn dependency:tree", vim.log.levels.ERROR)
      return
    end
    local conflicts = M.conflicts(result.stdout)
    if #conflicts == 0 then
      vim.notify("Every library has the version its users asked for")
      return
    end
    vim.ui.select(conflicts, {
      prompt = "Version conflicts",
      format_item = function(entry)
        return ("%s  uses %s, wanted %s"):format(entry.artifact, entry.used, table.concat(entry.wanted, ", "))
      end,
    }, function(entry)
      if entry then
        vim.cmd("new")
        vim.bo.buftype, vim.bo.bufhidden = "nofile", "wipe"
        vim.api.nvim_buf_set_lines(0, 0, -1, false, vim.split((result.stdout:gsub("%[INFO%] ", "")), "\n"))
        vim.fn.setreg("/", vim.pesc(entry.artifact):gsub("%%", "\\"))
        vim.fn.search(entry.artifact:gsub("%.", "\\."), "w")
      end
    end)
  end))
  if not ok then
    vim.notify("Maven is not installed", vim.log.levels.ERROR)
  end
end

return M
