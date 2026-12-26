package demo;

import jakarta.persistence.Entity;
import jakarta.persistence.Id;
import jakarta.persistence.Table;

@Entity
public class OrderItem {
    @Id
    Long id;
    String productName;
}

@Entity
@Table(name = "customers", schema = "PUBLIC")
class Customer {
    @Id
    Long id;
}
