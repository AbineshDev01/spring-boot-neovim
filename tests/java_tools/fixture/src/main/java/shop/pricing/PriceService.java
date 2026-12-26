package shop.pricing;

import org.springframework.context.ApplicationEventPublisher;
import org.springframework.stereotype.Service;

@Service
public class PriceService {
    private final ApplicationEventPublisher events;

    public PriceService(ApplicationEventPublisher events) {
        this.events = events;
    }

    public long price(String product, int amount) {
        events.publishEvent(new PriceAsked(product));
        return amount * 100L;
    }

    public boolean isCheap(String product) {
        return price(product, 1) < 200;
    }

    static String currency() {
        return "EUR";
    }
}
