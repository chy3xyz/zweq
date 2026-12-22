//! providers 子域 API — Provider 管理端 CRUD 与连通性检查（拆分自原 AiApi，处理函数正文逐字搬运）。

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const url_guard = @import("../../../http/url_guard.zig");
const service = @import("../../../ai_service.zig");
const db_error = @import("../../../middleware_db_error.zig");

const ProviderDto = struct {
    id: i64,
    name: []const u8,
    endpoint: []const u8,
    models: []const u8,
    fallback_providers: []const u8,
    enabled: bool,
    has_keys: bool,
    created_at: i64,
    updated_at: i64,
};

fn toProviderDto(row: service.ProviderRow) ProviderDto {
    return .{
        .id = row.id,
        .name = row.name,
        .endpoint = row.endpoint,
        .models = row.models,
        .fallback_providers = row.fallback_providers,
        .enabled = row.enabled,
        .has_keys = row.api_keys_encrypted.len > 0,
        .created_at = row.created_at,
        .updated_at = row.updated_at,
    };
}

const SaveProviderReq = struct {
    name: []const u8,
    endpoint: []const u8,
    api_keys: ?[]const []const u8 = null,
    models: ?[]const u8 = null,
    fallback_providers: ?[]const u8 = null,
    enabled: ?bool = null,
};

