//! 交易域 · 订单子域读服务：订单 / 明细 / 汇总 / 概览 / 统计。

const std = @import("std");
const db_mod = @import("../../../../apps_core.zig").db;
const host = @import("../../../../shop_service.zig");
const ShopService = host.ShopService;
const ShopError = host.ShopError;
const OrderSummary = host.OrderSummary;
const OrderStats = host.OrderStats;
const FanOrderOverview = host.FanOrderOverview;
const ShopOrderRow = host.ShopOrderRow;
const ShopOrderProductRow = host.ShopOrderProductRow;
const OrderListResult = host.OrderListResult;

pub fn getOrder(self: *ShopService, id: i64) ShopError!?ShopOrderRow {
    return self.store.trade.getOrder(id) catch |db_err| return db_mod.toServiceError(db_err);
}

pub fn listOrders(self: *ShopService, page: usize, page_size: usize, tenant_id: i64, account_id: i64, openid: []const u8, status: i64, pickup_type: []const u8) ShopError!OrderListResult {
    return self.listOrdersBudget(page, page_size, tenant_id, account_id, openid, status, pickup_type, null);
}

/// listOrders 的请求预算版（budget_ms = ctx.deadline_ms，null = 无界）：
/// 查询超预算 → zent QueryTimeout/PoolWaitTimeout → RequestTimeout。
/// HTTP 入口（管理端订单列表/C 端我的订单）用本变体；智能客服等内部
/// 旁路读保持无界（原方法）。
pub fn listOrdersBudget(self: *ShopService, page: usize, page_size: usize, tenant_id: i64, account_id: i64, openid: []const u8, status: i64, pickup_type: []const u8, budget_ms: ?i64) ShopError!OrderListResult {
    return self.store.trade.listOrdersBudget(page, page_size, tenant_id, account_id, openid, status, pickup_type, budget_ms) catch |err| switch (err) {
        error.PoolWaitTimeout, error.QueryTimeout => error.RequestTimeout,
        else => error.Unexpected,
    };
}

pub fn listOrderProducts(self: *ShopService, order_id: i64) ShopError![]ShopOrderProductRow {
    return self.store.trade.listOrderProducts(order_id) catch |db_err| return db_mod.toServiceError(db_err);
}

pub fn getOrderProduct(self: *ShopService, id: i64) ShopError!?ShopOrderProductRow {
    return self.store.trade.getOrderProduct(id) catch |db_err| return db_mod.toServiceError(db_err);
}

pub fn orderSummaries(self: *ShopService, order_ids: []const i64) ShopError![]OrderSummary {
    var out = std.ArrayList(OrderSummary).empty;
    errdefer {
        for (out.items) |s| s.free(self.allocator);
        out.deinit(self.allocator);
    }
    // 一条 IN 查询拉全部明细，内存里按 order_id 分组（原逐单查询在公开
    // 接口上是 N+1：30 个 id = 30 条 SQL）。
    const all = self.store.trade.listOrderProductsByIds(order_ids) catch |db_err| return db_mod.toServiceError(db_err);
    defer {
        for (all) |op| op.free(self.allocator);
        if (all.len > 0) self.allocator.free(all);
    }
    for (order_ids) |oid| {
        var first: ?ShopOrderProductRow = null;
        var count: i64 = 0;
        for (all) |op| {
            if (op.order_id != oid) continue;
            if (first == null) first = op;
            count += 1;
        }
        const cover_image = if (first) |op|
            (self.allocator.dupe(u8, op.image) catch |db_err| return db_mod.toServiceError(db_err))
        else
            (self.allocator.dupe(u8, "") catch |db_err| return db_mod.toServiceError(db_err));
        errdefer self.allocator.free(cover_image);
        const summary = if (count > 1)
            std.fmt.allocPrint(self.allocator, "{s} 等{d}件", .{ first.?.name, count }) catch |db_err| return db_mod.toServiceError(db_err)
        else if (count == 1)
            (self.allocator.dupe(u8, first.?.name) catch |db_err| return db_mod.toServiceError(db_err))
        else
            (self.allocator.dupe(u8, "") catch |db_err| return db_mod.toServiceError(db_err));
        out.append(self.allocator, .{
            .order_id = oid,
            .cover_image = cover_image,
            .item_count = count,
            .summary = summary,
        }) catch |db_err| return db_mod.toServiceError(db_err);
    }
    return out.toOwnedSlice(self.allocator) catch |db_err| return db_mod.toServiceError(db_err);
}

pub fn fanOrderOverview(self: *ShopService, tenant_id: i64, account_id: i64, openid: []const u8, order_timeout_secs: i64) ShopError!FanOrderOverview {
    return .{
        .pending_pay = self.store.trade.countOrdersByStatusOpenid(tenant_id, account_id, openid, 0) catch |db_err| return db_mod.toServiceError(db_err),
        .pending_ship = self.store.trade.countOrdersByStatusOpenid(tenant_id, account_id, openid, 1) catch |db_err| return db_mod.toServiceError(db_err),
        .shipped = self.store.trade.countOrdersByStatusOpenid(tenant_id, account_id, openid, 2) catch |db_err| return db_mod.toServiceError(db_err),
        .completed = self.store.trade.countOrdersByStatusOpenid(tenant_id, account_id, openid, 3) catch |db_err| return db_mod.toServiceError(db_err),
        .order_timeout_secs = order_timeout_secs,
    };
}

pub fn orderStats(self: *ShopService, tenant_id: i64, account_id: i64) ShopError!OrderStats {
    return .{
        .pending_pay = self.store.trade.countOrdersByStatus(tenant_id, account_id, 0) catch |db_err| return db_mod.toServiceError(db_err),
        .pending_ship = self.store.trade.countOrdersByStatus(tenant_id, account_id, 1) catch |db_err| return db_mod.toServiceError(db_err),
        .completed = self.store.trade.countOrdersByStatus(tenant_id, account_id, 3) catch |db_err| return db_mod.toServiceError(db_err),
        .total_sales = self.store.trade.sumPaidAmount(tenant_id, account_id) catch |db_err| return db_mod.toServiceError(db_err),
    };
}
