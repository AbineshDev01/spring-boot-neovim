package demo.more;

import demo.App;
import org.junit.jupiter.api.Test;
import org.springframework.boot.test.context.SpringBootTest;

@SpringBootTest(classes = App.class)
class AppContextTests {

    @Test
    void contextLoads() {
        System.out.println("context is up");
        System.out.println("plain \u001b[31mred\u001b[0m \u001b[1;32mok\u001b[m end");
    }
}
