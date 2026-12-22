//! 交易域 · 收货地址子域服务：新增 / 列表 / 修改 / 删除 / 设默认。

const std = @import("std");
const db_mod = @import("../../../../apps_core.zig").db;
const host = @import("../../../../shop_service.zig");
const ShopService = host.ShopService;
const ShopError = host.ShopError;
const AddressInput = host.AddressInput;
const ShopAddressRow = host.ShopAddressRow;

// ── 地址 ─────────────────────────────────────────────

pub fn createAddress(self: *ShopService, tenant_id: i64, account_id: i64, a: AddressInput) ShopError!i64 {
    if (std.mem.trim(u8, a.name, " \t").len == 0 or std.mem.trim(u8, a.mobile, " \t").len == 0) return error.InvalidInput;
    return self.store.trade.createAddress(tenant_id, account_id, a, self.now()) catch |db_err| return db_mod.toServiceError(db_err);
}

pub fn listAddresses(self: *ShopService, tenant_id: i64, openid: []const u8) ShopError![]ShopAddressRow {
    return self.store.trade.listAddresses(tenant_id, openid) catch |db_err| return db_mod.toServiceError(db_err);
}

pub fn deleteAddress(self: *ShopService, tenant_id: i64, openid: []const u8, id: i64) ShopError!void {
    if (!(self.store.trade.deleteAddress(tenant_id, openid, id) catch |db_err| return db_mod.toServiceError(db_err))) return error.NotFound;
}

pub fn setAddressDefault(self: *ShopService, tenant_id: i64, openid: []const u8, id: i64) ShopError!void {
    self.store.trade.setDefaultAddress(tenant_id, openid, id, self.now()) catch |err| switch (err) {
        error.AddressNotFound => return error.NotFound,
        error.InvalidInput => return error.InvalidInput,
        else => return error.Unexpected,
    };
}

pub fn updateAddress(self: *ShopService, tenant_id: i64, openid: []const u8, id: i64, a: anytype) ShopError!void {
    if (std.mem.trim(u8, a.name, " \t").len == 0 or std.mem.trim(u8, a.mobile, " \t").len == 0) return error.InvalidInput;
    self.store.trade.updateAddress(tenant_id, openid, id, a, self.now()) catch |err| switch (err) {
        error.AddressNotFound => return error.NotFound,
        error.InvalidInput => return error.InvalidInput,
        else => return error.Unexpected,
    };
}
