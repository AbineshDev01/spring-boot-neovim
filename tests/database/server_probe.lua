-- The database window on real servers, given as JDBC URLs; skipped without:
--   PROBE_POSTGRES='jdbc:postgresql://localhost:5432/scratch' PROBE_MYSQL='jdbc:mysql://localhost:3306/scratch' \
--   PROBE_USER=me PROBE_PASSWORD=secret tests/database/run.sh server
-- Use empty scratch databases: the probe drops and creates its tables.
local T = dofile(vim.env.PROBE_COMMON)
local check, wait = T.check, T.wait
vim.o.columns, vim.o.lines = 200, 50
local database = require("config.database")
local sources = require("config.database.sources")
local servers = {
  { name = "pg", url = vim.env.PROBE_POSTGRES, schema = "public", mark = '"', slow = "select pg_sleep(20)",
    many = "select * from generate_series(1, 1200) n",
    types = [[id serial primary key, name varchar(50) not null, uid uuid, doc jsonb, tags text[], at timestamptz, ok boolean, price numeric(10,2) default 1.5, raw bytea, day date]],
    values = [[(default, 'Zoë', '8f14e45f-ceea-467f-a8f5-0d5b1c2d3e4f', '{"a": 1}', '{x,y}', '2026-01-02 03:04:05+00', true, 9.90, '\x0102', '2026-01-02')]],
    edits = { { "{x,y}", "{z}" }, { "8f14", "00000000-0000-0000-0000-000000000001" }, { '{"a"', '{"b": 2}' }, { "t  │", "f" }, { "9.90", "10.25" } },
    after = "select tags::text, uid::text, doc::text, ok::text, price::text from \"Odd Names\"",
    expected = { "{z}", "00000000-0000-0000-0000-000000000001", '{"b": 2}', "false", "10.25" } },
  { name = "my", url = vim.env.PROBE_MYSQL, mark = "`", slow = "select sleep(20)",
    many = "with recursive n(x) as (select 1 union all select x + 1 from n where x < 1000) select * from n",
    types = [[id bigint unsigned auto_increment primary key, name varchar(50) not null, doc json, at datetime(3), ok tinyint(1), kind enum('a','b'), price decimal(10,2) default 1.5, raw varbinary(10), day date, bits bit(1), y year]],
    values = [[(default, 'Zoë', '{"a": 1}', '2026-01-02 03:04:05.678', 1, 'a', 9.90, x'0102', '2026-01-02', b'1', 2026)]],
    edits = { { '{"a"', '{"b": 2}' }, { "9.90", "10.25" }, { "05.678", "2027-02-03 04:05:06.700" }, { "2026 ", "2030" } },
    after = "select cast(doc as char), cast(price as char), cast(at as char), cast(y as char) from `Odd Names`",
    expected = { '{"b": 2}', "10.25", "2027-02-03 04:05:06.700", "2030" } },
}
local any
for _, server in ipairs(servers) do
  if server.url then
    any = true
    sources.store(T.root, nil, { name = server.name, url = server.url, user = vim.env.PROBE_USER, readOnly = false })
  else
    print("SKIP " .. server.name)
  end
end
if not any then T.done() return end
vim.cmd("edit " .. T.root .. "/pom.xml")
local ctx
local function type_value(text)
  vim.api.nvim_buf_set_lines(0, 0, -1, false, vim.split(text, "\n"))
  vim.api.nvim_feedkeys(vim.keycode("<C-s>"), "xt", false)
end
local function submit()
  T.press("result", "W")
  local shown = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  vim.api.nvim_feedkeys(vim.keycode("<CR>"), "xt", false)
  vim.wait(300) T.idle()
  return shown
end

