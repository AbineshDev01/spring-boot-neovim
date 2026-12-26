package shop.pricing;

import org.aspectj.lang.annotation.Aspect;
import org.aspectj.lang.annotation.Before;
import org.springframework.context.event.EventListener;
import org.springframework.stereotype.Component;

@Aspect
@Component
public class PriceLog {
    @Before("execution(* shop.pricing.PriceService.price(..))")
    public void beforePrice() {}

    @EventListener
    public void onAsked(PriceAsked asked) {}
}
