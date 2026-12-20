//! 交易域 · 订单子域持久层（自提核销防暴力）：失败计数 / 冷却 / 清零。

const crud = @import("zent").crud_helpers;

pub fn Ops(comptime Store: type) type {
    return struct {
        // ── 自提核销防暴力（跨实例，落库）─────────────────────────────
        // 语义与原进程内 PickupGuard 相同（连错 max_fails 次 → 冷却 lockout_secs 秒，
        // 核销成功清零），但计数在库里：多实例共享、进程重启不清零。
        // 并发：先 UPDATE 原子自增，未命中再 INSERT（UNIQUE(order_id) 兜底，
        // 并发首插撞唯一索引时吞掉再自增一次）。

        /// 冷却窗口未过 → true（拒绝核销）。
        pub fn pickupLocked(self: *Store, order_id: i64, now: i64) !bool {
            const t = self.client.shop_pickup_guard;
            var q = t.Query();
            defer q.deinit();
            _ = try q.Where(.{t.predicates.order_idEQ(.{ .int = order_id })});
            const e_opt = try q.First();
            if (e_opt) |e| {
                var row = e;
                defer t.deinitRow(&row);
                return row.locked_until > now;
            }
            return false;
        }

        /// 记一次「码不匹配」；累计到 max_fails 进冷却并清零计数。
        pub fn pickupFail(self: *Store, tenant_id: i64, order_id: i64, now: i64, max_fails: i64, lockout_secs: i64) !void {
            const t = self.client.shop_pickup_guard;
            const preds = t.predicates;
            var affected = crud.increment(t, "fails", 1, &.{preds.order_idEQ(.{ .int = order_id })}) catch 0;
            if (affected == 0) {
                if (crud.create(t, .{
                    .tenant_id = tenant_id,
                    .order_id = order_id,
                    .fails = 1,
                    .locked_until = 0,
                    .created_at = now,
                    .updated_at = now,
                })) |row| {
                    var r = row;
                    t.deinitRow(&r);
                    return; // 首次失败：计数 1，不足以锁定
                } else |_| {
                    // 并发首插撞 UNIQUE(order_id)：对方已插入，自增一次即可。
                    affected = crud.increment(t, "fails", 1, &.{preds.order_idEQ(.{ .int = order_id })}) catch 0;
                }
            }
            if (affected == 0) return; // 仍无行（极端竞态）：放弃本次计数，不影响核销主流程
            var q = t.Query();
            defer q.deinit();
            _ = try q.Where(.{preds.order_idEQ(.{ .int = order_id })});
            const e_opt = try q.First();
            if (e_opt) |e| {
                var row = e;
                defer t.deinitRow(&row);
                if (row.fails >= max_fails) {
                    var upd = t.Update();
                    defer upd.deinit();
                    _ = try upd.set("locked_until", .{ .int = now + lockout_secs });
                    _ = try upd.set("fails", .{ .int = 0 });
                    _ = try upd.Where(.{preds.order_idEQ(.{ .int = order_id })});
                    _ = try upd.Save();
                }
            }
        }

        /// 核销成功：清掉该订单的失败记录（顺带让表不膨胀）。
        pub fn pickupReset(self: *Store, order_id: i64) !void {
            const t = self.client.shop_pickup_guard;
            var d = t.Delete();
            defer d.deinit();
            _ = try d.Where(.{t.predicates.order_idEQ(.{ .int = order_id })});
            _ = try d.Exec();
        }
    };
}
