//! recharge 子域 API：充值下单 / 完成 / 订单列表 + 微信支付 v2/v3 退款
//! （处理函数正文逐字搬运自原 PaymentApi 单体；共享辅助经 ApiT 调用）。

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const mw = @import("../../../middleware_auth.zig");
const db_error = @import("../../../middleware_db_error.zig");
const host = @import("../../../payment_service.zig");

const service = host;

const OrderDto = struct {
    id: i64,
    order_no: []const u8,
    fan_id: i64,
    amount: i64,
    channel: []const u8,
    status: []const u8,
    paid_at: i64,
    created_at: i64,
};

fn toOrderDto(row: service.RechargeOrderRow) OrderDto {
    return .{
        .id = row.id,
        .order_no = row.order_no,
        .fan_id = row.fan_id,
        .amount = std.fmt.parseInt(i64, row.amount, 10) catch 0,
        .channel = row.channel,
        .status = row.status,
        .paid_at = row.paid_at,
        .created_at = row.created_at,
    };
}

const RechargeReq = struct {
    account_id: i64,
    fan_id: i64,
    amount: i64,
    /// WeChat openid — required for real v3 JSAPI prepay.
    openid: ?[]const u8 = null,
};

const RefundV2Req = struct {
    out_trade_no: []const u8,
    out_refund_no: []const u8,
    total_fee: []const u8,
    refund_fee: []const u8,
    refund_desc: []const u8 = "",
};

const RefundV3Req = struct {
    out_trade_no: []const u8,
    out_refund_no: []const u8,
    refund_amount: i64,
    total_amount: i64,
};

