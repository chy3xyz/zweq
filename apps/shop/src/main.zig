//! apps/shop sidecar — Zig zmodu modulith implementation of side.py.
//!
//! HTTP surface (mounted without an `/api/v1` prefix; app_proxy strips it):
//!   content: /content/articles, /content/articles/{id},
//!     /content/admin/articles, /content/admin/articles/{id},
//!     /content/outlets, /content/admin/outlets, /content/admin/outlets/{id},
//!     /content/admin/webhooks, /content/admin/webhooks/{id};
//!   catalog: /catalog/categories, /catalog/categories/{id},
//!     /catalog/products, /catalog/products/{id}, /catalog/admin/products;
//!   /healthz.
//!
//! DB: ZWEQ_APP_DB (sqlite file). Secret: ZWEQ_APP_SECRET, defaulting to the
//! manifest secret. Port: argv[1], else ZWEQ_APP_PORT, else 39010.

const std = @import("std");
const zmodu = @import("zmodu");
const http = zmodu.http;

const auth = @import("auth.zig");
const envelope = @import("envelope.zig");
const routes = @import("routes.zig");
const shared_mod = @import("state.zig");
const content = @import("modules/content/module.zig");
const catalog = @import("modules/catalog/module.zig");

pub const panic = zmodu.panicHook;

const AppState = struct {};
const default_port: u16 = 39010;

/// Set once before the server starts so the 404 fallback (a bare HandlerFn with
/// no route state pointer) can verify the signature and read its config.
var fallback_shared: ?*const shared_mod.Shared = null;

fn default404(ctx: *http.Context) !void {
    // side.py answers /healthz before the signature check, for any method.
    if (std.mem.eql(u8, ctx.path, "/healthz")) {
        try envelope.health(ctx);
        return;
    }
    const shared = fallback_shared orelse {
        try envelope.fail(ctx, 500, "apps/shop sidecar error: shared state missing");
        return;
    };
    const now = zmodu.time.wallClockSeconds(shared.io);
    if (!auth.verify(shared.secret, auth.headersFromContext(ctx), now)) {
        try envelope.fail(ctx, 401, auth.invalid_message);
        return;
    }
    // A known path with the wrong method is 405; anything else is side.py's
    // 501 "not migrated" reply (including ids that are not \d+).
    if (routes.classify(ctx.path) != null) {
        try routes.respondMethodNotAllowed(ctx);
    } else {
        try routes.respondUnknown(ctx);
    }
}

/// side.py: `path = urlparse(self.path).path.rstrip("/") or "/"`.
fn rewriteTrailingSlash(ctx: *http.Context) void {
    const p = ctx.path;
    if (p.len <= 1) return;
    var end = p.len;
    while (end > 1 and p[end - 1] == '/') end -= 1;
    if (end == p.len) return;
    ctx.path = ctx.allocator.dupe(u8, p[0..end]) catch return;
}

fn healthz(ctx: *http.Context) !void {
    try envelope.health(ctx);
}

fn resolvePort(init: std.process.Init) !u16 {
    var arg_it = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer arg_it.deinit();
    _ = arg_it.skip(); // argv[0]
    if (arg_it.next()) |arg| {
        return std.fmt.parseInt(u16, arg, 10) catch {
            std.log.err("invalid port argument: {s}", .{arg});
            return error.InvalidPort;
        };
    }
    if (init.environ_map.get("ZWEQ_APP_PORT")) |raw| {
        if (raw.len > 0) {
            return std.fmt.parseInt(u16, raw, 10) catch {
                std.log.err("invalid ZWEQ_APP_PORT: {s}", .{raw});
                return error.InvalidPort;
            };
        }
    }
    return default_port;
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    const port = try resolvePort(init);
    const secret_env = init.environ_map.get("ZWEQ_APP_SECRET") orelse "";
    const shared = shared_mod.Shared{
        .io = io,
        .db_path = init.environ_map.get("ZWEQ_APP_DB") orelse "",
        .secret = if (secret_env.len > 0) secret_env else auth.default_secret,
        .app_token = init.environ_map.get("ZWEQ_APP_TOKEN") orelse "",
        .slug = init.environ_map.get("ZWEQ_APP_SLUG") orelse "shop",
        .host_base = init.environ_map.get("ZWEQ_APP_HOST_BASE") orelse "",
    };
    fallback_shared = &shared;

    // 1. Build and start the module graph (modulith).
    var builder = zmodu.builder(allocator, io);
    defer builder.deinit();
    var app = try builder.withName("shop").build(.{ content.ContentModule, catalog.CatalogModule });
    defer app.deinit();
    try app.start();
    defer app.stop();

    // 2. Configure the HTTP server.
    var server = http.Server.initWithConfig(io, allocator, .{
        .port = port,
        .name = "shop-sidecar",
    });
    defer server.deinit();
    server.setPathRewriter(rewriteTrailingSlash);
    server.default_404 = default404;

    // 3. Mount the module route tables at the root: nest content/catalog -> /content/...
    var app_state: AppState = .{};
    var router = http.Router(AppState).init(io, allocator, &server, &app_state);
    defer router.deinit();

    var content_api = content.ContentApi{ .shared = &shared };
    var catalog_api = catalog.CatalogApi{ .shared = &shared };

    http.assertNoDupes(.{ content.ContentApi, catalog.CatalogApi });
    var scope = router.scope("");
    try scope.mountAll(.{
        .{ .Mod = content.ContentApi, .state = &content_api },
        .{ .Mod = catalog.CatalogApi, .state = &catalog_api },
    });
    try scope.get("healthz", healthz, null);

    std.log.info("shop sidecar listening on 0.0.0.0:{d} (db={s})", .{
        port,
        if (shared.db_path.len > 0) shared.db_path else "<unset>",
    });
    try server.start();
}
