//! HTTP API for the content slice: routes, HMAC gate, JSON parsing/enveloping.
//! Paths are mounted under `/content` (module_name "content", nest {...}).

const std = @import("std");
const zmodu = @import("zmodu");
const http = zmodu.http;

const auth = @import("../../auth.zig");
const envelope = @import("../../envelope.zig");
const params = @import("../../params.zig");
const route_meta = @import("../../routes.zig");
const shared_mod = @import("../../state.zig");
const db = @import("../../db.zig");
const model = @import("model.zig");
const service = @import("service.zig");
const url_guard = @import("../../url_guard.zig");
const host_bridge = @import("../../host_bridge.zig");

pub const ContentApi = struct {
    pub const module_name = "content";
    pub const nest = .{"content"};
    pub const State = @This();

    shared: *const shared_mod.Shared,

    pub const routes = [_]http.RouteSpec(State){
        .{ .method = .GET, .path = "articles", .handler = listPublic, .meta = .{ .auth = .public } },
        .{ .method = .GET, .path = "articles/{id}", .handler = detail, .meta = .{ .auth = .public } },
        .{ .method = .GET, .path = "admin/articles", .handler = listAdmin, .meta = .{ .auth = .public } },
        .{ .method = .POST, .path = "admin/articles", .handler = create, .meta = .{ .auth = .public } },
        .{ .method = .DELETE, .path = "admin/articles/{id}", .handler = remove, .meta = .{ .auth = .public } },
        .{ .method = .GET, .path = "outlets", .handler = outletList, .meta = .{ .auth = .public } },
        .{ .method = .POST, .path = "admin/outlets", .handler = outletCreate, .meta = .{ .auth = .public } },
        .{ .method = .DELETE, .path = "admin/outlets/{id}", .handler = outletDelete, .meta = .{ .auth = .public } },
        .{ .method = .POST, .path = "admin/webhooks", .handler = webhookCreate, .meta = .{ .auth = .public } },
        .{ .method = .GET, .path = "admin/webhooks", .handler = webhookList, .meta = .{ .auth = .public } },
        .{ .method = .DELETE, .path = "admin/webhooks/{id}", .handler = webhookDelete, .meta = .{ .auth = .public } },
        .{ .method = .POST, .path = "ai/assistant", .handler = assistant, .meta = .{ .auth = .public } },
        .{ .method = .POST, .path = "auth/login", .handler = cLogin, .meta = .{ .auth = .public } },
    };

    const ListData = struct {
        list: []const model.Article,
        total: i64,
        page: i64,
        pageSize: i64,
    };

    const Created = struct { id: i64 };

    fn requireAuth(ctx: *http.Context, self: *const State) !bool {
        const now = zmodu.time.wallClockSeconds(self.shared.io);
        if (!auth.verify(self.shared.secret, auth.headersFromContext(ctx), now)) {
            try envelope.fail(ctx, 401, auth.invalid_message);
            return false;
        }
        return true;
    }

    fn failInternal(ctx: *http.Context, err: anyerror) !void {
        const msg = try std.fmt.allocPrint(ctx.allocator, "apps/shop sidecar error: {s}", .{@errorName(err)});
        defer ctx.allocator.free(msg);
        try envelope.fail(ctx, 500, msg);
    }

    fn openDb(ctx: *http.Context, self: *const State) !?db.Sqlite {
        if (self.shared.db_path.len == 0) {
            try envelope.fail(ctx, 503, db.missing_path_message);
            return null;
        }
        return db.open(ctx.allocator, self.shared.db_path) catch |err| {
            try failInternal(ctx, err);
            return null;
        };
    }

    fn listPublic(ctx: *http.Context, self: *State) !void {
        try listCore(ctx, self, true);
    }

    fn listAdmin(ctx: *http.Context, self: *State) !void {
        try listCore(ctx, self, false);
    }

    fn listCore(ctx: *http.Context, self: *State, public: bool) !void {
        if (!try requireAuth(ctx, self)) return;
        const tenant = auth.tenantId(ctx);
        const pg = params.pageParams(ctx, 20, if (public) 50 else 100);
        const account_id = params.queryInt(ctx, "account_id", 0);

        var holder = (try openDb(ctx, self)) orelse return;
        defer holder.close();

        const res = service.listArticles(ctx.allocator, &holder, .{
            .tenant_id = tenant,
            .account_id = account_id,
            .public = public,
            .page = pg.page,
            .page_size = pg.size,
        }) catch |err| return failInternal(ctx, err);

        try envelope.ok(ctx, ListData{
            .list = res.list,
            .total = res.total,
            .page = pg.page,
            .pageSize = pg.size,
        });
    }

    fn detail(ctx: *http.Context, self: *State) !void {
        if (!try requireAuth(ctx, self)) return;
        const id = route_meta.parsePathId(ctx.param("id") orelse "") orelse
            return route_meta.respondUnknown(ctx);
        const tenant = auth.tenantId(ctx);

        var holder = (try openDb(ctx, self)) orelse return;
        defer holder.close();

        const found = service.getArticle(ctx.allocator, &holder, tenant, id) catch |err| return failInternal(ctx, err);
        const article = found orelse {
            try envelope.fail(ctx, 404, "文章不存在");
            return;
        };
        try envelope.ok(ctx, article);
    }

    fn create(ctx: *http.Context, self: *State) !void {
        if (!try requireAuth(ctx, self)) return;
        const tenant = auth.tenantId(ctx);

        const raw = ctx.body orelse "";
        var parsed: ?std.json.Parsed(std.json.Value) = null;
        defer {
            if (parsed) |*p| p.deinit();
        }

        var obj: ?std.json.ObjectMap = null;
        if (raw.len != 0) {
            const p = std.json.parseFromSlice(std.json.Value, ctx.allocator, raw, .{}) catch {
                try envelope.fail(ctx, 400, "请求体格式错误");
                return;
            };
            parsed = p;
            if (parsed.?.value != .object) {
                try envelope.fail(ctx, 400, "请求体格式错误");
                return;
            }
            obj = parsed.?.value.object;
        }

        const account_id = jsonInt(if (obj) |o| o.get("account_id") else null, 0);
        const title = std.mem.trim(
            u8,
            try jsonText(ctx.allocator, if (obj) |o| o.get("title") else null),
            service.whitespace,
        );
        const content = try jsonText(ctx.allocator, if (obj) |o| o.get("content") else null);

        if (title.len == 0) {
            try envelope.fail(ctx, 400, "title 不能为空");
            return;
        }

        var holder = (try openDb(ctx, self)) orelse return;
        defer holder.close();

        const now_sec = zmodu.time.wallClockSeconds(self.shared.io);
        const created = service.createArticle(&holder, tenant, account_id, title, content, now_sec) catch |err|
            return failInternal(ctx, err);
        const new_id = created orelse {
            try envelope.fail(ctx, 400, "title 不能为空");
            return;
        };
        try envelope.ok(ctx, Created{ .id = new_id });
    }

    fn remove(ctx: *http.Context, self: *State) !void {
        if (!try requireAuth(ctx, self)) return;
        const id = route_meta.parsePathId(ctx.param("id") orelse "") orelse
            return route_meta.respondUnknown(ctx);
        const tenant = auth.tenantId(ctx);

        var holder = (try openDb(ctx, self)) orelse return;
        defer holder.close();
        service.deleteArticle(&holder, tenant, id) catch |err| return failInternal(ctx, err);
        try envelope.okRaw(ctx, "null");
    }

    // ── 门店（outlets） ─────────────────────────────────────────────

    fn outletList(ctx: *http.Context, self: *State) !void {
        if (!try requireAuth(ctx, self)) return;
        const tenant = auth.tenantId(ctx);
        const account_id = params.queryInt(ctx, "account_id", 0);

        var holder = (try openDb(ctx, self)) orelse return;
        defer holder.close();

        const list = service.listOutlets(ctx.allocator, &holder, tenant, account_id) catch |err|
            return failInternal(ctx, err);
        try envelope.ok(ctx, list);
    }

    fn outletCreate(ctx: *http.Context, self: *State) !void {
        if (!try requireAuth(ctx, self)) return;
        const tenant = auth.tenantId(ctx);
        const req = (try bindJson(OutletReq, ctx)) orelse return;

        var holder = (try openDb(ctx, self)) orelse return;
        defer holder.close();

        const now_sec = zmodu.time.wallClockSeconds(self.shared.io);
        const created = service.createOutlet(&holder, tenant, req.account_id, req.name, req.address, req.mobile, now_sec) catch |err|
            return failInternal(ctx, err);
        const new_id = created orelse {
            try envelope.fail(ctx, 400, "InvalidInput");
            return;
        };
        try envelope.ok(ctx, Created{ .id = new_id });
    }

    fn outletDelete(ctx: *http.Context, self: *State) !void {
        if (!try requireAuth(ctx, self)) return;
        const id = route_meta.parsePathId(ctx.param("id") orelse "") orelse {
            try envelope.fail(ctx, 400, "无效的门店 ID");
            return;
        };
        const tenant = auth.tenantId(ctx);

        var holder = (try openDb(ctx, self)) orelse return;
        defer holder.close();
        service.deleteOutlet(&holder, tenant, id) catch |err| return failInternal(ctx, err);
        try envelope.okRaw(ctx, "null");
    }

    // ── Webhook ────────────────────────────────────────────────────

    fn webhookCreate(ctx: *http.Context, self: *State) !void {
        if (!try requireAuth(ctx, self)) return;
        const tenant = auth.tenantId(ctx);
        const req = (try bindJson(WebhookReq, ctx)) orelse return;
        // SSRF 基线（old host handler 在 service 校验前先跑 url_guard）。
        if (!url_guard.isAcceptableOutboundUrl(req.url)) {
            try envelope.fail(ctx, 400, "Webhook 地址不允许（需 http(s) 且非内网地址）");
            return;
        }

        var holder = (try openDb(ctx, self)) orelse return;
        defer holder.close();

        const now_sec = zmodu.time.wallClockSeconds(self.shared.io);
        const created = service.createWebhook(&holder, tenant, req.account_id, req.url, req.events, now_sec) catch |err|
            return failInternal(ctx, err);
        const new_id = created orelse {
            try envelope.fail(ctx, 400, "InvalidInput");
            return;
        };
        try envelope.ok(ctx, Created{ .id = new_id });
    }

    fn webhookList(ctx: *http.Context, self: *State) !void {
        if (!try requireAuth(ctx, self)) return;
        const tenant = auth.tenantId(ctx);
        const account_id = params.queryInt(ctx, "account_id", 0);

        var holder = (try openDb(ctx, self)) orelse return;
        defer holder.close();

        const list = service.listWebhooks(ctx.allocator, &holder, tenant, account_id) catch |err|
            return failInternal(ctx, err);
        try envelope.ok(ctx, list);
    }

    fn webhookDelete(ctx: *http.Context, self: *State) !void {
        if (!try requireAuth(ctx, self)) return;
        const id = route_meta.parsePathId(ctx.param("id") orelse "") orelse {
            try envelope.fail(ctx, 400, "无效的 Webhook ID");
            return;
        };
        const tenant = auth.tenantId(ctx);

        var holder = (try openDb(ctx, self)) orelse return;
        defer holder.close();
        service.deleteWebhook(&holder, tenant, id) catch |err| return failInternal(ctx, err);
        try envelope.okRaw(ctx, "null");
    }

    // ── AI 助手 / C 端登录（sidecar-only） ─────────────────────────

    /// 旧 host aiAssistant：assistant() 的关键词规则 + `{reply}`。
    fn assistant(ctx: *http.Context, self: *State) !void {
        if (!try requireAuth(ctx, self)) return;
        const tenant = auth.tenantId(ctx);
        const req = (try bindJson(AssistantReq, ctx)) orelse return;

        var holder = (try openDb(ctx, self)) orelse return;
        defer holder.close();

        const reply = service.assistant(ctx.allocator, &holder, tenant, req.account_id, req.openid, req.question) catch |err| {
            try envelope.fail(ctx, 400, @errorName(err));
            return;
        };
        try envelope.ok(ctx, .{ .reply = reply });
    }

    /// 旧 host cLogin：宿主 bridge member.fan.login 做「fan get-or-create + 签 fan token」。
    fn cLogin(ctx: *http.Context, self: *State) !void {
        if (!try requireAuth(ctx, self)) return;
        const req = (try bindJson(CLoginReq, ctx)) orelse return;

        const base = host_bridge.resolveBaseUrl(ctx.allocator, self.shared.host_base, ctx.header("x-zweq-host")) catch |err| {
            try envelope.fail(ctx, host_bridge.statusFor(err), host_bridge.messageFor(err));
            return;
        };
        const token = host_bridge.fanLogin(
            ctx.allocator,
            self.shared.io,
            base,
            self.shared.slug,
            self.shared.app_token,
            req.account_id,
            req.openid,
        ) catch |err| {
            try envelope.fail(ctx, host_bridge.statusFor(err), host_bridge.messageFor(err));
            return;
        };
        try envelope.ok(ctx, .{ .token = token });
    }
};

