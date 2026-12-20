//! App API — sidecar runtime / config / health / preflight / webview / logs（按资源组拆分自 api.zig 单体；处理函数正文逐字搬运）。

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const mw = @import("../../middleware/auth.zig");
const audit_svc = @import("../audit/service.zig");
const manifest_mod = @import("../app_platform/manifest.zig");
const url_guard = @import("../../http/url_guard.zig");
const payment_service = @import("../payment/service.zig");
const setting_store_mod = @import("../setting/persistence.zig");
const permission_seed = @import("../permission/seed.zig");
const permission_persist = @import("../permission/persistence.zig");
const service = @import("../app_platform/service.zig");
const market_dto = @import("../app_platform/market_dto.zig");
const api_dto = @import("../app_platform/api_dto.zig");

/// secret 类型 settings 的返回值占位符：GET config 不回明文；PUT 传回占位符 = 不修改。
const SECRET_MASK = "********";

pub fn Mixin(comptime ApiT: type) type {
    return struct {
        const Self = ApiT;

        // 共享辅助（api_shared.zig 混入）—— 保留原单体中的裸名调用形式。
        const auditDo = ApiT.auditDo;
        const tenantScope = ApiT.tenantScope;
        const slugOf = ApiT.slugOf;
        const sendErr = ApiT.sendErr;

        pub fn startSidecar(ctx: *http.Context) !void {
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

        pub fn stopSidecar(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const slug = slugOf(ctx) orelse return;
            if (self.supervisor) |sup| sup.stop(slug);
            try ctx.okValue(.{ .slug = slug, .stopped = true });
            self.auditDo(ctx, "apps.stop", slug);
        }

        pub fn runtime(ctx: *http.Context) !void {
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

        pub fn isSecretSetting(settings: []const SettingDto, key: []const u8) bool {
            for (settings) |s| {
                if (std.mem.eql(u8, s.key, key) and std.mem.eql(u8, s.type, "secret")) return true;
            }
            return false;
        }

        pub fn getConfig(ctx: *http.Context) !void {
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

        pub fn setConfig(ctx: *http.Context) !void {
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
        pub fn preflight(ctx: *http.Context) !void {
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

        pub fn health(ctx: *http.Context) !void {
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

        /// 小程序 web-view 容器入口：返回 App 的 H5 地址（manifest.webview_url）。
        /// .auth = .optional：带合法 fan token 更好，匿名也可读；只要租户订阅有效。
        pub fn webview(ctx: *http.Context) !void {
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
        pub fn webviewList(ctx: *http.Context) !void {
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
        pub fn logs(ctx: *http.Context) !void {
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
    };
}
