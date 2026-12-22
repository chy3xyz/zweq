//! withdraw 子域 API：提现申请 / 提现记录列表 + 微信支付 v2/v3 企业付款、商家转账
//! （处理函数正文逐字搬运自原 PaymentApi 单体）。

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const mw = @import("../../../middleware_auth.zig");
const db_error = @import("../../../middleware_db_error.zig");
const host = @import("../../../payment_service.zig");

const service = host;

const WithdrawDto = struct {
    id: i64,
    fan_id: i64,
    amount: i64,
    status: []const u8,
    created_at: i64,
};

fn toWithdrawDto(row: service.WithdrawRow) WithdrawDto {
    return .{
        .id = row.id,
        .fan_id = row.fan_id,
        .amount = std.fmt.parseInt(i64, row.amount, 10) catch 0,
        .status = row.status,
        .created_at = row.created_at,
    };
}

const WithdrawReq = struct {
    account_id: i64,
    fan_id: i64,
    amount: i64,
};

const TransferV2Req = struct {
    open_id: []const u8,
    amount: i64,
    desc: []const u8,
    partner_trade_no: []const u8,
};

const TransferV3Req = struct {
    openid: []const u8,
    amount: i64,
    /// 商户单号（新版商家转账的 `out_bill_no`）。旧字段名 `out_batch_no` 仍被接受
    /// （老接口是批量转账，升级到新版后一笔一单）——两者都空则 400。
    out_bill_no: []const u8 = "",
    out_batch_no: []const u8 = "",
    /// 转账场景 ID（新版必填，如 1000 现金营销 / 1006 企业报销）。
    transfer_scene_id: []const u8 = "",
    /// 场景报备信息（新版必填）。默认按"现金营销"场景以 `remark` 作为活动名称报备。
    scene_info_type: []const u8 = "活动名称",
    scene_info_content: []const u8 = "",
    remark: []const u8 = "转账",
};

pub fn Mixin(comptime ApiT: type) type {
    return struct {
        const Self = ApiT;

        pub fn withdraw(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            try ApiT.setAuditActor(ctx, self);
            const admin_id = ctx.userIdInt(i64) orelse return;
            const tid = ApiT.tenantScope(ctx, self);

            const req = ctx.bindJson(WithdrawReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            const id = self.svc.requestWithdraw(tid, req.account_id, req.fan_id, req.amount) catch |err| {
                const msg = switch (err) {
                    error.InvalidAmount => "金额必须大于 0",
                    error.WithdrawInsufficient => "余额不足",
                    else => "操作失败",
                };
                try ctx.sendErrorResponse(400, 400, msg);
                return;
            };
            var d1: [128]u8 = undefined;
            const det1 = try std.fmt.bufPrint(&d1, "申请提现 {d}分", .{req.amount});
            self.audit.log(admin_id, ctx.getAttr("audit_actor") orelse "", "pay.withdraw", "payment", id, det1, zigmodu.http.RequestUtil.getRealIp(ctx), true, tid);
            try ctx.okValue(.{ .id = id });
        }

        pub fn withdraws(ctx: *http.Context) !void {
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
            var result = self.svc.listWithdrawsBudget(params.page, params.page_size, tid, account_id, ctx.deadline_ms) catch |err| {
                if (err == error.RequestTimeout) {
                    try ctx.sendErrorResponse(408, 408, "请求超时，请稍后重试");
                    return;
                }
                try db_error.sendDbError(ctx, err);
                return;
            };
            defer result.free(self.svc.allocator);
            const dtos = try zigmodu.http.Extract.toDtoList(ctx.allocator, result.items, WithdrawDto, toWithdrawDto);
            try zigmodu.http.sendPaged(ctx, dtos, @intCast(result.total), params, .ruoyi);
        }

        pub fn transferV2(ctx: *http.Context) !void {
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

            const req = ctx.bindJson(TransferV2Req) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer {
                ctx.allocator.free(req.open_id);
                ctx.allocator.free(req.desc);
                ctx.allocator.free(req.partner_trade_no);
            }
            self.svc.transferToWallet(ctx.allocator, cfg, req.open_id, req.amount, req.desc, req.partner_trade_no) catch |err| {
                const msg = switch (err) {
                    error.TransferFailed => "企业付款失败",
                    else => "操作失败",
                };
                try ctx.sendErrorResponse(400, 400, msg);
                return;
            };
            self.audit.log(admin_id, ctx.getAttr("audit_actor") orelse "", "payment.transfer", "payment", 0, "企业付款到零钱", zigmodu.http.RequestUtil.getRealIp(ctx), true, tid);
            try ctx.ok("null");
        }

        pub fn transferV3(ctx: *http.Context) !void {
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

            const req = ctx.bindJson(TransferV3Req) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer {
                ctx.allocator.free(req.openid);
                if (req.out_bill_no.len > 0) ctx.allocator.free(req.out_bill_no);
                if (req.out_batch_no.len > 0) ctx.allocator.free(req.out_batch_no);
                if (req.transfer_scene_id.len > 0) ctx.allocator.free(req.transfer_scene_id);
                if (req.scene_info_type.len > 0) ctx.allocator.free(req.scene_info_type);
                if (req.scene_info_content.len > 0) ctx.allocator.free(req.scene_info_content);
                if (req.remark.len > 0) ctx.allocator.free(req.remark);
            }
            // 新版商家转账：商户单号、转账场景、金额为正、备注非空都是微信侧必填，
            // 与其让微信返回一个笼统的 ApiError，不如在这里明确 400。
            const out_bill_no = if (req.out_bill_no.len > 0) req.out_bill_no else req.out_batch_no;
            if (out_bill_no.len == 0 or req.transfer_scene_id.len == 0 or req.amount <= 0) {
                try ctx.sendErrorResponse(400, 400, "缺少商户单号/转账场景(transfer_scene_id)/金额必须为正");
                return;
            }
            const scene_content = if (req.scene_info_content.len > 0) req.scene_info_content else req.remark;
            var result = self.svc.transferV3(ctx.allocator, cfg, req.openid, req.amount, out_bill_no, req.transfer_scene_id, req.scene_info_type, scene_content, req.remark) catch |err| {
                const msg = switch (err) {
                    error.InvalidPayConfig => "支付配置不完整",
                    error.InvalidPayArg => "转账参数不合法（单号/场景/金额/备注）",
                    error.PrepayFailed => "微信 v3 转账失败",
                    else => "操作失败",
                };
                try ctx.sendErrorResponse(400, 400, msg);
                return;
            };
            defer result.deinit(ctx.allocator);
            self.audit.log(admin_id, ctx.getAttr("audit_actor") orelse "", "payment.transfer.v3", "payment", 0, "v3 商家转账", zigmodu.http.RequestUtil.getRealIp(ctx), true, tid);
            // HTTP 200 只代表受理：把单据状态回给调用方。WAIT_USER_CONFIRM 时收款人需在
            // 微信确认，package_info 供小程序拉起收款页；SUCCESS/FAIL 等状态同样直出。
            try ctx.okValue(.{
                .out_bill_no = result.out_bill_no,
                .transfer_bill_no = result.transfer_bill_no,
                .state = result.state,
                .package_info = result.package_info,
            });
        }
    };
}
