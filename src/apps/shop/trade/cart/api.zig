//! 交易域 · 购物车子域处理器：加购 / 列表 / 改数量 / 删除。

const zigmodu = @import("zmodu");
const http = zigmodu.http;
const dto = @import("model.zig");
const db_error = @import("../../../../apps_core.zig").middleware.db_error;
const CartAddReq = dto.CartAddReq;
const CartDto = dto.CartDto;
const toCartDto = dto.toCartDto;

pub fn Mixin(comptime ApiT: type) type {
    return struct {
        const Self = ApiT;

        pub fn cartAdd(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = ApiT.tenantScope(ctx, self);
            const req = ctx.bindJson(CartAddReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer ctx.allocator.free(req.openid);
            const id = self.svc.addCart(tid, 0, req.openid, req.product_id, req.sku_id, req.quantity) catch |err| {
                try ctx.sendErrorResponse(400, 400, @errorName(err));
                return;
            };
            try ctx.okValue(.{ .id = id });
        }

        pub fn cartList(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = ApiT.tenantScope(ctx, self);
            const openid = ctx.query.get("openid") orelse {
                try ctx.sendErrorResponse(400, 400, "缺少 openid");
                return;
            };
            const rows = self.svc.listCarts(tid, openid) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            defer {
                for (rows) |r| r.free(self.svc.allocator);
                if (rows.len > 0) self.svc.allocator.free(rows);
            }
            const dtos = try zigmodu.http.Extract.toDtoList(ctx.allocator, rows, CartDto, toCartDto);
            try ctx.okValue(dtos);
        }

        pub fn cartUpdate(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = ApiT.tenantScope(ctx, self);
            const id = ctx.paramInt(i64, "id") catch {
                try ctx.sendErrorResponse(400, 400, "无效的购物车 ID");
                return;
            };
            const qty = ctx.queryInt(i64, "quantity", 1);
            // C 端 JWT 优先，query openid 兜底（与 orderOverview 同策略）。
            const buyer_owned = ApiT.cOpenid(ctx, self);
            defer if (buyer_owned) |b| self.svc.allocator.free(b);
            const openid_query = ctx.query.get("openid") orelse "";
            const openid = buyer_owned orelse openid_query;
            if (openid.len == 0) {
                try ctx.sendErrorResponse(400, 400, "缺少 openid");
                return;
            }
            self.svc.updateCart(tid, openid, id, qty) catch |err| {
                const msg = switch (err) {
                    error.NotFound => "购物车记录不存在",
                    else => @errorName(err),
                };
                try ctx.sendErrorResponse(400, 400, msg);
                return;
            };
            try ctx.ok("null");
        }

        pub fn cartDelete(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = ApiT.tenantScope(ctx, self);
            const id = ctx.paramInt(i64, "id") catch {
                try ctx.sendErrorResponse(400, 400, "无效的购物车 ID");
                return;
            };
            const buyer_owned = ApiT.cOpenid(ctx, self);
            defer if (buyer_owned) |b| self.svc.allocator.free(b);
            const openid_query = ctx.query.get("openid") orelse "";
            const openid = buyer_owned orelse openid_query;
            if (openid.len == 0) {
                try ctx.sendErrorResponse(400, 400, "缺少 openid");
                return;
            }
            self.svc.deleteCart(tid, openid, id) catch |err| {
                const msg = switch (err) {
                    error.NotFound => "购物车记录不存在",
                    else => @errorName(err),
                };
                try ctx.sendErrorResponse(400, 400, msg);
                return;
            };
            try ctx.ok("null");
        }
    };
}
