-- Source of the MongoDB helper that client.lua compiles against the project's
-- own driver: one process per connected data source, the protocol of helper.lua,
-- Java 8 syntax. What to run comes as JSON from mongo_shell.lua.
return [=[
import com.mongodb.ConnectionString;
import com.mongodb.MongoClientSettings;
import com.mongodb.client.AggregateIterable;
import com.mongodb.client.ClientSession;
import com.mongodb.client.FindIterable;
import com.mongodb.client.MongoClient;
import com.mongodb.client.MongoClients;
import com.mongodb.client.MongoCollection;
import com.mongodb.client.MongoCursor;
import com.mongodb.client.MongoDatabase;
import java.io.BufferedReader;
import java.io.InputStreamReader;
import java.io.PrintStream;
import java.nio.charset.StandardCharsets;
import java.time.Instant;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Base64;
import java.util.Collections;
import java.util.Deque;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.TreeSet;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;
import org.bson.BsonDocument;
import org.bson.BsonObjectId;
import org.bson.BsonType;
import org.bson.BsonValue;
import org.bson.Document;
import org.bson.json.JsonMode;
import org.bson.json.JsonWriterSettings;

public final class NvimMongoHelper {
    private static final JsonWriterSettings PLAIN = JsonWriterSettings.builder().outputMode(JsonMode.RELAXED).build();
    private static final JsonWriterSettings SHELL = JsonWriterSettings.builder().outputMode(JsonMode.SHELL).build();
    private static final int NUMBER = 8; // java.sql.Types.DOUBLE: aligned to the right
    private static PrintStream out;
    private static MongoClient client;
    private static String current;
    private static boolean readOnly;
    private static boolean transactions;
    private static volatile String runningId;
    private static volatile BsonDocument runningSession;
    private static final Set<String> cancelled = ConcurrentHashMap.newKeySet();

    public static void main(String[] args) throws Exception {
        out = new PrintStream(System.out, false, "UTF-8");
        System.setOut(System.err);
        java.util.logging.LogManager.getLogManager().reset(); // the driver logs every connection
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
        System.exit(0);
    }

    /** Ends the session of the running operation, which ends that on the server. */
    private static void cancel(String id) {
        cancelled.add(id);
        Thread thread = new Thread(() -> {
            try {
                while (id.equals(runningId)) {
                    BsonDocument session = runningSession;
                    if (session != null) {
                        client.getDatabase("admin").runCommand(
                            new Document("killSessions", Collections.singletonList(session)));
                    }
                    Thread.sleep(200);
                }
            } catch (RuntimeException | InterruptedException e) {
                System.err.println("cancel: " + e);
            }
        });
        thread.setDaemon(true);
        thread.start();
    }

    private static void answer(String id, String command, List<String> arguments) {
        Document result = new Document();
        long started = System.nanoTime();
        runningId = id;
        try {
            if (cancelled.contains(id)) {
                throw new IllegalStateException("Cancelled");
            }
            execute(command, arguments, result);
        } catch (Throwable e) {
            result.clear();
            result.put("error", message(e));
        }
        runningId = null;
        runningSession = null;
        if (cancelled.remove(id) && result.containsKey("error")) {
            result.put("cancelled", true);
        }
        result.put("id", Integer.valueOf(id));
        result.put("ms", (System.nanoTime() - started) / 1000000);
        out.println(result.toJson(PLAIN));
        out.flush();
    }

    static String message(Throwable error) {
        String text = error.getMessage() == null ? error.toString() : error.getMessage();
        // "Command failed with error 26 (NamespaceNotFound): '...' on server x. The full response is ..."
        return text.replaceFirst("(?s)\\.? The full response is \\{.*$", "");
    }

    private static void execute(String command, List<String> args, Document result) {
        switch (command) {
            case "connect": connect(args, result); break;
            case "readonly": readOnly = args.get(0).equals("1"); break;
            case "use": current = args.get(0); break;
            case "command": // database, command: the reply as it is
                try (ClientSession session = session()) {
                    result.put("reply", database(args.get(0)).runCommand(session, BsonDocument.parse(args.get(1)),
                        BsonDocument.class).toJson(PLAIN));
                }
                break;
            case "fields": fields(args, result); break;
            case "run":
                if (readOnly && !args.get(4).equals("1")) {
                    throw new IllegalStateException("The connection is read-only");
                }
                try (ClientSession session = session()) {
                    run(session, BsonDocument.parse(args.get(0)), Integer.parseInt(args.get(1)),
                        Integer.parseInt(args.get(2)), Integer.parseInt(args.get(3)), result);
                }
                break;
            case "apply":
                if (readOnly) {
                    throw new IllegalStateException("The connection is read-only");
                }
                MongoChanges.apply(transactions, BsonDocument.parse(args.get(0)), result);
                break;
            default: throw new IllegalStateException("Every change is written at once here, there is nothing to " + command);
        }
    }

    private static void connect(List<String> args, Document result) {
        ConnectionString url = new ConnectionString(args.get(0));
        client = MongoClients.create(MongoClientSettings.builder().applyConnectionString(url)
            .applyToClusterSettings(settings -> settings.serverSelectionTimeout(10, TimeUnit.SECONDS)).build());
        current = url.getDatabase() == null ? "test" : url.getDatabase();
        readOnly = args.get(1).equals("1");
        Document hello;
        try {
            hello = client.getDatabase("admin").runCommand(new Document("hello", 1));
        } catch (com.mongodb.MongoCommandException e) { // before 4.4
            hello = client.getDatabase("admin").runCommand(new Document("isMaster", 1));
        }
        transactions = hello.containsKey("setName") || "isdbgrid".equals(hello.get("msg"));
        String version = "";
        try {
            version = client.getDatabase("admin").runCommand(new Document("buildInfo", 1)).getString("version");
        } catch (com.mongodb.MongoCommandException e) {
            // not for this user
        }
        result.put("product", "MongoDB");
        result.put("version", version);
        result.put("current", current);
    }

    static ClientSession session() {
        ClientSession session = client.startSession();
        runningSession = session.getServerSession().getIdentifier();
        return session;
    }

    private static MongoDatabase database(String name) {
        return client.getDatabase(name == null ? current : name);
    }

    static MongoCollection<BsonDocument> collection(BsonDocument spec) {
        return database(spec).getCollection(spec.getString("collection").getValue(), BsonDocument.class);
    }

    private static MongoDatabase database(BsonDocument spec) {
        return database(spec.isString("db") ? spec.getString("db").getValue() : null);
    }

    // ---- statements ------------------------------------------------------

    private static void run(ClientSession session, BsonDocument spec, int limit, int skip, int longest, Document result) {
        List<BsonDocument> rows = new ArrayList<>();
        boolean more = false;
        switch (spec.getString("op").getValue()) {
            case "find": {
                int wanted = limit == 0 ? 0 : limit + 1;
                int own = number(spec, "limit");
                if (own > 0) { // the statement's own limit
                    wanted = wanted == 0 ? own - skip : Math.min(wanted, own - skip);
                    if (wanted <= 0) {
                        break;
                    }
                }
                FindIterable<BsonDocument> found = collection(spec).find(session, spec.getDocument("filter"))
                    .skip(number(spec, "skip") + skip).limit(wanted).maxTime(number(spec, "maxTimeMS"), TimeUnit.MILLISECONDS)
                    .projection(document(spec, "projection")).sort(document(spec, "sort"));
                if (spec.isString("hint")) {
                    found.hintString(spec.getString("hint").getValue());
                } else if (spec.containsKey("hint")) {
                    found.hint(spec.getDocument("hint"));
                }
                more = read(found.iterator(), limit, 0, rows);
                break;
            }
            case "aggregate": {
                List<BsonDocument> stages = new ArrayList<>();
                for (BsonValue stage : spec.getArray("pipeline")) {
                    stages.add(stage.asDocument());
                }
                AggregateIterable<BsonDocument> found = collection(spec).aggregate(session, stages);
                if (spec.containsKey("allowDiskUse")) {
                    found.allowDiskUse(spec.getBoolean("allowDiskUse").getValue());
                }
                more = read(found.iterator(), limit, skip, rows);
                break;
            }
            case "insert": {
                List<BsonDocument> documents = new ArrayList<>();
                for (BsonValue value : spec.getArray("documents")) {
                    documents.add(withId(value.asDocument()));
                }
                collection(spec).insertMany(session, documents);
                for (BsonDocument document : documents) {
                    rows.add(new BsonDocument("insertedId", document.get("_id")));
                }
                break;
            }
            default: {
                BsonDocument reply = database(spec).runCommand(session, spec.getDocument("command"), BsonDocument.class);
                if (reply.containsKey("writeErrors")) {
                    throw new IllegalStateException(
                        reply.getArray("writeErrors").get(0).asDocument().getString("errmsg").getValue());
                } else if (reply.containsKey("writeConcernError")) {
                    throw new IllegalStateException("Written, but: "
                        + reply.getDocument("writeConcernError").getString("errmsg").getValue());
                }
                BsonValue picked = spec.isString("pick") ? reply.get(spec.getString("pick").getValue())
                    : reply.isDocument("cursor") ? reply.getDocument("cursor").get("firstBatch") : null;
                String name = spec.isString("pick") ? spec.getString("pick").getValue() : "value";
                if (picked != null && picked.isArray()) {
                    List<BsonValue> values = picked.asArray();
                    int from = Math.min(skip, values.size());
                    int to = limit == 0 ? values.size() : Math.min(from + limit, values.size());
                    more = to < values.size();
                    for (BsonValue value : values.subList(from, to)) {
                        rows.add(value.isDocument() ? value.asDocument() : new BsonDocument(name, value));
                    }
                } else if (picked != null) {
                    rows.add(new BsonDocument(name.equals("n") ? "count" : name, picked));
                } else {
                    reply.keySet().removeAll(Arrays.asList("$clusterTime", "operationTime", "electionId", "opTime"));
                    rows.add(reply);
                }
            }
        }
        table(rows, longest, result);
        result.put("more", more);
    }

    private static boolean read(MongoCursor<BsonDocument> cursor, int limit, int skip, List<BsonDocument> rows) {
        try {
            for (int i = 0; cursor.hasNext(); i++) {
                BsonDocument document = cursor.next();
                if (i < skip) {
                    continue;
                }
                if (limit > 0 && rows.size() == limit) {
                    return true;
                }
                rows.add(document);
            }
            return false;
        } finally {
            cursor.close();
        }
    }

    private static int number(BsonDocument spec, String name) {
        return spec.containsKey(name) ? spec.getNumber(name).intValue() : 0;
    }

    private static BsonDocument document(BsonDocument spec, String name) {
        return spec.containsKey(name) ? spec.getDocument(name) : null;
    }

    static BsonDocument withId(BsonDocument document) {
        if (document.containsKey("_id")) {
            return document;
        }
        BsonDocument result = new BsonDocument("_id", new BsonObjectId());
        result.putAll(document);
        return result;
    }

    // ---- rows ------------------------------------------------------------

    /** A column per top-level field. */
    private static void table(List<BsonDocument> documents, int longest, Document result) {
        Map<String, Set<String>> types = new LinkedHashMap<>();
        for (BsonDocument document : documents) {
            for (Map.Entry<String, BsonValue> field : document.entrySet()) {
                Set<String> known = types.computeIfAbsent(field.getKey(), key -> new TreeSet<>());
                if (!field.getValue().isNull()) {
                    known.add(type(field.getValue()));
                }
            }
        }
        List<Object> columns = new ArrayList<>();
        for (Map.Entry<String, Set<String>> field : types.entrySet()) {
            Document column = new Document("name", field.getKey()).append("type", String.join("|", field.getValue()));
            if (!field.getValue().isEmpty() && Arrays.asList("int", "long", "double", "decimal").containsAll(field.getValue())) {
                column.append("jdbc", NUMBER);
            }
            columns.add(column);
        }
        List<Object> rows = new ArrayList<>();
        for (BsonDocument document : documents) {
            List<Object> cells = new ArrayList<>();
            for (String name : types.keySet()) {
                cells.add(cell(document.get(name), longest));
            }
            rows.add(cells);
        }
        result.put("columns", columns);
        result.put("rows", rows);
    }

    /** null, a string, or { text, size, type }; without the type when it was cut. */
    private static Object cell(BsonValue value, int longest) {
        if (value == null) {
            return new Document("text", "").append("size", 0).append("type", "missing");
        } else if (value.isNull()) {
            return null;
        }
        String text = text(value);
        boolean cut = longest > 0 && text.length() > longest;
        if (value.isString() && !cut) {
            return text;
        }
        Document cell = new Document("text", cut ? text.substring(0, longest) : text).append("size", text.length());
        return cut ? cell : cell.append("type", type(value));
    }

    /** Simple values as they are, others as the shell would write them. */
    private static String text(BsonValue value) {
        switch (value.getBsonType()) {
            case STRING: return value.asString().getValue();
            case INT32: return String.valueOf(value.asInt32().getValue());
            case INT64: return String.valueOf(value.asInt64().getValue());
            case DOUBLE: return String.valueOf(value.asDouble().getValue());
            case DECIMAL128: return value.asDecimal128().getValue().toString();
            case BOOLEAN: return String.valueOf(value.asBoolean().getValue());
            case OBJECT_ID: return value.asObjectId().getValue().toHexString();
            case DATE_TIME: return Instant.ofEpochMilli(value.asDateTime().getValue()).toString();
            default:
                String json = new BsonDocument("v", value).toJson(SHELL);
                return json.substring(json.indexOf(':') + 1, json.length() - 1).trim();
        }
    }

    private static String type(BsonValue value) {
        BsonType type = value.getBsonType();
        switch (type) {
            case INT32: return "int";
            case INT64: return "long";
            case DECIMAL128: return "decimal";
            case BOOLEAN: return "bool";
            case DATE_TIME: return "date";
            case OBJECT_ID: return "objectId";
            case DOCUMENT: return "object";
            case BINARY: return "binData";
            case REGULAR_EXPRESSION: return "regex";
            default: return type.name().toLowerCase();
        }
    }

    // ---- structure -------------------------------------------------------

    /** database, collection: [path, types, whether every sampled document has it] of a sample. */
    private static void fields(List<String> args, Document result) {
        Map<String, Set<String>> types = new LinkedHashMap<>();
        Map<String, Integer> counts = new LinkedHashMap<>();
        int documents = 0;
        try (ClientSession session = session();
                MongoCursor<BsonDocument> cursor = database(args.get(0)).getCollection(args.get(1), BsonDocument.class)
                    .aggregate(session, Collections.singletonList(BsonDocument.parse("{$sample: {size: 100}}")))
                    .maxTime(10, TimeUnit.SECONDS).iterator()) {
            while (cursor.hasNext()) {
                collect("", cursor.next(), 0, types, counts);
                documents++;
            }
        }
        List<Object> fields = new ArrayList<>();
        for (Map.Entry<String, Set<String>> field : types.entrySet()) {
            if (field.getValue().size() > 1 && field.getValue().stream().anyMatch(type -> type.startsWith("array<"))) {
                field.getValue().remove("array"); // the empty ones
            }
            fields.add(Arrays.asList(field.getKey(), String.join("|", field.getValue()),
                counts.get(field.getKey()) >= documents));
        }
        result.put("fields", fields);
    }

    private static void collect(String prefix, BsonDocument document, int depth, Map<String, Set<String>> types,
            Map<String, Integer> counts) {
        for (Map.Entry<String, BsonValue> field : document.entrySet()) {
            String path = prefix + field.getKey();
            BsonValue value = field.getValue();
            if (types.size() >= 500 && !types.containsKey(path)) {
                return; // keys that are data
            }
            counts.merge(path, 1, Integer::sum);
            Set<String> known = types.computeIfAbsent(path, key -> new TreeSet<>());
            if (value.isArray()) {
                Set<String> items = new TreeSet<>();
                for (BsonValue item : value.asArray()) {
                    items.add(type(item));
                }
                known.add("array" + (items.isEmpty() ? "" : "<" + String.join("|", items) + ">"));
                for (BsonValue item : value.asArray()) {
                    if (item.isDocument() && depth < 5) {
                        collect(path + ".", item.asDocument(), depth + 1, types, counts);
                    }
                }
            } else {
                known.add(type(value));
                if (value.isDocument() && depth < 5) {
                    collect(path + ".", value.asDocument(), depth + 1, types, counts);
                }
            }
        }
    }
}
]=] .. require("config.database.mongo_helper_changes")
