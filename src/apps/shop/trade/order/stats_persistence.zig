//! 交易域 · 订单子域持久层（统计）：按状态计数 / 已付金额汇总。

const std = @import("std");

pub fn Ops(comptime Store: type) type {
    return struct {
        // ── 订单统计（管理端仪表盘） ─────────────────────────

        pub fn countOrdersByStatus(self: *Store, tenant_id: i64, account_id: i64, status: i64) !i64 {
            var q = self.client.shop_order.Query();
            defer q.deinit();
            const preds = self.client.shop_order.predicates;
            _ = try q.Where(.{preds.tenant_idEQ(.{ .int = tenant_id })});
            if (account_id > 0) _ = try q.Where(.{preds.account_idEQ(.{ .int = account_id })});
            _ = try q.Where(.{preds.statusEQ(.{ .int = status })});
            return q.Count();
        }

        pub fn countOrdersByStatusOpenid(self: *Store, tenant_id: i64, account_id: i64, openid: []const u8, status: i64) !i64 {
            var q = self.client.shop_order.Query();
            defer q.deinit();
            const preds = self.client.shop_order.predicates;
            _ = try q.Where(.{preds.tenant_idEQ(.{ .int = tenant_id })});
            if (account_id > 0) _ = try q.Where(.{preds.account_idEQ(.{ .int = account_id })});
            if (openid.len > 0) _ = try q.Where(.{preds.openidEQ(.{ .string = openid })});
            _ = try q.Where(.{preds.statusEQ(.{ .int = status })});
            return q.Count();
        }

        // ── 储值卡套餐 ───────────────────────────────────────

        pub fn sumPaidAmount(self: *Store, tenant_id: i64, account_id: i64) !i64 {
            var q = self.client.shop_order.Query();
            defer q.deinit();
            const preds = self.client.shop_order.predicates;
            _ = try q.Where(.{preds.tenant_idEQ(.{ .int = tenant_id })});
            if (account_id > 0) _ = try q.Where(.{preds.account_idEQ(.{ .int = account_id })});
            // 过滤下推 SQL：只统计 已支付/已发货/已完成（>0）且跳过已取消（!=4），
            // 不再整表扫回 Zig 过滤。status>0 已排除待支付（0），无需再挡。
            _ = try q.Where(.{preds.statusGT(.{ .int = 0 })});
            _ = try q.Where(.{preds.statusNE(.{ .int = 4 })});
            // pay_amount 是 TEXT 存数字，求和需 CAST；用 AggregateText 取精确文本
            // 再 parseInt（SumOrZero 走 f64，金钱累加有精度风险，不适用）。
            // 注：CAST 对非数字文本得 0，与原 parseInt catch 0 的兜底语义一致
            // （极端形如 "12x" 时 SQL 取 12、原 Zig 取 0，实际写入均为纯数字，不影响）。
            const sum_text = (try q.AggregateText("SUM(CAST(pay_amount AS INTEGER))")) orelse return 0;
            defer self.allocator.free(sum_text);
            return std.fmt.parseInt(i64, sum_text, 10) catch 0;
        }
    };
}
