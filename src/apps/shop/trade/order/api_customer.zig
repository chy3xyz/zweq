//! 交易域 · 订单子域（C 端）处理器：下单 / 列表 / 概览 / 汇总 / 详情 / 取消 / 确认收货。

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const dto = @import("model.zig");
const db_error = @import("../../../../apps_core.zig").middleware.db_error;
const OrderCreateReq = dto.OrderCreateReq;
const OrderSummaryDto = dto.OrderSummaryDto;
const OrderDto = dto.OrderDto;
const toOrderDto = dto.toOrderDto;
const OrderProductDto = dto.OrderProductDto;
const toOrderProductDto = dto.toOrderProductDto;

pub fn Mixin(comptime ApiT: type) type {
    return struct {
        const Self = ApiT;

        pub fn orderCreate(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = ApiT.tenantScope(ctx, self);
            const req = ctx.bindJson(OrderCreateReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer {
                ctx.allocator.free(req.openid);
                ctx.allocator.free(req.coupon_code);
                ctx.allocator.free(req.client_trade_no);
                ctx.allocator.free(req.pay_type);
                ctx.allocator.free(req.remark);
                for (req.items) |it| _ = it;
            }
            // C 端 JWT 优先：带合法 C-token 时 openid 取自 token（忽略 body，防伪造）。
            const buyer_owned = ApiT.cOpenid(ctx, self);
            defer if (buyer_owned) |b| self.svc.allocator.free(b);
            const buyer_openid = buyer_owned orelse req.openid;
            const order_id = self.svc.createOrderBudget(tid, req.account_id, buyer_openid, req.address_id, req.items, req.coupon_code, req.client_trade_no, req.pay_type, req.pickup_store_id, req.remark, ctx.deadline_ms) catch |err| {
                switch (err) {
                    error.RequestTimeout => {
                        try ctx.sendErrorResponse(408, 408, "请求超时，请稍后重试");
                        return;
                    },
                    else => {},
                }
                const msg = switch (err) {
                    error.OutOfStock => "库存不足",
                    error.InsufficientBalance => "余额不足",
                    error.InvalidInput => "参数不合法",
                    error.NotFound => "商品不存在",
                    else => @errorName(err),
                };
                try ctx.sendErrorResponse(400, 400, msg);
                return;
            };
            // 待支付订单由 pay-params / pay-complete（mock）或微信 notify（v3）入账；余额支付在 createOrder 内处理。
            try ctx.okValue(.{ .id = order_id });
        }

        pub fn orderSummaries(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const ids_raw = ctx.query.get("ids") orelse "";
            if (ids_raw.len == 0) {
                try ctx.sendErrorResponse(400, 400, "缺少 ids");
                return;
            }
            var ids = std.ArrayList(i64).empty;
            defer ids.deinit(ctx.allocator);
            var it = std.mem.splitScalar(u8, ids_raw, ',');
            while (it.next()) |part| {
                const trimmed = std.mem.trim(u8, part, " \t");
                if (trimmed.len == 0) continue;
                const id = std.fmt.parseInt(i64, trimmed, 10) catch {
                    try ctx.sendErrorResponse(400, 400, "ids 格式错误");
                    return;
                };
                if (id <= 0) continue;
                if (ids.items.len >= 30) break;
                ids.append(ctx.allocator, id) catch |db_err| {
                    try db_error.sendDbError(ctx, db_err);
                    return;
                };
            }
            if (ids.items.len == 0) {
                try ctx.okValue(&.{});
                return;
            }
            const summaries = self.svc.orderSummaries(ids.items) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            defer {
                for (summaries) |s| s.free(self.svc.allocator);
                self.svc.allocator.free(summaries);
            }
            var dtos = try ctx.allocator.alloc(dto.OrderSummaryDto, summaries.len);
            defer ctx.allocator.free(dtos);
            for (summaries, 0..) |s, i| {
                dtos[i] = .{
                    .order_id = s.order_id,
                    .cover_image = s.cover_image,
                    .item_count = s.item_count,
                    .summary = s.summary,
                };
            }
            try ctx.okValue(dtos);
        }

        pub fn orderList(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = ApiT.tenantScope(ctx, self);
            const account_id = ctx.queryInt(i64, "account_id", 0);
            // C 端 JWT 优先，query openid 兜底；两者都没有时不能退化成“列出该账号全部订单”。
            const buyer_owned = ApiT.cOpenid(ctx, self);
            defer if (buyer_owned) |b| self.svc.allocator.free(b);
            const openid_query = ctx.query.get("openid") orelse "";
            const openid = buyer_owned orelse openid_query;
            if (openid.len == 0) {
                try ctx.sendErrorResponse(400, 400, "缺少 openid");
                return;
            }
            const status = ctx.queryInt(i64, "status", -1);
            if (account_id > 0 and self.order_timeout_secs > 0) {
                // 超时扫单是本次读请求的旁路兜底：失败不能拖垮列表，下一次带 account_id 的
                // 请求会重试（取消与库存回滚均幂等），故保留 best-effort 语义，仅留痕。
                _ = self.svc.autoCancelExpired(tid, account_id, self.order_timeout_secs) catch |err| {
                    std.log.warn("[shop] orderList 订单超时自动取消失败 tenant_id={d} account_id={d}: {s}", .{ tid, account_id, @errorName(err) });
                };
            }
            const params = zigmodu.http.PageParams.parse(ctx, .{ .max_page_size = 50 });
            var result = self.svc.listOrdersBudget(params.page, params.page_size, tid, account_id, openid, status, "", ctx.deadline_ms) catch |err| {
                if (err == error.RequestTimeout) {
                    try ctx.sendErrorResponse(408, 408, "请求超时，请稍后重试");
                    return;
                }
                std.log.err("[shop] orderList failed tenant_id={d} account_id={d} openid={s}: {s}", .{ tid, account_id, openid, @errorName(err) });
                try db_error.sendDbError(ctx, err);
                return;
            };
            defer result.free(self.svc.allocator);
            const dtos = try zigmodu.http.Extract.toDtoList(ctx.allocator, result.items, OrderDto, toOrderDto);
            try zigmodu.http.sendPaged(ctx, dtos, @intCast(result.total), params, .ruoyi);
        }

        pub fn orderOverview(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = ApiT.tenantScope(ctx, self);
            const account_id = ctx.queryInt(i64, "account_id", 0);
            const buyer_owned = ApiT.cOpenid(ctx, self);
            defer if (buyer_owned) |b| self.svc.allocator.free(b);
            const openid_query = ctx.query.get("openid") orelse "";
            const openid = buyer_owned orelse openid_query;
            if (openid.len == 0) {
                try ctx.sendErrorResponse(400, 400, "缺少 openid");
                return;
            }
            if (account_id > 0 and self.order_timeout_secs > 0) {
                // 同 orderList：扫单失败不影响本次概览，下一次请求会重试，故仅留痕不回错。
                _ = self.svc.autoCancelExpired(tid, account_id, self.order_timeout_secs) catch |err| {
                    std.log.warn("[shop] orderOverview 订单超时自动取消失败 tenant_id={d} account_id={d}: {s}", .{ tid, account_id, @errorName(err) });
                };
            }
            const overview = self.svc.fanOrderOverview(tid, account_id, openid, self.order_timeout_secs) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            try ctx.okValue(overview);
        }

        pub fn orderDetail(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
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
            // 订单详情含地址/openid：C 端 JWT 优先，query openid 兜底，且必须匹配订单归属；
            // 缺少 openid 时不再返回任意订单（此前是公开 IDOR）。
            const buyer_owned = ApiT.cOpenid(ctx, self);
            defer if (buyer_owned) |b| self.svc.allocator.free(b);
            const openid_query = ctx.query.get("openid") orelse "";
            const openid = buyer_owned orelse openid_query;
            if (openid.len == 0) {
                try ctx.sendErrorResponse(400, 400, "缺少 openid");
                return;
            }
            if (!std.mem.eql(u8, o.openid, openid)) {
                try ctx.sendErrorResponse(404, 404, "订单不存在");
                return;
            }
            const ops = self.svc.listOrderProducts(id) catch &.{};
            defer {
                for (ops) |op| op.free(self.svc.allocator);
                if (ops.len > 0) self.svc.allocator.free(ops);
            }
            const item_dtos = try zigmodu.http.Extract.toDtoList(ctx.allocator, ops, OrderProductDto, toOrderProductDto);
            const commented_ids = self.svc.listCommentedOrderProductIds(id) catch &.{};
            defer if (commented_ids.len > 0) self.svc.allocator.free(commented_ids);
            try ctx.okValue(.{
                .order = toOrderDto(o),
                .items = item_dtos,
                .commented_order_product_ids = commented_ids,
            });
        }

        pub fn orderCancel(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = ApiT.tenantScope(ctx, self);
            const id = ctx.paramInt(i64, "id") catch {
                try ctx.sendErrorResponse(400, 400, "无效的订单 ID");
                return;
            };
            // C 端 JWT 优先，query openid 兜底；缺 openid 无法做归属校验。
            const buyer_owned = ApiT.cOpenid(ctx, self);
            defer if (buyer_owned) |b| self.svc.allocator.free(b);
            const openid_query = ctx.query.get("openid") orelse "";
            const openid = buyer_owned orelse openid_query;
            if (openid.len == 0) {
                try ctx.sendErrorResponse(400, 400, "缺少 openid");
                return;
            }
            self.svc.cancelOrder(tid, openid, id) catch |err| {
                const msg = switch (err) {
                    error.NotFound => "订单不存在",
                    error.OrderStateConflict => "订单状态不可取消",
                    else => @errorName(err),
                };
                try ctx.sendErrorResponse(400, 400, msg);
                return;
            };
            try ctx.ok("null");
        }

        pub fn orderConfirm(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const id = ctx.paramInt(i64, "id") catch {
                try ctx.sendErrorResponse(400, 400, "无效的订单 ID");
                return;
            };
            // 归属校验（与 orderDetail / orderCancel 同口径）：C 端 JWT 优先，query
            // openid 兜底。此前这里直接 confirmOrder(id)——路由是 .auth = .public，
            // 任何人都能把他人已发货订单改成已完成。
            const buyer_owned = ApiT.cOpenid(ctx, self);
            defer if (buyer_owned) |b| self.svc.allocator.free(b);
            const openid = buyer_owned orelse (ctx.query.get("openid") orelse "");
            if (openid.len == 0) {
                try ctx.sendErrorResponse(400, 400, "缺少 openid");
                return;
            }
            const o_opt = self.svc.getOrder(id) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            const o = o_opt orelse {
                try ctx.sendErrorResponse(404, 404, "订单不存在");
                return;
            };
            defer o.free(self.svc.allocator);
            // 他人订单按「不存在」回，不泄露存在性。
            if (!std.mem.eql(u8, o.openid, openid)) {
                try ctx.sendErrorResponse(404, 404, "订单不存在");
                return;
            }
            self.svc.confirmOrder(id) catch |err| {
                try ctx.sendErrorResponse(400, 400, @errorName(err));
                return;
            };
            try ctx.ok("null");
        }
    };
}
