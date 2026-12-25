package demo.more;

import static org.junit.jupiter.api.Assertions.assertEquals;

import org.junit.jupiter.api.MethodOrderer;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.TestInfo;
import org.junit.jupiter.api.TestMethodOrder;

@TestMethodOrder(MethodOrderer.MethodName.class)
class OverloadTests {
    // broken

    @Test
    void quick() {
        System.out.println("quick output");
    }

    @Test
    void same(TestInfo info) {
        System.out.println("injected overload");
        assertEquals("one\ntwo\nthree", "one\n2\nthree");
    }

    @Test
    void same() {
        System.out.println("plain overload");
    }

    @Test
    void slowest() throws InterruptedException {
        Thread.sleep(300);
    }
}