pub fn Mixin(comptime ApiT: type) type {
    return struct {
        const Self = ApiT;

        pub fn recharge(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            try ApiT.setAuditActor(ctx, self);
            const admin_id = ctx.userIdInt(i64) orelse return;
            const tid = ApiT.tenantScope(ctx, self);

            const req = ctx.bindJson(RechargeReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer if (req.openid) |o| ctx.allocator.free(o);
            const pay_cfg = ApiT.readPayConfig(ctx, self, tid);
            const result = if (pay_cfg) |cfg|
                self.svc.createV3RechargeOrder(ctx.allocator, tid, req.account_id, req.fan_id, req.amount, req.openid orelse "", cfg)
            else
                self.svc.createRechargeOrder(ctx.allocator, tid, req.account_id, req.fan_id, req.amount);
            const row = result catch |err| {
                const msg = switch (err) {
                    error.InvalidAmount => "金额必须大于 0",
                    error.InvalidPayConfig => "支付配置不完整（缺 mchid/appid/serial_no/私钥）",
                    error.PrepayFailed => "微信支付下单失败",
                    else => "操作失败",
                };
                try ctx.sendErrorResponse(400, 400, msg);
                return;
            };
            defer row.free(self.svc.allocator);
            var d1: [128]u8 = undefined;
            const det1 = try std.fmt.bufPrint(&d1, "创建充值订单 {s} {s}分", .{ row.order_no, row.amount });
            self.audit.log(admin_id, ctx.getAttr("audit_actor") orelse "", "pay.recharge", "payment", row.id, det1, zigmodu.http.RequestUtil.getRealIp(ctx), true, tid);
            try ctx.okValue(toOrderDto(row));
        }

        pub fn complete(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            try ApiT.setAuditActor(ctx, self);
            const admin_id = ctx.userIdInt(i64) orelse return;
            const tid = ApiT.tenantScope(ctx, self);

            const order_no = ctx.pathParam("order_no") orelse {
                try ctx.sendErrorResponse(400, 400, "缺少订单号");
                return;
            };
            const paid = self.svc.completeRechargeBudget(tid, order_no, ctx.deadline_ms) catch |err| {
                if (err == error.RequestTimeout) {
                    try ctx.sendErrorResponse(408, 408, "请求超时，请稍后重试");
                    return;
                }
                try db_error.sendDbError(ctx, err);
                return;
            };
            if (!paid) {
                try ctx.sendErrorResponse(409, 409, "订单不存在或已处理");
                return;
            }
            var d1: [128]u8 = undefined;
            const det1 = try std.fmt.bufPrint(&d1, "完成充值 {s}", .{order_no});
            self.audit.log(admin_id, ctx.getAttr("audit_actor") orelse "", "pay.complete", "payment", 0, det1, zigmodu.http.RequestUtil.getRealIp(ctx), true, tid);
            try ctx.ok("null");
        }

        pub fn orders(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            try ApiT.setAuditActor(ctx, self);
            const tid = ApiT.tenantScope(ctx, self);

            const account_raw = ctx.queryParam("account_id") orelse {
                try ctx.sendErrorResponse(400, 400, "缺少 account_id");
                return;
            };
            const account_id = std.fmt.parseInt(i64, account_raw, 10) catch {
                try ctx.sendErrorResponse(400, 400, "无效的 account_id");
                return;
            };
            const params = zigmodu.http.PageParams.parse(ctx, .{ .max_page_size = 100 });
            var result = self.svc.listOrdersBudget(params.page, params.page_size, tid, account_id, ctx.deadline_ms) catch |err| {
                if (err == error.RequestTimeout) {
                    try ctx.sendErrorResponse(408, 408, "请求超时，请稍后重试");
                    return;
                }
                try db_error.sendDbError(ctx, err);
                return;
            };
            defer result.free(self.svc.allocator);
            const dtos = try zigmodu.http.Extract.toDtoList(ctx.allocator, result.items, OrderDto, toOrderDto);
            try zigmodu.http.sendPaged(ctx, dtos, @intCast(result.total), params, .ruoyi);
        }

        pub fn refundV2(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            try ApiT.setAuditActor(ctx, self);
            const admin_id = ctx.userIdInt(i64) orelse return;
            const tid = mw.authTenantIdOrDefault(ctx, self.default_tenant_id);
            const cfg_opt = ApiT.readPayV2Config(ctx, self, tid);
            const cfg = cfg_opt orelse {
                try ctx.sendErrorResponse(400, 400, "未配置微信支付 V2（wechat_pay_v2_mchid/key/cert_p12）");
                return;
            };
            defer cfg.deinit(ctx.allocator);

            const req = ctx.bindJson(RefundV2Req) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer {
                ctx.allocator.free(req.out_trade_no);
                ctx.allocator.free(req.out_refund_no);
                ctx.allocator.free(req.total_fee);
                ctx.allocator.free(req.refund_fee);
                if (req.refund_desc.len > 0) ctx.allocator.free(req.refund_desc);
            }
            self.svc.refundV2(ctx.allocator, cfg, req.out_trade_no, req.out_refund_no, req.total_fee, req.refund_fee, req.refund_desc) catch |err| {
                const msg = switch (err) {
                    error.RefundFailed => "微信退款失败",
                    else => "操作失败",
                };
                try ctx.sendErrorResponse(400, 400, msg);
                return;
            };
            self.audit.log(admin_id, ctx.getAttr("audit_actor") orelse "", "payment.refund", "payment", 0, "V2 退款", zigmodu.http.RequestUtil.getRealIp(ctx), true, tid);
            try ctx.ok("null");
        }

        pub fn refundV3(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            try ApiT.setAuditActor(ctx, self);
            const admin_id = ctx.userIdInt(i64) orelse return;
            const tid = mw.authTenantIdOrDefault(ctx, self.default_tenant_id);
            const cfg_opt = ApiT.readPayConfig(ctx, self, tid);
            const cfg = cfg_opt orelse {
                try ctx.sendErrorResponse(400, 400, "未配置微信支付 v3（wechat_pay_mchid/appid/serial_no/private_key）");
                return;
            };
            defer cfg.deinit(ctx.allocator);

            const req = ctx.bindJson(RefundV3Req) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer {
                ctx.allocator.free(req.out_trade_no);
                ctx.allocator.free(req.out_refund_no);
            }
            self.svc.refundV3(ctx.allocator, cfg, req.out_trade_no, req.out_refund_no, req.refund_amount, req.total_amount) catch |err| {
                const msg = switch (err) {
                    error.InvalidPayConfig => "支付配置不完整",
                    error.PrepayFailed => "微信 v3 退款失败",
                    else => "操作失败",
                };
                try ctx.sendErrorResponse(400, 400, msg);
                return;
            };
            self.audit.log(admin_id, ctx.getAttr("audit_actor") orelse "", "payment.refund.v3", "payment", 0, "v3 退款", zigmodu.http.RequestUtil.getRealIp(ctx), true, tid);
            try ctx.ok("null");
        }
    };
}
