package shop;

import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;
import shop.pricing.PriceService;

@RestController
public class OrderController extends BaseController {
    private final PriceService prices;

    public OrderController(PriceService prices) {
        this.prices = prices;
    }

    @GetMapping("/orders/{product}/price")
    public long price(@PathVariable String product, @RequestParam(defaultValue = "1") int amount) {
        return prices.price(product, amount);
    }

    String greeting() {
        return prices.isCheap("tea") ? "cheap" : "dear";
    }
}
