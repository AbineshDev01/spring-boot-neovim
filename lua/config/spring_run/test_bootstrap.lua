-- Source of the JUnit Platform bootstrap that test_runner.lua compiles.
--
-- Only APIs stable across junit-platform 1.x/6.x:
-- LauncherFactory, LauncherDiscoveryRequestBuilder, DiscoverySelectors,
-- TestExecutionListener, MethodSource.
return [=[
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.io.PrintStream;
import java.lang.reflect.Method;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import org.junit.platform.engine.DiscoverySelector;
import org.junit.platform.engine.TestExecutionResult;
import org.junit.platform.engine.TestSource;
import org.junit.platform.engine.discovery.DiscoverySelectors;
import org.junit.platform.engine.support.descriptor.ClassSource;
import org.junit.platform.engine.support.descriptor.MethodSource;
import org.junit.platform.launcher.Launcher;
import org.junit.platform.launcher.LauncherDiscoveryRequest;
import org.junit.platform.launcher.TestExecutionListener;
import org.junit.platform.launcher.TestIdentifier;
import org.junit.platform.launcher.TestPlan;
import org.junit.platform.launcher.core.LauncherDiscoveryRequestBuilder;
import org.junit.platform.launcher.core.LauncherFactory;

/** Prints NEOTEST|status|class|method(types)|log file|detail lines for JUnit Platform tests and
 * captures each test's stdout/stderr into its own log file, IntelliJ-style. */
public final class JavaAnalyzerTestBootstrap {
    private static final String PREFIX = "NEOTEST|";
    private static final String SELECT_CLASS = "--select-class=";
    private static final String SELECT_METHOD = "--select-method=";
    private static final String LOG_DIR = "--log-dir=";
    private static int reportedCount = 0;
    private static Path logDir;
    private static ConsoleFile consoleFile;
    private static int failedCount = 0;

    public static void main(String[] args) {
        List<DiscoverySelector> selectors = new ArrayList<>();
        for (String arg : args) {
            if (arg.startsWith(SELECT_CLASS)) {
                selectors.add(DiscoverySelectors.selectClass(arg.substring(SELECT_CLASS.length())));
            } else if (arg.startsWith(SELECT_METHOD)) {
                addMethod(selectors, arg.substring(SELECT_METHOD.length()));
            } else if (arg.startsWith(LOG_DIR)) {
                logDir = Paths.get(arg.substring(LOG_DIR.length()));
            }
        }
        if (selectors.isEmpty()) {
            System.err.println(PREFIX + "ERROR|no selectors given");
            System.exit(2);
        }
        if (logDir != null) {
            try {
                Files.createDirectories(logDir);
            } catch (IOException e) {
                System.err.println(PREFIX + "ERROR|cannot create log dir " + logDir);
                logDir = null;
            }
        }
        if (logDir != null) {
            try {
                // the whole-run console log: everything the process prints,
                // teed from startup so the console can be followed live
                // while tests run (per-test capture stacks on top of this)
                consoleFile = new ConsoleFile(new FileOutputStream(logDir.resolve("console.log").toFile()));
                events = new PrintStream(
                    new FileOutputStream(logDir.resolve("events.log").toFile()), true, "UTF-8");
                PrintStream realOut = System.out;
                PrintStream realErr = System.err;
                System.setOut(new PrintStream(new TeeOutputStream(realOut, consoleFile), true));
                System.setErr(new PrintStream(new TeeOutputStream(realErr, consoleFile), true));
            } catch (IOException e) {
                System.err.println(PREFIX + "ERROR|cannot open console log: " + e);
            }
        }
        LauncherDiscoveryRequest request = LauncherDiscoveryRequestBuilder.request()
            .selectors(selectors)
            .build();
        Launcher launcher = LauncherFactory.create();
        TestPlan plan = launcher.discover(request);
        launcher.execute(request, new TestExecutionListener() {
            @Override
            public void testPlanExecutionStarted(TestPlan running) {
                for (TestIdentifier root : running.getRoots()) {
                    planEvent(running, root);
                }
            }

            @Override
            public void dynamicTestRegistered(TestIdentifier id) {
                nodeEvent(id);
            }

            @Override
            public void executionStarted(TestIdentifier id) {
                startEvent(id);
                if (id.isTest()) {
                    startCapture(id);
                }
            }

            @Override
            public void executionSkipped(TestIdentifier id, String reason) {
                event("SKIP", nodeId(id.getUniqueId()), clean(reason));
                report("skipped", id, null);
                // a @Disabled class is skipped as a whole: its tests get no
                // events of their own
                for (TestIdentifier child : plan.getDescendants(id)) {
                    report("skipped", child, null);
                }
            }

            @Override
            public void executionFinished(TestIdentifier id, TestExecutionResult result) {
                if (id.isTest()) {
                    report(result.getStatus() == TestExecutionResult.Status.SUCCESSFUL ? "passed"
                        : result.getStatus() == TestExecutionResult.Status.ABORTED ? "skipped"
                        : "failed", id, result.getThrowable().orElse(null));
                    stopCapture();
                    recordDiff(id, result.getThrowable().orElse(null));
                } else if (result.getStatus() == TestExecutionResult.Status.FAILED) {
                    // container-level failure: class or engine initialization problem
                    System.out.println(PREFIX + "CONTAINER-FAILED|" + id.getDisplayName());
                    result.getThrowable().ifPresent(t -> t.printStackTrace(System.err));
                    failedCount++;
                }
                finishEvent(id, result.getStatus());
            }
        });
        System.out.flush();
        System.err.flush();
        if (reportedCount == 0) {
            int tests = countLeaves(plan);
            if (tests == 0) {
                System.err.println(PREFIX + "ERROR|no tests discovered (missing engine? JUnit 4 needs junit-vintage-engine)");
                exit(2);
            }
            System.err.println(PREFIX + "ERROR|no test results reported for " + tests + " discovered tests");
            exit(2);
        }
        exit(failedCount > 0 ? 1 : 0);
    }

    private static void exit(int code) {
        event("END", code);
        System.exit(code);
    }

    /** Selects by name, so test methods with parameters (parameterized tests,
     * injected fixtures) resolve too: selectMethod("C#m") finds only m(). */
    private static void addMethod(List<DiscoverySelector> selectors, String spec) {
        int hash = spec.indexOf('#');
        String name = spec.substring(hash + 1);
        if (name.endsWith(")")) { // one particular overload
            selectors.add(DiscoverySelectors.selectMethod(spec));
            return;
        }
        int before = selectors.size();
        try {
            Class<?> type = Class.forName(spec.substring(0, hash), false,
                Thread.currentThread().getContextClassLoader());
            for (Class<?> c = type; c != null && selectors.size() == before; c = c.getSuperclass()) {
                for (Method method : c.getDeclaredMethods()) {
                    if (method.getName().equals(name) && !method.isSynthetic()) {
                        selectors.add(DiscoverySelectors.selectMethod(type, method));
                    }
                }
            }
        } catch (ClassNotFoundException | LinkageError e) {
            // fall through: JUnit reports the unresolvable selector itself
        }
        if (selectors.size() == before) {
            selectors.add(DiscoverySelectors.selectMethod(spec));
        }
    }

    // ---- events.log: the test tree, for the test console ----------------
    //
    //   NODE   id parentId test|container class method displayName paramTypes
    //   START  id consoleOffset
    //   FINISH id consoleOffset passed|failed|aborted millis
    //   SKIP   id reason
    //   DIFF   id (its values are in <id>.expected and <id>.actual)
    //   END    exitCode
    //
    // Tab-separated. Offsets are byte positions in console.log, so the output
    // of any node, containers included, is a slice of that file.

    private static PrintStream events;
    private static final Map<String, Integer> nodeIds = new HashMap<>();
    private static final Map<String, Long> startTimes = new HashMap<>();

    private static synchronized void event(Object... fields) {
        if (events == null) {
            return;
        }
        StringBuilder line = new StringBuilder();
        for (Object field : fields) {
            line.append(line.length() == 0 ? "" : "\t").append(field);
        }
        // one write per event, "\n" on every platform
        events.print(line.append('\n'));
        events.flush();
    }

    private static String clean(String text) {
        return text == null ? "" : text.replaceAll("[\\t\\r\\n]+", " ");
    }

    private static synchronized int nodeId(String uniqueId) {
        Integer id = nodeIds.get(uniqueId);
        if (id == null) {
            id = nodeIds.size() + 1;
            nodeIds.put(uniqueId, id);
        }
        return id;
    }

    private static void planEvent(TestPlan plan, TestIdentifier id) {
        nodeEvent(id);
        for (TestIdentifier child : plan.getChildren(id)) {
            planEvent(plan, child);
        }
    }

    private static void nodeEvent(TestIdentifier id) {
        String className = "";
        String methodName = "";
        String types = "";
        TestSource source = id.getSource().orElse(null);
        if (source instanceof MethodSource) {
            className = ((MethodSource) source).getClassName();
            methodName = ((MethodSource) source).getMethodName();
            types = parameterTypes((MethodSource) source);
        } else if (source instanceof ClassSource) {
            className = ((ClassSource) source).getClassName();
        }
        int parent = id.getParentId().map(JavaAnalyzerTestBootstrap::nodeId).orElse(0);
        event("NODE", nodeId(id.getUniqueId()), parent, id.isTest() ? "test" : "container",
            className, methodName, clean(id.getDisplayName()), types);
    }

    private static String parameterTypes(MethodSource method) {
        String types = method.getMethodParameterTypes();
        return types == null ? "" : types.replace(" ", "");
    }

    /** Overloads differ in their parameter types only. */
    private static String signature(MethodSource method) {
        return method.getMethodName() + "(" + parameterTypes(method) + ")";
    }

    /** Reflection, because not every test classpath has opentest4j. */
    private static void recordDiff(TestIdentifier id, Throwable error) {
        Class<?> type = error == null || logDir == null ? null : error.getClass();
        while (type != null && !type.getName().equals("org.opentest4j.AssertionFailedError")) {
            type = type.getSuperclass();
        }
        if (type == null) {
            return;
        }
        try {
            if ((Boolean) type.getMethod("isExpectedDefined").invoke(error)
                && (Boolean) type.getMethod("isActualDefined").invoke(error)) {
                for (String side : new String[] {"Expected", "Actual"}) {
                    Object value = type.getMethod("get" + side).invoke(error);
                    String text = String.valueOf(
                        value.getClass().getMethod("getStringRepresentation").invoke(value));
                    Files.write(logDir.resolve(nodeId(id.getUniqueId()) + "." + side.toLowerCase()),
                        text.getBytes(StandardCharsets.UTF_8));
                }
                event("DIFF", nodeId(id.getUniqueId()));
            }
        } catch (ReflectiveOperationException | IOException | RuntimeException e) {
            // no diff then: the message and stack trace are in the log anyway
        }
    }

    private static long consoleOffset() {
        return consoleFile == null ? 0 : consoleFile.position();
    }

    private static synchronized void startEvent(TestIdentifier id) {
        event("START", nodeId(id.getUniqueId()), consoleOffset());
        startTimes.put(id.getUniqueId(), System.nanoTime());
    }

    private static synchronized void finishEvent(TestIdentifier id, TestExecutionResult.Status status) {
        Long started = startTimes.remove(id.getUniqueId());
        long millis = started == null ? 0 : (System.nanoTime() - started) / 1_000_000;
        String name = status == TestExecutionResult.Status.SUCCESSFUL ? "passed"
            : status == TestExecutionResult.Status.ABORTED ? "aborted" : "failed";
        event("FINISH", nodeId(id.getUniqueId()), consoleOffset(), name, millis);
    }

    // ---- per-test log capture -------------------------------------------

    /** Writes to two streams: the process console and the test's log file. */
    private static final class TeeOutputStream extends OutputStream {
        private final OutputStream console;
        private final OutputStream file;

        TeeOutputStream(OutputStream console, OutputStream file) {
            this.console = console;
            this.file = file;
        }

        @Override
        public void write(int b) throws IOException {
            console.write(b);
            file.write(b);
        }

        @Override
        public void write(byte[] bytes, int off, int len) throws IOException {
            console.write(bytes, off, len);
            file.write(bytes, off, len);
        }

        @Override
        public void flush() throws IOException {
            console.flush();
            file.flush();
        }
    }

    /** console.log, with its length tracked for the offsets in events.log. */
    private static final class ConsoleFile extends OutputStream {
        private final OutputStream file;
        private long position = 0;
        private int last = '\n';

        ConsoleFile(OutputStream file) {
            this.file = file;
        }

        @Override
        public synchronized void write(int b) throws IOException {
            file.write(b);
            position++;
            last = b;
        }

        @Override
        public synchronized void write(byte[] bytes, int off, int len) throws IOException {
            if (len > 0) {
                file.write(bytes, off, len);
                position += len;
                last = bytes[off + len - 1];
            }
        }

        synchronized long position() {
            return position;
        }

        synchronized boolean atLineStart() {
            return last == '\n';
        }
    }

    private static PrintStream capturedOut;
    private static PrintStream capturedErr;
    private static FileOutputStream logFile;

    private static String logFileName(MethodSource method) {
        String name = (method.getClassName() + "." + signature(method)).replaceAll("[^\\w.$(),]", "_");
        // file systems stop at 255 bytes
        return (name.length() <= 200 ? name
            : name.substring(0, 200) + "_" + Integer.toHexString(name.hashCode())) + ".log";
    }

    private static void startCapture(TestIdentifier id) {
        if (logDir == null) {
            return;
        }
        TestSource source = id.getSource().orElse(null);
        if (!(source instanceof MethodSource)) {
            return;
        }
        MethodSource method = (MethodSource) source;
        try {
            FileOutputStream out = new FileOutputStream(
                logDir.resolve(logFileName(method)).toFile(),
                true); // append: every invocation of a parameterized test lands here
            // keep the real console streams: teeing means the run output
            // window still shows everything, interleaved as it happened
            PrintStream realOut = System.out;
            PrintStream realErr = System.err;
            System.setOut(new PrintStream(new TeeOutputStream(realOut, out), true));
            System.setErr(new PrintStream(new TeeOutputStream(realErr, out), true));
            logFile = out;
            capturedOut = realOut;
            capturedErr = realErr;
        } catch (IOException e) {
            System.err.println(PREFIX + "ERROR|cannot open test log: " + e);
        }
    }

    private static void stopCapture() {
        if (logFile == null) {
            return;
        }
        System.setOut(capturedOut);
        System.setErr(capturedErr);
        try {
            logFile.close();
        } catch (IOException e) {
            // best-effort: a failed close loses nothing already written
        }
        logFile = null;
    }

    private static void report(String status, TestIdentifier id, Throwable error) {
        TestSource source = id.getSource().orElse(null);
        if (!(source instanceof MethodSource)) {
            return; // class/engine containers have ClassSource; nothing to map
        }
        MethodSource method = (MethodSource) source;
        String detail = "";
        if (error != null) {
            detail = error.getMessage() == null ? error.toString() : error.getMessage();
            // one line, no separators: the protocol is pipe-delimited
            detail = detail.replace('|', ' ').replaceAll("[\\r\\n]+", " ");
            if (detail.length() > 300) {
                detail = detail.substring(0, 300);
            }
        }
        if (consoleFile != null && !consoleFile.atLineStart()) {
            System.out.println(); // the test left an unfinished line behind
        }
        System.out.println(PREFIX + status + "|" + method.getClassName() + "|"
            + signature(method) + "|" + (logFile == null ? "" : logFileName(method)) + "|" + detail);
        System.out.flush();
        reportedCount++;
        if (status.equals("failed")) {
            failedCount++;
        }
        if (error != null) {
            error.printStackTrace(System.err);
        }
    }

    private static int countLeaves(TestPlan plan) {
        int count = 0;
        for (TestIdentifier root : plan.getRoots()) {
            count += countLeaves(plan, root);
        }
        return count;
    }

    private static int countLeaves(TestPlan plan, TestIdentifier id) {
        if (id.isTest()) {
            return 1;
        }
        int count = 0;
        for (TestIdentifier child : plan.getChildren(id)) {
            count += countLeaves(plan, child);
        }
        return count;
    }
}
]=]
