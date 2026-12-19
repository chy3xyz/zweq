//! Query-string parsing helpers that mirror the Python sidecar's `as_int` /
//! `_page` / `escape_like` behaviour.

const std = @import("std");
const zmodu = @import("zmodu");
const http = zmodu.http;

/// Python `int(v)` with a fallback: trims surrounding whitespace, rejects
/// floats and non-numeric strings (both -> `default`).
pub fn parseI64(s: []const u8, default: i64) i64 {
    const t = std.mem.trim(u8, s, " \t\n\r\x0b\x0c");
    if (t.len == 0) return default;
    return std.fmt.parseInt(i64, t, 10) catch default;
}

/// `as_int(q.get(name), default)`.
pub fn queryInt(ctx: *const http.Context, name: []const u8, default: i64) i64 {
    const raw = ctx.query.getFirst(name) orelse return default;
    return parseI64(raw, default);
}

pub const PageParams = struct { page: i64, size: i64 };

/// `_page(q, default_size, max_size)`: defaults page=1, size=default_size;
/// page clamps to >=1 and size to [1, max_size].
pub fn pageParams(ctx: *const http.Context, default_size: i64, max_size: i64) PageParams {
    var page = queryInt(ctx, "page", 1);
    if (page < 1) page = 1;
    var size = queryInt(ctx, "page_size", default_size);
    if (size < 1) size = 1;
    if (size > max_size) size = max_size;
    return .{ .page = page, .size = size };
}

/// `(page - 1) * size`, saturating instead of overflowing on absurd page numbers.
pub fn offsetFor(page: i64, size: i64) i64 {
    if (page <= 1 or size <= 0) return 0;
    const pages = page - 1;
    if (pages > @divTrunc(std.math.maxInt(i64), size)) return std.math.maxInt(i64);
    return pages * size;
}

/// Python `(q.get("keyword") or "").strip()`.
pub fn trimmedQuery(ctx: *const http.Context, name: []const u8) []const u8 {
    const raw = ctx.query.getFirst(name) orelse "";
    return std.mem.trim(u8, raw, " \t\n\r\x0b\x0c");
}

/// Wrap backslash, percent and underscore for SQLite `LIKE ... ESCAPE '\\'`.
pub fn escapeLike(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (s) |ch| {
        if (ch == '\\' or ch == '%' or ch == '_') try out.append(allocator, '\\');
        try out.append(allocator, ch);
    }
    return out.toOwnedSlice(allocator);
}

pub fn likePattern(allocator: std.mem.Allocator, keyword: []const u8) ![]u8 {
    const escaped = try escapeLike(allocator, keyword);
    defer allocator.free(escaped);
    return std.fmt.allocPrint(allocator, "%{s}%", .{escaped});
}

test "parseI64 mirrors python int() with default" {
    try std.testing.expectEqual(@as(i64, 42), parseI64("42", 0));
    try std.testing.expectEqual(@as(i64, 42), parseI64("  42 ", 0));
    try std.testing.expectEqual(@as(i64, 0), parseI64("4.2", 0));
    try std.testing.expectEqual(@as(i64, 7), parseI64("", 7));
    try std.testing.expectEqual(@as(i64, 7), parseI64("abc", 7));
    try std.testing.expectEqual(@as(i64, -3), parseI64("-3", 0));
}

test "escapeLike escapes backslash, percent and underscore" {
    const allocator = std.testing.allocator;
    const out = try escapeLike(allocator, "100%_a\\b");
    defer allocator.free(out);
    try std.testing.expectEqualStrings("100\\%\\_a\\\\b", out);
    const pat = try likePattern(allocator, "a%b");
    defer allocator.free(pat);
    try std.testing.expectEqualStrings("%a\\%b%", pat);
}

test "offsetFor saturates" {
    try std.testing.expectEqual(@as(i64, 0), offsetFor(1, 20));
    try std.testing.expectEqual(@as(i64, 40), offsetFor(3, 20));
    try std.testing.expect(offsetFor(std.math.maxInt(i64), 20) > 0);
}
