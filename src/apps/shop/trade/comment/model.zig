//! 交易域 · 商品评价子域模型：ShopComment schema / ShopCommentRow / 评价 DTO。

const std = @import("std");
const zent = @import("zent");
const field = zent.core.field;
const index = zent.core.index;
const Schema = zent.core.schema.Schema;
const service = @import("../../../../shop_service.zig");

/// 商品评价（订单商品维度，一单一件一条）。
pub const ShopComment = Schema("ShopComment", .{
    .fields = &.{
        field.Int("tenant_id").Default(1),
        field.Int("account_id"),
        field.Int("order_product_id"),
        field.Int("product_id"),
        field.String("openid"),
        field.Int("star").Default(5),
        field.String("content").Default(""),
    },
    .indexes = &.{
        index.Named("idx_shop_comment_tenant_product", &.{ "tenant_id", "product_id" }),
        index.Named("idx_shop_comment_order_product", &.{"order_product_id"}),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});

pub const ShopCommentRow = struct {
    id: i64,
    account_id: i64,
    order_product_id: i64,
    product_id: i64,
    openid: []const u8,
    star: i64,
    content: []const u8,
    created_at: i64,

    pub fn free(self: ShopCommentRow, allocator: std.mem.Allocator) void {
        allocator.free(self.openid);
        allocator.free(self.content);
    }
};

pub const CommentReq = struct {
    account_id: i64,
    order_product_id: i64,
    product_id: i64,
    openid: []const u8,
    star: i64 = 5,
    content: []const u8 = "",
};

pub const CommentDto = struct {
    id: i64,
    product_id: i64,
    openid: []const u8,
    star: i64,
    content: []const u8,
    created_at: i64,
};

pub fn toCommentDto(row: service.ShopCommentRow) CommentDto {
    return .{ .id = row.id, .product_id = row.product_id, .openid = row.openid, .star = row.star, .content = row.content, .created_at = row.created_at };
}
