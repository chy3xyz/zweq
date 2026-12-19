//! Path classification shared by the 404 fallback (which mirrors the Python
//! sidecar's 405 / 501 responses) and by path-id parsing.

const std = @import("std");
const zmodu = @import("zmodu");
const http = zmodu.http;
const envelope = @import("envelope.zig");

pub const PathKind = enum {
    article_list,
    article_detail,
    article_admin_list,
    article_admin_detail,
    category_list,
    category_detail,
    product_list,
    product_detail,
    product_admin_list,
    outlet_list,
    outlet_admin_list,
    outlet_admin_detail,
    webhook_admin_list,
    webhook_admin_detail,
    assistant,
    c_login,
};

pub fn isDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |ch| if (ch < '0' or ch > '9') return false;
    return true;
}

/// Parse the numeric id from a `{id}` route segment; null when it is not a
/// `\d+` match (side.py's regexes only accept decimal digits).
pub fn parsePathId(text: []const u8) ?i64 {
    if (!isDigits(text)) return null;
    return std.fmt.parseInt(i64, text, 10) catch null;
}

/// Classify a normalized (trailing-slash-stripped) path. Mirrors the
/// `re.fullmatch(r"...[0-9]+", path)` shapes in side.py: a path with a
/// non-numeric id is unknown (501), not 404.
pub fn classify(path: []const u8) ?PathKind {
    if (std.mem.eql(u8, path, "/content/articles")) return .article_list;
    if (std.mem.eql(u8, path, "/content/admin/articles")) return .article_admin_list;
    if (std.mem.eql(u8, path, "/catalog/categories")) return .category_list;
    if (std.mem.eql(u8, path, "/catalog/products")) return .product_list;
    if (std.mem.eql(u8, path, "/catalog/admin/products")) return .product_admin_list;
    if (std.mem.eql(u8, path, "/content/outlets")) return .outlet_list;
    if (std.mem.eql(u8, path, "/content/admin/outlets")) return .outlet_admin_list;
    if (std.mem.eql(u8, path, "/content/admin/webhooks")) return .webhook_admin_list;
    if (std.mem.eql(u8, path, "/content/ai/assistant")) return .assistant;
    if (std.mem.eql(u8, path, "/content/auth/login")) return .c_login;

    if (std.mem.startsWith(u8, path, "/content/articles/") and isDigits(path["/content/articles/".len..]))
        return .article_detail;
    if (std.mem.startsWith(u8, path, "/content/admin/articles/") and isDigits(path["/content/admin/articles/".len..]))
        return .article_admin_detail;
    if (std.mem.startsWith(u8, path, "/catalog/products/") and isDigits(path["/catalog/products/".len..]))
        return .product_detail;
    if (std.mem.startsWith(u8, path, "/catalog/categories/") and isDigits(path["/catalog/categories/".len..]))
        return .category_detail;
    if (std.mem.startsWith(u8, path, "/content/admin/outlets/") and isDigits(path["/content/admin/outlets/".len..]))
        return .outlet_admin_detail;
    if (std.mem.startsWith(u8, path, "/content/admin/webhooks/") and isDigits(path["/content/admin/webhooks/".len..]))
        return .webhook_admin_detail;
    return null;
}

pub fn respondMethodNotAllowed(ctx: *http.Context) !void {
    try envelope.fail(ctx, 405, "method not allowed");
}

/// side.py's catch-all: `apps/shop: 该路径尚未迁移到 App 版: {METHOD} {path}`.
pub fn respondUnknown(ctx: *http.Context) !void {
    const msg = try std.fmt.allocPrint(
        ctx.allocator,
        "apps/shop: 该路径尚未迁移到 App 版: {s} {s}",
        .{ ctx.method.toString(), ctx.path },
    );
    defer ctx.allocator.free(msg);
    try envelope.fail(ctx, 501, msg);
}

test "classify matches only numeric ids" {
    try std.testing.expectEqual(PathKind.article_detail, classify("/content/articles/12").?);
    try std.testing.expectEqual(PathKind.article_admin_detail, classify("/content/admin/articles/12").?);
    try std.testing.expectEqual(PathKind.product_detail, classify("/catalog/products/1").?);
    try std.testing.expect(classify("/content/articles/abc") == null);
    try std.testing.expect(classify("/content/articles/") == null);
    try std.testing.expect(classify("/content/articles") == .article_list);
    try std.testing.expectEqual(PathKind.category_detail, classify("/catalog/categories/3").?);
    try std.testing.expectEqual(PathKind.outlet_list, classify("/content/outlets").?);
    try std.testing.expectEqual(PathKind.outlet_admin_list, classify("/content/admin/outlets").?);
    try std.testing.expectEqual(PathKind.outlet_admin_detail, classify("/content/admin/outlets/4").?);
    try std.testing.expectEqual(PathKind.webhook_admin_list, classify("/content/admin/webhooks").?);
    try std.testing.expectEqual(PathKind.webhook_admin_detail, classify("/content/admin/webhooks/5").?);
    try std.testing.expectEqual(PathKind.assistant, classify("/content/ai/assistant").?);
    try std.testing.expectEqual(PathKind.c_login, classify("/content/auth/login").?);
    try std.testing.expect(classify("/content/admin/outlets/abc") == null);
    try std.testing.expect(classify("/nope") == null);
}

test "parsePathId rejects non-digits and out-of-range" {
    try std.testing.expectEqual(@as(?i64, 12), parsePathId("12"));
    try std.testing.expect(parsePathId("12x") == null);
    try std.testing.expect(parsePathId("") == null);
    try std.testing.expect(parsePathId("-1") == null);
    try std.testing.expect(parsePathId("99999999999999999999999999") == null);
}
