//! wiring/static.zig — 单二进制 SPA / uploads 静态文件中间件。
//!
//! 原样自 `main.zig` 搬迁：StaticCtx / uploads_dir 的进程级静态槽 + 两个 server
//! 级中间件（staticMiddleware 处理 SPA fallback、uploadsStaticMiddleware 服务
//! `/uploads/*`）。`install` 只在 cfg.static_dir 非空时注册，注册顺序不变。

const std = @import("std");
const zigmodu = @import("zmodu");
const db_error = @import("../middleware/db_error.zig");

/// 注册静态托管中间件（仅在配置了 static_dir 时）。调用点仍在路由注册之后。
pub fn install(server: *zigmodu.http.Server, static_dir: []const u8, upload_dir: []const u8) !void {
    if (static_dir.len > 0) {
        StaticCtx.dir = static_dir;
        uploads_dir = upload_dir;
        try server.addMiddleware(uploadsStaticMiddleware());
        try server.addMiddleware(staticMiddleware());
        std.log.info("[static] serving SPA from {s}", .{static_dir});
    }
}

// ── Static hosting (single-binary SPA) ──────────────────────────────────

const StaticCtx = struct {
    var dir: []const u8 = "web/dist";
};

/// Upload directory, populated at startup so the public `/uploads/*` static
/// middleware can read it without capturing a stack pointer.
var uploads_dir: []const u8 = "uploads";

/// Map a file extension to a Content-Type.
fn staticContentType(rel: []const u8) []const u8 {
    const ext = std.fs.path.extension(rel);
    if (std.mem.eql(u8, ext, ".html")) return "text/html; charset=utf-8";
    if (std.mem.eql(u8, ext, ".js")) return "application/javascript; charset=utf-8";
    if (std.mem.eql(u8, ext, ".css")) return "text/css; charset=utf-8";
    if (std.mem.eql(u8, ext, ".json")) return "application/json";
    if (std.mem.eql(u8, ext, ".svg")) return "image/svg+xml";
    if (std.mem.eql(u8, ext, ".png")) return "image/png";
    if (std.mem.eql(u8, ext, ".jpg") or std.mem.eql(u8, ext, ".jpeg")) return "image/jpeg";
    if (std.mem.eql(u8, ext, ".webp")) return "image/webp";
    if (std.mem.eql(u8, ext, ".ico")) return "image/x-icon";
    if (std.mem.eql(u8, ext, ".woff2")) return "font/woff2";
    if (std.mem.eql(u8, ext, ".woff")) return "font/woff";
    if (std.mem.eql(u8, ext, ".ttf")) return "font/ttf";
    if (std.mem.eql(u8, ext, ".map")) return "application/json";
    return "application/octet-stream";
}

/// Serve one file under the static dir as the HTTP response body.
fn serveStaticFile(ctx: *zigmodu.http.Context, io: std.Io, rel: []const u8) !bool {
    const full = try std.fmt.allocPrint(ctx.allocator, "{s}/{s}", .{ StaticCtx.dir, rel });
    defer ctx.allocator.free(full);

    var f = std.Io.Dir.cwd().openFile(io, full, .{}) catch |err| {
        std.log.warn("[static] open {s}: {s}", .{ full, @errorName(err) });
        return false;
    };
    defer f.close(io);

    var body = std.ArrayList(u8).empty;
    defer body.deinit(ctx.allocator);
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = f.readStreaming(io, &.{buf[0..]}) catch |err| {
            // Zig 0.17: EOF surfaces as error.EndOfStream, not n==0.
            if (err == error.EndOfStream) break;
            std.log.warn("[static] read {s}: {s}", .{ full, @errorName(err) });
            return false;
        };
        if (n == 0) break;
        try body.appendSlice(ctx.allocator, buf[0..n]);
        if (body.items.len > 32 * 1024 * 1024) {
            try ctx.sendErrorResponse(413, 413, "File too large");
            return true;
        }
    }
    // Use the proven ctx.text() response path, then override Content-Type.
    try ctx.text(200, body.items);
    try ctx.setHeader("Content-Type", staticContentType(rel));
    return true;
}

