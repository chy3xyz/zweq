//! 交易域 · 收货地址子域持久层：地址 CRUD / 默认地址单语句翻转。

const std = @import("std");
const zent = @import("zent");
const crud = zent.crud_helpers;
const model = @import("model.zig");
const ShopAddressRow = model.ShopAddressRow;

pub fn Ops(comptime Store: type) type {
    return struct {
        // ── 地址 ──────────────────────────────────────────────────

        pub fn createAddress(self: *Store, tenant_id: i64, account_id: i64, a: anytype, now: i64) !i64 {
            var row = try crud.create(self.client.shop_address, .{
                .tenant_id = tenant_id,
                .account_id = account_id,
                .openid = a.openid,
                .name = a.name,
                .mobile = a.mobile,
                .region = a.region,
                .detail = a.detail,
                .is_default = a.is_default,
                .created_at = now,
                .updated_at = now,
            });
            defer self.client.shop_address.deinitRow(&row);
            if (a.is_default == 1) {
                // 新行已落库成功：清旧默认失败只破坏 "唯一默认" 这一派生不变量（用户重新置默认
                // 即可修复），不能因此连累已成功的创建，故保留 best-effort 语义，仅留痕。
                clearDefaultAddress(self, tenant_id, a.openid, row.id) catch |err| {
                    std.log.err("[shop] createAddress 清除旧默认地址失败 openid={s} except_id={d}: {s}", .{ a.openid, row.id, @errorName(err) });
                };
            }
            return row.id;
        }

        fn clearDefaultAddress(self: *Store, tenant_id: i64, openid: []const u8, except_id: i64) !void {
            const preds = self.client.shop_address.predicates;
            var upd = self.client.shop_address.Update();
            defer upd.deinit();
            _ = try upd.set("is_default", .{ .int = 0 });
            _ = try upd.Where(.{ preds.tenant_idEQ(.{ .int = tenant_id }), preds.openidEQ(.{ .string = openid }), preds.is_defaultEQ(.{ .int = 1 }), preds.idNE(.{ .int = except_id }) });
            _ = try upd.Save();
        }

        pub fn listAddresses(self: *Store, tenant_id: i64, openid: []const u8) ![]ShopAddressRow {
            var q = self.client.shop_address.Query();
            defer q.deinit();
            const preds = self.client.shop_address.predicates;
            _ = try q.Where(.{preds.tenant_idEQ(.{ .int = tenant_id })});
            _ = try q.Where(.{preds.openidEQ(.{ .string = openid })});
            _ = try q.OrderBy(&[_]zent.sql.Order{ zent.sql.OrderDesc("is_default"), zent.sql.OrderDesc("created_at") });
            var rows = try q.All();
            defer self.client.shop_address.deinitRows(&rows);
            var out = try self.allocator.alloc(ShopAddressRow, rows.items.len);
            errdefer self.allocator.free(out);
            var n: usize = 0;
            errdefer for (out[0..n]) |r| r.free(self.allocator);
            for (rows.items) |e| {
                const openid_dup = try self.allocator.dupe(u8, e.openid);
                errdefer self.allocator.free(openid_dup);
                const name = try self.allocator.dupe(u8, e.name);
                errdefer self.allocator.free(name);
                const mobile = try self.allocator.dupe(u8, e.mobile);
                errdefer self.allocator.free(mobile);
                const region = try self.allocator.dupe(u8, e.region);
                errdefer self.allocator.free(region);
                const detail = try self.allocator.dupe(u8, e.detail);
                out[n] = .{ .id = e.id, .account_id = e.account_id, .openid = openid_dup, .name = name, .mobile = mobile, .region = region, .detail = detail, .is_default = e.is_default, .created_at = e.created_at orelse 0 };
                n += 1;
            }
            return out;
        }

        /// 按 id 读地址，带 tenant_id 归属条件：防跨租户把他人收货地址
        /// （PII）快照写进本租户订单。
        pub fn getAddress(self: *Store, tenant_id: i64, id: i64) !?ShopAddressRow {
            const preds = self.client.shop_address.predicates;
            var entity = (try crud.first(self.client.shop_address, .{ preds.idEQ(.{ .int = id }), preds.tenant_idEQ(.{ .int = tenant_id }) })) orelse return null;
            defer self.client.shop_address.deinitRow(&entity);
            const openid_dup = try self.allocator.dupe(u8, entity.openid);
            const name = try self.allocator.dupe(u8, entity.name);
            const mobile = try self.allocator.dupe(u8, entity.mobile);
            const region = try self.allocator.dupe(u8, entity.region);
            const detail = try self.allocator.dupe(u8, entity.detail);
            return .{ .id = entity.id, .account_id = entity.account_id, .openid = openid_dup, .name = name, .mobile = mobile, .region = region, .detail = detail, .is_default = entity.is_default, .created_at = entity.created_at orelse 0 };
        }

        /// 删除带归属条件（tenant_id + openid），affected==0 即越权/不存在。
        pub fn deleteAddress(self: *Store, tenant_id: i64, openid: []const u8, id: i64) !bool {
            const preds = self.client.shop_address.predicates;
            var d = self.client.shop_address.Delete();
            defer d.deinit();
            _ = try d.Where(.{ preds.idEQ(.{ .int = id }), preds.tenant_idEQ(.{ .int = tenant_id }), preds.openidEQ(.{ .string = openid }) });
            return (try d.Exec()) > 0;
        }

        /// 置默认地址：单语句原子翻转——CASE 把本用户地址的 is_default 一次写成
        /// "目标是 1、其余是 0"，消除原"先置 1 再清其他"两写之间的多默认/零默认窗口
        /// （原顺序并发下可能出现双默认，反向顺序则可能把默认全清掉）。
        /// 归属校验仍依赖前置 getAddress（tenant + openid），WHERE 也带 tenant+openid，
        /// 目标行必然落在本用户地址集内。
        pub fn setDefaultAddress(self: *Store, tenant_id: i64, openid: []const u8, id: i64, now: i64) !void {
            const row_opt = try self.getAddress(tenant_id, id);
            const row = row_opt orelse return error.AddressNotFound;
            defer row.free(self.allocator);
            if (!std.mem.eql(u8, row.openid, openid)) return error.InvalidInput;

            const preds = self.client.shop_address.predicates;
            var upd = self.client.shop_address.Update();
            defer upd.deinit();
            _ = try upd.setExprArgs("is_default", "CASE WHEN id = ? THEN 1 ELSE 0 END", &.{.{ .int = id }});
            // updated_at 只对目标行刷新，保持与原两写版本逐字段等价。
            _ = try upd.setExprArgs("updated_at", "CASE WHEN id = ? THEN ? ELSE updated_at END", &.{ .{ .int = id }, .{ .int = now } });
            _ = try upd.Where(.{ preds.tenant_idEQ(.{ .int = tenant_id }), preds.openidEQ(.{ .string = openid }) });
            _ = try upd.Save();
        }

        pub fn updateAddress(self: *Store, tenant_id: i64, openid: []const u8, id: i64, a: anytype, now: i64) !void {
            const row_opt = try self.getAddress(tenant_id, id);
            const row = row_opt orelse return error.AddressNotFound;
            defer row.free(self.allocator);
            if (!std.mem.eql(u8, row.openid, openid)) return error.InvalidInput;

            const preds = self.client.shop_address.predicates;
            var upd = self.client.shop_address.Update();
            defer upd.deinit();
            _ = try upd.set("name", .{ .string = a.name });
            _ = try upd.set("mobile", .{ .string = a.mobile });
            _ = try upd.set("region", .{ .string = a.region });
            _ = try upd.set("detail", .{ .string = a.detail });
            _ = try upd.set("updated_at", .{ .int = now });
            if (a.is_default == 1) {
                _ = try upd.set("is_default", .{ .int = 1 });
            }
            _ = try upd.Where(.{preds.idEQ(.{ .int = id })});
            _ = try upd.Save();
            if (a.is_default == 1) {
                try clearDefaultAddress(self, tenant_id, openid, id);
            }
        }
    };
}
