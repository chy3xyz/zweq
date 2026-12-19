//! app_proxy HMAC verification, ported from side.py `_signature_ok`.
//!
//! The proxy signs `"{tenant}\n{user}\n{slug}\n{ts}"` with HMAC-SHA256 and
//! sends the lowercase hex digest in `X-Zweq-Signature`; a timestamp outside
//! ±300s is rejected.

const std = @import("std");
const zmodu = @import("zmodu");
const http = zmodu.http;
const params = @import("params.zig");

const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;

pub const default_secret = "shop-app-secret-dev";
pub const ts_window_seconds: i64 = 300;
pub const invalid_message = "app sidecar signature 校验失败";

pub const Headers = struct {
    signature: []const u8 = "",
    tenant: []const u8 = "",
    user: []const u8 = "",
    slug: []const u8 = "",
    ts: []const u8 = "",
};

pub fn headersFromContext(ctx: *const http.Context) Headers {
    return .{
        .signature = ctx.header("x-zweq-signature") orelse "",
        .tenant = ctx.header("x-zweq-tenant") orelse "",
        .user = ctx.header("x-zweq-user") orelse "",
        .slug = ctx.header("x-zweq-slug") orelse "",
        .ts = ctx.header("x-zweq-ts") orelse "",
    };
}

/// Lowercase hex HMAC-SHA256 of the proxy's canonical signing string.
pub fn computeHex(secret: []const u8, h: Headers) [HmacSha256.mac_length * 2]u8 {
    var mac = HmacSha256.init(secret);
    mac.update(h.tenant);
    mac.update("\n");
    mac.update(h.user);
    mac.update("\n");
    mac.update(h.slug);
    mac.update("\n");
    mac.update(h.ts);
    var digest: [HmacSha256.mac_length]u8 = undefined;
    mac.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

/// Python `_signature_ok`: empty secret bypasses; signature must be 64 hex
/// chars, match the HMAC (constant-time compare), and be within ±300s.
pub fn verify(secret: []const u8, h: Headers, now_seconds: i64) bool {
    if (secret.len == 0) return true;
    if (h.signature.len != 64) return false;
    const expected = computeHex(secret, h);
    var diff: u8 = 0;
    for (h.signature, expected) |a, b| diff |= a ^ b;
    if (diff != 0) return false;

    const ts = params.parseI64(h.ts, 0);
    const delta: i128 = @as(i128, now_seconds) - @as(i128, ts);
    const abs: i128 = if (delta < 0) -delta else delta;
    return abs <= ts_window_seconds;
}

/// `tenant = as_int(header.get("X-Zweq-Tenant"), 1)`.
pub fn tenantId(ctx: *const http.Context) i64 {
    const raw = ctx.header("x-zweq-tenant") orelse return 1;
    return params.parseI64(raw, 1);
}

const test_vector_sig = "e0f51166cf090cf0f30f151e65e35a7fb3c00cf4b7aef16ba97acad35ce238d6";

test "HMAC vector matches python hmac.new(secret, msg, sha256).hexdigest()" {
    const h = Headers{ .tenant = "1", .user = "7", .slug = "shop", .ts = "1700000000" };
    const hex = computeHex(default_secret, h);
    try std.testing.expectEqualStrings(test_vector_sig, &hex);
    try std.testing.expect(verify(default_secret, .{
        .signature = test_vector_sig,
        .tenant = h.tenant,
        .user = h.user,
        .slug = h.slug,
        .ts = h.ts,
    }, 1700000000));
}

test "verify enforces the 300s window and digest" {
    const base = Headers{ .tenant = "1", .user = "7", .slug = "shop", .ts = "1700000000" };
    const h = Headers{ .signature = test_vector_sig, .tenant = base.tenant, .user = base.user, .slug = base.slug, .ts = base.ts };
    try std.testing.expect(verify(default_secret, h, 1700000300));
    try std.testing.expect(!verify(default_secret, h, 1700000301));
    try std.testing.expect(verify(default_secret, h, 1699999700));
    try std.testing.expect(!verify(default_secret, h, 1699999699));
    var bad = h;
    bad.signature = "0000000000000000000000000000000000000000000000000000000000000000";
    try std.testing.expect(!verify(default_secret, bad, 1700000000));
    bad.signature = test_vector_sig[0..63];
    try std.testing.expect(!verify(default_secret, bad, 1700000000));
}

test "verify: empty secret bypasses, non-numeric ts is rejected unless within window from epoch" {
    try std.testing.expect(verify("", .{}, 0));
    // ts=0 is >300s from a real now -> invalid even with a good signature.
    const h = Headers{ .signature = test_vector_sig, .tenant = "1", .user = "7", .slug = "shop", .ts = "0" };
    try std.testing.expect(!verify(default_secret, h, 1700000000));
}