/// Server-level middleware: serve the SPA from the static dir and short-circuit
/// routing (no `next`) for non-API paths. API / WeChat / health paths pass
/// through to the router.
fn staticMiddleware() zigmodu.http.Middleware {
    return .{
        .func = struct {
            fn handle(ctx: *zigmodu.http.Context, next: zigmodu.http.HandlerFn, _: ?*anyopaque) anyerror!void {
                if (ctx.method != .GET) return next(ctx);
                const raw = ctx.raw_path;
                // `ctx.path` is query-stripped with a leading slash; match the
                // OpenAPI docs paths exactly so they reach the router instead of
                // being served the SPA fallback.
                if (std.mem.startsWith(u8, raw, "/api") or std.mem.startsWith(u8, raw, "/wx") or
                    std.mem.startsWith(u8, raw, "/health") or std.mem.startsWith(u8, raw, "/metrics") or
                    std.mem.eql(u8, ctx.path, "/openapi.json") or std.mem.eql(u8, ctx.path, "/docs") or
                    std.mem.eql(u8, ctx.path, "/scalar"))
                {
                    return next(ctx);
                }
                const io = ctx.io orelse return next(ctx);
                var rel = raw;
                while (rel.len > 0 and rel[0] == '/') rel = rel[1..];
                if (rel.len == 0) rel = "index.html";
                // Path traversal guard.
                if (std.mem.indexOf(u8, rel, "..") != null or std.mem.indexOf(u8, rel, "\\") != null) {
                    try ctx.sendErrorResponse(400, 400, "Bad path");
                    return;
                }
                if (try serveStaticFile(ctx, io, rel)) return;
                // Missing file: assets 404; SPA routes fall back to index.html.
                if (std.mem.startsWith(u8, rel, "static/")) {
                    try ctx.sendErrorResponse(404, 404, "Not Found");
                    return;
                }
                _ = try serveStaticFile(ctx, io, "index.html");
                if (!ctx.responded) return next(ctx);
            }
        }.handle,
    };
}

/// Serve uploaded files from the upload directory under `/uploads/*` as
/// inline content (so `<img src>` works). Intentionally public — the JWT
/// middleware skips the `uploads` prefix — and path-traversal guarded.
fn uploadsStaticMiddleware() zigmodu.http.Middleware {
    return .{
        .func = struct {
            fn handle(ctx: *zigmodu.http.Context, next: zigmodu.http.HandlerFn, _: ?*anyopaque) anyerror!void {
                if (ctx.method != .GET) return next(ctx);
                const raw = ctx.raw_path;
                if (!std.mem.startsWith(u8, raw, "/uploads/")) return next(ctx);
                const io = ctx.io orelse return next(ctx);
                const rel = raw["/uploads/".len..];
                if (std.mem.indexOf(u8, rel, "..") != null or std.mem.indexOf(u8, rel, "\\") != null) {
                    try ctx.sendErrorResponse(400, 400, "Bad path");
                    return;
                }
                const full = try std.fmt.allocPrint(ctx.allocator, "{s}/{s}", .{ uploads_dir, rel });
                defer ctx.allocator.free(full);
                var f = std.Io.Dir.cwd().openFile(io, full, .{}) catch {
                    try ctx.sendErrorResponse(404, 404, "Not Found");
                    return;
                };
                defer f.close(io);

                var body = std.ArrayList(u8).empty;
                defer body.deinit(ctx.allocator);
                var buf: [8192]u8 = undefined;
                while (true) {
                    const n = f.readStreaming(io, &.{buf[0..]}) catch |err| {
                        if (err == error.EndOfStream) break;
                        try db_error.sendDbError(ctx, err);
                        return;
                    };
                    if (n == 0) break;
                    try body.appendSlice(ctx.allocator, buf[0..n]);
                    if (body.items.len > 50 * 1024 * 1024) {
                        try ctx.sendErrorResponse(413, 413, "File too large");
                        return;
                    }
                }
                try ctx.text(200, body.items);
                try ctx.setHeader("Content-Type", staticContentType(rel));
                try ctx.setHeader("Cache-Control", "public, max-age=31536000, immutable");
            }
        }.handle,
    };
}
