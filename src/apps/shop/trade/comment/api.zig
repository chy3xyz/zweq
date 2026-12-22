//! 交易域 · 商品评价子域处理器：按商品查评价 / 发表评价。

const zigmodu = @import("zmodu");
const http = zigmodu.http;
const dto = @import("model.zig");
const db_error = @import("../../../../apps_core.zig").middleware.db_error;
const CommentReq = dto.CommentReq;
const CommentDto = dto.CommentDto;
const toCommentDto = dto.toCommentDto;

pub fn Mixin(comptime ApiT: type) type {
    return struct {
        const Self = ApiT;

        pub fn productComments(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const product_id = ctx.queryInt(i64, "product_id", 0);
            if (product_id <= 0) {
                try ctx.sendErrorResponse(400, 400, "缺少 product_id");
                return;
            }
            const rows = self.svc.listComments(product_id) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            defer {
                for (rows) |r| r.free(self.svc.allocator);
                if (rows.len > 0) self.svc.allocator.free(rows);
            }
            const dtos = try zigmodu.http.Extract.toDtoList(ctx.allocator, rows, CommentDto, toCommentDto);
            try ctx.okValue(dtos);
        }

        pub fn commentCreate(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = ApiT.tenantScope(ctx, self);
            const req = ctx.bindJson(CommentReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer {
                ctx.allocator.free(req.openid);
                ctx.allocator.free(req.content);
            }
            const id = self.svc.createComment(tid, req.account_id, .{
                .order_product_id = req.order_product_id,
                .product_id = req.product_id,
                .openid = req.openid,
                .star = req.star,
                .content = req.content,
            }) catch |err| {
                const msg = switch (err) {
                    error.Duplicate => "该商品已评价",
                    error.InvalidInput => "参数不合法",
                    error.NotFound => "订单不存在",
                    error.OrderStateConflict => "订单未完成，暂不可评价",
                    else => @errorName(err),
                };
                try ctx.sendErrorResponse(400, 400, msg);
                return;
            };
            try ctx.okValue(.{ .id = id });
        }
    };
}
