//! wallet 子域存储：钱包查询 / 创建 / 扣减 / 入账（PaymentStore 的 Ops 方法组，方法体逐字搬运）。

const std = @import("std");
const zent = @import("zent");
const persist = @import("../../../payment_persistence.zig");
const WalletRow = persist.WalletRow;

pub fn Ops(comptime Store: type) type {
    return struct {
        // ── Wallet ────────────────────────────────────────────────────

        pub fn getWallet(self: *Store, tenant_id: i64, account_id: i64, fan_id: i64) !?WalletRow {
            return self.getWalletOn(self.client, tenant_id, account_id, fan_id);
        }

        /// 事务感知读取，见 `getWallet`。传入 tx.client 时读取的是事务视图。
        pub fn getWalletOn(self: *Store, client: anytype, tenant_id: i64, account_id: i64, fan_id: i64) !?WalletRow {
            var q = client.wallet.Query();
            defer q.deinit();
            const preds = client.wallet.predicates;
            _ = try q.Where(.{preds.tenant_idEQ(.{ .int = tenant_id })});
            _ = try q.Where(.{preds.account_idEQ(.{ .int = account_id })});
            _ = try q.Where(.{preds.fan_idEQ(.{ .int = fan_id })});
            _ = q.Limit(1);
            const entity_opt = try q.First();
            var entity = entity_opt orelse return null;
            defer client.wallet.deinitRow(&entity);
            const balance = try self.allocator.dupe(u8, entity.balance);
            errdefer self.allocator.free(balance);
            return .{
                .id = entity.id,
                .tenant_id = entity.tenant_id,
                .account_id = entity.account_id,
                .fan_id = entity.fan_id,
                .balance = balance,
                .updated_at = entity.updated_at orelse 0,
            };
        }

        /// Create a wallet (balance 0) if absent, return its id.
        pub fn ensureWallet(self: *Store, tenant_id: i64, account_id: i64, fan_id: i64, now: i64) !i64 {
            return self.ensureWalletOn(self.client, tenant_id, account_id, fan_id, now);
        }

        /// 事务感知版本，见 `ensureWallet`。
        pub fn ensureWalletOn(self: *Store, client: anytype, tenant_id: i64, account_id: i64, fan_id: i64, now: i64) !i64 {
            const existing = try self.getWalletOn(client, tenant_id, account_id, fan_id);
            if (existing) |w| {
                const id = w.id;
                w.free(self.allocator);
                return id;
            }
            var b = try client.wallet.Create();
            defer b.deinit();
            _ = try b.setFieldValue("tenant_id", tenant_id);
            _ = try b.setFieldValue("account_id", account_id);
            _ = try b.setFieldValue("fan_id", fan_id);
            _ = try b.setFieldValue("balance", "0");
            _ = try b.setFieldValue("created_at", now);
            _ = try b.setFieldValue("updated_at", now);
            var row = try b.Save();
            defer client.wallet.deinitRow(&row);
            return row.id;
        }

        /// 原子扣减钱包（乐观锁：balance >= amount），余额不足返回 false。
        pub fn debitWallet(self: *Store, allocator: std.mem.Allocator, tenant_id: i64, account_id: i64, fan_id: i64, amount: i64, now: i64) !bool {
            _ = allocator;
            const wid = try self.ensureWallet(tenant_id, account_id, fan_id, now);
            const preds = self.client.wallet.predicates;
            // 余额守卫参数化（zent.sql.RawArgs）：amount 走绑定参数而非拼进 SQL 文本。
            const amount_str = try std.fmt.allocPrint(self.allocator, "{d}", .{amount});
            defer self.allocator.free(amount_str);
            var upd = self.client.wallet.Update();
            defer upd.deinit();
            _ = try upd.setExprArgs("balance", "balance - ?", &.{.{ .string = amount_str }});
            _ = try upd.setFieldValue("updated_at", now);
            _ = try upd.Where(.{ preds.idEQ(.{ .int = wid }), zent.sql.RawArgs("CAST(balance AS INTEGER) >= ?", &.{.{ .int = amount }}) });
            const affected = try upd.Save();
            return affected > 0;
        }

        /// Add `delta` cents to a fan's wallet. Returns the new balance.
        pub fn creditWallet(self: *Store, tenant_id: i64, account_id: i64, fan_id: i64, delta: i64, now: i64) !i64 {
            return self.creditWalletOn(self.client, tenant_id, account_id, fan_id, delta, now);
        }

        /// 事务感知版本，见 `creditWallet`。传入 tx.client 时充值与入账在同一事务内。
        pub fn creditWalletOn(self: *Store, client: anytype, tenant_id: i64, account_id: i64, fan_id: i64, delta: i64, now: i64) !i64 {
            const wid = try self.ensureWalletOn(client, tenant_id, account_id, fan_id, now);
            const delta_str = try std.fmt.allocPrint(self.allocator, "{d}", .{delta});
            defer self.allocator.free(delta_str);
            const preds = client.wallet.predicates;
            var upd = client.wallet.Update();
            defer upd.deinit();
            _ = try upd.setExprArgs("balance", "balance + ?", &.{.{ .string = delta_str }});
            _ = try upd.setFieldValue("updated_at", now);
            _ = try upd.Where(.{preds.idEQ(.{ .int = wid })});
            _ = try upd.Save();
            const current = (try self.getWalletOn(client, tenant_id, account_id, fan_id)) orelse return error.Unexpected;
            defer current.free(self.allocator);
            return try std.fmt.parseInt(i64, current.balance, 10);
        }
    };
}