pub fn Mixin(comptime ApiT: type) type {
    return struct {
        const Self = ApiT;
        const authUid = ApiT.authUid;
        const setAuditActor = ApiT.setAuditActor;

        // ── Provider CRUD ──

        pub fn listProviders(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            try setAuditActor(ctx, self);
            const params = zigmodu.http.PageParams.parse(ctx, .{ .max_page_size = 100 });
            var result = self.svc.store.listProviders(params.page, params.page_size) catch |err| {
                std.log.err("internal error: {s}", .{@errorName(err)});
                try db_error.sendDbError(ctx, err);
                return;
            };
            // 行与数组由 `AiStore.dupProvider`/`listProviders` 用 store 分配器（进程 gpa）分配，`ctx.allocator` 是连接 arena（free 是 no-op）→ 用拥有者释放。
            defer result.free(self.svc.store.allocator);
            const dtos = try zigmodu.http.Extract.toDtoList(ctx.allocator, result.items, ProviderDto, toProviderDto);
            try zigmodu.http.sendPaged(ctx, dtos, @intCast(result.total), params, .ruoyi);
        }

        pub fn createProvider(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            try setAuditActor(ctx, self);
            const req = ctx.bindJson(SaveProviderReq) catch {
                try ctx.sendErrorResponse(400, 400, "无效的请求 JSON");
                return;
            };
            if (req.name.len == 0 or req.endpoint.len == 0) {
                try ctx.sendErrorResponse(400, 400, "Provider 名称与端点不能为空");
                return;
            }
            // SSRF 基线：endpoint 会被服务端主动请求，只允许 http(s) 且非字面内网地址。
            if (!url_guard.isAcceptableOutboundUrl(req.endpoint)) {
                try ctx.sendErrorResponse(400, 400, "endpoint 不允许（需 http(s) 且非内网地址）");
                return;
            }

            var enc_keys: []const u8 = "";
            var enc_buf: ?[]u8 = null;
            defer if (enc_buf) |b| ctx.allocator.free(b);

            if (req.api_keys) |keys| {
                if (keys.len > 0) {
                    const plain_json = std.json.Stringify.valueAlloc(ctx.allocator, keys, .{}) catch |err| {
                        std.log.err("internal error: {s}", .{@errorName(err)});
                        try db_error.sendDbError(ctx, err);
                        return;
                    };
                    defer ctx.allocator.free(plain_json);
                    enc_buf = self.svc.encryptKeys(ctx.allocator, plain_json) catch |err| switch (err) {
                        error.MissingKeySecret => {
                            try ctx.sendErrorResponse(400, 400, "站点未配置 AI 密钥主控密钥 (ZWEQ_AI_KEY_SECRET),无法加密保存");
                            return;
                        },
                        else => {
                            std.log.err("internal error: {s}", .{@errorName(err)});
                            try db_error.sendDbError(ctx, err);
                            return;
                        },
                    };
                    enc_keys = enc_buf.?;
                }
            }

            const now = zigmodu.time.wallClockSeconds(self.svc.io);
            const id = self.svc.store.createProvider(
                req.name,
                req.endpoint,
                enc_keys,
                req.models orelse "",
                req.fallback_providers orelse "",
                req.enabled orelse true,
                now,
            ) catch |err| {
                std.log.err("internal error: {s}", .{@errorName(err)});
                try db_error.sendDbError(ctx, err);
                return;
            };

            try ctx.okValue(.{ .id = id });
        }

        pub fn updateProvider(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            try setAuditActor(ctx, self);
            const id = ctx.paramInt(i64, "id") catch {
                try ctx.sendErrorResponse(400, 400, "无效的 Provider ID");
                return;
            };
            const cur_opt = self.svc.store.getProvider(id) catch |err| {
                std.log.err("internal error: {s}", .{@errorName(err)});
                try db_error.sendDbError(ctx, err);
                return;
            };
            const cur = cur_opt orelse {
                try ctx.sendErrorResponse(404, 404, "Provider 不存在");
                return;
            };
            // 行由 `AiStore.dupProvider` 用 store 分配器（进程 gpa）分配，`ctx.allocator` 是连接 arena（free 是 no-op）→ 用拥有者释放。
            defer cur.free(self.svc.store.allocator);

            const req = ctx.bindJson(SaveProviderReq) catch {
                try ctx.sendErrorResponse(400, 400, "无效的请求 JSON");
                return;
            };

            // SSRF 基线：与创建入口同款校验（endpoint 为必填字段，空值同样会被拒绝）。
            if (!url_guard.isAcceptableOutboundUrl(req.endpoint)) {
                try ctx.sendErrorResponse(400, 400, "endpoint 不允许（需 http(s) 且非内网地址）");
                return;
            }

            var enc_keys = cur.api_keys_encrypted;
            var enc_buf: ?[]u8 = null;
            defer if (enc_buf) |b| ctx.allocator.free(b);

            if (req.api_keys) |keys| {
                if (keys.len > 0) {
                    const plain_json = std.json.Stringify.valueAlloc(ctx.allocator, keys, .{}) catch |err| {
                        std.log.err("internal error: {s}", .{@errorName(err)});
                        try db_error.sendDbError(ctx, err);
                        return;
                    };
                    defer ctx.allocator.free(plain_json);
                    enc_buf = self.svc.encryptKeys(ctx.allocator, plain_json) catch |err| switch (err) {
                        error.MissingKeySecret => {
                            try ctx.sendErrorResponse(400, 400, "未配置 ZWEQ_AI_KEY_SECRET");
                            return;
                        },
                        else => {
                            std.log.err("internal error: {s}", .{@errorName(err)});
                            try db_error.sendDbError(ctx, err);
                            return;
                        },
                    };
                    enc_keys = enc_buf.?;
                }
            }

            const now = zigmodu.time.wallClockSeconds(self.svc.io);
            _ = self.svc.store.updateProvider(
                id,
                req.name,
                req.endpoint,
                enc_keys,
                req.models orelse cur.models,
                req.fallback_providers orelse cur.fallback_providers,
                req.enabled orelse cur.enabled,
                now,
            ) catch |err| {
                std.log.err("internal error: {s}", .{@errorName(err)});
                try db_error.sendDbError(ctx, err);
                return;
            };

            try ctx.ok("null");
        }

        pub fn deleteProvider(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            try setAuditActor(ctx, self);
            const id = ctx.paramInt(i64, "id") catch {
                try ctx.sendErrorResponse(400, 400, "无效的 Provider ID");
                return;
            };
            self.svc.store.deleteProvider(id) catch |err| {
                std.log.err("internal error: {s}", .{@errorName(err)});
                try db_error.sendDbError(ctx, err);
                return;
            };
            try ctx.ok("null");
        }

        pub fn checkProvider(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            try setAuditActor(ctx, self);
            const id = ctx.paramInt(i64, "id") catch {
                try ctx.sendErrorResponse(400, 400, "无效的 Provider ID");
                return;
            };
            const result = self.svc.checkProvider(ctx.allocator, id) catch |err| switch (err) {
                error.ProviderNotFound => {
                    try ctx.sendErrorResponse(404, 404, "Provider 不存在");
                    return;
                },
                error.ProviderDisabled => {
                    try ctx.sendErrorResponse(400, 400, "Provider 已停用");
                    return;
                },
                error.EmptyApiKeys => {
                    try ctx.sendErrorResponse(400, 400, "Provider 未配置密钥");
                    return;
                },
                error.EmptyModel => {
                    try ctx.sendErrorResponse(400, 400, "Provider 未配置模型");
                    return;
                },
                else => {
                    // 连接失败的内部错误类型只记录到服务端日志（见下方 std.log.err），
                    // 不再透传给客户端，避免泄漏内部错误名。
                    std.log.err("provider connect test failed: {s}", .{@errorName(err)});
                    try ctx.sendErrorResponse(502, 502, "连接测试失败，请检查网络或 Provider 配置");
                    return;
                },
            };
            try ctx.okValue(.{ .status = result });
        }
    };
}
