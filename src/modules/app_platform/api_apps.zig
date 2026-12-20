//! App API — App 注册 / 列表 / 详情 / 启停 / 安装 / 升级（按资源组拆分自 api.zig 单体；处理函数正文逐字搬运）。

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

        pub fn list(ctx: *http.Context) !void {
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
        pub fn install(ctx: *http.Context) !void {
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
        pub fn upgrade(ctx: *http.Context) !void {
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

        pub fn register(ctx: *http.Context) !void {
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

        pub fn detail(ctx: *http.Context) !void {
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

        pub fn remove(ctx: *http.Context) !void {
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

        pub fn setStatus(ctx: *http.Context) !void {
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
    };
}
