package demo;

import java.util.List;
import org.springframework.data.jpa.repository.JpaRepository;
import org.springframework.data.jpa.repository.Query;

interface OrderItemRepository extends JpaRepository<OrderItem, Long> {
    @Query(value = """
            select id, product_name
              from order_item
             where id in (:ids) and product_name <> 'it''s "x"'
            """, nativeQuery = true)
    List<OrderItem> inTextBlock(List<Long> ids);

    @Query(nativeQuery = true, value = "select count(*) as total " // a comment with "quotes"
        + "from order_item where id > ?1")
    long concatenated(long min);

    @Query("select o from OrderItem o")
    List<OrderItem> jpql();

    @Query(value = "select * from order_item where id = " + Constants.ID, nativeQuery = true)
    List<OrderItem> constant();
}
