//! 交易域 · 退款子域模型：ShopRefund schema / ShopRefundRow / 退款 DTO。

const std = @import("std");
const zent = @import("zent");
const field = zent.core.field;
const index = zent.core.index;
const Schema = zent.core.schema.Schema;
const service = @import("../../../../shop_service.zig");

/// 退款申请。status: 0=待审核 1=已同意 2=已拒绝。
pub const ShopRefund = Schema("ShopRefund", .{
    .fields = &.{
        field.Int("tenant_id").Default(1),
        field.Int("account_id"),
        field.Int("order_id"),
        field.String("openid"),
        field.String("reason"),
        field.Decimal("amount").Default("0"),
        field.Int("status").Default(0),
    },
    .indexes = &.{
        index.Named("idx_shop_refund_tenant_order", &.{ "tenant_id", "order_id" }),
        index.Named("idx_shop_refund_tenant_openid", &.{ "tenant_id", "openid" }),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});

pub const ShopRefundRow = struct {
    id: i64,
    account_id: i64,
    order_id: i64,
    openid: []const u8,
    reason: []const u8,
    amount: []const u8,
    status: i64,
    created_at: i64,

    pub fn free(self: ShopRefundRow, allocator: std.mem.Allocator) void {
        allocator.free(self.openid);
        allocator.free(self.reason);
        allocator.free(self.amount);
    }
};

pub const RefundListResult = struct {
    items: []ShopRefundRow,
    total: i64,

    pub fn free(self: *RefundListResult, allocator: std.mem.Allocator) void {
        for (self.items) |r| r.free(allocator);
        allocator.free(self.items);
    }
};

pub const RefundApplyReq = struct {
    account_id: i64,
    order_id: i64,
    openid: []const u8,
    reason: []const u8,
};

pub const RefundAuditReq = struct {
    order_id: i64,
    approve: bool,
};

pub const RefundDto = struct {
    id: i64,
    account_id: i64,
    order_id: i64,
    openid: []const u8,
    reason: []const u8,
    amount: i64,
    status: i64,
    created_at: i64,
};

pub fn toRefundDto(row: service.ShopRefundRow) RefundDto {
    return .{
        .id = row.id,
        .account_id = row.account_id,
        .order_id = row.order_id,
        .openid = row.openid,
        .reason = row.reason,
        .amount = std.fmt.parseInt(i64, row.amount, 10) catch 0,
        .status = row.status,
        .created_at = row.created_at,
    };
}
