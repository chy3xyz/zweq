//! App API — 租户级热插拔 App 的注册 / 套餐 / 订阅 / 凭证。

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const mw = @import("../../middleware/auth.zig");
const service = @import("service.zig");

const AppDto = struct {
    id: i64,
    slug: []const u8,
    name: []const u8,
    version: []const u8,
    description: []const u8,
    base_url: []const u8,
    status: []const u8,
    trial_days: i64,
    subscription_status: []const u8,
    plan_code: []const u8,
    expires_at: i64,
    active: bool,
};

const PlanDto = struct {
    id: i64,
    slug: []const u8,
    code: []const u8,
    title: []const u8,
    price_cents: i64,
    days: i64,
};

const SubscriptionDto = struct {
    slug: []const u8,
    plan_code: []const u8,
    status: []const u8,
    started_at: i64,
    expires_at: i64,
    trial: bool,
    active: bool,
};

const ReceiptDto = struct {
    id: i64,
    slug: []const u8,
    plan_code: []const u8,
    amount_cents: i64,
    days: i64,
    note: []const u8,
    created_at: i64,
};

const RegisterReq = struct {
    slug: []const u8,
    name: []const u8,
    version: []const u8 = "1.0.0",
    description: []const u8 = "",
    base_url: []const u8 = "",
    secret: []const u8 = "",
    trial_days: i64 = 0,
    manifest: []const u8 = "{}",
};

const PlanReq = struct {
    code: []const u8,
    title: []const u8 = "",
    price_cents: i64,
    days: i64 = 30,
};

const SubscribeReq = struct {
    plan_code: []const u8,
    note: []const u8 = "",
};

const StatusReq = struct {
    status: []const u8,
};

