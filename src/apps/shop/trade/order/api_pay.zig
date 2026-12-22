//! 交易域 · 订单子域（支付）处理器：支付参数 / mock 支付完成。

const std = @import("std");
const http = @import("zmodu").http;
const payment_service = @import("../../../../apps_core.zig").payment.service;
const db_error = @import("../../../../apps_core.zig").middleware.db_error;

pub fn Mixin(comptime ApiT: type) type {
    return struct {
        const Self = ApiT;

        /// 订单支付参数：站点配了微信支付 v3 → JSAPI prepay；未配 → mock。
        pub fn orderPayParams(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = ApiT.tenantScope(ctx, self);
            const id = ctx.paramInt(i64, "id") catch {
                try ctx.sendErrorResponse(400, 400, "无效的订单 ID");
                return;
            };
            const o_opt = self.svc.getOrder(id) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            const o = o_opt orelse {
                try ctx.sendErrorResponse(404, 404, "订单不存在");
                return;
            };
            defer o.free(self.svc.allocator);
            if (o.status != 0) {
                try ctx.sendErrorResponse(400, 400, "订单已支付或不可支付");
                return;
            }
            const openid_owned = ApiT.cOpenid(ctx, self);
            defer if (openid_owned) |o_| self.svc.allocator.free(o_);
            const openid = openid_owned orelse o.openid;

            // v3 配置（站点设置）。
            var cfg = payment_service.PayConfig{};
            var has_mch = false;
            const keys = [_][]const u8{ "wechat_pay_mchid", "wechat_pay_appid", "wechat_pay_serial_no", "wechat_pay_private_key", "wechat_pay_notify_url", "wechat_pay_platform_cert" };
            for (keys) |key| {
                const row_opt = self.settings.get(tid, key) catch null;
                if (row_opt) |row| {
                    defer row.free(self.settings.allocator);
                    if (row.value.len == 0) continue;
                    const dup = ctx.allocator.dupe(u8, row.value) catch continue;
                    if (std.mem.eql(u8, key, "wechat_pay_mchid")) {
                        cfg.mch_id = dup;
                        has_mch = true;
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
            const pay_amount = std.fmt.parseInt(i64, o.pay_amount, 10) catch 0;
            if (!has_mch) {
                try ctx.okValue(.{ .mode = "mock", .amount = pay_amount, .order_no = o.order_no });
                return;
            }
            defer cfg.deinit(ctx.allocator);
            const pay_opt = self.svc.payment_svc orelse {
                try ctx.sendErrorResponse(400, 400, "支付服务未就绪");
                return;
            };
            const psvc: *payment_service.PaymentService = @ptrCast(@alignCast(pay_opt));
            const jsapi = psvc.fetchJsapiPayParams(ctx.allocator, cfg, o.order_no, pay_amount, "商城订单", openid) catch {
                try ctx.sendErrorResponse(400, 400, "获取支付参数失败");
                return;
            };
            defer jsapi.deinit(ctx.allocator);
            try ctx.okValue(.{
                .mode = "wxpay_v3",
                .payment = .{
                    .timeStamp = jsapi.time_stamp,
                    .nonceStr = jsapi.nonce_str,
                    .package = jsapi.package,
                    .signType = jsapi.sign_type,
                    .paySign = jsapi.pay_sign,
                },
            });
        }

        /// mock 支付完成（v3 模式下由微信 notify 触发，本接口拒绝）。
        pub fn orderPayComplete(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = ApiT.tenantScope(ctx, self);
            const id = ctx.paramInt(i64, "id") catch {
                try ctx.sendErrorResponse(400, 400, "无效的订单 ID");
                return;
            };
            const o_opt = self.svc.getOrder(id) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            const o = o_opt orelse {
                try ctx.sendErrorResponse(404, 404, "订单不存在");
                return;
            };
            defer o.free(self.svc.allocator);
            if (o.status != 0) {
                try ctx.sendErrorResponse(400, 400, "订单已支付或不可支付");
                return;
            }
            // C 端身份校验：买家必须与订单一致（token 优先）。
            const buyer_owned = ApiT.cOpenid(ctx, self) orelse {
                try ctx.sendErrorResponse(401, 401, "请先登录");
                return;
            };
            defer self.svc.allocator.free(buyer_owned);
            if (!std.mem.eql(u8, buyer_owned, o.openid)) {
                try ctx.sendErrorResponse(403, 403, "无权操作他人订单");
                return;
            }
            self.svc.markPaid(tid, o.account_id, id) catch |err| {
                try ctx.sendErrorResponse(400, 400, @errorName(err));
                return;
            };
            try ctx.ok("null");
        }
    };
}