for _, server in ipairs(servers) do
  if server.url then
    local function named(text) return server.name .. ": " .. text end
    if T.win("tree") == -1 then vim.cmd("Database") end
    ctx = database.context()
    -- a wrong password first
    T.secrets = { "wrong", vim.env.PROBE_PASSWORD }
    T.press("tree", "<CR>", server.name)
    wait(function() return #T.secrets == 1 end)
    vim.wait(1500)
    if #T.secrets == 1 then T.press("tree", "<CR>", server.name) end
    check(wait(function() local c = database.connection(ctx) return c and c.name == server.name and c.loaded end, 20000), named("connects after a wrong password"), T.notes)
    local c = database.connection(ctx)
    local function q(sql) return T.quiet(c, sql) end
    local odd = server.mark .. "Odd Names" .. server.mark
    for _, name in ipairs({ "children", odd }) do q("drop table if exists " .. name) end
    q("create table " .. odd .. " (" .. server.types .. ")")
    q("insert into " .. odd .. " values " .. server.values)
    q(("create table children (a int, b int, odd_id %s, primary key (a, b), foreign key (odd_id) references %s(id))"):format(server.name == "pg" and "int" or "bigint unsigned", odd))
    q("create index children_odd on children(odd_id)")
    T.press("tree", "r", server.name)
    check(wait(function() return T.row("tree", "children") and T.row("tree", "Odd Names") end), named("lists the tables"), T.lines("tree"))
    wait(function() return c.loaded end)
    T.press("tree", "l", "children$")
    check(wait(function() return T.row("tree", "primary key %(a, b%)") and T.row("tree", "%(odd_id%) → Odd Names%(id%)") and T.row("tree", "children_odd") end, 5000), named("keys and indexes"), T.lines("tree"))
    T.press("tree", "D", "Odd Names$")
    local ddl = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
    check(ddl:find("primary key (id)", 1, true) and ddl:find("Odd Names", 1, true), named("DDL"), ddl)
    vim.api.nvim_feedkeys("q", "xt", false)
    local schema = T.root .. "/.java-analyzer/database/schema.sql"
    check(wait(function()
      local lines = vim.uv.fs_stat(schema) and vim.fn.readfile(schema) or {}
      return lines[1] == "-- live schema: " .. server.name and table.concat(lines):find('"Odd Names"', 1, true) and table.concat(lines):find("foreign key", 1, true)
    end, 10000), named("schema.sql"), vim.uv.fs_stat(schema) and vim.fn.readfile(schema))

    -- editing
    T.press("tree", "<CR>", "Odd Names$") vim.wait(50) T.idle()
    check(T.row("result", "Zoë"), named("shows the data"), T.lines("result"))
    for _, edit in ipairs(server.edits) do
      T.press("result", "i", "Zoë", edit[1]) type_value(edit[2])
    end
    T.notes = {}
    local shown = submit()
    local after = q(server.after).rows[1]
    check(vim.deep_equal(after, server.expected), named("edits keep their types"), { shown, after, T.notes })
    T.press("result", "o") T.press("result", "i", "<default>.*<default>", "<default>")
    type_value("77")
    T.notes = {}
    submit()
    check(T.noted("Nothing was changed") and #q("select * from " .. odd).rows == 1, named("the server's refusal rolls back"), T.notes)
    T.press("result", "u")

    -- a transaction
    T.press("result", "t") wait(function() return c.manual end, 3000)
    T.press("result", "i", "Zoë", "Zoë") type_value("Tx")
    submit()
    check(c.dirty and q("select name from " .. odd).rows[1][1] == "Tx", named("not committed yet"))
    T.press("result", "U") wait(function() return not c.dirty end, 3000)
    check(q("select name from " .. odd).rows[1][1] == "Zoë", named("rolled back"))
    T.press("result", "t") wait(function() return not c.manual end, 3000)

    -- statements
    vim.api.nvim_set_current_win(vim.fn.win_getid(vim.fn.winnr("#")))
    T.press("tree", "c", server.name)
    T.sql_win = vim.api.nvim_get_current_win()
    check(vim.bo.filetype == "sql", named("c opens a console"), vim.bo.filetype)
    local text = T.run("select nope from " .. odd)
    local mark = vim.diagnostic.get(0)[1] or vim.diagnostic.get(vim.api.nvim_win_get_buf(T.sql_win))[1] or {}
    check(mark.lnum == 0 and mark.col == 7, named("an error is marked"), { text, mark })
    text = T.run("select 1 as still_fine")
    check(text:find("still_fine", 1, true), named("an error does not end the session"), text)
    T.run(server.many)
    check(#T.lines("result") == 501, named("pages"), #T.lines("result"))
    vim.api.nvim_set_current_win(T.sql_win)
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { server.slow })
    local started = vim.uv.now()
    vim.api.nvim_feedkeys(vim.keycode("<CR>"), "xt", false)
    wait(function() return T.winbar("result"):find("Running…") ~= nil end, 5000) vim.wait(500)
    vim.api.nvim_set_current_win(T.sql_win)
    vim.api.nvim_feedkeys(vim.keycode("<C-c>"), "xt", false)
    T.idle()
    check(vim.uv.now() - started < 8000, named("cancel stops the statement on the server"), T.winbar("result"))
    check(T.run("select 5 as alive"):find("alive"), named("and the connection still works"), T.text("result"))
    vim.api.nvim_set_current_win(T.sql_win)
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "select * from children where odd_id = 1" })
    vim.api.nvim_feedkeys(" De", "xmt", false) vim.wait(100) T.idle()
    check(#T.lines("result") >= 1 and not T.winbar("result"):find("Error"), named("explain"), T.lines("result"))

    -- mistakes are marked without running anything
    local buf = vim.api.nvim_win_get_buf(T.sql_win)
    local namespace = vim.api.nvim_get_namespaces()["database-check"]
    local function marked(sql, count)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { sql })
      vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf })
      vim.wait(500)
      wait(function() return #vim.diagnostic.get(buf, { namespace = namespace }) == count end, 3000)
      return vim.diagnostic.get(buf, { namespace = namespace })
    end
    for _, manual in ipairs({ false, true }) do
      if manual then
        T.press("tree", "t", server.name) wait(function() return c.manual end, 3000)
        q("insert into " .. odd .. " (name) values ('kept')")
        c.dirty = true
      end
      local mode = manual and " (in a transaction)" or ""
      local found = marked("select id, nme from " .. odd, 1)
      check(found[1] and found[1].col == 11 and found[1].end_col == 14, named("a wrong column is marked" .. mode), found)
      found = marked("select * from " .. odd .. " whre id = 1 and", 1)
      check(#found == 1, named("syntax" .. mode), found)
      found = marked("insert into children (a, c) values (1, 2)", 1)
      check(found[1] and found[1].message:find("c", 1, true), named("a wrong column of an insert" .. mode), found)
      found = marked("select * from children where a = :a and b in (:b) limit :n; insert into children values (1, 1, 1); delete from children where a = ?", 0)
      check(#found == 0 and #q("select * from children").rows == 0, named("nothing on good ones, and nothing runs" .. mode), found)
    end
    check(#q("select * from " .. odd).rows == 2, named("the open transaction is still there"))
    T.press("tree", "U", server.name) wait(function() return not c.dirty end, 3000)
    check(#q("select * from " .. odd).rows == 1, named("and can be rolled back"))
    T.press("tree", "t", server.name) wait(function() return not c.manual end, 3000)

    -- read-only holds on the server too, whatever we take a statement for
    T.press("tree", "R", server.name) wait(function() return c.read_only end, 3000)
    local refused
    c.client:request("run", { "insert into " .. odd .. " (name) values ('no')", 0, 0, 0, 0 }, function(r) refused = r end)
    wait(function() return refused end, 5000)
    check(refused.error and #q("select * from " .. odd).rows == 1, named("read-only is the server's business"), refused)
    T.press("tree", "R", server.name) wait(function() return not c.read_only end, 3000)
    for _, name in ipairs({ "children", odd }) do q("drop table " .. name) end
    T.press("tree", "d", server.name) -- its rows would be found first
    wait(function() return not T.row("tree", "children") end, 5000)
  end
end
check(#T.files_with(T.root, vim.env.PROBE_PASSWORD) == 0, "the password is in no file", T.files_with(T.root, vim.env.PROBE_PASSWORD))
T.done()
