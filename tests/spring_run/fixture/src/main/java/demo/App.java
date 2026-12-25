package demo;

import org.springframework.boot.SpringApplication;
import org.springframework.boot.autoconfigure.SpringBootApplication;

@SpringBootApplication
public class App {
    public static void main(String[] args) {
        System.out.println("env=" + System.getenv("PROBE_VAR") + " cwd=" + System.getProperty("user.dir"));
        if (args.length > 0) {
            explode();
        }
        SpringApplication.run(App.class, args);
    }

    public static void explode() {
        throw new IllegalStateException("outer", new IllegalArgumentException("root cause"));
    }
}
