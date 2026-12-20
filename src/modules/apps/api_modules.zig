//! App API — App module 列表 / 启停（按资源组拆分自 api.zig 单体；处理函数正文逐字搬运）。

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

        const AppModuleDto = struct {
            name: []const u8,
            title: []const u8,
            enabled: bool,
            webview_url: []const u8 = "",
        };

        pub fn listAppModules(ctx: *http.Context) !void {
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
        pub fn setAppModule(ctx: *http.Context) !void {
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
    };
}
