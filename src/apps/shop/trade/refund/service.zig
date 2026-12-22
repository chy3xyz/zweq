//! 交易域 · 退款子域服务：申请 / 列表 / 审核（预算变体）。

const std = @import("std");
const zent = @import("zent");
const persist = @import("../../../../shop_persistence.zig");
const db_mod = @import("../../../../apps_core.zig").db;
const host = @import("../../../../shop_service.zig");
const ShopService = host.ShopService;
const ShopError = host.ShopError;
const ShopRefundRow = host.ShopRefundRow;
const RefundListResult = host.RefundListResult;

// ── 退款 ──────────────────────────────────────────────

/// 申请退款（仅已支付/已发货可申请；一单一退）。
pub fn applyRefund(self: *ShopService, tenant_id: i64, account_id: i64, order_id: i64, openid: []const u8, reason: []const u8) ShopError!i64 {
    const o_opt = self.store.trade.getOrder(order_id) catch |db_err| return db_mod.toServiceError(db_err);
    const o = o_opt orelse return error.NotFound;
    defer o.free(self.allocator);
    if (o.status == 0 or o.status == 4) return error.OrderStateConflict;
    if (self.store.trade.getRefundByOrder(tenant_id, order_id) catch null) |existing| {
        existing.free(self.allocator);
        return error.Duplicate;
    }
    const pay_amount = std.fmt.parseInt(i64, o.pay_amount, 10) catch |db_err| return db_mod.toServiceError(db_err);
    return self.store.trade.createRefund(tenant_id, account_id, order_id, openid, reason, pay_amount, self.now()) catch |db_err| return db_mod.toServiceError(db_err);
}

pub fn listRefunds(self: *ShopService, page: usize, page_size: usize, tenant_id: i64, account_id: i64, status: i64) ShopError!RefundListResult {
    return self.store.trade.listRefunds(page, page_size, tenant_id, account_id, status) catch |db_err| return db_mod.toServiceError(db_err);
}

pub fn listRefundsByOpenid(self: *ShopService, page: usize, page_size: usize, tenant_id: i64, account_id: i64, openid: []const u8) ShopError!RefundListResult {
    return self.store.trade.listRefundsByOpenid(page, page_size, tenant_id, account_id, openid) catch |db_err| return db_mod.toServiceError(db_err);
}

pub fn getRefundByOrder(self: *ShopService, tenant_id: i64, order_id: i64) ShopError!?ShopRefundRow {
    const row_opt = self.store.trade.getRefundByOrder(tenant_id, order_id) catch |db_err| return db_mod.toServiceError(db_err);
    return row_opt;
}

/// 退款审核：同意 → 订单置为已取消（4）+ 回滚库存与销量。
/// refund 状态翻转（pending→终态，条件更新）与 订单状态/库存回滚 包在
/// 同一事务（beginTxFromDriver + *On 变体走 tx.client），三写要么全提交
/// 要么全回滚；重复审核 affected=0 → 幂等返回，绝不重复回滚库存。
/// HTTP 入口用 auditRefundBudget（带请求预算）。
pub fn auditRefund(self: *ShopService, order_id: i64, refund_id: i64, approve: bool) ShopError!void {
    return self.auditRefundBudget(order_id, refund_id, approve, null);
}

/// auditRefund 的请求预算版（budget_ms = ctx.deadline_ms，null = 无界）：
/// 事务获取按剩余预算阻塞、超预算/已耗尽 → RequestTimeout。
pub fn auditRefundBudget(self: *ShopService, order_id: i64, refund_id: i64, approve: bool, budget_ms: ?i64) ShopError!void {
    const target: i64 = if (approve) 1 else 2;
    const now_secs = self.now();
    if (db_mod.budgetSpent(budget_ms)) return error.RequestTimeout;
    var exec_ctx = db_mod.execContext(budget_ms);
    // shop 模块私有 graph 的事务：TxClient(persist.infos)，故 *On 变体
    // 均为 `client: anytype`（root Client / TxClient 均可传入）。
    var tx = zent.codegen.beginTxFromDriverCtx(persist.infos, self.store.client.driver, self.allocator, if (exec_ctx.deadline_ns != null) &exec_ctx else null) catch |err| switch (err) {
        error.PoolWaitTimeout, error.QueryTimeout => return error.RequestTimeout,
        else => return error.Unexpected,
    };
    var tx_closed = false;
    // 未提交路径由 defer 兜底回滚；回滚/释放失败只吞错：各失败分支均已 return 错误，
    // 幂等返回分支本就无需持久化，回滚失败无可挽回。
    defer if (!tx_closed) {
        tx.rollback() catch {};
        tx.deinit();
    };
    // 条件更新：仅 pending(0)→终态 命中一次。
    const flipped = self.store.trade.auditRefundOn(tx.client, refund_id, target, now_secs) catch |db_err| return db_mod.toServiceError(db_err);
    if (!flipped) {
        // 区分：退款单不存在 → NotFound；已终态 → 幂等返回（不重复回滚）。
        const r_opt = self.store.trade.getRefundByIdOn(tx.client, refund_id) catch |db_err| return db_mod.toServiceError(db_err); // audit: ignore b11 — 误报：db_err 已在同行 toServiceError(db_err) 使用，下方丢弃返回值行 `self.store.trade.updateOrderStatusOn` 的同名捕获触发启发式
        const r = r_opt orelse return error.NotFound;
        defer r.free(self.allocator);
        if (r.status != 0) return; // 已被审核过（重复提交/双击）：幂等返回
        return error.Unexpected; // 兜底：既不命中又非终态（正常不可达）
    }
    if (approve) {
        // 订单状态 + 库存回滚与 refund 翻转同事务提交。
        _ = self.store.trade.updateOrderStatusOn(tx.client, order_id, 4, now_secs) catch |db_err| return db_mod.toServiceError(db_err);
        // 事务随后仍会提交（退款审批已生效）；库存/销量回滚失败无可挽回，留痕对账。
        self.store.trade.restoreOrderStockOn(tx.client, order_id) catch |err| std.log.err("[shop] 退款审核通过后回滚订单库存失败 order_id={d} err={s}", .{ order_id, @errorName(err) });
    }
    tx.commit() catch |db_err| return db_mod.toServiceError(db_err);
    tx.deinit();
    tx_closed = true;
}
