//! ruoyi-style response envelope, matching side.py `ok` / `fail`:
//!   success: {"code":0,"msg":"ok","data":...}
//!   failure: {"code":<http status>,"msg":...,"data":null}

const std = @import("std");
const zmodu = @import("zmodu");
const http = zmodu.http;

pub const content_type = "application/json; charset=utf-8";

pub fn okPayload(allocator: std.mem.Allocator, data_json: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{{\"code\":0,\"msg\":\"ok\",\"data\":{s}}}", .{data_json});
}

pub fn failPayload(allocator: std.mem.Allocator, status: u16, msg: []const u8) ![]u8 {
    const msg_json = try std.json.Stringify.valueAlloc(allocator, msg, .{});
    defer allocator.free(msg_json);
    return std.fmt.allocPrint(allocator, "{{\"code\":{d},\"msg\":{s},\"data\":null}}", .{ status, msg_json });
}

/// Serialize `value` as the envelope's `data` member.
pub fn ok(ctx: *http.Context, value: anytype) !void {
    const data_json = try std.json.Stringify.valueAlloc(ctx.allocator, value, .{});
    defer ctx.allocator.free(data_json);
    try okRaw(ctx, data_json);
}

/// `data_json` must be valid JSON (e.g. "null" for an empty success).
pub fn okRaw(ctx: *http.Context, data_json: []const u8) !void {
    const body = try okPayload(ctx.allocator, data_json);
    defer ctx.allocator.free(body);
    try ctx.json(200, body);
    try ctx.setHeader("Content-Type", content_type);
}

pub fn fail(ctx: *http.Context, status: u16, msg: []const u8) !void {
    const body = try failPayload(ctx.allocator, status, msg);
    defer ctx.allocator.free(body);
    try ctx.json(status, body);
    try ctx.setHeader("Content-Type", content_type);
}

/// The unauthenticated health reply: {"ok":true} (not enveloped, like side.py).
pub fn health(ctx: *http.Context) !void {
    try ctx.json(200, "{\"ok\":true}");
    try ctx.setHeader("Content-Type", content_type);
}

test "okPayload renders the ruoyi success envelope" {
    const allocator = std.testing.allocator;
    const body = try okPayload(allocator, "{\"id\":5}");
    defer allocator.free(body);
    try std.testing.expectEqualStrings("{\"code\":0,\"msg\":\"ok\",\"data\":{\"id\":5}}", body);

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 0), parsed.value.object.get("code").?.integer);
    try std.testing.expectEqualStrings("ok", parsed.value.object.get("msg").?.string);
    try std.testing.expectEqual(@as(i64, 5), parsed.value.object.get("data").?.object.get("id").?.integer);
}

test "failPayload escapes the message and sets code to the http status" {
    const allocator = std.testing.allocator;
    const body = try failPayload(allocator, 404, "文章不存在");
    defer allocator.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 404), parsed.value.object.get("code").?.integer);
    try std.testing.expectEqualStrings("文章不存在", parsed.value.object.get("msg").?.string);
    try std.testing.expect(parsed.value.object.get("data").? == .null);

    const quoted = try failPayload(allocator, 400, "a \"quoted\" msg");
    defer allocator.free(quoted);
    var parsed2 = try std.json.parseFromSlice(std.json.Value, allocator, quoted, .{});
    defer parsed2.deinit();
    try std.testing.expectEqualStrings("a \"quoted\" msg", parsed2.value.object.get("msg").?.string);
}
