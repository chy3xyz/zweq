//! App Bridge 只读能力（v2/v3）：setting.get / user.get / member.fan / payment.wallet /
//! coupon.userlist / member_card.view / distribution.get。
//! comptime Mixin(Self) 模式，handler 正文自 bridge.zig 逐字搬运。

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const manifest_mod = @import("../../app_platform/kernel/manifest.zig");
const db_error = @import("../../../middleware_db_error.zig");
const types = @import("bridge_types.zig");
const reject = @import("bridge_shared.zig").reject;

const parseNonNegativeId = types.parseNonNegativeId;
const isValidOpenid = types.isValidOpenid;
const parsePageQuery = types.parsePageQuery;
const parseCouponCursor = types.parseCouponCursor;
const encodeCouponCursor = types.encodeCouponCursor;
const isSecretSettingKey = types.isSecretSettingKey;
const userService = types.userService;
const fanStore = types.fanStore;
const walletReader = types.walletReader;
const couponUserReader = types.couponUserReader;
const memberCardReader = types.memberCardReader;
const distributorReader = types.distributorReader;

pub fn Mixin(comptime SelfT: type) type {
    return struct {
        const Self = SelfT;

        pub fn settingGet(ctx: *http.Context, self: *Self, m: *const manifest_mod.Manifest, tenant: i64) !void {
            if (ctx.method != .GET) {
                try reject(ctx, 405, "setting.get 需要 GET");
                return;
            }
            const key = ctx.queryParam("key") orelse {
                try reject(ctx, 400, "缺少 key");
                return;
            };
            if (key.len == 0 or key.len > 128) {
                try reject(ctx, 400, "key 不合法");
                return;
            }
            if (isSecretSettingKey(key) or manifestSecretSetting(m.settings, key)) {
                try reject(ctx, 403, "secret 配置不可通过 bridge 读取");
                return;
            }
            const settings = self.settings orelse {
                try reject(ctx, 503, "setting 服务未启用");
                return;
            };
            const row_opt = settings.get(tenant, key) catch |err| {
                try db_error.sendDbError(ctx, err);
                return;
            };
            const row = row_opt orelse {
                try reject(ctx, 404, "配置不存在");
                return;
            };
            defer row.free(settings.allocator);
            try ctx.okValue(.{ .key = key, .value = row.value });
        }

        pub fn manifestSecretSetting(settings: []const manifest_mod.Setting, key: []const u8) bool {
            for (settings) |s| {
                if (std.mem.eql(u8, s.key, key) and std.mem.eql(u8, s.type, "secret")) return true;
            }
            return false;
        }

        pub fn userGet(ctx: *http.Context, tenant: i64) !void {
            if (ctx.method != .GET) {
                try reject(ctx, 405, "user.get 需要 GET");
                return;
            }
            const id_text = ctx.queryParam("id") orelse {
                try reject(ctx, 400, "缺少 id");
                return;
            };
            const id = std.fmt.parseInt(i64, id_text, 10) catch {
                try reject(ctx, 400, "id 不合法");
                return;
            };
            if (id <= 0) {
                try reject(ctx, 400, "id 不合法");
                return;
            }
            const svc = userService() orelse {
                try reject(ctx, 503, "user 服务未启用");
                return;
            };
            const row_opt = svc.getUserById(id) catch |err| {
                try db_error.sendDbError(ctx, err);
                return;
            };
            const row = row_opt orelse {
                try reject(ctx, 404, "用户不存在");
                return;
            };
            defer row.free(svc.store.allocator);
            if (row.tenant_id != tenant) {
                try reject(ctx, 404, "用户不存在");
                return;
            }
            // 只返回最小安全字段；不含密码哈希 / token / 其他敏感列。
            try ctx.okValue(.{ .id = row.id, .name = row.name, .email = row.email, .admin = row.admin });
        }

        pub fn memberFan(ctx: *http.Context, tenant: i64) !void {
            if (ctx.method != .GET) {
                try reject(ctx, 405, "member.fan 需要 GET");
                return;
            }
            const account_text = ctx.queryParam("account_id") orelse {
                try reject(ctx, 400, "缺少 account_id");
                return;
            };
            const account_id = std.fmt.parseInt(i64, account_text, 10) catch {
                try reject(ctx, 400, "account_id 不合法");
                return;
            };
            const openid = ctx.queryParam("openid") orelse {
                try reject(ctx, 400, "缺少 openid");
                return;
            };
            if (openid.len == 0 or openid.len > 128) {
                try reject(ctx, 400, "openid 不合法");
                return;
            }
            const store = fanStore() orelse {
                try reject(ctx, 503, "member 服务未启用");
                return;
            };
            const row_opt = store.getByOpenid(tenant, account_id, openid) catch |err| {
                try db_error.sendDbError(ctx, err);
                return;
            };
            const row = row_opt orelse {
                try reject(ctx, 404, "粉丝不存在");
                return;
            };
            defer row.free(store.allocator);
            if (row.tenant_id != tenant) {
                try reject(ctx, 404, "粉丝不存在");
                return;
            }
            try ctx.okValue(.{ .id = row.id, .openid = row.openid, .nickname = row.nickname, .subscribed = row.subscribed, .points = row.points });
        }

        pub fn paymentWallet(ctx: *http.Context, tenant: i64) !void {
            if (ctx.method != .GET) {
                try reject(ctx, 405, "payment.wallet 需要 GET");
                return;
            }
            const account_text = ctx.queryParam("account_id") orelse {
                try reject(ctx, 400, "缺少 account_id");
                return;
            };
            const account_id = parseNonNegativeId(account_text) orelse {
                try reject(ctx, 400, "account_id 不合法");
                return;
            };
            const fan_text = ctx.queryParam("fan_id") orelse {
                try reject(ctx, 400, "缺少 fan_id");
                return;
            };
            const fan_id = parseNonNegativeId(fan_text) orelse {
                try reject(ctx, 400, "fan_id 不合法");
                return;
            };
            const reader = walletReader() orelse {
                try reject(ctx, 503, "payment 服务未启用");
                return;
            };
            const view_opt = reader.readFn(reader.ctx, tenant, account_id, fan_id) catch |err| {
                try db_error.sendDbError(ctx, err);
                return;
            };
            if (view_opt) |v| {
                try ctx.okValue(.{ .account_id = v.account_id, .fan_id = v.fan_id, .balance = v.balance, .updated_at = v.updated_at });
                return;
            }
            // 与 payment.wallet HTTP 接口一致：无钱包行 → 余额 0（不是 404）。
            try ctx.okValue(.{ .account_id = account_id, .fan_id = fan_id, .balance = @as(i64, 0), .updated_at = @as(i64, 0) });
        }

        pub fn couponUserlist(ctx: *http.Context, tenant: i64) !void {
            if (ctx.method != .GET) {
                try reject(ctx, 405, "coupon.userlist 需要 GET");
                return;
            }
            const account_text = ctx.queryParam("account_id") orelse {
                try reject(ctx, 400, "缺少 account_id");
                return;
            };
            const account_id = parseNonNegativeId(account_text) orelse {
                try reject(ctx, 400, "account_id 不合法");
                return;
            };
            const openid = ctx.queryParam("openid") orelse {
                try reject(ctx, 400, "缺少 openid");
                return;
            };
            if (!isValidOpenid(openid)) {
                try reject(ctx, 400, "openid 不合法");
                return;
            }
            var page = parsePageQuery(ctx.queryParam("page"), ctx.queryParam("page_size")) orelse {
                try reject(ctx, 400, "page / page_size 不合法");
                return;
            };
            if (ctx.queryParam("cursor")) |cursor_text| {
                if (ctx.queryParam("page") != null) {
                    try reject(ctx, 400, "cursor 与 page 不能同时使用");
                    return;
                }
                page.page = parseCouponCursor(cursor_text) orelse {
                    try reject(ctx, 400, "cursor 不合法");
                    return;
                };
            }
            const reader = couponUserReader() orelse {
                try reject(ctx, 503, "coupon 服务未启用");
                return;
            };
            const result = reader.readFn(reader.ctx, ctx.allocator, tenant, account_id, openid, page.page, page.page_size) catch |err| {
                try db_error.sendDbError(ctx, err);
                return;
            };
            const total_u: usize = if (result.total > 0) @intCast(result.total) else 0;
            const has_more = page.page < (total_u + page.page_size - 1) / page.page_size;
            const next_cursor: ?[]const u8 = if (has_more) try encodeCouponCursor(ctx.allocator, page.page + 1) else null;
            try ctx.okValue(.{ .list = result.items, .total = result.total, .page = page.page, .page_size = page.page_size, .next_cursor = next_cursor });
        }

        pub fn memberCardView(ctx: *http.Context, tenant: i64) !void {
            if (ctx.method != .GET) {
                try reject(ctx, 405, "member_card.view 需要 GET");
                return;
            }
            const account_text = ctx.queryParam("account_id") orelse {
                try reject(ctx, 400, "缺少 account_id");
                return;
            };
            const account_id = parseNonNegativeId(account_text) orelse {
                try reject(ctx, 400, "account_id 不合法");
                return;
            };
            const openid = ctx.queryParam("openid") orelse {
                try reject(ctx, 400, "缺少 openid");
                return;
            };
            if (!isValidOpenid(openid)) {
                try reject(ctx, 400, "openid 不合法");
                return;
            }
            const reader = memberCardReader() orelse {
                try reject(ctx, 503, "member_card 服务未启用");
                return;
            };
            const view_opt = reader.readFn(reader.ctx, ctx.allocator, tenant, account_id, openid) catch |err| {
                try db_error.sendDbError(ctx, err);
                return;
            };
            const view = view_opt orelse {
                try reject(ctx, 404, "会员卡不存在");
                return;
            };
            try ctx.okValue(.{
                .account_id = view.account_id,
                .openid = view.openid,
                .level_name = view.level_name,
                .level = view.level,
                .discount = view.discount,
                .points = view.points,
                .total_points = view.total_points,
                .created_at = view.created_at,
            });
        }

        pub fn distributionGet(ctx: *http.Context, tenant: i64) !void {
            if (ctx.method != .GET) {
                try reject(ctx, 405, "distribution.get 需要 GET");
                return;
            }
            const account_text = ctx.queryParam("account_id") orelse {
                try reject(ctx, 400, "缺少 account_id");
                return;
            };
            const account_id = parseNonNegativeId(account_text) orelse {
                try reject(ctx, 400, "account_id 不合法");
                return;
            };
            const openid = ctx.queryParam("openid") orelse {
                try reject(ctx, 400, "缺少 openid");
                return;
            };
            if (!isValidOpenid(openid)) {
                try reject(ctx, 400, "openid 不合法");
                return;
            }
            const reader = distributorReader() orelse {
                try reject(ctx, 503, "distribution 服务未启用");
                return;
            };
            const view_opt = reader.readFn(reader.ctx, ctx.allocator, tenant, account_id, openid) catch |err| {
                try db_error.sendDbError(ctx, err);
                return;
            };
            const view = view_opt orelse {
                try reject(ctx, 404, "分销员不存在");
                return;
            };
            try ctx.okValue(.{
                .id = view.id,
                .account_id = view.account_id,
                .openid = view.openid,
                .commission_balance = view.commission_balance,
                .total_commission = view.total_commission,
                .status = view.status,
                .created_at = view.created_at,
            });
        }
    };
}
