-- The part of the JDBC helper (see helper.lua) that lists what is in the database.
return [=[

final class Metadata {
    static void schemas(Connection connection, Map<String, Object> result) throws SQLException {
        List<Object> names = new ArrayList<>();
        DatabaseMetaData meta = connection.getMetaData();
        if (NvimDatabaseHelper.is("SQLite")) {
            names.add("main");
            result.put("current", "main");
        } else {
            try (ResultSet set = NvimDatabaseHelper.byCatalog() ? meta.getCatalogs() : meta.getSchemas()) {
                while (set.next()) {
                    names.add(set.getString(1));
                }
            }
            result.put("current", NvimDatabaseHelper.byCatalog() ? connection.getCatalog() : connection.getSchema());
        }
        result.put("schemas", names);
    }

    private static String catalog(Connection connection, String schema) throws SQLException {
        return NvimDatabaseHelper.byCatalog() ? schema : connection.getCatalog();
    }

    private static String pattern(String schema) {
        return NvimDatabaseHelper.byCatalog() || NvimDatabaseHelper.is("SQLite") ? null : schema;
    }

    /** `_` is a wildcard in metadata patterns, so other schemas slip in. */
    private static boolean belongs(ResultSet set, String schema) throws SQLException {
        return pattern(schema) == null || schema.equals(set.getString(2));
    }

    static void tables(Connection connection, String schema, Map<String, Object> result) throws SQLException {
        DatabaseMetaData meta = connection.getMetaData();
        List<Object> tables = new ArrayList<>();
        try (ResultSet set = meta.getTables(catalog(connection, schema), pattern(schema), "%", null)) {
            while (set.next()) {
                String type = String.valueOf(set.getString(4));
                if (belongs(set, schema) && (type.contains("TABLE") || type.contains("VIEW"))
                        && !type.contains("SYSTEM") && !type.contains("TOAST")) {
                    tables.add(Arrays.asList(set.getString(3), type.contains("VIEW") ? "view" : "table"));
                }
            }
        }
        List<Object> columns = new ArrayList<>();
        if (NvimDatabaseHelper.is("SQLite")) { // its driver fails when asked for many tables at once
            for (Object table : tables) {
                columns(meta, schema, (String) ((List<?>) table).get(0), columns);
            }
        } else {
            columns(meta, schema, null, columns);
        }
        result.put("tables", tables);
        result.put("columns", columns);
    }

    /** The columns of one table, or with null of all. */
    private static void columns(DatabaseMetaData meta, String schema, String table, List<Object> columns)
            throws SQLException {
        String pattern = table == null ? "%" : table;
        try (ResultSet set = meta.getColumns(catalog(meta.getConnection(), schema), pattern(schema), pattern, "%")) {
            while (set.next()) {
                if (belongs(set, schema) && (table == null || table.equals(set.getString(3)))) {
                    // in this order: Oracle streams the default, which has to be read last to first
                    String fallback = set.getString(13);
                    columns.add(Arrays.asList(set.getString(3), set.getString(4), set.getInt(5), set.getString(6),
                        set.getInt(7), set.getInt(9), set.getInt(11) == DatabaseMetaData.columnNoNulls, fallback));
                }
            }
        }
    }

    /** schema, tables: primary key, foreign keys and indexes of each. */
    static void keys(Connection connection, List<String> args, Map<String, Object> result) throws SQLException {
        DatabaseMetaData meta = connection.getMetaData();
        String catalog = catalog(connection, args.get(0));
        String schema = pattern(args.get(0));
        Map<String, Object> tables = new LinkedHashMap<>();
        for (String table : args.subList(1, args.size())) {
            List<Object> primary = new ArrayList<>();
            List<Object> foreign = new ArrayList<>();
            List<Object> indexes = new ArrayList<>();
            try (ResultSet set = meta.getPrimaryKeys(catalog, schema, table)) {
                while (set.next()) {
                    primary.add(Arrays.asList(set.getString(4), set.getInt(5), set.getString(6)));
                }
            }
            try (ResultSet set = meta.getImportedKeys(catalog, schema, table)) {
                while (set.next()) {
                    foreign.add(Arrays.asList(set.getInt(9), set.getString(8),
                        NvimDatabaseHelper.byCatalog() ? set.getString(1) : set.getString(2), set.getString(3), set.getString(4),
                        set.getString(12)));
                }
            }
            // approximate: Oracle would analyze the table otherwise
            try (ResultSet set = meta.getIndexInfo(catalog, schema, table, false, true)) {
                while (set.next()) {
                    if (set.getString(6) != null && set.getString(9) != null) {
                        indexes.add(Arrays.asList(set.getString(6), set.getString(9), !set.getBoolean(4)));
                    }
                }
            }
            Map<String, Object> keys = new LinkedHashMap<>();
            keys.put("primary", primary);
            keys.put("foreign", foreign);
            keys.put("indexes", indexes);
            tables.put(table, keys);
        }
        result.put("keys", tables);
    }
}
]=]
