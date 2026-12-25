package demo;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertTrue;

import org.junit.jupiter.api.Disabled;
import org.junit.jupiter.api.Nested;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.params.ParameterizedTest;
import org.junit.jupiter.params.provider.ValueSource;

class ProbeTests {

    @Test
    void passes() {
        System.out.println("hello from passes");
        System.err.println("and stderr from passes");
        System.out.print("no newline at the end");
    }

    @Test
    void sees_config_env() {
        assertEquals("from-config", System.getenv("PROBE_TEST_ENV"));
    }

    @Test
    void failsOnPurpose() {
        System.out.println("about to fail");
        App.explode();
    }

    @Test
    void slowPasses() throws InterruptedException {
        System.out.println("slow test starting");
        Thread.sleep(2500);
        System.out.println("slow test done");
    }

    @Test
    @Disabled("not today")
    void ignored() {
    }

    @ParameterizedTest
    @ValueSource(ints = {1, 2, 3})
    void parameterized(int n) {
        System.out.println("value " + n);
        assertTrue(n != 2);
    }

    void notATest() {
    }

    @Nested
    class Inner {

        @Test
        void innerPasses() {
            System.out.println("hello from innerPasses");
        }
    }
}
