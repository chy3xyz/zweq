//! 交易域 · 购物车子域持久层：购物车行 upsert / 列表 / 改数量 / 删除。

const zent = @import("zent");
const crud = zent.crud_helpers;
const model = @import("model.zig");
const ShopCartRow = model.ShopCartRow;

pub fn Ops(comptime Store: type) type {
    return struct {
        /// 已存在则数量累加；不存在则插入。
        /// 保留 query-then-update/insert 而不用 zent SaveOrUpdate，原因：
        /// 1) shop_cart 无 (tenant_id, openid, sku_id) 唯一索引，SaveOrUpdateOn 没有
        ///    冲突目标（SQLite 侧无唯一键匹配会直接报错），SaveOrUpdate 退化为按主键
        ///    冲突，新行未带主键时仍是裸 INSERT，并发重复行依旧；
        /// 2) zent 单行 SaveOrUpdate 在 SQLite 是 INSERT OR REPLACE（整行删除重插），
        ///    会换新行 id，且无法表达 "quantity = 旧值 + n" 的累加语义。
        /// 遗留竞态：两个并发请求同时查不到行时仍会产生重复购物车行（丢更新不至于，
        /// 已有行的累加是单行原子 UPDATE）；彻底修法是给表加唯一索引后改走
        /// SaveOrUpdateOnWith + "{t:quantity} + {x:quantity}"（需动 model/迁移）。
        pub fn upsertCart(self: *Store, tenant_id: i64, account_id: i64, openid: []const u8, product_id: i64, sku_id: i64, quantity: i64, now: i64) !i64 {
            var q = self.client.shop_cart.Query();
            defer q.deinit();
            const preds = self.client.shop_cart.predicates;
            _ = try q.Where(.{preds.tenant_idEQ(.{ .int = tenant_id })});
            _ = try q.Where(.{preds.openidEQ(.{ .string = openid })});
            _ = try q.Where(.{preds.sku_idEQ(.{ .int = sku_id })});
            const entity_opt = try q.First();
            if (entity_opt) |e_opt| {
                var e = e_opt;
                defer self.client.shop_cart.deinitRow(&e);
                var upd = self.client.shop_cart.Update();
                defer upd.deinit();
                _ = try upd.set("quantity", .{ .int = e.quantity + quantity });
                _ = try upd.Where(.{preds.idEQ(.{ .int = e.id })});
                _ = try upd.Save();
                return e.id;
            }
            var row = try crud.create(self.client.shop_cart, .{
                .tenant_id = tenant_id,
                .account_id = account_id,
                .openid = openid,
                .product_id = product_id,
                .sku_id = sku_id,
                .quantity = quantity,
                .created_at = now,
                .updated_at = now,
            });
            defer self.client.shop_cart.deinitRow(&row);
            return row.id;
        }

        pub fn listCarts(self: *Store, tenant_id: i64, openid: []const u8) ![]ShopCartRow {
            var q = self.client.shop_cart.Query();
            defer q.deinit();
            const preds = self.client.shop_cart.predicates;
            _ = try q.Where(.{preds.tenant_idEQ(.{ .int = tenant_id })});
            _ = try q.Where(.{preds.openidEQ(.{ .string = openid })});
            var rows = try q.All();
            defer self.client.shop_cart.deinitRows(&rows);
            var out = try self.allocator.alloc(ShopCartRow, rows.items.len);
            errdefer self.allocator.free(out);
            var n: usize = 0;
            errdefer for (out[0..n]) |r| r.free(self.allocator);
            for (rows.items) |e| {
                const openid_dup = try self.allocator.dupe(u8, e.openid);
                out[n] = .{ .id = e.id, .account_id = e.account_id, .openid = openid_dup, .product_id = e.product_id, .sku_id = e.sku_id, .quantity = e.quantity, .created_at = e.created_at orelse 0 };
                n += 1;
            }
            return out;
        }

        /// 数量更新带归属条件（tenant_id + openid），affected==0 即越权/不存在。
        pub fn updateCartQuantity(self: *Store, tenant_id: i64, openid: []const u8, id: i64, quantity: i64) !bool {
            const preds = self.client.shop_cart.predicates;
            var upd = self.client.shop_cart.Update();
            defer upd.deinit();
            _ = try upd.set("quantity", .{ .int = quantity });
            _ = try upd.Where(.{ preds.idEQ(.{ .int = id }), preds.tenant_idEQ(.{ .int = tenant_id }), preds.openidEQ(.{ .string = openid }) });
            return (try upd.Save()) > 0;
        }

        /// 删除带归属条件（tenant_id + openid），affected==0 即越权/不存在。
        pub fn deleteCart(self: *Store, tenant_id: i64, openid: []const u8, id: i64) !bool {
            const preds = self.client.shop_cart.predicates;
            var d = self.client.shop_cart.Delete();
            defer d.deinit();
            _ = try d.Where(.{ preds.idEQ(.{ .int = id }), preds.tenant_idEQ(.{ .int = tenant_id }), preds.openidEQ(.{ .string = openid }) });
            return (try d.Exec()) > 0;
        }
    };
}
