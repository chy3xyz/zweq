//! 交易域 · 商品评价子域持久层：按订单商品读 / 创建 / 按商品列表。

const zent = @import("zent");
const crud = zent.crud_helpers;
const model = @import("model.zig");
const ShopCommentRow = model.ShopCommentRow;

pub fn Ops(comptime Store: type) type {
    return struct {
        // ── 评价 ──────────────────────────────────────────────

        pub fn getCommentByOrderProduct(self: *Store, order_product_id: i64) !?ShopCommentRow {
            var q = self.client.shop_comment.Query();
            defer q.deinit();
            const preds = self.client.shop_comment.predicates;
            _ = try q.Where(.{preds.order_product_idEQ(.{ .int = order_product_id })});
            _ = q.Limit(1);
            var rows = try q.All();
            defer self.client.shop_comment.deinitRows(&rows);
            if (rows.items.len == 0) return null;
            const e = rows.items[0];
            return .{
                .id = e.id,
                .account_id = e.account_id,
                .order_product_id = e.order_product_id,
                .product_id = e.product_id,
                .openid = try self.allocator.dupe(u8, e.openid),
                .star = e.star,
                .content = try self.allocator.dupe(u8, e.content),
                .created_at = e.created_at orelse 0,
            };
        }

        pub fn createComment(self: *Store, tenant_id: i64, account_id: i64, c: anytype, now: i64) !i64 {
            var row = try crud.create(self.client.shop_comment, .{
                .tenant_id = tenant_id,
                .account_id = account_id,
                .order_product_id = c.order_product_id,
                .product_id = c.product_id,
                .openid = c.openid,
                .star = c.star,
                .content = c.content,
                .created_at = now,
                .updated_at = now,
            });
            defer self.client.shop_comment.deinitRow(&row);
            return row.id;
        }

        pub fn listCommentsByProduct(self: *Store, product_id: i64) ![]ShopCommentRow {
            var q = self.client.shop_comment.Query();
            defer q.deinit();
            const preds = self.client.shop_comment.predicates;
            _ = try q.Where(.{preds.product_idEQ(.{ .int = product_id })});
            _ = try q.OrderBy(&[_]zent.sql.Order{zent.sql.OrderDesc("created_at")});
            var rows = try q.All();
            defer self.client.shop_comment.deinitRows(&rows);
            var out = try self.allocator.alloc(ShopCommentRow, rows.items.len);
            errdefer self.allocator.free(out);
            var n: usize = 0;
            errdefer for (out[0..n]) |r| r.free(self.allocator);
            for (rows.items) |e| {
                out[n] = .{
                    .id = e.id,
                    .account_id = e.account_id,
                    .order_product_id = e.order_product_id,
                    .product_id = e.product_id,
                    .openid = try self.allocator.dupe(u8, e.openid),
                    .star = e.star,
                    .content = try self.allocator.dupe(u8, e.content),
                    .created_at = e.created_at orelse 0,
                };
                n += 1;
            }
            return out;
        }
    };
}
