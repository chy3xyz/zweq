//! 交易域 · 收藏子域持久层：收藏 / 是否收藏 / 取消 / 列表。

const zent = @import("zent");
const crud = zent.crud_helpers;
const model = @import("model.zig");
const ShopFavoriteRow = model.ShopFavoriteRow;

pub fn Ops(comptime Store: type) type {
    return struct {
        // ── 收藏 ──────────────────────────────────────────────

        pub fn favorite(self: *Store, tenant_id: i64, account_id: i64, openid: []const u8, product_id: i64, now: i64) !void {
            if (self.isFavorite(tenant_id, openid, product_id) catch false) return;
            var row = try crud.create(self.client.shop_favorite, .{
                .tenant_id = tenant_id,
                .account_id = account_id,
                .openid = openid,
                .product_id = product_id,
                .created_at = now,
                .updated_at = now,
            });
            defer self.client.shop_favorite.deinitRow(&row);
        }

        pub fn isFavorite(self: *Store, tenant_id: i64, openid: []const u8, product_id: i64) !bool {
            var q = self.client.shop_favorite.Query();
            defer q.deinit();
            const preds = self.client.shop_favorite.predicates;
            _ = try q.Where(.{preds.tenant_idEQ(.{ .int = tenant_id })});
            _ = try q.Where(.{preds.openidEQ(.{ .string = openid })});
            _ = try q.Where(.{preds.product_idEQ(.{ .int = product_id })});
            _ = q.Limit(1);
            return (try q.Count()) > 0;
        }

        pub fn unfavorite(self: *Store, id: i64) !bool {
            const preds = self.client.shop_favorite.predicates;
            var d = self.client.shop_favorite.Delete();
            defer d.deinit();
            _ = try d.Where(.{preds.idEQ(.{ .int = id })});
            return (try d.Exec()) > 0;
        }

        pub fn listFavorites(self: *Store, tenant_id: i64, openid: []const u8) ![]ShopFavoriteRow {
            var q = self.client.shop_favorite.Query();
            defer q.deinit();
            const preds = self.client.shop_favorite.predicates;
            _ = try q.Where(.{preds.tenant_idEQ(.{ .int = tenant_id })});
            _ = try q.Where(.{preds.openidEQ(.{ .string = openid })});
            _ = try q.OrderBy(&[_]zent.sql.Order{zent.sql.OrderDesc("created_at")});
            var rows = try q.All();
            defer self.client.shop_favorite.deinitRows(&rows);
            var out = try self.allocator.alloc(ShopFavoriteRow, rows.items.len);
            errdefer self.allocator.free(out);
            var n: usize = 0;
            errdefer for (out[0..n]) |r| r.free(self.allocator);
            for (rows.items) |e| {
                out[n] = .{
                    .id = e.id,
                    .account_id = e.account_id,
                    .openid = try self.allocator.dupe(u8, e.openid),
                    .product_id = e.product_id,
                    .created_at = e.created_at orelse 0,
                };
                n += 1;
            }
            return out;
        }
    };
}
