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
