//! withdraw 子域存储：提现创建 / 分页列表（PaymentStore 的 Ops 方法组，方法体逐字搬运）。

const std = @import("std");
const zent = @import("zent");
const persist = @import("../../../payment_persistence.zig");
const db_mod = @import("../../../db.zig");
const WithdrawRow = persist.WithdrawRow;
const WithdrawListResult = persist.WithdrawListResult;

pub fn Ops(comptime Store: type) type {
    return struct {
        fn dupWithdraw(self: *Store, e: anytype) !WithdrawRow {
            const amount = try self.allocator.dupe(u8, e.amount);
            errdefer self.allocator.free(amount);
            const status = try self.allocator.dupe(u8, e.status);
            errdefer self.allocator.free(status);
            return .{
                .id = e.id,
                .tenant_id = e.tenant_id,
                .account_id = e.account_id,
                .fan_id = e.fan_id,
                .amount = amount,
                .status = status,
                .created_at = e.created_at orelse 0,
            };
        }

        // ── Withdraw ──────────────────────────────────────────────────

        pub fn createWithdraw(self: *Store, tenant_id: i64, account_id: i64, fan_id: i64, amount: i64, now: i64) !i64 {
            const amount_str = try std.fmt.allocPrint(self.allocator, "{d}", .{amount});
            defer self.allocator.free(amount_str);
            var b = try self.client.withdraw.Create();
            defer b.deinit();
            _ = try b.setFieldValue("tenant_id", tenant_id);
            _ = try b.setFieldValue("account_id", account_id);
            _ = try b.setFieldValue("fan_id", fan_id);
            _ = try b.setFieldValue("amount", amount_str);
            _ = try b.setFieldValue("status", "pending");
            _ = try b.setFieldValue("created_at", now);
            var row = try b.Save();
            defer self.client.withdraw.deinitRow(&row);
            return row.id;
        }

        /// 提现分页列表。带请求预算的版本见 listWithdrawsBudget。
        pub fn listWithdraws(self: *Store, page: usize, page_size: usize, tenant_id: i64, account_id: i64) !WithdrawListResult {
            return self.listWithdrawsBudget(page, page_size, tenant_id, account_id, null);
        }

        /// listWithdraws 的请求预算版（budget_ms = ctx.deadline_ms，null = 无界）。
        pub fn listWithdrawsBudget(self: *Store, page: usize, page_size: usize, tenant_id: i64, account_id: i64, budget_ms: ?i64) !WithdrawListResult {
            var q = self.client.withdraw.Query();
            defer q.deinit();
            db_mod.applyDeadline(&q, budget_ms);
            const preds = self.client.withdraw.predicates;
            _ = try q.Where(.{preds.tenant_idEQ(.{ .int = tenant_id })});
            _ = try q.Where(.{preds.account_idEQ(.{ .int = account_id })});
            _ = try q.OrderBy(&[_]zent.sql.Order{zent.sql.OrderDesc("id")});

            var paged = try q.paged(page, page_size);
            defer paged.deinit();

            var out = try self.allocator.alloc(WithdrawRow, paged.items.items.len);
            var n: usize = 0;
            errdefer {
                for (out[0..n]) |r| r.free(self.allocator);
                self.allocator.free(out);
            }
            for (paged.items.items) |e| {
                out[n] = try dupWithdraw(self, e);
                n += 1;
            }
            return .{ .items = out, .total = paged.total };
        }
    };
}
