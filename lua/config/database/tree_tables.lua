-- The rows of the database window for a JDBC source: schemas > tables and views >
-- columns, keys and indexes.

local M = {}

local function table_rows(add, base, tbl)
  for _, column in ipairs(tbl.columns) do
    add(vim.tbl_extend("force", base, {
      kind = "column",
      icon = column.primary and "primary" or column.foreign and "foreign" or "column",
      text = column.name,
      name = column.name,
      detail = column.type .. (column.not_null and "" or "?"),
    }))
  end
  local function key(icon, text, name)
    add(vim.tbl_extend("force", base, { kind = "key", icon = icon, text = text, name = name }))
  end
  local function list(names)
    return "(" .. table.concat(names, ", ") .. ")"
  end
  if tbl.primary then
    key("primary", "primary key " .. list(tbl.primary.columns), tbl.primary.name)
  end
  for _, foreign in ipairs(tbl.foreign) do
    key("foreign", ("%s → %s%s"):format(list(foreign.columns), foreign.table, list(foreign.references)), foreign.name)
  end
  for _, index in ipairs(tbl.indexes) do
    key("index", index.name .. " " .. list(index.columns) .. (index.unique and " unique" or ""), index.name)
  end
  if not tbl.keys_loaded then
    add(vim.tbl_extend("force", base, { kind = "hint", detail = "loading keys…" }))
  end
end

--- The rows below a connected source; `ui` has `open` and `filter`.
function M.rows(add, source, connection, ui)
  local model, filter = connection.model, ui.filter and ui.filter:lower()
  for _, item in ipairs(model.schemas) do
    local key = source.name .. "\n" .. item.name
    local base = { source = source, schema = item }
    add(vim.tbl_extend("error", base, {
      kind = "schema",
      icon = "schema",
      text = item.name,
      name = item.name,
      depth = 1,
      key = key,
      bold = item.name == model.current,
      detail = item.tables and #item.tables .. "" or nil,
    }))
    for _, tbl in ipairs((ui.open[key] or filter) and item.tables or {}) do
      if not filter or tbl.name:lower():find(filter, 1, true) then
        local table_key = key .. "\n" .. tbl.name
        base.table = tbl
        add(vim.tbl_extend("error", base, {
          kind = "table",
          icon = tbl.kind,
          text = tbl.name,
          name = tbl.name,
          depth = 2,
          key = table_key,
        }))
        if ui.open[table_key] then
          base.depth = 3
          table_rows(add, base, tbl)
          base.depth = nil
        end
      end
    end
  end
end

return M
