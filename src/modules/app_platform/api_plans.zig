//! App API — 套餐 / 订阅 / 试用 / 取消 / 凭证（按资源组拆分自 api.zig 单体；处理函数正文逐字搬运）。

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

        pub fn listPlans(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const slug = slugOf(ctx) orelse return;
            const plans = self.svc.listPlans(tid, slug) catch |err| {
                try sendErr(ctx, err);
                return;
            };
            defer {
                for (plans) |p| p.free(self.svc.allocator);
                self.svc.allocator.free(plans);
            }
            var dtos = std.ArrayList(api_dto.PlanDto).empty;
            defer dtos.deinit(ctx.allocator);
            for (plans) |p| {
                try dtos.append(ctx.allocator, .{ .id = p.id, .slug = p.slug, .code = p.code, .title = p.title, .price_cents = p.price_cents, .days = p.days, .modules = p.modules });
            }
            try ctx.okValue(.{ .items = dtos.items });
        }

        pub fn upsertPlan(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const slug = slugOf(ctx) orelse return;
            const req = ctx.bindJson(api_dto.PlanReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer {
                ctx.allocator.free(req.code);
                ctx.allocator.free(req.title);
                if (req.modules) |m| ctx.allocator.free(m);
            }
            const id = self.svc.upsertPlan(tid, slug, req.code, req.title, req.price_cents, req.days) catch |err| {
                try sendErr(ctx, err);
                return;
            };
            if (req.modules) |m| {
                self.svc.setPlanModules(tid, slug, req.code, m) catch |err| {
                    try sendErr(ctx, err);
                    return;
                };
            }
            try ctx.okValue(.{ .id = id, .code = req.code });
            self.auditDo(ctx, "apps.plan", req.code);
        }

        pub fn subscribe(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const slug = slugOf(ctx) orelse return;
            const req = ctx.bindJson(api_dto.SubscribeReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer {
                ctx.allocator.free(req.plan_code);
                ctx.allocator.free(req.note);
            }
            const res = self.svc.subscribe(tid, slug, req.plan_code, req.note) catch |err| {
                try sendErr(ctx, err);
                return;
            };
            defer {
                res.subscription.free(self.svc.allocator);
                res.receipt.free(self.svc.allocator);
            }
            try ctx.okValue(.{
                .subscription = .{
                    .slug = res.subscription.slug,
                    .plan_code = res.subscription.plan_code,
                    .status = res.subscription.status,
                    .started_at = res.subscription.started_at,
                    .expires_at = res.subscription.expires_at,
                    .trial = res.subscription.trial,
                    .active = service.subscriptionValid(res.subscription, zigmodu.time.wallClockSeconds(self.svc.io)),
                },
                .receipt = .{ .amount_cents = res.receipt.amount_cents, .days = res.receipt.days, .plan_code = res.receipt.plan_code },
            });
            var abuf: [200]u8 = undefined;
            const adet = std.fmt.bufPrint(&abuf, "subscribe {s} plan {s}", .{ slug, req.plan_code }) catch "";
            self.auditDo(ctx, "apps.subscribe", adet);
        }

        pub fn trial(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const slug = slugOf(ctx) orelse return;
            const res = self.svc.startTrial(tid, slug) catch |err| {
                try sendErr(ctx, err);
                return;
            };
            defer {
                res.subscription.free(self.svc.allocator);
                res.receipt.free(self.svc.allocator);
            }
            try ctx.okValue(.{ .subscription = .{
                .slug = res.subscription.slug,
                .plan_code = res.subscription.plan_code,
                .status = res.subscription.status,
                .started_at = res.subscription.started_at,
                .expires_at = res.subscription.expires_at,
                .trial = res.subscription.trial,
                .active = true,
            } });
            self.auditDo(ctx, "apps.trial", slug);
        }

        pub fn cancel(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const slug = slugOf(ctx) orelse return;
            self.svc.cancel(tid, slug) catch |err| {
                try sendErr(ctx, err);
                return;
            };
            try ctx.okValue(.{ .cancelled = true });
            self.auditDo(ctx, "apps.cancel", slug);
        }

        pub fn subscription(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const slug = slugOf(ctx) orelse return;
            const sub_opt = self.svc.getSubscription(tid, slug) catch |err| {
                try sendErr(ctx, err);
                return;
            };
            const sub = sub_opt orelse {
                try ctx.okValue(.{ .subscription = null });
                return;
            };
            defer sub.free(self.svc.allocator);
            try ctx.okValue(.{ .subscription = .{
                .slug = sub.slug,
                .plan_code = sub.plan_code,
                .status = sub.status,
                .started_at = sub.started_at,
                .expires_at = sub.expires_at,
                .trial = sub.trial,
                .active = service.subscriptionValid(sub, zigmodu.time.wallClockSeconds(self.svc.io)),
            } });
        }

        pub fn receipts(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const slug = slugOf(ctx) orelse return;
            const rs = self.svc.receipts(tid, slug) catch |err| {
                try sendErr(ctx, err);
                return;
            };
            defer {
                for (rs) |r| r.free(self.svc.allocator);
                self.svc.allocator.free(rs);
            }
            var dtos = std.ArrayList(api_dto.ReceiptDto).empty;
            defer dtos.deinit(ctx.allocator);
            for (rs) |r| {
                try dtos.append(ctx.allocator, .{ .id = r.id, .slug = r.slug, .plan_code = r.plan_code, .amount_cents = r.amount_cents, .days = r.days, .note = r.note, .created_at = r.created_at });
            }
            try ctx.okValue(.{ .items = dtos.items });
        }
    };
}
