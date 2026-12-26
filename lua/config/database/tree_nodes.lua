-- The rows of the database window below a source that is not JDBC. They are read
-- from the server as they are opened, some in pages.
--
-- node: { name = what y copies, text = what is shown instead, icon, detail,
--         warning, current, leaf = has no children, children = nil until loaded,
--         more = what to show when there are further ones, table = what <CR> opens
--         in the grid, schema = { name } if `s` can choose it }
--
-- type.children(connection, node, filter, callback(error, children, more)) reads
-- them, or for a node that has some the next page: it returns all so far.

local M = {}

local function load(connection, node, filter)
  if node.loading then
    return
  end
  node.loading = true
  connection.type.children(connection, node, filter, function(err, children, more)
    node.loading = false
    node.children = children or node.children or {}
    node.more = more
    node.error = err
    require("config.database.tree").refresh()
  end)
end

--- The rows below a connected source; `ui` has `open` and `filter`.
function M.rows(add, source, connection, ui)
  local filter = ui.filter
  local filters_here = filter and not connection.type.set_filter
  local function hint(depth, node, text, action)
    add({ kind = "hint", detail = text, depth = depth, source = source, more = action, node = node })
  end
  local function add_nodes(nodes, parent_key, depth)
    for _, node in ipairs(nodes) do
      local key = parent_key .. "\n" .. node.name
      if not (filters_here and node.table) or node.name:lower():find(filter:lower(), 1, true) then
        add({
          kind = node.table and "table" or "node",
          icon = node.icon,
          text = node.text or node.name,
          name = node.name,
          detail = node.detail,
          warning = node.warning,
          bold = node.current or (node.schema ~= nil and node.schema.name == connection.model.current),
          depth = depth,
          key = not node.leaf and key or nil,
          source = source,
          schema = node.schema,
          table = node.table,
        })
        if not node.leaf and (ui.open[key] or (filters_here and not node.table)) then
          if not node.children then
            load(connection, node, filter)
          end
          add_nodes(node.children or {}, key, depth + 1)
          if node.error then
            hint(depth + 1, node, node.error:gsub("\n.*", ""))
          elseif node.loading then
            hint(depth + 1, node, "loading…")
          elseif node.more then
            hint(depth + 1, node, node.more .. ", <CR> loads more", function()
              load(connection, node, filter)
              require("config.database.tree").refresh()
            end)
          elseif #node.children == 0 then
            hint(depth + 1, node, filter and "nothing matches" or "empty")
          end
        end
      end
    end
  end
  add_nodes(connection.model.nodes, source.name, 1)
end

return M
