//! 交易域 · 订单子域持久层（库存原语）：SKU 库存返还 / 销量回退。

const std = @import("std");
const crud = @import("zent").crud_helpers;

pub fn Ops(comptime Store: type) type {
    return struct {
        // ── 商品域库存原语的交易侧内联副本 ────────────────────
        // 取消/失败链路需直接增补 SKU 库存、扣减销量；实现与 CatalogStore 同款
        // crud.increment 单行语句。表归属商品域，但为避免子域之间互相持引用而内联。
        pub fn restoreSkuStockOn(_: *Store, client: anytype, sku_id: i64, n: i64) !void {
            const sp = client.shop_product_sku.predicates;
            _ = crud.increment(client.shop_product_sku, "stock", n, &.{sp.idEQ(.{ .int = sku_id })}) catch |err| {
                std.log.err("[shop] 返还 SKU 库存失败 sku_id={d} n={d}: {s}", .{ sku_id, n, @errorName(err) });
            };
        }

        pub fn restoreSkuStock(self: *Store, sku_id: i64, n: i64) !void {
            return self.restoreSkuStockOn(self.client, sku_id, n);
        }

        pub fn subtractProductSalesOn(_: *Store, client: anytype, product_id: i64, n: i64) !void {
            const p = client.shop_product.predicates;
            _ = crud.increment(client.shop_product, "sales", -n, &.{p.idEQ(.{ .int = product_id })}) catch |err| {
                std.log.err("[shop] 回退商品销量失败 product_id={d} n={d}: {s}", .{ product_id, n, @errorName(err) });
            };
        }

        pub fn subtractProductSales(self: *Store, product_id: i64, n: i64) !void {
            return self.subtractProductSalesOn(self.client, product_id, n);
        }
    };
}
