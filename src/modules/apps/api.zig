//! App API — 租户级热插拔 App 的注册 / 套餐 / 订阅 / 凭证。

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

/// secret 类型 settings 的返回值占位符：GET config 不回明文；PUT 传回占位符 = 不修改。
const SECRET_MASK = "********";

pub fn AppsApi(comptime Service: type) type {
    return struct {
        const Self = @This();
        svc: *Service,
        default_tenant_id: i64,
        /// sidecar 进程托管（可选）：不注入 → start/stop/runtime 返回 503。
        supervisor: ?*@import("supervisor.zig").Supervisor = null,
        audit: ?*audit_svc.AuditService = null,
        payment: ?*payment_service.PaymentService = null,
        settings: ?*setting_store_mod.SettingStore = null,
        /// App base_url 是否允许字面内网/回环地址（本机 sidecar 需要 true；默认 false 防 SSRF）。
        allow_private_base_url: bool = false,
        /// 权限表（可选）：注册 App 时把 manifest.permissions 补种进 RBAC 并绑 founder/admin。
        role_store: ?*permission_persist.RoleStore = null,

        pub const module_name = "apps";
        pub const nest: []const []const u8 = &.{};
        pub const State = Self;

        const api_routes: []const http.RouteSpec(Self) = &.{
            .{ .method = .GET, .path = "apps", .handler = http.wrapHandler(Self, list), .meta = .{ .permission = "apps:read" } },
            .{ .method = .POST, .path = "apps", .handler = http.wrapHandler(Self, register), .meta = .{ .permission = "apps:write" } },
            .{ .method = .POST, .path = "apps/install", .handler = http.wrapHandler(Self, install), .meta = .{ .permission = "apps:write" } },
            .{ .method = .GET, .path = "app-market", .handler = http.wrapHandler(Self, marketList), .meta = .{ .permission = "apps:read" } },
            .{ .method = .POST, .path = "app-market", .handler = http.wrapHandler(Self, marketPublish), .meta = .{ .permission = "apps:write" } },
            .{ .method = .GET, .path = "app-market/{slug}", .handler = http.wrapHandler(Self, marketDetail), .meta = .{ .permission = "apps:read" } },
            .{ .method = .POST, .path = "app-market/{slug}/rate", .handler = http.wrapHandler(Self, marketRate), .meta = .{ .permission = "apps:read" } },
            .{ .method = .POST, .path = "app-market/{slug}/package", .handler = http.wrapHandler(Self, marketUploadPackage), .meta = .{ .permission = "apps:write" } },
            .{ .method = .POST, .path = "app-market/{slug}/install", .handler = http.wrapHandler(Self, marketInstall), .meta = .{ .permission = "apps:write" } },
            .{ .method = .POST, .path = "app-market/{slug}/status", .handler = http.wrapHandler(Self, marketStatus), .meta = .{ .permission = "apps:write" } },
            .{ .method = .DELETE, .path = "app-market/{slug}/rate", .handler = http.wrapHandler(Self, marketRateDelete), .meta = .{ .permission = "apps:read" } },
            .{ .method = .POST, .path = "app-market/{slug}/ratings/{id}/reply", .handler = http.wrapHandler(Self, marketRatingReply), .meta = .{ .permission = "apps:write" } },
            .{ .method = .POST, .path = "app-market/{slug}/ratings/{id}/hidden", .handler = http.wrapHandler(Self, marketRatingHidden), .meta = .{ .permission = "apps:write" } },
            .{ .method = .POST, .path = "apps/{slug}/upgrade", .handler = http.wrapHandler(Self, upgrade), .meta = .{ .permission = "apps:write" } },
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
            .{ .method = .GET, .path = "apps/{slug}/config", .handler = http.wrapHandler(Self, getConfig), .meta = .{ .permission = "apps:read" } },
            .{ .method = .PUT, .path = "apps/{slug}/config", .handler = http.wrapHandler(Self, setConfig), .meta = .{ .permission = "apps:write" } },
            .{ .method = .GET, .path = "apps/{slug}/health", .handler = http.wrapHandler(Self, health), .meta = .{ .permission = "apps:read" } },
            .{ .method = .GET, .path = "apps/{slug}/modules", .handler = http.wrapHandler(Self, listAppModules), .meta = .{ .permission = "apps:read" } },
            .{ .method = .POST, .path = "apps/{slug}/modules/{module}", .handler = http.wrapHandler(Self, setAppModule), .meta = .{ .permission = "apps:write" } },
            .{ .method = .GET, .path = "apps/{slug}/preflight", .handler = http.wrapHandler(Self, preflight), .meta = .{ .permission = "apps:read" } },
            .{ .method = .POST, .path = "apps/{slug}/subscribe/v3", .handler = http.wrapHandler(Self, subscribeV3), .meta = .{ .permission = "apps:write" } },
            .{ .method = .POST, .path = "apps/{slug}/orders/{order_no}/complete", .handler = http.wrapHandler(Self, completeOrder), .meta = .{ .permission = "apps:write" } },
            .{ .method = .POST, .path = "apps/{slug}/orders/{order_no}/close", .handler = http.wrapHandler(Self, closeOrder), .meta = .{ .permission = "apps:write" } },
            .{ .method = .GET, .path = "apps/{slug}/orders", .handler = http.wrapHandler(Self, listOrders), .meta = .{ .permission = "apps:read" } },
            .{ .method = .GET, .path = "apps/{slug}/webview", .handler = http.wrapHandler(Self, webview), .meta = .{ .auth = .optional } },
            .{ .method = .GET, .path = "app-webviews", .handler = http.wrapHandler(Self, webviewList), .meta = .{ .auth = .optional } },
            .{ .method = .GET, .path = "apps/{slug}/logs", .handler = http.wrapHandler(Self, logs), .meta = .{ .permission = "apps:read" } },
        };
        pub const routes: []const http.RouteSpec(Self) = api_routes ++ @import("bridge.zig").Bridge(Self).routes ++ @import("outbox_api.zig").OutboxApi(Self).routes;
        pub fn init(svc: *Service, default_tenant_id: i64) Self {
            return .{ .svc = svc, .default_tenant_id = default_tenant_id };
        }

        pub fn withSupervisor(self: *Self, sup: *@import("supervisor.zig").Supervisor) void {
            self.supervisor = sup;
        }

        pub fn withAudit(self: *Self, audit: *audit_svc.AuditService) void {
            self.audit = audit;
        }

        pub fn withPayment(self: *Self, pay: *payment_service.PaymentService, settings: *setting_store_mod.SettingStore) void {
            self.payment = pay;
            self.settings = settings;
        }

        pub fn withBaseUrlPolicy(self: *Self, allow_private: bool) void {
            self.allow_private_base_url = allow_private;
        }

        pub fn withPermissionStore(self: *Self, store: *permission_persist.RoleStore) void {
            self.role_store = store;
        }

        fn auditDo(self: *Self, ctx: *http.Context, action: []const u8, det: []const u8) void {
            const a = self.audit orelse return;
            const uid = ctx.userIdInt(i64) orelse 0;
            a.log(uid, ctx.getAttr("audit_actor") orelse "", action, "app", 0, det, zigmodu.http.RequestUtil.getRealIp(ctx), true, tenantScope(ctx, self));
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
            const params = zigmodu.http.PageParams.parse(ctx, .{ .max_page_size = 100 });
            const paged = self.svc.listPaged(tid, params.page, params.page_size) catch |err| {
                try sendErr(ctx, err);
                return;
            };
            const rows = paged.items;
            defer {
                for (rows) |r| r.free(self.svc.allocator);
                self.svc.allocator.free(rows);
            }
            var dtos = std.ArrayList(api_dto.AppDto).empty;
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
                    .install_state = r.install_state,
                    .install_error = r.install_error,
                });
            }
            try ctx.okValue(.{ .items = dtos.items, .total = paged.total, .page = params.page, .page_size = params.page_size });
        }

        /// POST /api/v1/apps/install — 上传 App 包（zip body）→ 解压 → 迁移 → 起 sidecar。
        fn install(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const body = ctx.body orelse {
                try ctx.sendErrorResponse(400, 400, "缺少 zip 请求体（Content-Type: application/zip）");
                return;
            };
            const out = self.svc.installPackage(tid, body) catch |err| switch (err) {
                error.EmptyPackage => {
                    try ctx.sendErrorResponse(400, 400, "zip 为空");
                    return;
                },
                error.PackageBadZip => {
                    try ctx.sendErrorResponse(400, 400, "zip 不合法");
                    return;
                },
                error.PackageUnsafeEntry => {
                    try ctx.sendErrorResponse(400, 400, "zip 含不安全路径（绝对路径 / .. / 反斜杠）");
                    return;
                },
                error.PackageTooLarge => {
                    try ctx.sendErrorResponse(413, 413, "zip 过大（解压后 >128MB 或 >20000 条目）");
                    return;
                },
                error.PackageNoManifest => {
                    try ctx.sendErrorResponse(400, 400, "包内缺 manifest.json");
                    return;
                },
                error.PackageInvalidManifest => {
                    try ctx.sendErrorResponse(400, 400, "manifest.json 不合法");
                    return;
                },
                error.InvalidSlug => {
                    try ctx.sendErrorResponse(400, 400, "manifest.slug 不合法（小写字母/数字/-/_，≤64）");
                    return;
                },
                error.InvalidName => {
                    try ctx.sendErrorResponse(400, 400, "manifest.name 为空");
                    return;
                },
                error.AlreadyInstalled => {
                    try ctx.sendErrorResponse(409, 409, "该 App 已安装");
                    return;
                },
                error.InstallFailed => {
                    try ctx.sendErrorResponse(500, 500, "安装失败（迁移出错，install_state=failed）");
                    return;
                },
                else => {
                    try sendErr(ctx, err);
                    return;
                },
            };
            defer self.svc.allocator.free(out.slug);

            // 安装完成：权限补种 + 起 sidecar。
            if (self.svc.get(tid, out.slug) catch null) |row| {
                defer row.free(self.svc.allocator);
                if (self.role_store) |rs| {
                    if (manifest_mod.parse(ctx.allocator, row.manifest, out.slug)) |parsed| {
                        defer parsed.deinit();
                        if (parsed.value.permissions.len > 0) {
                            _ = permission_seed.ensureAppPermissions(self.svc.allocator, self.svc.io, rs, tid, parsed.value.permissions) catch |err| {
                                std.log.warn("[apps] install 权限补种失败 slug={s} err={s}", .{ out.slug, @errorName(err) });
                            };
                        }
                    } else |_| {}
                }
                if (self.supervisor) |sup| {
                    sup.clearSuppression(out.slug);
                    sup.start(out.slug, row.manifest, row.base_url, row.tenant_id, row.secret) catch |err| switch (err) {
                        error.NoServerCmd => {},
                        error.InvalidManifest => {},
                        error.ShuttingDown => {},
                        else => std.log.warn("[apps] install 后启动 sidecar 失败 slug={s} err={s}", .{ out.slug, @errorName(err) }),
                    };
                }
            }

            self.svc.autoSubscribeDefault(tid, out.slug);
            self.svc.bumpMarketInstall(out.slug);
            var abuf: [200]u8 = undefined;
            const adet = std.fmt.bufPrint(&abuf, "install app {s}", .{out.slug}) catch "";
            try ctx.okValue(.{ .slug = out.slug, .files = out.files, .migrations = out.migrations, .install_state = "installed" });
            self.auditDo(ctx, "apps.install", adet);
        }

        /// POST /api/v1/apps/{slug}/upgrade — 上传新版本 zip，升级已安装的 App。
        fn upgrade(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const slug = slugOf(ctx) orelse return;
            const body = ctx.body orelse {
                try ctx.sendErrorResponse(400, 400, "缺少 zip 请求体（Content-Type: application/zip）");
                return;
            };
            const force = blk: {
                const q = ctx.queryParam("force") orelse break :blk false;
                break :blk std.mem.eql(u8, q, "1") or std.ascii.eqlIgnoreCase(q, "true");
            };
            const out = self.svc.upgradePackage(tid, slug, body, force) catch |err| switch (err) {
                error.VersionDowngrade => {
                    try ctx.sendErrorResponse(400, 400, "不允许降级（新版本号低于当前版本）");
                    return;
                },
                error.SameVersion => {
                    try ctx.sendErrorResponse(409, 409, "版本相同（?force=1 可强制重装）");
                    return;
                },
                error.NotFound => {
                    try ctx.sendErrorResponse(404, 404, "App 不存在");
                    return;
                },
                error.NotInstalled => {
                    try ctx.sendErrorResponse(409, 409, "App 未安装或安装未完成（请用 install）");
                    return;
                },
                error.SlugMismatch => {
                    try ctx.sendErrorResponse(400, 400, "manifest.slug 与 URL 中的 slug 不一致");
                    return;
                },
                error.EmptyPackage => {
                    try ctx.sendErrorResponse(400, 400, "zip 为空");
                    return;
                },
                error.PackageBadZip => {
                    try ctx.sendErrorResponse(400, 400, "zip 不合法");
                    return;
                },
                error.PackageUnsafeEntry => {
                    try ctx.sendErrorResponse(400, 400, "zip 含不安全路径（绝对路径 / .. / 反斜杠）");
                    return;
                },
                error.PackageTooLarge => {
                    try ctx.sendErrorResponse(413, 413, "zip 过大（解压后 >128MB 或 >20000 条目）");
                    return;
                },
                error.PackageNoManifest => {
                    try ctx.sendErrorResponse(400, 400, "包内缺 manifest.json");
                    return;
                },
                error.PackageInvalidManifest => {
                    try ctx.sendErrorResponse(400, 400, "manifest.json 不合法");
                    return;
                },
                error.InvalidSlug => {
                    try ctx.sendErrorResponse(400, 400, "manifest.slug 不合法（小写字母/数字/-/_，≤64）");
                    return;
                },
                error.InvalidName => {
                    try ctx.sendErrorResponse(400, 400, "manifest.name 为空");
                    return;
                },
                error.InstallFailed => {
                    try ctx.sendErrorResponse(500, 500, "升级失败（迁移出错，已回滚旧目录）");
                    return;
                },
                else => {
                    try sendErr(ctx, err);
                    return;
                },
            };
            defer self.svc.allocator.free(out.slug);

            if (self.svc.get(tid, out.slug) catch null) |row| {
                defer row.free(self.svc.allocator);
                if (self.role_store) |rs| {
                    if (manifest_mod.parse(ctx.allocator, row.manifest, out.slug)) |parsed| {
                        defer parsed.deinit();
                        if (parsed.value.permissions.len > 0) {
                            _ = permission_seed.ensureAppPermissions(self.svc.allocator, self.svc.io, rs, tid, parsed.value.permissions) catch |err| {
                                std.log.warn("[apps] upgrade 权限补种失败 slug={s} err={s}", .{ out.slug, @errorName(err) });
                            };
                        }
                    } else |_| {}
                }
                if (self.supervisor) |sup| {
                    // 重启 sidecar 让新代码生效。
                    sup.stop(out.slug);
                    sup.start(out.slug, row.manifest, row.base_url, row.tenant_id, row.secret) catch |err| switch (err) {
                        error.NoServerCmd => {},
                        error.InvalidManifest => {},
                        error.ShuttingDown => {},
                        else => std.log.warn("[apps] upgrade 后启动 sidecar 失败 slug={s} err={s}", .{ out.slug, @errorName(err) }),
                    };
                }
            }

            try ctx.okValue(.{ .slug = out.slug, .files = out.files, .migrations = out.migrations, .install_state = "installed" });
            self.auditDo(ctx, "apps.upgrade", out.slug);
        }

        // ── App 市场（列表 / 搜索 / 安装量 / 评分）──────────────

        fn marketList(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const params = zigmodu.http.PageParams.parse(ctx, .{ .max_page_size = 100 });
            const inc_raw = ctx.queryParam("include_unpublished") orelse "";
            const include_unpublished = (std.mem.eql(u8, inc_raw, "1") or std.ascii.eqlIgnoreCase(inc_raw, "true")) and ctx.permissionMatches("apps:write");
            const query = Service.MarketQuery{
                .q = ctx.queryParam("q") orelse "",
                .category = ctx.queryParam("category") orelse "",
                .sort = ctx.queryParam("sort") orelse "installs",
                .page = params.page,
                .page_size = params.page_size,
                .include_unpublished = include_unpublished,
            };
            const page = self.svc.listMarket(query) catch |err| {
                try sendErr(ctx, err);
                return;
            };
            defer {
                for (page.items) |r| r.free(self.svc.allocator);
                self.svc.allocator.free(page.items);
            }
            var dtos = std.ArrayList(market_dto.MarketItemDto).empty;
            defer dtos.deinit(ctx.allocator);
            for (page.items) |r| {
                var d = market_dto.marketItemDto(r);
                if (self.svc.get(tid, r.slug) catch null) |app| {
                    defer app.free(self.svc.allocator);
                    d.installed = std.mem.eql(u8, app.install_state, "installed");
                }
                try dtos.append(ctx.allocator, d);
            }

            // 分类全集（不受当前 category 过滤影响）供前端筛选下拉用。
            var cats = std.ArrayList([]const u8).empty;
            defer cats.deinit(ctx.allocator);
            if (self.svc.listMarket(.{ .page = 1, .page_size = 100 }) catch null) |all| {
                defer {
                    for (all.items) |r| r.free(self.svc.allocator);
                    self.svc.allocator.free(all.items);
                }
                for (all.items) |r| {
                    var seen = false;
                    for (cats.items) |c| {
                        if (std.mem.eql(u8, c, r.category)) {
                            seen = true;
                            break;
                        }
                    }
                    if (!seen) try cats.append(ctx.allocator, try ctx.allocator.dupe(u8, r.category));
                }
            }

            try ctx.okValue(.{ .items = dtos.items, .total = page.total, .page = params.page, .page_size = params.page_size, .categories = cats.items });
        }

        fn marketDetail(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const slug = slugOf(ctx) orelse return;
            const opt = self.svc.getMarketItem(slug) catch |err| {
                try sendErr(ctx, err);
                return;
            };
            const item = opt orelse {
                try ctx.sendErrorResponse(404, 404, "市场上没有这个 App");
                return;
            };
            defer item.free(self.svc.allocator);

            const ratings = self.svc.marketRatings(slug, 20) catch |err| {
                try sendErr(ctx, err);
                return;
            };
            defer {
                for (ratings) |r| r.free(self.svc.allocator);
                self.svc.allocator.free(ratings);
            }
            var rdtos = std.ArrayList(market_dto.MarketRatingDto).empty;
            defer rdtos.deinit(ctx.allocator);
            for (ratings) |r| try rdtos.append(ctx.allocator, .{ .id = r.id, .stars = r.stars, .comment = r.comment, .reply = r.reply, .reply_at = r.reply_at, .hidden = r.hidden, .created_at = r.created_at });

            var my_dto: ?market_dto.MarketRatingDto = null;
            if (self.svc.myMarketRating(tid, slug) catch null) |my| {
                defer my.free(self.svc.allocator);
                my_dto = .{ .id = my.id, .stars = my.stars, .comment = my.comment, .reply = my.reply, .reply_at = my.reply_at, .hidden = my.hidden, .created_at = my.created_at };
            }

            var idto = market_dto.marketItemDto(item);
            if (self.svc.get(tid, slug) catch null) |app| {
                defer app.free(self.svc.allocator);
                idto.installed = std.mem.eql(u8, app.install_state, "installed");
            }
            try ctx.okValue(.{ .item = idto, .ratings = rdtos.items, .my_rating = my_dto });
        }

        fn marketPublish(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const req = ctx.bindJson(market_dto.MarketPublishReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer {
                ctx.allocator.free(req.slug);
                ctx.allocator.free(req.name);
                ctx.allocator.free(req.summary);
                ctx.allocator.free(req.description);
                ctx.allocator.free(req.category);
                ctx.allocator.free(req.author);
                ctx.allocator.free(req.version);
                ctx.allocator.free(req.icon);
                ctx.allocator.free(req.homepage);
            }
            const id = self.svc.publishMarketItem(.{
                .slug = req.slug,
                .name = req.name,
                .summary = req.summary,
                .description = req.description,
                .category = req.category,
                .author = req.author,
                .version = req.version,
                .icon = req.icon,
                .homepage = req.homepage,
                .price_cents = req.price_cents,
                .published = req.published,
            }) catch |err| switch (err) {
                error.InvalidSlug => {
                    try ctx.sendErrorResponse(400, 400, "slug 不合法（小写字母/数字/-/_，≤64）");
                    return;
                },
                error.InvalidName => {
                    try ctx.sendErrorResponse(400, 400, "name 为空");
                    return;
                },
                else => {
                    try sendErr(ctx, err);
                    return;
                },
            };
            try ctx.okValue(.{ .id = id, .slug = req.slug });
            self.auditDo(ctx, "apps.market.publish", req.slug);
        }

        fn marketRate(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const slug = slugOf(ctx) orelse return;
            const req = ctx.bindJson(market_dto.MarketRateReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer ctx.allocator.free(req.comment);
            self.svc.rateMarket(tid, slug, req.stars, req.comment) catch |err| switch (err) {
                error.InvalidRating => {
                    try ctx.sendErrorResponse(400, 400, "stars 必须是 1–5");
                    return;
                },
                error.NotFound => {
                    try ctx.sendErrorResponse(404, 404, "市场上没有这个 App");
                    return;
                },
                else => {
                    try sendErr(ctx, err);
                    return;
                },
            };
            try ctx.okValue(.{ .slug = slug, .stars = req.stars });
            self.auditDo(ctx, "apps.market.rate", slug);
        }

        /// POST app-market/{slug}/package — 上架者上传安装包（zip body）。
        fn marketUploadPackage(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const slug = slugOf(ctx) orelse return;
            const body = ctx.body orelse {
                try ctx.sendErrorResponse(400, 400, "缺少 zip 请求体（Content-Type: application/zip）");
                return;
            };
            self.svc.saveMarketPackage(slug, body) catch |err| switch (err) {
                error.NotFound => {
                    try ctx.sendErrorResponse(404, 404, "市场上没有这个 App");
                    return;
                },
                error.EmptyPackage => {
                    try ctx.sendErrorResponse(400, 400, "zip 为空");
                    return;
                },
                else => {
                    try sendErr(ctx, err);
                    return;
                },
            };
            try ctx.okValue(.{ .slug = slug, .size = body.len });
            self.auditDo(ctx, "apps.market.package", slug);
        }

        /// POST app-market/{slug}/install — 从市场上该条目的安装包安装（读 .market/<slug>.zip → install）。
        fn marketInstall(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const slug = slugOf(ctx) orelse return;
            const out = self.svc.installFromMarket(tid, slug) catch |err| switch (err) {
                error.NotFound => {
                    try ctx.sendErrorResponse(404, 404, "市场上没有这个 App");
                    return;
                },
                error.PackageNotFound => {
                    try ctx.sendErrorResponse(400, 400, "市场条目还没有安装包（先 POST /package 上传 zip）");
                    return;
                },
                error.EmptyPackage => {
                    try ctx.sendErrorResponse(400, 400, "zip 为空");
                    return;
                },
                error.PackageBadZip => {
                    try ctx.sendErrorResponse(400, 400, "zip 不合法");
                    return;
                },
                error.PackageUnsafeEntry => {
                    try ctx.sendErrorResponse(400, 400, "zip 含不安全路径（绝对路径 / .. / 反斜杠）");
                    return;
                },
                error.PackageTooLarge => {
                    try ctx.sendErrorResponse(413, 413, "zip 过大（解压后 >128MB 或 >20000 条目）");
                    return;
                },
                error.PackageNoManifest => {
                    try ctx.sendErrorResponse(400, 400, "包内缺 manifest.json");
                    return;
                },
                error.PackageInvalidManifest => {
                    try ctx.sendErrorResponse(400, 400, "manifest.json 不合法");
                    return;
                },
                error.InvalidSlug => {
                    try ctx.sendErrorResponse(400, 400, "manifest.slug 不合法（小写字母/数字/-/_，≤64）");
                    return;
                },
                error.InvalidName => {
                    try ctx.sendErrorResponse(400, 400, "manifest.name 为空");
                    return;
                },
                error.AlreadyInstalled => {
                    try ctx.sendErrorResponse(409, 409, "该 App 已安装");
                    return;
                },
                error.InstallFailed => {
                    try ctx.sendErrorResponse(500, 500, "安装失败（迁移出错，install_state=failed）");
                    return;
                },
                else => {
                    try sendErr(ctx, err);
                    return;
                },
            };
            defer self.svc.allocator.free(out.slug);

            if (self.svc.get(tid, out.slug) catch null) |row| {
                defer row.free(self.svc.allocator);
                if (self.role_store) |rs| {
                    if (manifest_mod.parse(ctx.allocator, row.manifest, out.slug)) |parsed| {
                        defer parsed.deinit();
                        if (parsed.value.permissions.len > 0) {
                            _ = permission_seed.ensureAppPermissions(self.svc.allocator, self.svc.io, rs, tid, parsed.value.permissions) catch |err| {
                                std.log.warn("[apps] market install 权限补种失败 slug={s} err={s}", .{ out.slug, @errorName(err) });
                            };
                        }
                    } else |_| {}
                }
                if (self.supervisor) |sup| {
                    sup.clearSuppression(out.slug);
                    sup.start(out.slug, row.manifest, row.base_url, row.tenant_id, row.secret) catch |err| switch (err) {
                        error.NoServerCmd => {},
                        error.InvalidManifest => {},
                        error.ShuttingDown => {},
                        else => std.log.warn("[apps] market install 后启动 sidecar 失败 slug={s} err={s}", .{ out.slug, @errorName(err) }),
                    };
                }
            }

            self.svc.autoSubscribeDefault(tid, out.slug);
            try ctx.okValue(.{ .slug = out.slug, .files = out.files, .migrations = out.migrations, .install_state = "installed" });
            self.auditDo(ctx, "apps.market.install", out.slug);
        }

        /// POST app-market/{slug}/status — 上架 / 下架。
        fn marketStatus(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const slug = slugOf(ctx) orelse return;
            const req = ctx.bindJson(market_dto.MarketStatusReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            self.svc.setMarketPublished(slug, req.published) catch |err| switch (err) {
                error.NotFound => {
                    try ctx.sendErrorResponse(404, 404, "市场上没有这个 App");
                    return;
                },
                else => {
                    try sendErr(ctx, err);
                    return;
                },
            };
            try ctx.okValue(.{ .slug = slug, .published = req.published });
            self.auditDo(ctx, if (req.published) "apps.market.publish_status" else "apps.market.unpublish", slug);
        }

        /// DELETE app-market/{slug}/rate — 删除「我的评分」。
        fn marketRateDelete(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const slug = slugOf(ctx) orelse return;
            const deleted = self.svc.deleteMyMarketRating(tid, slug) catch |err| {
                try sendErr(ctx, err);
                return;
            };
            if (!deleted) {
                try ctx.sendErrorResponse(404, 404, "你还没有评过分");
                return;
            }
            try ctx.okValue(.{ .slug = slug, .deleted = true });
            self.auditDo(ctx, "apps.market.rate.delete", slug);
        }

        /// POST app-market/{slug}/ratings/{id}/reply — 管理员回复评论。
        fn marketRatingReply(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const slug = slugOf(ctx) orelse return;
            const id = ctx.paramInt(i64, "id") catch {
                try ctx.sendErrorResponse(400, 400, "id 不合法");
                return;
            };
            const req = ctx.bindJson(market_dto.MarketReplyReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer ctx.allocator.free(req.reply);
            self.svc.moderateMarketRating(slug, id, req.reply, null) catch |err| switch (err) {
                error.NotFound => {
                    try ctx.sendErrorResponse(404, 404, "评分不存在");
                    return;
                },
                else => {
                    try sendErr(ctx, err);
                    return;
                },
            };
            try ctx.okValue(.{ .id = id, .reply = req.reply });
            self.auditDo(ctx, "apps.market.rating.reply", slug);
        }

        /// POST app-market/{slug}/ratings/{id}/hidden — 审核（屏蔽 / 恢复评分）。
        fn marketRatingHidden(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const slug = slugOf(ctx) orelse return;
            const id = ctx.paramInt(i64, "id") catch {
                try ctx.sendErrorResponse(400, 400, "id 不合法");
                return;
            };
            const req = ctx.bindJson(market_dto.MarketHiddenReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            self.svc.moderateMarketRating(slug, id, null, req.hidden) catch |err| switch (err) {
                error.NotFound => {
                    try ctx.sendErrorResponse(404, 404, "评分不存在");
                    return;
                },
                else => {
                    try sendErr(ctx, err);
                    return;
                },
            };
            try ctx.okValue(.{ .id = id, .hidden = req.hidden });
            self.auditDo(ctx, "apps.market.rating.hidden", slug);
        }

        // ── App modules（manifest.modules[] 的启停状态）──────────

        const AppModuleDto = struct {
            name: []const u8,
            title: []const u8,
            enabled: bool,
            webview_url: []const u8 = "",
        };

        fn listAppModules(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const slug = slugOf(ctx) orelse return;
            const app_opt = self.svc.get(tid, slug) catch |err| {
                try sendErr(ctx, err);
                return;
            };
            const app = app_opt orelse {
                try ctx.sendErrorResponse(404, 404, "App 不存在");
                return;
            };
            defer app.free(self.svc.allocator);
            var parsed = manifest_mod.parse(ctx.allocator, app.manifest, slug) catch {
                try ctx.sendErrorResponse(400, 400, "manifest 不合法");
                return;
            };
            defer parsed.deinit();
            var dtos = std.ArrayList(AppModuleDto).empty;
            defer dtos.deinit(ctx.allocator);
            for (parsed.value.modules) |m| {
                const enabled = self.svc.isModuleEnabled(tid, slug, m.name) catch true;
                try dtos.append(ctx.allocator, .{ .name = m.name, .title = m.title, .enabled = enabled, .webview_url = m.webview_url });
            }
            try ctx.okValue(.{ .items = dtos.items, .modular = parsed.value.modules.len > 0 });
        }

        const AppModuleSetReq = struct { enabled: bool = true };

        /// POST apps/{slug}/modules/{module} {enabled} — 启停一个 app module。
        fn setAppModule(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const slug = slugOf(ctx) orelse return;
            const mod_name = ctx.paramStr("module") catch null orelse {
                try ctx.sendErrorResponse(400, 400, "缺少 module");
                return;
            };
            const req = ctx.bindJson(AppModuleSetReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            self.svc.setModuleEnabled(tid, slug, mod_name, req.enabled) catch |err| switch (err) {
                error.NotFound => {
                    try ctx.sendErrorResponse(404, 404, "App 不存在");
                    return;
                },
                error.ModuleNotFound => {
                    try ctx.sendErrorResponse(404, 404, "该 App 没有这个 module");
                    return;
                },
                error.NoModules => {
                    try ctx.sendErrorResponse(400, 400, "该 App 的 manifest 未声明 modules");
                    return;
                },
                error.InvalidManifest => {
                    try ctx.sendErrorResponse(400, 400, "manifest 不合法");
                    return;
                },
                else => {
                    try sendErr(ctx, err);
                    return;
                },
            };
            try ctx.okValue(.{ .slug = slug, .module = mod_name, .enabled = req.enabled });
            self.auditDo(ctx, "apps.module.status", mod_name);
        }

        fn register(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const req = ctx.bindJson(api_dto.RegisterReq) catch {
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
            // base_url 出站校验（SSRF 基线）：默认拒绝字面内网/回环地址；本机 sidecar
            // 需显式打开 ZWEQ_APPS_ALLOW_PRIVATE_BASE_URL（只校验 http(s) 形状）。
            if (req.base_url.len > 0) {
                const ok = if (self.allow_private_base_url) url_guard.isHttpUrl(req.base_url) else url_guard.isAcceptableOutboundUrl(req.base_url);
                if (!ok) {
                    try ctx.sendErrorResponse(400, 400, "base_url 必须是 http(s) 地址且不能指向内网/回环（本机 sidecar 请设 ZWEQ_APPS_ALLOW_PRIVATE_BASE_URL=true）");
                    return;
                }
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
            // manifest.permissions → RBAC：否则非 admin 的菜单/权限码永远匹配不上。
            if (self.role_store) |rs| {
                if (manifest_mod.parse(ctx.allocator, req.manifest, req.slug)) |parsed| {
                    defer parsed.deinit();
                    if (parsed.value.permissions.len > 0) {
                        _ = permission_seed.ensureAppPermissions(self.svc.allocator, self.svc.io, rs, tid, parsed.value.permissions) catch |err| {
                            std.log.warn("[apps] manifest 权限补种失败 slug={s} err={s}", .{ req.slug, @errorName(err) });
                        };
                    }
                } else |_| {}
            }
            if (self.supervisor) |sup| sup.clearSuppression(req.slug);
            try ctx.okValue(.{ .id = id, .slug = req.slug });
            var abuf: [200]u8 = undefined;
            const adet = std.fmt.bufPrint(&abuf, "register app {s}", .{req.slug}) catch "";
            self.auditDo(ctx, "apps.register", adet);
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
            var plan_dtos = std.ArrayList(api_dto.PlanDto).empty;
            defer plan_dtos.deinit(ctx.allocator);
            for (plans) |p| {
                try plan_dtos.append(ctx.allocator, .{ .id = p.id, .slug = p.slug, .code = p.code, .title = p.title, .price_cents = p.price_cents, .days = p.days, .modules = p.modules });
            }

            var sub_dto: ?api_dto.SubscriptionDto = null;
            // 注意：defer 必须在函数作用域（if 块里会提前释放 sub 字符串 → sub_dto use-after-free）。
            const sub_opt = self.svc.getSubscription(tid, slug) catch null;
            defer if (sub_opt) |sub| sub.free(self.svc.allocator);
            if (sub_opt) |sub| {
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
                .install_state = r.install_state,
                .install_error = r.install_error,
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
            // 卸载：把 sidecar 也停掉（否则删 App 后进程还在跑）。
            if (self.supervisor) |sup| sup.stop(slug);
            try ctx.okValue(.{ .deleted = true });
            self.auditDo(ctx, "apps.remove", slug);
        }

        fn setStatus(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const slug = slugOf(ctx) orelse return;
            const req = ctx.bindJson(api_dto.StatusReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer ctx.allocator.free(req.status);
            self.svc.setStatus(tid, slug, req.status) catch |err| {
                try sendErr(ctx, err);
                return;
            };
            // 停用 → 停 sidecar；重新启用 → 解除抑制，等 scheduled tick 自动拉起。
            if (self.supervisor) |sup| {
                if (std.mem.eql(u8, req.status, "active")) {
                    sup.clearSuppression(slug);
                } else {
                    sup.stop(slug);
                }
            }
            try ctx.okValue(.{ .slug = slug, .status = req.status });
            self.auditDo(ctx, "apps.set_status", req.status);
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
            var dtos = std.ArrayList(api_dto.PlanDto).empty;
            defer dtos.deinit(ctx.allocator);
            for (plans) |p| {
                try dtos.append(ctx.allocator, .{ .id = p.id, .slug = p.slug, .code = p.code, .title = p.title, .price_cents = p.price_cents, .days = p.days, .modules = p.modules });
            }
            try ctx.okValue(.{ .items = dtos.items });
        }

        fn upsertPlan(ctx: *http.Context) !void {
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

        fn subscribe(ctx: *http.Context) !void {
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
            self.auditDo(ctx, "apps.trial", slug);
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
            self.auditDo(ctx, "apps.cancel", slug);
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
            var dtos = std.ArrayList(api_dto.ReceiptDto).empty;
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
            sup.start(slug, row.manifest, row.base_url, row.tenant_id, row.secret) catch |err| switch (err) {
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
            self.auditDo(ctx, "apps.start", slug);
        }

        fn stopSidecar(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const slug = slugOf(ctx) orelse return;
            if (self.supervisor) |sup| sup.stop(slug);
            try ctx.okValue(.{ .slug = slug, .stopped = true });
            self.auditDo(ctx, "apps.stop", slug);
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

        const ConfigReq = struct {
            key: []const u8,
            value: []const u8,
        };

        const ConfigDto = struct {
            key: []const u8,
            value: []const u8,
        };

        const SettingDto = struct {
            key: []const u8,
            label: []const u8,
            type: []const u8,
        };

        fn isSecretSetting(settings: []const SettingDto, key: []const u8) bool {
            for (settings) |s| {
                if (std.mem.eql(u8, s.key, key) and std.mem.eql(u8, s.type, "secret")) return true;
            }
            return false;
        }

        fn getConfig(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const slug = slugOf(ctx) orelse return;

            const app_opt = self.svc.get(tid, slug) catch |err| {
                try sendErr(ctx, err);
                return;
            };
            const app = app_opt orelse {
                try ctx.sendErrorResponse(404, 404, "App 不存在");
                return;
            };
            defer app.free(self.svc.allocator);

            var settings = std.ArrayList(SettingDto).empty;
            defer settings.deinit(ctx.allocator);
            if (manifest_mod.parse(ctx.allocator, app.manifest, slug)) |parsed| {
                defer parsed.deinit();
                for (parsed.value.settings) |st| {
                    try settings.append(ctx.allocator, .{
                        .key = try ctx.allocator.dupe(u8, st.key),
                        .label = try ctx.allocator.dupe(u8, st.label),
                        .type = try ctx.allocator.dupe(u8, st.type),
                    });
                }
            } else |_| {}

            const rows = self.svc.configs(tid, slug) catch |err| {
                try sendErr(ctx, err);
                return;
            };
            defer {
                for (rows) |r| r.free(self.svc.allocator);
                self.svc.allocator.free(rows);
            }
            var vals = std.ArrayList(ConfigDto).empty;
            defer vals.deinit(ctx.allocator);
            for (rows) |r| {
                // secret 类型的值不回明文（只回占位符）；PUT 传回占位符 = 不修改。
                const secret = isSecretSetting(settings.items, r.config_key);
                try vals.append(ctx.allocator, .{
                    .key = r.config_key,
                    .value = if (secret and r.config_value.len > 0) SECRET_MASK else r.config_value,
                });
            }
            try ctx.okValue(.{ .settings = settings.items, .values = vals.items });
        }

        fn setConfig(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const slug = slugOf(ctx) orelse return;
            const req = ctx.bindJson(ConfigReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer {
                ctx.allocator.free(req.key);
                ctx.allocator.free(req.value);
            }
            if (std.mem.eql(u8, req.value, SECRET_MASK)) {
                // 占位符 = 不修改（GET config 对 secret 值只返回占位符）。
                try ctx.okValue(.{ .key = req.key, .saved = true });
                return;
            }
            self.svc.setConfig(tid, slug, req.key, req.value) catch |err| switch (err) {
                error.InvalidSetting => {
                    try ctx.sendErrorResponse(400, 400, "配置项未在 manifest.settings 中声明");
                    return;
                },
                else => {
                    try sendErr(ctx, err);
                    return;
                },
            };
            var dbuf: [160]u8 = undefined;
            const det = std.fmt.bufPrint(&dbuf, "config {s}.{s}", .{ slug, req.key }) catch "";
            self.auditDo(ctx, "apps.config", det);
            try ctx.okValue(.{ .key = req.key, .saved = true });
        }

        const PreflightCheck = struct {
            name: []const u8,
            ok: bool,
            detail: []const u8,
        };

        /// 安装前检查：manifest / server.cmd / base_url / health 探针 / 订阅。
        fn preflight(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const slug = slugOf(ctx) orelse return;
            const app_opt = self.svc.get(tid, slug) catch |err| {
                try sendErr(ctx, err);
                return;
            };
            const app = app_opt orelse {
                try ctx.sendErrorResponse(404, 404, "App 不存在");
                return;
            };
            defer app.free(self.svc.allocator);

            var checks = std.ArrayList(PreflightCheck).empty;
            defer checks.deinit(ctx.allocator);
            var all_ok = true;

            var manifest_ok = false;
            var cmd_ok = false;
            var cmd_exec_ok = false;
            var cmd_exec_detail: []const u8 = "manifest 未声明 server.cmd";
            var health_path: []const u8 = "/healthz";
            if (manifest_mod.parse(ctx.allocator, app.manifest, slug)) |parsed| {
                defer parsed.deinit();
                manifest_ok = true;
                if (parsed.value.server) |srv| {
                    cmd_ok = std.mem.trim(u8, srv.cmd, " \t").len > 0;
                    health_path = try ctx.allocator.dupe(u8, srv.health);
                    if (cmd_ok) {
                        var tok = std.mem.tokenizeScalar(u8, srv.cmd, ' ');
                        if (tok.next()) |first| {
                            if (std.mem.indexOfScalar(u8, first, '/') != null) {
                                if (std.Io.Dir.cwd().statFile(self.svc.io, first, .{})) |st| {
                                    cmd_exec_ok = st.kind == .file and (st.permissions.toMode() & 0o111) != 0;
                                    cmd_exec_detail = if (cmd_exec_ok) first else "server.cmd 可执行文件不存在或无 x 位";
                                } else |_| {
                                    cmd_exec_detail = "server.cmd 可执行文件不存在";
                                }
                            } else {
                                cmd_exec_ok = true;
                                cmd_exec_detail = "server.cmd 首段无路径（按 PATH 查找）";
                            }
                        }
                    }
                }
            } else |_| {}
            try checks.append(ctx.allocator, .{ .name = "manifest", .ok = manifest_ok, .detail = if (manifest_ok) "manifest 可解析" else "manifest 解析失败" });
            try checks.append(ctx.allocator, .{ .name = "server.cmd", .ok = cmd_ok, .detail = if (cmd_ok) "已声明 server.cmd" else "manifest 未声明 server.cmd" });
            try checks.append(ctx.allocator, .{ .name = "server.cmd.exec", .ok = cmd_exec_ok, .detail = cmd_exec_detail });
            if (!manifest_ok or !cmd_ok) all_ok = false;
            if (!cmd_exec_ok) all_ok = false;

            const base_ok = app.base_url.len > 0 and (if (self.allow_private_base_url) url_guard.isHttpUrl(app.base_url) else url_guard.isAcceptableOutboundUrl(app.base_url));
            try checks.append(ctx.allocator, .{ .name = "base_url", .ok = base_ok, .detail = if (base_ok) app.base_url else "base_url 为空或被 SSRF 策略拒绝" });
            if (!base_ok) all_ok = false;

            var health_ok = false;
            if (base_ok) {
                if (std.fmt.allocPrint(ctx.allocator, "{s}{s}", .{ std.mem.trimEnd(u8, app.base_url, "/"), health_path })) |u| {
                    var client = zigmodu.http.HttpClient.init(self.svc.allocator, self.svc.io, 2, 2_000);
                    defer client.deinit();
                    var req = zigmodu.http.HttpClient.HttpRequest.init(ctx.allocator, "GET", u);
                    defer req.deinit();
                    if (client.request(req)) |rv| {
                        var resp = rv;
                        defer resp.deinit();
                        health_ok = resp.status_code >= 200 and resp.status_code < 300;
                    } else |_| {}
                } else |_| {}
            }
            try checks.append(ctx.allocator, .{ .name = "health", .ok = health_ok, .detail = if (health_ok) "健康检查通过" else "健康检查未通过（sidecar 未启动或 health 路径不对）" });
            if (!health_ok) all_ok = false;

            const sub_ok = self.svc.isActive(tid, slug) catch false;
            try checks.append(ctx.allocator, .{ .name = "subscription", .ok = sub_ok, .detail = if (sub_ok) "已订阅/试用中" else "未订阅（代理会 402）" });
            if (!sub_ok) all_ok = false;

            try ctx.okValue(.{ .ok = all_ok, .checks = checks.items });
        }

        fn health(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const slug = slugOf(ctx) orelse return;

            const app_opt = self.svc.get(tid, slug) catch |err| {
                try sendErr(ctx, err);
                return;
            };
            const app = app_opt orelse {
                try ctx.sendErrorResponse(404, 404, "App 不存在");
                return;
            };
            defer app.free(self.svc.allocator);
            if (app.base_url.len == 0) {
                try ctx.sendErrorResponse(503, 503, "App 未配置 base_url");
                return;
            }

            var health_path: []const u8 = "/healthz";
            if (manifest_mod.parse(ctx.allocator, app.manifest, slug)) |parsed| {
                defer parsed.deinit();
                if (parsed.value.server) |srv| {
                    health_path = ctx.allocator.dupe(u8, srv.health) catch health_path;
                }
            } else |_| {}

            const base = std.mem.trimEnd(u8, app.base_url, "/");
            const url = std.fmt.allocPrint(ctx.allocator, "{s}{s}", .{ base, health_path }) catch return;

            var client = zigmodu.http.HttpClient.init(self.svc.allocator, self.svc.io, 4, 5_000);
            defer client.deinit();
            var req = zigmodu.http.HttpClient.HttpRequest.init(ctx.allocator, "GET", url);
            defer req.deinit();
            if (client.request(req)) |resp_v| {
                var resp = resp_v;
                defer resp.deinit();
                try ctx.okValue(.{ .ok = resp.status_code == 200, .status = resp.status_code, .url = url });
            } else |err| {
                try ctx.okValue(.{ .ok = false, .status = @as(u16, 0), .url = url, .err = @errorName(err) });
            }
        }

        const SubscribeV3Req = struct {
            plan_code: []const u8,
            openid: []const u8 = "",
        };

        const AppOrderDto = struct {
            id: i64,
            order_no: []const u8,
            slug: []const u8,
            plan_code: []const u8,
            amount_cents: i64,
            days: i64,
            status: []const u8,
            paid_at: i64,
            created_at: i64,
        };

        fn orderDto(r: service.AppOrderRow) AppOrderDto {
            return .{
                .id = r.id,
                .order_no = r.order_no,
                .slug = r.slug,
                .plan_code = r.plan_code,
                .amount_cents = r.amount_cents,
                .days = r.days,
                .status = r.status,
                .paid_at = r.paid_at,
                .created_at = r.created_at,
            };
        }

        /// 读站点微信支付 v3 商户配置（与 payment api 同款）。返回 null = 未配置。
        fn readPayConfig(ctx: *http.Context, self: *Self, tid: i64) ?payment_service.PayConfig {
            const settings = self.settings orelse return null;
            var cfg = payment_service.PayConfig{};
            const keys = [_][]const u8{ "wechat_pay_mchid", "wechat_pay_appid", "wechat_pay_serial_no", "wechat_pay_private_key", "wechat_pay_notify_url", "wechat_pay_platform_cert" };
            for (keys) |key| {
                const row_opt = settings.get(tid, key) catch null;
                if (row_opt) |row| {
                    defer row.free(settings.allocator);
                    if (row.value.len == 0) continue;
                    const dup = ctx.allocator.dupe(u8, row.value) catch continue;
                    if (std.mem.eql(u8, key, "wechat_pay_mchid")) {
                        cfg.mch_id = dup;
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
            if (cfg.mch_id.len == 0) {
                cfg.deinit(ctx.allocator);
                return null;
            }
            return cfg;
        }

        /// 在线订阅下单：POST /api/v1/apps/{slug}/subscribe/v3 {plan_code, openid}
        /// 配了微信支付 → JSAPI 预下单返回支付参数；未配 → mock 订单（随后调
        /// /orders/{order_no}/complete 模拟支付）。
        fn subscribeV3(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const slug = slugOf(ctx) orelse return;
            const req = ctx.bindJson(SubscribeV3Req) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer {
                ctx.allocator.free(req.plan_code);
                ctx.allocator.free(req.openid);
            }
            const order = self.svc.createOrder(tid, slug, req.plan_code, req.openid) catch |err| switch (err) {
                error.NotFound => {
                    try ctx.sendErrorResponse(404, 404, "App 不存在");
                    return;
                },
                error.InvalidPlan => {
                    try ctx.sendErrorResponse(400, 400, "套餐不存在或价格为 0");
                    return;
                },
                else => {
                    try sendErr(ctx, err);
                    return;
                },
            };
            defer order.free(self.svc.allocator);

            const cfg_opt = readPayConfig(ctx, self, tid);
            if (cfg_opt) |cfg| {
                defer cfg.deinit(ctx.allocator);
                const psvc = self.payment orelse {
                    try ctx.sendErrorResponse(503, 503, "支付服务未就绪");
                    return;
                };
                if (req.openid.len == 0) {
                    try ctx.sendErrorResponse(400, 400, "openid 必填（微信 JSAPI 支付）");
                    return;
                }
                const jsapi = psvc.fetchJsapiPayParams(ctx.allocator, cfg, order.order_no, order.amount_cents, "App 订阅", req.openid) catch {
                    try ctx.sendErrorResponse(400, 400, "获取支付参数失败");
                    return;
                };
                defer jsapi.deinit(ctx.allocator);
                self.auditDo(ctx, "apps.subscribe.v3", slug);
                try ctx.okValue(.{
                    .mode = "wxpay_v3",
                    .order_no = order.order_no,
                    .amount_cents = order.amount_cents,
                    .payment = .{
                        .timeStamp = jsapi.time_stamp,
                        .nonceStr = jsapi.nonce_str,
                        .package = jsapi.package,
                        .signType = jsapi.sign_type,
                        .paySign = jsapi.pay_sign,
                    },
                });
                return;
            }

            // 未配置微信支付 → mock 订单（开发 / 自测）。
            self.auditDo(ctx, "apps.subscribe.v3.mock", slug);
            try ctx.okValue(.{
                .mode = "mock",
                .order_no = order.order_no,
                .amount_cents = order.amount_cents,
            });
        }

        /// mock 完成支付：POST /api/v1/apps/{slug}/orders/{order_no}/complete
        /// 真实 v3 回调走 /api/pay/v3/notify（PaymentService → extra_order_hook）。
        fn completeOrder(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const order_no = ctx.paramStr("order_no") catch null orelse {
                try ctx.sendErrorResponse(400, 400, "缺少订单号");
                return;
            };
            const paid = self.svc.completeOrder(tid, order_no) catch |err| switch (err) {
                error.NotFound => {
                    try ctx.sendErrorResponse(404, 404, "订单不存在");
                    return;
                },
                error.OrderExpired => {
                    try ctx.sendErrorResponse(410, 410, "订单已过期，请重新下单");
                    return;
                },
                else => {
                    try sendErr(ctx, err);
                    return;
                },
            };
            if (!paid) {
                try ctx.sendErrorResponse(409, 409, "订单不存在或已处理");
                return;
            }
            self.auditDo(ctx, "apps.order.complete", order_no);
            try ctx.okValue(.{ .paid = true, .order_no = order_no });
        }

        /// 取消一张 pending 的订阅订单（pending → closed）。
        fn closeOrder(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const order_no = ctx.paramStr("order_no") catch null orelse {
                try ctx.sendErrorResponse(400, 400, "缺少订单号");
                return;
            };
            const closed = self.svc.cancelOrder(tid, order_no) catch |err| {
                try sendErr(ctx, err);
                return;
            };
            if (!closed) {
                try ctx.sendErrorResponse(409, 409, "订单不存在或已处理");
                return;
            }
            self.auditDo(ctx, "apps.order.close", order_no);
            try ctx.okValue(.{ .closed = true, .order_no = order_no });
        }

        fn listOrders(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const slug = slugOf(ctx) orelse return;
            const rows = self.svc.listOrders(tid, slug) catch |err| {
                try sendErr(ctx, err);
                return;
            };
            defer {
                for (rows) |r| r.free(self.svc.allocator);
                self.svc.allocator.free(rows);
            }
            var dtos = std.ArrayList(AppOrderDto).empty;
            defer dtos.deinit(ctx.allocator);
            for (rows) |r| try dtos.append(ctx.allocator, orderDto(r));
            try ctx.okValue(.{ .items = dtos.items });
        }

        /// 小程序 web-view 容器入口：返回 App 的 H5 地址（manifest.webview_url）。
        /// .auth = .optional：带合法 fan token 更好，匿名也可读；只要租户订阅有效。
        fn webview(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = tenantScope(ctx, self);
            const slug = slugOf(ctx) orelse return;
            const app_opt = self.svc.get(tid, slug) catch |err| {
                try sendErr(ctx, err);
                return;
            };
            const app = app_opt orelse {
                try ctx.sendErrorResponse(404, 404, "App 不存在");
                return;
            };
            defer app.free(self.svc.allocator);
            if (!std.mem.eql(u8, app.status, "active")) {
                try ctx.sendErrorResponse(404, 404, "App 已停用");
                return;
            }
            const active = self.svc.isActive(tid, slug) catch false;
            if (!active) {
                try ctx.sendErrorResponse(402, 402, "未订阅该 App 或订阅已过期，请先开通");
                return;
            }
            // ?module=xxx → 该 module 自己的 webview_url；不带 → 顶层（或第一个 module 的）webview_url。
            const want_module = ctx.queryParam("module") orelse "";
            var url: []const u8 = "";
            var title: []const u8 = app.name;
            if (manifest_mod.parse(ctx.allocator, app.manifest, slug)) |parsed| {
                defer parsed.deinit();
                if (want_module.len > 0) {
                    var found = false;
                    for (parsed.value.modules) |mod| {
                        if (std.mem.eql(u8, mod.name, want_module)) {
                            found = true;
                            if (mod.webview_url.len > 0) url = ctx.allocator.dupe(u8, mod.webview_url) catch "";
                            if (mod.title.len > 0) title = try ctx.allocator.dupe(u8, mod.title);
                            break;
                        }
                    }
                    if (!found) {
                        try ctx.sendErrorResponse(404, 404, "未知模块");
                        return;
                    }
                    if (url.len == 0) {
                        try ctx.sendErrorResponse(400, 400, "该 module 未配置 webview_url");
                        return;
                    }
                    const enabled = self.svc.isModuleEnabled(tid, slug, want_module) catch true;
                    if (!enabled) {
                        try ctx.sendErrorResponse(403, 403, "模块未启用");
                        return;
                    }
                } else if (parsed.value.webview_url.len > 0) {
                    url = ctx.allocator.dupe(u8, parsed.value.webview_url) catch "";
                }
            } else |_| {}
            if (url.len == 0) {
                try ctx.sendErrorResponse(400, 400, "该 App 未配置 webview_url（manifest）");
                return;
            }
            try ctx.okValue(.{ .slug = slug, .name = app.name, .title = title, .url = url, .module = if (want_module.len > 0) want_module else "" });
        }

        const WebAppDto = struct {
            slug: []const u8,
            name: []const u8,
            title: []const u8,
            url: []const u8,
            module: []const u8 = "",
        };

        /// C 端（小程序）可见的 App 入口列表：租户订阅有效 + 有 webview_url。
        fn webviewList(ctx: *http.Context) !void {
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
            var out = std.ArrayList(WebAppDto).empty;
            defer out.deinit(ctx.allocator);
            for (rows) |r| {
                if (!std.mem.eql(u8, r.status, "active")) continue;
                const active = self.svc.isActive(tid, r.slug) catch false;
                if (!active) continue;
                if (manifest_mod.parse(ctx.allocator, r.manifest, r.slug)) |parsed| {
                    defer parsed.deinit();
                    if (parsed.value.modules.len > 0) {
                        // 每个声明了 webview_url 且启用的 module 一条入口（module 字段带名字）。
                        for (parsed.value.modules) |mod| {
                            if (mod.webview_url.len == 0) continue;
                            const enabled = self.svc.isModuleEnabled(tid, r.slug, mod.name) catch true;
                            if (!enabled) continue;
                            try out.append(ctx.allocator, .{
                                .slug = try ctx.allocator.dupe(u8, r.slug),
                                .name = try ctx.allocator.dupe(u8, r.name),
                                .title = try ctx.allocator.dupe(u8, if (mod.title.len > 0) mod.title else r.name),
                                .url = try ctx.allocator.dupe(u8, mod.webview_url),
                                .module = try ctx.allocator.dupe(u8, mod.name),
                            });
                        }
                    } else {
                        if (parsed.value.webview_url.len == 0) continue;
                        try out.append(ctx.allocator, .{
                            .slug = try ctx.allocator.dupe(u8, r.slug),
                            .name = try ctx.allocator.dupe(u8, r.name),
                            .title = try ctx.allocator.dupe(u8, r.name),
                            .url = try ctx.allocator.dupe(u8, parsed.value.webview_url),
                        });
                    }
                } else |_| {}
            }
            try ctx.okValue(.{ .items = out.items });
        }

        /// sidecar 日志尾部：GET /api/v1/apps/{slug}/logs?bytes=4096
        fn logs(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const slug = slugOf(ctx) orelse return;
            const sup = self.supervisor orelse {
                try ctx.sendErrorResponse(503, 503, "supervisor 未启用");
                return;
            };
            const want = ctx.queryInt(i64, "bytes", 4096);
            const max_bytes: usize = @intCast(std.math.clamp(want, 1, 65536));
            const text = sup.readLog(ctx.allocator, slug, max_bytes) catch |err| {
                std.log.warn("[apps] 读 sidecar 日志失败 slug={s} err={s}", .{ slug, @errorName(err) });
                try ctx.okValue(.{ .slug = slug, .log = "" });
                return;
            };
            try ctx.okValue(.{ .slug = slug, .log = text });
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