pub fn AppsApi(comptime Service: type) type {
    return struct {
        const Self = @This();
        svc: *Service,
        default_tenant_id: i64,
        /// sidecar 进程托管（可选）：不注入 → start/stop/runtime 返回 503。
        supervisor: ?*@import("supervisor.zig").Supervisor = null,

        pub const module_name = "apps";
        pub const nest: []const []const u8 = &.{};
        pub const State = Self;

        pub const routes: []const http.RouteSpec(Self) = &.{
            .{ .method = .GET, .path = "apps", .handler = http.wrapHandler(Self, list), .meta = .{ .permission = "apps:read" } },
            .{ .method = .POST, .path = "apps", .handler = http.wrapHandler(Self, register), .meta = .{ .permission = "apps:write" } },
            .{ .method = .GET, .path = "apps/{slug}", .handler = http.wrapHandler(Self, detail), .meta = .{ .permission = "apps:read" } },
            .{ .method = .PUT, .path = "apps/{slug}", .handler = http.wrapHandler(Self, register), .meta = .{ .permission = "apps:write" } },
            .{ .method = .DELETE, .path = "apps/{slug}", .handler = http.wrapHandler(Self, remove), .meta = .{ .permission = "apps:write" } },
            .{ .method = .POST, .path = "apps/{slug}/status", .handler = http.wrapHandler(Self, setStatus), .meta = .{ .permission = "apps:write" } },
            .{ .method = .GET, .path = "apps/{slug}/plans", .handler = http.wrapHandler(Self, listPlans), .meta = .{ .permission = "apps:read" } },
            .{ .method = .POST, .path = "apps/{slug}/plans", .handler = http.wrapHandler(Self, upsertPlan), .meta = .{ .permission = "apps:write" } },
            .{ .method = .POST, .path = "apps/{slug}/subscribe", .handler = http.wrapHandler(Self, subscribe), .meta = .{ .permission = "apps:write" } },
            .{ .method = .POST, .path = "apps/{slug}/trial", .handler = http.wrapHandler(Self, trial), .meta = .{ .permission = "apps:write" } },
            .{ .method = .POST, .path = "apps/{slug}/cancel", .handler = http.wrapHandler(Self, cancel), .meta = .{ .permission = "apps:write" } },
            .{ .method = .GET, .path = "apps/{slug}/subscription", .handler = http.wrapHandler(Self, subscription), .meta = .{ .permission = "apps:read" } },
            .{ .method = .GET, .path = "apps/{slug}/receipts", .handler = http.wrapHandler(Self, receipts), .meta = .{ .permission = "apps:read" } },
            .{ .method = .POST, .path = "apps/{slug}/start", .handler = http.wrapHandler(Self, startSidecar), .meta = .{ .permission = "apps:write" } },
            .{ .method = .POST, .path = "apps/{slug}/stop", .handler = http.wrapHandler(Self, stopSidecar), .meta = .{ .permission = "apps:write" } },
            .{ .method = .GET, .path = "apps/{slug}/runtime", .handler = http.wrapHandler(Self, runtime), .meta = .{ .permission = "apps:read" } },
        };

        pub fn init(svc: *Service, default_tenant_id: i64) Self {
            return .{ .svc = svc, .default_tenant_id = default_tenant_id };
        }

        pub fn withSupervisor(self: *Self, sup: *@import("supervisor.zig").Supervisor) void {
            self.supervisor = sup;
        }

        fn tenantScope(ctx: *http.Context, self: *Self) i64 {
            return mw.authTenantIdOrDefault(ctx, self.default_tenant_id);
        }

        fn slugOf(ctx: *http.Context) ?[]const u8 {
            return ctx.paramStr("slug") catch null;
        }

        fn list(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const rows = self.svc.list(tid) catch |err| {
                try sendErr(ctx, err);
                return;
            };
            defer {
                for (rows) |r| r.free(self.svc.allocator);
                self.svc.allocator.free(rows);
            }
            var dtos = std.ArrayList(AppDto).empty;
            defer dtos.deinit(ctx.allocator);
            var subs = std.ArrayList(service.AppSubscriptionRow).empty;
            defer {
                for (subs.items) |s| s.free(self.svc.allocator);
                subs.deinit(ctx.allocator);
            }
            for (rows) |r| {
                var sub_status: []const u8 = "";
                var plan_code: []const u8 = "";
                var expires_at: i64 = 0;
                var active = false;
                if (self.svc.getSubscription(tid, r.slug) catch null) |sub| {
                    try subs.append(ctx.allocator, sub);
                    sub_status = sub.status;
                    plan_code = sub.plan_code;
                    expires_at = sub.expires_at;
                    active = service.subscriptionValid(sub, zigmodu.time.wallClockSeconds(self.svc.io));
                }
                try dtos.append(ctx.allocator, .{
                    .id = r.id,
                    .slug = r.slug,
                    .name = r.name,
                    .version = r.version,
                    .description = r.description,
                    .base_url = r.base_url,
                    .status = r.status,
                    .trial_days = r.trial_days,
                    .subscription_status = sub_status,
                    .plan_code = plan_code,
                    .expires_at = expires_at,
                    .active = active,
                });
            }
            try ctx.okValue(.{ .items = dtos.items });
        }

        fn register(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const req = ctx.bindJson(RegisterReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer {
                ctx.allocator.free(req.slug);
                ctx.allocator.free(req.name);
                ctx.allocator.free(req.version);
                ctx.allocator.free(req.description);
                ctx.allocator.free(req.base_url);
                ctx.allocator.free(req.secret);
                ctx.allocator.free(req.manifest);
            }
            const id = self.svc.register(tid, .{
                .slug = req.slug,
                .name = req.name,
                .version = req.version,
                .description = req.description,
                .base_url = req.base_url,
                .secret = req.secret,
                .trial_days = req.trial_days,
                .manifest = req.manifest,
            }) catch |err| {
                try sendErr(ctx, err);
                return;
            };
            try ctx.okValue(.{ .id = id, .slug = req.slug });
        }

        fn detail(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const slug = slugOf(ctx) orelse {
                try ctx.sendErrorResponse(400, 400, "缺少 slug");
                return;
            };
            const row_opt = self.svc.get(tid, slug) catch |err| {
                try sendErr(ctx, err);
                return;
            };
            const r = row_opt orelse {
                try ctx.sendErrorResponse(404, 404, "App 不存在");
                return;
            };
            defer r.free(self.svc.allocator);

            const plans = self.svc.listPlans(tid, slug) catch |err| {
                try sendErr(ctx, err);
                return;
            };
            defer {
                for (plans) |p| p.free(self.svc.allocator);
                self.svc.allocator.free(plans);
            }
            var plan_dtos = std.ArrayList(PlanDto).empty;
            defer plan_dtos.deinit(ctx.allocator);
            for (plans) |p| {
                try plan_dtos.append(ctx.allocator, .{ .id = p.id, .slug = p.slug, .code = p.code, .title = p.title, .price_cents = p.price_cents, .days = p.days });
            }

            var sub_dto: ?SubscriptionDto = null;
            if (self.svc.getSubscription(tid, slug) catch null) |sub| {
                defer sub.free(self.svc.allocator);
                sub_dto = .{
                    .slug = sub.slug,
                    .plan_code = sub.plan_code,
                    .status = sub.status,
                    .started_at = sub.started_at,
                    .expires_at = sub.expires_at,
                    .trial = sub.trial,
                    .active = service.subscriptionValid(sub, zigmodu.time.wallClockSeconds(self.svc.io)),
                };
            }
            try ctx.okValue(.{
                .id = r.id,
                .slug = r.slug,
                .name = r.name,
                .version = r.version,
                .description = r.description,
                .base_url = r.base_url,
                .status = r.status,
                .trial_days = r.trial_days,
                .manifest = r.manifest,
                .plans = plan_dtos.items,
                .subscription = sub_dto,
            });
        }

        fn remove(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const slug = slugOf(ctx) orelse return;
            self.svc.remove(tid, slug) catch |err| {
                try sendErr(ctx, err);
                return;
            };
            try ctx.okValue(.{ .deleted = true });
        }

        fn setStatus(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const slug = slugOf(ctx) orelse return;
            const req = ctx.bindJson(StatusReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer ctx.allocator.free(req.status);
            self.svc.setStatus(tid, slug, req.status) catch |err| {
                try sendErr(ctx, err);
                return;
            };
            try ctx.okValue(.{ .slug = slug, .status = req.status });
        }

        fn listPlans(ctx: *http.Context) !void {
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
            var dtos = std.ArrayList(PlanDto).empty;
            defer dtos.deinit(ctx.allocator);
            for (plans) |p| {
                try dtos.append(ctx.allocator, .{ .id = p.id, .slug = p.slug, .code = p.code, .title = p.title, .price_cents = p.price_cents, .days = p.days });
            }
            try ctx.okValue(.{ .items = dtos.items });
        }

        fn upsertPlan(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const slug = slugOf(ctx) orelse return;
            const req = ctx.bindJson(PlanReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer {
                ctx.allocator.free(req.code);
                ctx.allocator.free(req.title);
            }
            const id = self.svc.upsertPlan(tid, slug, req.code, req.title, req.price_cents, req.days) catch |err| {
                try sendErr(ctx, err);
                return;
            };
            try ctx.okValue(.{ .id = id, .code = req.code });
        }

        fn subscribe(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const slug = slugOf(ctx) orelse return;
            const req = ctx.bindJson(SubscribeReq) catch {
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
        }

        fn trial(ctx: *http.Context) !void {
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
        }

        fn cancel(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const slug = slugOf(ctx) orelse return;
            self.svc.cancel(tid, slug) catch |err| {
                try sendErr(ctx, err);
                return;
            };
            try ctx.okValue(.{ .cancelled = true });
        }

        fn subscription(ctx: *http.Context) !void {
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

        fn receipts(ctx: *http.Context) !void {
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
            var dtos = std.ArrayList(ReceiptDto).empty;
            defer dtos.deinit(ctx.allocator);
            for (rs) |r| {
                try dtos.append(ctx.allocator, .{ .id = r.id, .slug = r.slug, .plan_code = r.plan_code, .amount_cents = r.amount_cents, .days = r.days, .note = r.note, .created_at = r.created_at });
            }
            try ctx.okValue(.{ .items = dtos.items });
        }

        fn startSidecar(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const slug = slugOf(ctx) orelse return;
            const sup = self.supervisor orelse {
                try ctx.sendErrorResponse(503, 503, "supervisor 未启用");
                return;
            };
            const row_opt = self.svc.get(tid, slug) catch |err| {
                try sendErr(ctx, err);
                return;
            };
            const row = row_opt orelse {
                try ctx.sendErrorResponse(404, 404, "App 不存在");
                return;
            };
            defer row.free(self.svc.allocator);
            sup.start(slug, row.manifest) catch |err| switch (err) {
                error.NoServerCmd => {
                    try ctx.sendErrorResponse(400, 400, "manifest 未声明 server.cmd");
                    return;
                },
                error.InvalidManifest => {
                    try ctx.sendErrorResponse(400, 400, "manifest 不合法");
                    return;
                },
                error.ShuttingDown => {
                    try ctx.sendErrorResponse(503, 503, "服务正在停机");
                    return;
                },
                else => {
                    try ctx.sendErrorResponse(500, 500, "启动 sidecar 失败");
                    return;
                },
            };
            try ctx.okValue(.{ .slug = slug, .started = true });
        }

        fn stopSidecar(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const slug = slugOf(ctx) orelse return;
            if (self.supervisor) |sup| sup.stop(slug);
            try ctx.okValue(.{ .slug = slug, .stopped = true });
        }

        fn runtime(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const slug = slugOf(ctx) orelse return;
            const sup = self.supervisor orelse {
                try ctx.sendErrorResponse(503, 503, "supervisor 未启用");
                return;
            };
            var buf: [256]u8 = undefined;
            const st = sup.status(slug, &buf);
            try ctx.okValue(.{ .slug = slug, .running = st.running, .pid = st.pid, .restarts = st.restarts, .cmd = st.cmd });
        }

        fn sendErr(ctx: *http.Context, err: anyerror) !void {
            switch (err) {
                error.InvalidSlug => try ctx.sendErrorResponse(400, 400, "slug 只能包含小写字母、数字、-、_"),
                error.InvalidName => try ctx.sendErrorResponse(400, 400, "name 不能为空"),
                error.InvalidPlan => try ctx.sendErrorResponse(400, 400, "套餐不合法或不存在"),
                error.InvalidManifest => try ctx.sendErrorResponse(400, 400, "manifest 不合法（menus.label/href、permissions 的 module:action 等）"),
                error.NotFound => try ctx.sendErrorResponse(404, 404, "App 不存在"),
                error.AlreadySubscribed => try ctx.sendErrorResponse(409, 409, "已有有效订阅"),
                error.NoTrial => try ctx.sendErrorResponse(400, 400, "该 App 未提供试用"),
                else => {
                    const db_error = @import("../../middleware/db_error.zig");
                    try db_error.sendDbError(ctx, err);
                },
            }
        }
    };
}
