//! 交易域 · 收货地址子域模型：ShopAddress schema / ShopAddressRow / AddressReq / AddressDto。

const std = @import("std");
const zent = @import("zent");
const field = zent.core.field;
const index = zent.core.index;
const Schema = zent.core.schema.Schema;
const service = @import("../../../../shop_service.zig");

/// 收货地址。
pub const ShopAddress = Schema("ShopAddress", .{
    .fields = &.{
        field.Int("tenant_id").Default(1),
        field.Int("account_id"),
        field.String("openid"),
        field.String("name"),
        field.String("mobile"),
        field.String("region"),
        field.String("detail"),
        field.Int("is_default").Default(0),
    },
    .indexes = &.{
        index.Named("idx_shop_address_tenant_openid", &.{ "tenant_id", "openid" }),
        index.Named("idx_shop_address_tenant_account", &.{ "tenant_id", "account_id" }),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});

pub const ShopAddressRow = struct {
    id: i64,
    account_id: i64,
    openid: []const u8,
    name: []const u8,
    mobile: []const u8,
    region: []const u8,
    detail: []const u8,
    is_default: i64,
    created_at: i64,

    pub fn free(self: ShopAddressRow, allocator: std.mem.Allocator) void {
        allocator.free(self.openid);
        allocator.free(self.name);
        allocator.free(self.mobile);
        allocator.free(self.region);
        allocator.free(self.detail);
    }
};

pub const AddressReq = struct {
    openid: []const u8,
    name: []const u8,
    mobile: []const u8,
    region: []const u8,
    detail: []const u8,
    is_default: i64 = 0,
};

pub const AddressDto = struct {
    id: i64,
    openid: []const u8,
    name: []const u8,
    mobile: []const u8,
    region: []const u8,
    detail: []const u8,
    is_default: i64,
};

pub fn toAddressDto(row: service.ShopAddressRow) AddressDto {
    return .{ .id = row.id, .openid = row.openid, .name = row.name, .mobile = row.mobile, .region = row.region, .detail = row.detail, .is_default = row.is_default };
}
