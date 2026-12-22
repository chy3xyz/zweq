//! 交易域 · 退款子域处理器：申请 / 按订单查 / 管理端列表 / 审核。

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const dto = @import("model.zig");
const db_error = @import("../../../../apps_core.zig").middleware.db_error;
const RefundApplyReq = dto.RefundApplyReq;
const RefundAuditReq = dto.RefundAuditReq;
const RefundDto = dto.RefundDto;
const toRefundDto = dto.toRefundDto;

pub fn Mixin(comptime ApiT: type) type {
    return struct {
        const Self = ApiT;

        pub fn refundApply(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = ApiT.tenantScope(ctx, self);
            const req = ctx.bindJson(RefundApplyReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer {
                ctx.allocator.free(req.openid);
                ctx.allocator.free(req.reason);
            }
            _ = self.svc.applyRefund(tid, req.account_id, req.order_id, req.openid, req.reason) catch |err| {
                const msg = switch (err) {
                    error.OrderStateConflict => "当前订单状态不可退款",
                    error.Duplicate => "该订单已申请退款",
                    error.NotFound => "订单不存在",
                    else => @errorName(err),
                };
                try ctx.sendErrorResponse(400, 400, msg);
                return;
            };
            try ctx.ok("null");
        }

        pub fn refundByOrder(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = ApiT.tenantScope(ctx, self);
            const order_id = ctx.queryInt(i64, "order_id", 0);
            const buyer_owned = ApiT.cOpenid(ctx, self);
            defer if (buyer_owned) |b| self.svc.allocator.free(b);
            const openid_query = ctx.query.get("openid") orelse "";
            const openid = buyer_owned orelse openid_query;
            if (order_id <= 0) {
                if (openid.len == 0) {
                    try ctx.sendErrorResponse(400, 400, "缺少 openid");
                    return;
                }
                const account_id = ctx.queryInt(i64, "account_id", 0);
                const params = zigmodu.http.PageParams.parse(ctx, .{ .max_page_size = 50 });
                var result = self.svc.listRefundsByOpenid(params.page, params.page_size, tid, account_id, openid) catch |db_err| {
                    try db_error.sendDbError(ctx, db_err);
                    return;
                };
                defer result.free(self.svc.allocator);
                const dtos = try zigmodu.http.Extract.toDtoList(ctx.allocator, result.items, RefundDto, toRefundDto);
                try zigmodu.http.sendPaged(ctx, dtos, @intCast(result.total), params, .ruoyi);
                return;
            }
            if (openid.len == 0) {
                try ctx.sendErrorResponse(400, 400, "缺少 openid");
                return;
            }
            const row_opt = self.svc.getRefundByOrder(tid, order_id) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            const row = row_opt orelse {
                try ctx.ok("null");
                return;
            };
            defer row.free(self.svc.allocator);
            if (!std.mem.eql(u8, row.openid, openid)) {
                try ctx.sendErrorResponse(403, 403, "无权查看");
                return;
            }
            try ctx.okValue(toRefundDto(row));
        }

        pub fn adminRefunds(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            try ApiT.setAuditActor(ctx, self);
            const tid = ApiT.tenantScope(ctx, self);
            const account_id = ctx.queryInt(i64, "account_id", 0);
            const status = ctx.queryInt(i64, "status", -1);
            const params = zigmodu.http.PageParams.parse(ctx, .{ .max_page_size = 100 });
            var result = self.svc.listRefunds(params.page, params.page_size, tid, account_id, status) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            defer result.free(self.svc.allocator);
            const dtos = try zigmodu.http.Extract.toDtoList(ctx.allocator, result.items, RefundDto, toRefundDto);
            try zigmodu.http.sendPaged(ctx, dtos, @intCast(result.total), params, .ruoyi);
        }

        pub fn adminRefundAudit(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            try ApiT.setAuditActor(ctx, self);
            const admin_id = ctx.userIdInt(i64) orelse return;
            const id = ctx.paramInt(i64, "id") catch {
                try ctx.sendErrorResponse(400, 400, "无效的退款 ID");
                return;
            };
            const req = ctx.bindJson(RefundAuditReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            self.svc.auditRefundBudget(req.order_id, id, req.approve, ctx.deadline_ms) catch |err| {
                if (err == error.RequestTimeout) {
                    try ctx.sendErrorResponse(408, 408, "请求超时，请稍后重试");
                    return;
                }
                try ctx.sendErrorResponse(400, 400, @errorName(err));
                return;
            };
            self.audit.log(admin_id, ctx.getAttr("audit_actor") orelse "", "shop.refund.audit", "shop_refund", id, if (req.approve) "同意退款" else "拒绝退款", zigmodu.http.RequestUtil.getRealIp(ctx), true, ApiT.tenantScope(ctx, self));
            try ctx.ok("null");
        }
    };
}
