//! App API — 订阅订单（v3）/ 订单完成 / 关闭 / 列表 / 支付配置（按资源组拆分自 api.zig 单体；处理函数正文逐字搬运）。

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const mw = @import("../../middleware/auth.zig");
const audit_svc = @import("../audit/service.zig");
const manifest_mod = @import("manifest.zig");
const url_guard = @import("../../http/url_guard.zig");
const payment_service = @import("../payment/service.zig");
const setting_store_mod = @import("../setting/persistence.zig");
const permission_seed = @import("../permission/seed.zig");
const permission_persist = @import("../permission/persistence.zig");
const service = @import("service.zig");
const market_dto = @import("market_dto.zig");
const api_dto = @import("api_dto.zig");

pub fn Mixin(comptime ApiT: type) type {
    return struct {
        const Self = ApiT;

        // 共享辅助（api_shared.zig 混入）—— 保留原单体中的裸名调用形式。
        const auditDo = ApiT.auditDo;
        const tenantScope = ApiT.tenantScope;
        const slugOf = ApiT.slugOf;
        const sendErr = ApiT.sendErr;

        const SubscribeV3Req = struct {
            plan_code: []const u8,
            openid: []const u8 = "",
        };

        const AppOrderDto = struct {
            id: i64,
            order_no: []const u8,
            slug: []const u8,
            plan_code: []const u8,
            amount_cents: i64,
            days: i64,
            status: []const u8,
            paid_at: i64,
            created_at: i64,
        };

        pub fn orderDto(r: service.AppOrderRow) AppOrderDto {
            return .{
                .id = r.id,
                .order_no = r.order_no,
                .slug = r.slug,
                .plan_code = r.plan_code,
                .amount_cents = r.amount_cents,
                .days = r.days,
                .status = r.status,
                .paid_at = r.paid_at,
                .created_at = r.created_at,
            };
        }

        /// 读站点微信支付 v3 商户配置（与 payment api 同款）。返回 null = 未配置。
        pub fn readPayConfig(ctx: *http.Context, self: *Self, tid: i64) ?payment_service.PayConfig {
            const settings = self.settings orelse return null;
            var cfg = payment_service.PayConfig{};
            const keys = [_][]const u8{ "wechat_pay_mchid", "wechat_pay_appid", "wechat_pay_serial_no", "wechat_pay_private_key", "wechat_pay_notify_url", "wechat_pay_platform_cert" };
            for (keys) |key| {
                const row_opt = settings.get(tid, key) catch null;
                if (row_opt) |row| {
                    defer row.free(settings.allocator);
                    if (row.value.len == 0) continue;
                    const dup = ctx.allocator.dupe(u8, row.value) catch continue;
                    if (std.mem.eql(u8, key, "wechat_pay_mchid")) {
                        cfg.mch_id = dup;
                    } else if (std.mem.eql(u8, key, "wechat_pay_appid")) {
                        cfg.app_id = dup;
                    } else if (std.mem.eql(u8, key, "wechat_pay_serial_no")) {
                        cfg.serial_no = dup;
                    } else if (std.mem.eql(u8, key, "wechat_pay_private_key")) {
                        cfg.private_key_pem = dup;
                    } else if (std.mem.eql(u8, key, "wechat_pay_notify_url")) {
                        cfg.notify_url = dup;
                    } else if (std.mem.eql(u8, key, "wechat_pay_platform_cert")) {
                        cfg.platform_cert = dup;
                    }
                }
            }
            if (cfg.mch_id.len == 0) {
                cfg.deinit(ctx.allocator);
                return null;
            }
            return cfg;
        }

        /// 在线订阅下单：POST /api/v1/apps/{slug}/subscribe/v3 {plan_code, openid}
        /// 配了微信支付 → JSAPI 预下单返回支付参数；未配 → mock 订单（随后调
        /// /orders/{order_no}/complete 模拟支付）。
        pub fn subscribeV3(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const slug = slugOf(ctx) orelse return;
            const req = ctx.bindJson(SubscribeV3Req) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer {
                ctx.allocator.free(req.plan_code);
                ctx.allocator.free(req.openid);
            }
            const order = self.svc.createOrder(tid, slug, req.plan_code, req.openid) catch |err| switch (err) {
                error.NotFound => {
                    try ctx.sendErrorResponse(404, 404, "App 不存在");
                    return;
                },
                error.InvalidPlan => {
                    try ctx.sendErrorResponse(400, 400, "套餐不存在或价格为 0");
                    return;
                },
                else => {
                    try sendErr(ctx, err);
                    return;
                },
            };
            defer order.free(self.svc.allocator);

            const cfg_opt = readPayConfig(ctx, self, tid);
            if (cfg_opt) |cfg| {
                defer cfg.deinit(ctx.allocator);
                const psvc = self.payment orelse {
                    try ctx.sendErrorResponse(503, 503, "支付服务未就绪");
                    return;
                };
                if (req.openid.len == 0) {
                    try ctx.sendErrorResponse(400, 400, "openid 必填（微信 JSAPI 支付）");
                    return;
                }
                const jsapi = psvc.fetchJsapiPayParams(ctx.allocator, cfg, order.order_no, order.amount_cents, "App 订阅", req.openid) catch {
                    try ctx.sendErrorResponse(400, 400, "获取支付参数失败");
                    return;
                };
                defer jsapi.deinit(ctx.allocator);
                self.auditDo(ctx, "apps.subscribe.v3", slug);
                try ctx.okValue(.{
                    .mode = "wxpay_v3",
                    .order_no = order.order_no,
                    .amount_cents = order.amount_cents,
                    .payment = .{
                        .timeStamp = jsapi.time_stamp,
                        .nonceStr = jsapi.nonce_str,
                        .package = jsapi.package,
                        .signType = jsapi.sign_type,
                        .paySign = jsapi.pay_sign,
                    },
                });
                return;
            }

            // 未配置微信支付 → mock 订单（开发 / 自测）。
            self.auditDo(ctx, "apps.subscribe.v3.mock", slug);
            try ctx.okValue(.{
                .mode = "mock",
                .order_no = order.order_no,
                .amount_cents = order.amount_cents,
            });
        }

        /// mock 完成支付：POST /api/v1/apps/{slug}/orders/{order_no}/complete
        /// 真实 v3 回调走 /api/pay/v3/notify（PaymentService → extra_order_hook）。
        pub fn completeOrder(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const order_no = ctx.paramStr("order_no") catch null orelse {
                try ctx.sendErrorResponse(400, 400, "缺少订单号");
                return;
            };
            const paid = self.svc.completeOrder(tid, order_no) catch |err| switch (err) {
                error.NotFound => {
                    try ctx.sendErrorResponse(404, 404, "订单不存在");
                    return;
                },
                error.OrderExpired => {
                    try ctx.sendErrorResponse(410, 410, "订单已过期，请重新下单");
                    return;
                },
                else => {
                    try sendErr(ctx, err);
                    return;
                },
            };
            if (!paid) {
                try ctx.sendErrorResponse(409, 409, "订单不存在或已处理");
                return;
            }
            self.auditDo(ctx, "apps.order.complete", order_no);
            try ctx.okValue(.{ .paid = true, .order_no = order_no });
        }

        /// 取消一张 pending 的订阅订单（pending → closed）。
        pub fn closeOrder(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const order_no = ctx.paramStr("order_no") catch null orelse {
                try ctx.sendErrorResponse(400, 400, "缺少订单号");
                return;
            };
            const closed = self.svc.cancelOrder(tid, order_no) catch |err| {
                try sendErr(ctx, err);
                return;
            };
            if (!closed) {
                try ctx.sendErrorResponse(409, 409, "订单不存在或已处理");
                return;
            }
            self.auditDo(ctx, "apps.order.close", order_no);
            try ctx.okValue(.{ .closed = true, .order_no = order_no });
        }

        pub fn listOrders(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const slug = slugOf(ctx) orelse return;
            const rows = self.svc.listOrders(tid, slug) catch |err| {
                try sendErr(ctx, err);
                return;
            };
            defer {
                for (rows) |r| r.free(self.svc.allocator);
                self.svc.allocator.free(rows);
            }
            var dtos = std.ArrayList(AppOrderDto).empty;
            defer dtos.deinit(ctx.allocator);
            for (rows) |r| try dtos.append(ctx.allocator, orderDto(r));
            try ctx.okValue(.{ .items = dtos.items });
        }
    };
}
