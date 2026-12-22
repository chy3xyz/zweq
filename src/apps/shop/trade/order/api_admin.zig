//! 交易域 · 订单子域（管理端）处理器：订单列表 / 发货 / 统计 / 自提核销。

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const dto = @import("model.zig");
const db_error = @import("../../../../apps_core.zig").middleware.db_error;
const PickupReq = dto.PickupReq;
const ShipReq = dto.ShipReq;
const OrderDto = dto.OrderDto;
const toOrderDto = dto.toOrderDto;

pub fn Mixin(comptime ApiT: type) type {
    return struct {
        const Self = ApiT;

        pub fn adminOrders(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            try ApiT.setAuditActor(ctx, self);
            const tid = ApiT.tenantScope(ctx, self);
            const account_id = ctx.queryInt(i64, "account_id", 0);
            const status = ctx.queryInt(i64, "status", -1);
            const pickup_type = ctx.query.get("pickup_type") orelse "";
            if (pickup_type.len > 0 and !std.mem.eql(u8, pickup_type, "delivery") and !std.mem.eql(u8, pickup_type, "self")) {
                try ctx.sendErrorResponse(400, 400, "配送方式仅支持 delivery/self");
                return;
            }
            const params = zigmodu.http.PageParams.parse(ctx, .{ .max_page_size = 100 });
            var result = self.svc.listOrdersBudget(params.page, params.page_size, tid, account_id, "", status, pickup_type, ctx.deadline_ms) catch |err| {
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

        pub fn adminShip(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            try ApiT.setAuditActor(ctx, self);
            const admin_id = ctx.userIdInt(i64) orelse return;
            const id = ctx.paramInt(i64, "id") catch {
                try ctx.sendErrorResponse(400, 400, "无效的订单 ID");
                return;
            };
            const req = ctx.bindJson(ShipReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer {
                ctx.allocator.free(req.company);
                ctx.allocator.free(req.no);
            }
            self.svc.shipOrder(id, req.company, req.no) catch |err| {
                try ctx.sendErrorResponse(400, 400, @errorName(err));
                return;
            };
            self.audit.log(admin_id, ctx.getAttr("audit_actor") orelse "", "shop.order.ship", "shop_order", id, "订单发货", zigmodu.http.RequestUtil.getRealIp(ctx), true, ApiT.tenantScope(ctx, self));
            try ctx.ok("null");
        }

        pub fn adminStats(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            try ApiT.setAuditActor(ctx, self);
            const tid = ApiT.tenantScope(ctx, self);
            const account_id = ctx.queryInt(i64, "account_id", 0);
            const stats = self.svc.orderStats(tid, account_id) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            try ctx.okValue(stats);
        }

        pub fn orderPickup(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            try ApiT.setAuditActor(ctx, self);
            const admin_id = ctx.userIdInt(i64) orelse return;
            const id = ctx.paramInt(i64, "id") catch {
                try ctx.sendErrorResponse(400, 400, "无效的订单 ID");
                return;
            };
            const req = ctx.bindJson(PickupReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer ctx.allocator.free(req.code);
            self.svc.pickupOrder(ApiT.tenantScope(ctx, self), id, req.code) catch |err| {
                const msg = switch (err) {
                    error.OrderStateConflict => "订单状态不可核销",
                    error.InvalidInput => "核销码不正确",
                    error.NotFound => "订单不存在",
                    error.PickupLocked => "核销失败次数过多，请 15 分钟后再试",
                    else => @errorName(err),
                };
                const status: u16 = if (err == error.PickupLocked) 429 else 400;
                try ctx.sendErrorResponse(status, status, msg);
                return;
            };
            self.audit.log(admin_id, ctx.getAttr("audit_actor") orelse "", "shop.order.pickup", "shop_order", id, "自提核销", zigmodu.http.RequestUtil.getRealIp(ctx), true, ApiT.tenantScope(ctx, self));
            try ctx.ok("null");
        }
    };
}
