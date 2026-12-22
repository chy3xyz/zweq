//! 交易域 · 收藏子域模型：ShopFavorite schema / ShopFavoriteRow / 收藏 DTO。

const std = @import("std");
const zent = @import("zent");
const field = zent.core.field;
const index = zent.core.index;
const Schema = zent.core.schema.Schema;
const service = @import("../../../../shop_service.zig");

/// 商品收藏（openid + product 唯一）。
pub const ShopFavorite = Schema("ShopFavorite", .{
    .fields = &.{
        field.Int("tenant_id").Default(1),
        field.Int("account_id"),
        field.String("openid"),
        field.Int("product_id"),
    },
    .indexes = &.{
        index.Named("idx_shop_favorite_tenant_openid", &.{ "tenant_id", "openid" }),
        index.Named("idx_shop_favorite_product", &.{"product_id"}),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});

pub const ShopFavoriteRow = struct {
    id: i64,
    account_id: i64,
    openid: []const u8,
    product_id: i64,
    created_at: i64,

    pub fn free(self: ShopFavoriteRow, allocator: std.mem.Allocator) void {
        allocator.free(self.openid);
    }
};

pub const FavoriteReq = struct {
    account_id: i64,
    openid: []const u8,
    product_id: i64,
};

pub const FavoriteDto = struct {
    id: i64,
    openid: []const u8,
    product_id: i64,
    created_at: i64,
};

pub fn toFavoriteDto(row: service.ShopFavoriteRow) FavoriteDto {
    return .{ .id = row.id, .openid = row.openid, .product_id = row.product_id, .created_at = row.created_at };
}