/// side.py's `as_int(body.get(...), 0)` for a JSON value.
fn jsonInt(value: ?std.json.Value, default: i64) i64 {
    const val = value orelse return default;
    return switch (val) {
        .integer => |n| n,
        .float => |f| blk: {
            if (!std.math.isFinite(f)) break :blk default;
            if (f < -9.0e18 or f > 9.0e18) break :blk default;
            break :blk @intFromFloat(f);
        },
        .number_string => |s| params.parseI64(s, default),
        .bool => |b| if (b) 1 else 0,
        .string => |s| params.parseI64(s, default),
        else => default,
    };
}

/// side.py's `str(body.get(key) or "")`: strings pass through, other truthy
/// scalars are stringified, falsy values become the empty string.
fn jsonText(allocator: std.mem.Allocator, value: ?std.json.Value) ![]const u8 {
    const val = value orelse return "";
    return switch (val) {
        .null => "",
        .bool => |b| if (b) "True" else "",
        .integer => |n| if (n == 0) "" else try std.fmt.allocPrint(allocator, "{d}", .{n}),
        .float => |f| if (f == 0) "" else try std.fmt.allocPrint(allocator, "{d}", .{f}),
        .number_string => |s| s,
        .string => |s| s,
        .array, .object => "",
    };
}

// ── old host OutletReq / WebhookReq DTOs + strict JSON binding ──────

const OutletReq = struct {
    account_id: i64,
    name: []const u8,
    address: []const u8 = "",
    mobile: []const u8 = "",
};

const WebhookReq = struct {
    account_id: i64,
    url: []const u8,
    events: []const u8 = "order.paid",
};

const AssistantReq = struct {
    account_id: i64,
    openid: []const u8,
    question: []const u8,
};

const CLoginReq = struct {
    account_id: i64,
    openid: []const u8,
};

/// old host ctx.bindJson(T): strict field types, unknown fields ignored,
/// declared defaults honoured; malformed/missing body → 400 请求体格式错误.
fn bindJson(comptime T: type, ctx: *http.Context) !?T {
    const raw = ctx.body orelse "";
    if (raw.len == 0) {
        try envelope.fail(ctx, 400, "请求体格式错误");
        return null;
    }
    const parsed = std.json.parseFromSlice(T, ctx.allocator, raw, .{ .ignore_unknown_fields = true }) catch {
        try envelope.fail(ctx, 400, "请求体格式错误");
        return null;
    };
    return parsed.value;
}
