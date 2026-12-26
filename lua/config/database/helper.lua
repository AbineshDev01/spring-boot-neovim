-- Source of the JDBC helper that client.lua compiles: one process per
-- connected data source, only java.sql, Java 8 syntax.
--
-- A request is one line of tab-separated fields: id, command, then base64
-- arguments ("-" is null). Every request but `cancel` gets one JSON line back.
return [=[
import java.io.BufferedReader;
import java.io.InputStreamReader;
import java.io.PrintStream;
import java.math.BigDecimal;
import java.nio.charset.StandardCharsets;
import java.sql.Connection;
import java.sql.DatabaseMetaData;
import java.sql.DriverManager;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.ResultSetMetaData;
import java.sql.SQLException;
import java.sql.Savepoint;
import java.sql.Statement;
import java.sql.Timestamp;
import java.sql.Types;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Base64;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Properties;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

public final class NvimDatabaseHelper {
    private static PrintStream out;
    private static Connection connection;
    private static String product = "";
    private static volatile String runningId;
    private static volatile Statement running;
    private static final Set<String> cancelled = ConcurrentHashMap.newKeySet();

    public static void main(String[] args) throws Exception {
        out = new PrintStream(System.out, false, "UTF-8");
        System.setOut(System.err); // a chatty driver must not break the protocol
        ExecutorService worker = Executors.newSingleThreadExecutor();
        BufferedReader in = new BufferedReader(new InputStreamReader(System.in, StandardCharsets.UTF_8));
        String line;
        while ((line = in.readLine()) != null) {
            String[] fields = line.split("\t", -1);
            String id = fields[0];
            List<String> arguments = new ArrayList<>();
            for (int i = 2; i < fields.length; i++) {
                arguments.add(fields[i].equals("-") ? null
                    : new String(Base64.getDecoder().decode(fields[i]), StandardCharsets.UTF_8));
            }
            if (fields[1].equals("cancel")) {
                cancel(arguments.get(0));
            } else {
                worker.execute(() -> answer(id, fields[1], arguments));
            }
        }
        System.exit(0); // Neovim is gone or disconnected; also ends a running query
    }

    /** A cancel that arrives just before the statement starts is lost, hence the loop. */
    private static void cancel(String id) {
        cancelled.add(id);
        Thread thread = new Thread(() -> {
            try {
                while (id.equals(runningId)) {
                    Statement statement = running;
                    if (statement != null) {
                        statement.cancel();
                    }
                    Thread.sleep(200);
                }
            } catch (SQLException | InterruptedException e) {
                System.err.println("cancel: " + e);
            }
        });
        thread.setDaemon(true);
        thread.start();
    }

    private static void answer(String id, String command, List<String> arguments) {
        Map<String, Object> result = new LinkedHashMap<>();
        long started = System.nanoTime();
        runningId = id;
        try {
            if (cancelled.contains(id)) {
                throw new SQLException("Cancelled");
            }
            execute(id, command, arguments, result);
        } catch (Throwable e) {
            result.clear();
            result.put("error", message(e));
            result.put("position", position(e));
        }
        runningId = null;
        running = null;
        if (cancelled.remove(id) && result.containsKey("error")) {
            result.put("cancelled", true);
        }
        result.put("id", Integer.valueOf(id));
        result.put("ms", (System.nanoTime() - started) / 1000000);
        StringBuilder json = new StringBuilder();
        write(json, result);
        out.println(json);
        out.flush();
    }

    private static void execute(String id, String command, List<String> args, Map<String, Object> result)
            throws Exception {
        switch (command) {
            case "connect": connect(args, result); break;
            case "run": run(id, args, result); break;
            case "check": check(args.get(0), args.get(1).equals("1"), result); break;
            case "apply": apply(args, result); break;
            case "commit": connection.commit(); break;
            case "rollback": connection.rollback(); break;
            case "autocommit": connection.setAutoCommit(args.get(0).equals("1")); break;
            case "readonly": readOnly(args.get(0).equals("1")); break;
            case "use":
                if (byCatalog()) {
                    connection.setCatalog(args.get(0));
                } else {
                    connection.setSchema(args.get(0));
                }
                break;
            case "schemas": Metadata.schemas(connection, result); break;
            case "tables": Metadata.tables(connection, args.get(0), result); break;
            case "keys": Metadata.keys(connection, args, result); break;
            default: throw new SQLException("Unknown command " + command);
        }
    }

    private static void connect(List<String> args, Map<String, Object> result) throws SQLException {
        if (args.get(3) != null) {
            try {
                Class.forName(args.get(3));
            } catch (ClassNotFoundException | LinkageError e) {
                // the url may still find a driver by itself
            }
        }
        Properties properties = new Properties();
        if (args.get(1) != null) {
            properties.setProperty("user", args.get(1));
        }
        if (args.get(2) != null) {
            properties.setProperty("password", args.get(2));
        }
        if (args.get(0).startsWith("jdbc:postgresql:")) { // else only transactions are read-only
            properties.setProperty("readOnlyMode", "always");
        }
        if (args.get(0).startsWith("jdbc:mysql:")) { // else 2026 is 2026-01-01
            properties.setProperty("yearIsDateType", "false");
        }
        connection = DriverManager.getConnection(args.get(0), properties);
        DatabaseMetaData meta = connection.getMetaData();
        product = meta.getDatabaseProductName();
        if (args.get(4).equals("1")) {
            readOnly(true);
        }
        result.put("product", product);
        result.put("version", meta.getDatabaseProductVersion());
        result.put("quote", meta.getIdentifierQuoteString().trim());
        result.put("folding", meta.storesUpperCaseIdentifiers() ? "upper"
            : meta.storesLowerCaseIdentifiers() && is("PostgreSQL") ? "lower" : "none");
    }

    static boolean is(String name) {
        return product.contains(name);
    }

    /** These call a schema a catalog. */
    static boolean byCatalog() {
        return is("MySQL") || is("MariaDB");
    }

    private static void readOnly(boolean on) throws SQLException {
        if (is("SQLite")) { // refuses setReadOnly on an open connection
            try (Statement statement = connection.createStatement()) {
                statement.execute("PRAGMA query_only = " + (on ? 1 : 0));
            }
        } else {
            connection.setReadOnly(on);
        }
    }

    // ---- statements ------------------------------------------------------

    /** sql, page size (0: all), rows to skip, longest cell (0: any), "1" if it only reads, parameters */
    private static void run(String id, List<String> args, Map<String, Object> result) throws SQLException {
        String sql = args.get(0);
        int limit = Integer.parseInt(args.get(1));
        int skip = Integer.parseInt(args.get(2));
        int longest = Integer.parseInt(args.get(3));
        List<String> parameters = args.subList(5, args.size());
        boolean prepared = !parameters.isEmpty() || sql.contains("??");
        try (Statement statement = prepared ? connection.prepareStatement(sql) : connection.createStatement()) {
            running = statement;
            // only for queries: SQL Server applies it to an UPDATE too
            if (limit > 0 && args.get(4).equals("1")) {
                statement.setMaxRows(skip + limit + 1);
            }
            for (int i = 0; i < parameters.size(); i++) {
                String parameter = parameters.get(i);
                if (parameter != null && parameter.startsWith("s")) {
                    ((PreparedStatement) statement).setString(i + 1, parameter.substring(1));
                } else {
                    guess((PreparedStatement) statement, i + 1, parameter == null ? null : parameter.substring(1));
                }
            }
            if (cancelled.contains(id)) {
                throw new SQLException("Cancelled");
            }
            boolean rows = prepared ? ((PreparedStatement) statement).execute() : statement.execute(sql);
            long count = -1;
            while (!rows) {
                int updated = statement.getUpdateCount();
                if (updated == -1) {
                    result.put("count", Math.max(count, 0));
                    return;
                }
                count = Math.max(count, 0) + updated;
                rows = statement.getMoreResults();
            }
            try (ResultSet set = statement.getResultSet()) {
                read(id, set, limit, skip, longest, result);
            }
        }
    }

    /** Has the database look at a query or DML statement without running it: `problem` is what it says. */
    private static void check(String sql, boolean dirty, Map<String, Object> result) throws SQLException {
        boolean mysql = is("MySQL") || is("MariaDB");
        if (!mysql && !is("PostgreSQL") && !is("H2") && !is("SQLite")) {
            result.put("unsupported", true);
            return;
        }
        // an error would end a PostgreSQL transaction
        Savepoint before = is("PostgreSQL") && !connection.getAutoCommit() ? connection.setSavepoint() : null;
        // MySQL's driver would run a query for its metadata
        try (PreparedStatement statement = connection.prepareStatement(mysql ? "PREPARE nvim_check FROM ?" : sql)) {
            if (mysql) {
                statement.setString(1, sql);
                statement.execute();
            } else if (before != null || is("PostgreSQL")) {
                statement.getMetaData(); // describes it on the server
            }
        } catch (SQLException e) {
            result.put("problem", message(e));
            result.put("position", position(e));
            result.put("state", e.getSQLState());
        }
        if (before != null) {
            if (dirty) {
                connection.rollback(before);
            } else {
                connection.rollback(); // no transaction stays open for this
            }
        }
    }

    private static void read(String id, ResultSet set, int limit, int skip, int longest, Map<String, Object> result)
            throws SQLException {
        ResultSetMetaData meta = set.getMetaData();
        List<Object> columns = new ArrayList<>();
        for (int i = 1; i <= meta.getColumnCount(); i++) {
            Map<String, Object> column = new LinkedHashMap<>();
            column.put("name", meta.getColumnLabel(i));
            column.put("jdbc", meta.getColumnType(i));
            column.put("type", String.valueOf(meta.getColumnTypeName(i)));
            columns.add(column);
        }
        List<Object> rows = new ArrayList<>();
        boolean more = false;
        for (int row = 0; set.next(); row++) {
            if (cancelled.contains(id)) {
                throw new SQLException("Cancelled");
            }
            if (row < skip) {
                continue;
            }
            if (limit > 0 && rows.size() == limit) {
                more = true;
                break;
            }
            List<Object> cells = new ArrayList<>();
            for (int i = 1; i <= columns.size(); i++) {
                cells.add(cell(set, i, meta.getColumnType(i), String.valueOf(meta.getColumnTypeName(i)), longest));
            }
            rows.add(cells);
        }
        result.put("columns", columns);
        result.put("rows", rows);
        result.put("more", more);
    }

    /** null, a string, or for what cannot be edited { text, size, binary }. */
    private static Object cell(ResultSet set, int i, int type, String typeName, int longest) throws SQLException {
        byte[] bytes = null;
        if (is("SQLite")) { // types belong to values, not to columns
            Object value = set.getObject(i);
            bytes = value instanceof byte[] ? (byte[]) value : null;
        } else if (Arrays.asList(Types.BINARY, Types.VARBINARY, Types.LONGVARBINARY, Types.BLOB).contains(type)
                && !typeName.equalsIgnoreCase("uuid")) {
            bytes = set.getBytes(i);
            if (bytes == null) {
                return null;
            }
        }
        String text;
        int size;
        if (bytes != null) {
            StringBuilder hex = new StringBuilder("0x");
            for (int b = 0; b < bytes.length && (longest == 0 || b < longest); b++) {
                hex.append(String.format("%02x", bytes[b]));
            }
            text = hex.toString();
            size = bytes.length;
        } else {
            text = set.getString(i);
            if (text == null || longest == 0 || text.length() <= longest) {
                return text;
            }
            size = text.length();
            text = text.substring(0, longest);
        }
        Map<String, Object> cell = new LinkedHashMap<>();
        cell.put("text", text);
        cell.put("size", size);
        cell.put("binary", bytes != null);
        return cell;
    }

    /** A value the user typed for a parameter. */
    private static void guess(PreparedStatement statement, int i, String value) throws SQLException {
        int type = Types.OTHER;
        if (!is("PostgreSQL") && !is("SQLite") && !byCatalog()) {
            try {
                type = statement.getParameterMetaData().getParameterType(i);
            } catch (SQLException | RuntimeException e) {
                // the driver cannot tell: go by what the value looks like
            }
        }
        if (type == Types.OTHER && value != null && !is("PostgreSQL")) {
            type = value.matches("-?(0|[1-9]\\d{0,17})") ? Types.BIGINT
                : value.matches("-?(0|[1-9]\\d*)\\.\\d+") ? Types.DECIMAL
                : value.matches("true|false") ? Types.BOOLEAN : Types.VARCHAR;
        }
        bind(statement, i, type, value);
    }

    private static void bind(PreparedStatement statement, int i, int type, String value) throws SQLException {
        if (value == null) {
            statement.setNull(i, is("PostgreSQL") || type == Types.OTHER ? Types.NULL : type);
            return;
        }
        if (is("PostgreSQL")) { // the server finds out the type, as for a quoted literal
            statement.setObject(i, value, Types.OTHER);
            return;
        }
        try {
            switch (type) {
                case Types.TINYINT: case Types.SMALLINT: case Types.INTEGER: case Types.BIGINT:
                    statement.setLong(i, Long.parseLong(value));
                    return;
                case Types.FLOAT: case Types.REAL: case Types.DOUBLE:
                    statement.setDouble(i, Double.parseDouble(value));
                    return;
                case Types.DECIMAL: case Types.NUMERIC:
                    if (is("SQLite")) { // would store a BigDecimal as text
                        statement.setDouble(i, Double.parseDouble(value));
                    } else {
                        statement.setBigDecimal(i, new BigDecimal(value));
                    }
                    return;
                case Types.BIT: case Types.BOOLEAN:
                    if (value.matches("(?i)true|false|0|1")) {
                        statement.setBoolean(i, value.equals("1") || value.equalsIgnoreCase("true"));
                        return;
                    }
                    break;
                case Types.DATE: case Types.TIMESTAMP:
                    if (is("Oracle")) { // reads strings in the session's own format
                        statement.setTimestamp(i, Timestamp.valueOf(value.length() == 10 ? value + " 00:00:00" : value));
                        return;
                    }
                    break;
                default:
            }
        } catch (IllegalArgumentException e) {
            // not a value of that type: the database says so better than we could
        }
        statement.setString(i, value);
    }

    /** Per statement: sql, number of parameters, then type and value of each. All or nothing. */
    private static void apply(List<String> args, Map<String, Object> result) throws SQLException {
        boolean auto = connection.getAutoCommit();
        Savepoint savepoint = null;
        if (auto) {
            connection.setAutoCommit(false);
        } else {
            savepoint = connection.setSavepoint();
        }
        int done = 0;
        try {
            for (int at = 0; at < args.size(); done++) {
                try (PreparedStatement statement = connection.prepareStatement(args.get(at))) {
                    int parameters = Integer.parseInt(args.get(at + 1));
                    for (int i = 0; i < parameters; i++) {
                        bind(statement, i + 1, Integer.parseInt(args.get(at + 2 + 2 * i)), args.get(at + 3 + 2 * i));
                    }
                    at += 2 + 2 * parameters;
                    int rows = statement.executeUpdate();
                    if (rows != 1) {
                        throw new SQLException("Change " + (done + 1) + " matches " + rows
                            + " rows instead of 1: the row was changed or deleted by somebody else");
                    }
                }
            }
            if (auto) {
                connection.commit();
            }
        } catch (SQLException | RuntimeException e) {
            if (auto) {
                connection.rollback();
            } else {
                connection.rollback(savepoint);
            }
            throw e;
        } finally {
            if (auto) {
                connection.setAutoCommit(true);
            }
        }
        result.put("count", done);
    }

    // ---- output ----------------------------------------------------------

    private static String message(Throwable error) {
        String text = error.getMessage() == null ? error.toString() : error.getMessage();
        Throwable cause = error;
        while (cause.getCause() != null && cause.getCause() != cause) {
            cause = cause.getCause();
        }
        return cause == error || cause.getMessage() == null || text.contains(cause.getMessage()) ? text
            : text + "\nCaused by: " + cause.getMessage();
    }

    /** 1-based character of the error, which only the PostgreSQL driver tells. */
    private static Object position(Throwable error) {
        try {
            Object details = error.getClass().getMethod("getServerErrorMessage").invoke(error);
            return details.getClass().getMethod("getPosition").invoke(details);
        } catch (ReflectiveOperationException | RuntimeException e) {
            return null;
        }
    }

    private static void write(StringBuilder json, Object value) {
        if (value == null || value instanceof Number || value instanceof Boolean) {
            json.append(value);
        } else if (value instanceof Map) {
            json.append('{');
            String separator = "";
            for (Map.Entry<?, ?> entry : ((Map<?, ?>) value).entrySet()) {
                json.append(separator);
                write(json, entry.getKey());
                json.append(':');
                write(json, entry.getValue());
                separator = ",";
            }
            json.append('}');
        } else if (value instanceof List) {
            json.append('[');
            String separator = "";
            for (Object item : (List<?>) value) {
                json.append(separator);
                write(json, item);
                separator = ",";
            }
            json.append(']');
        } else {
            json.append('"');
            for (char c : value.toString().toCharArray()) {
                if (c == '"' || c == '\\') {
                    json.append('\\').append(c);
                } else if (c < ' ') {
                    json.append(String.format("\\u%04x", (int) c));
                } else {
                    json.append(c);
                }
            }
            json.append('"');
        }
    }
}
]=] .. require("config.database.helper_metadata")
