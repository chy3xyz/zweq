//! Sidecar → 宿主 App Bridge 的最小 HTTP 客户端（content/auth/login 用）。
//!
//! 宿主地址：优先用 supervisor 注入的 `ZWEQ_APP_HOST_BASE`（可信）；没有时
//! 回落到 app_proxy 透传的 `X-Zweq-Host`（= 入站 Host 头，本地闸门兜底）。
//! 认证用 supervisor 注入的安装 token `ZWEQ_APP_TOKEN`（Bearer zqt.*）。
//! 只调用 `POST /api/v1/apps/{slug}/bridge/member.fan.login`。

const std = @import("std");
const zmodu = @import("zmodu");

pub const FanLoginError = error{
    HostBridgeNotConfigured,
    HostBridgeInvalidHost,
    HostBridgeUnreachable,
    HostBridgeRejected,
    HostBridgeInvalidResponse,
    HostBridgeMissingToken,
    OutOfMemory,
};

/// `X-Zweq-Host` 只允许 host[:port] 字符（含 IPv6 的 [..]）；带路径/空白/@ 一律拒。
pub fn validHostHeader(host: []const u8) bool {
    if (host.len == 0 or host.len > 255) return false;
    for (host) |ch| {
        switch (ch) {
            'a'...'z', 'A'...'Z', '0'...'9', '.', '-', ':', '[', ']' => {},
            else => return false,
        }
    }
    return true;
}

/// supervisor 注入的 `ZWEQ_APP_HOST_BASE` 优先；否则从 `X-Zweq-Host` 拼 http://。
pub fn resolveBaseUrl(
    allocator: std.mem.Allocator,
    shared_host_base: []const u8,
    header_host: ?[]const u8,
) FanLoginError![]const u8 {
    if (shared_host_base.len > 0) return shared_host_base;
    const host = header_host orelse return error.HostBridgeNotConfigured;
    if (!validHostHeader(host)) return error.HostBridgeInvalidHost;
    return std.fmt.allocPrint(allocator, "http://{s}", .{host}) catch error.OutOfMemory;
}

pub fn statusFor(err: FanLoginError) u16 {
    return switch (err) {
        error.HostBridgeNotConfigured => 503,
        error.OutOfMemory => 500,
        else => 502,
    };
}

pub fn messageFor(err: FanLoginError) []const u8 {
    return switch (err) {
        error.HostBridgeNotConfigured => "host bridge 未配置",
        error.HostBridgeInvalidHost => "host bridge 地址不合法",
        error.HostBridgeUnreachable => "host bridge 调用失败",
        error.HostBridgeRejected => "host bridge 拒绝请求",
        error.HostBridgeInvalidResponse => "host bridge 响应格式错误",
        error.HostBridgeMissingToken => "host bridge 响应缺少 token",
        error.OutOfMemory => "OutOfMemory",
    };
}

const FanLoginBody = struct {
    account_id: i64,
    openid: []const u8,
};

/// POST /api/v1/apps/{slug}/bridge/member.fan.login → 解析 `{code:0,data:{token}}`。
/// 返回的 token 由 `allocator` 持有。
pub fn fanLogin(
    allocator: std.mem.Allocator,
    io: std.Io,
    base_url: []const u8,
    slug: []const u8,
    token: []const u8,
    account_id: i64,
    openid: []const u8,
) FanLoginError![]const u8 {
    if (base_url.len == 0 or slug.len == 0 or token.len == 0) return error.HostBridgeNotConfigured;

    const url = std.fmt.allocPrint(allocator, "{s}/api/v1/apps/{s}/bridge/member.fan.login", .{ std.mem.trimEnd(u8, base_url, "/"), slug }) catch return error.OutOfMemory;
    const body = std.json.Stringify.valueAlloc(allocator, FanLoginBody{ .account_id = account_id, .openid = openid }, .{}) catch return error.OutOfMemory;
    const auth_hdr = std.fmt.allocPrint(allocator, "Bearer {s}", .{token}) catch return error.OutOfMemory;

    var client = zmodu.http.HttpClient.init(allocator, io, 1, 5_000);
    defer client.deinit();
    var req = zmodu.http.HttpClient.HttpRequest.init(allocator, "POST", url);
    defer req.deinit();
    req.setHeader("Authorization", auth_hdr) catch return error.OutOfMemory;
    req.setHeader("Content-Type", "application/json") catch return error.OutOfMemory;
    req.setBody(body) catch return error.OutOfMemory;

    var resp = client.request(req) catch return error.HostBridgeUnreachable;
    defer resp.deinit();
    if (resp.status_code != 200) return error.HostBridgeRejected;

    var parsed = std.json.parseFromSlice(std.json.Value, allocator, resp.body, .{}) catch return error.HostBridgeInvalidResponse;
    defer parsed.deinit();
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return error.HostBridgeInvalidResponse,
    };
    const code = switch (obj.get("code") orelse return error.HostBridgeInvalidResponse) {
        .integer => |n| n,
        else => return error.HostBridgeInvalidResponse,
    };
    if (code != 0) return error.HostBridgeRejected;
    const data = obj.get("data") orelse return error.HostBridgeInvalidResponse;
    const data_obj = switch (data) {
        .object => |o| o,
        else => return error.HostBridgeInvalidResponse,
    };
    const token_val = data_obj.get("token") orelse return error.HostBridgeMissingToken;
    const token_str = switch (token_val) {
        .string => |s| s,
        else => return error.HostBridgeMissingToken,
    };
    if (token_str.len == 0) return error.HostBridgeMissingToken;
    return allocator.dupe(u8, token_str) catch return error.OutOfMemory;
}

test "validHostHeader accepts host:port only" {
    try std.testing.expect(validHostHeader("127.0.0.1:8497"));
    try std.testing.expect(validHostHeader("localhost:3000"));
    try std.testing.expect(validHostHeader("[::1]:8497"));
    try std.testing.expect(!validHostHeader(""));
    try std.testing.expect(!validHostHeader("evil.com/path"));
    try std.testing.expect(!validHostHeader("user@evil.com"));
    try std.testing.expect(!validHostHeader("evil.com x"));
}

test "resolveBaseUrl prefers the injected host base and validates the header" {
    const a = std.testing.allocator;
    try std.testing.expectEqualStrings("http://127.0.0.1:1", try resolveBaseUrl(a, "http://127.0.0.1:1", "ignored:2"));
    const made = try resolveBaseUrl(a, "", "127.0.0.1:8497");
    defer a.free(made);
    try std.testing.expectEqualStrings("http://127.0.0.1:8497", made);
    try std.testing.expectError(error.HostBridgeNotConfigured, resolveBaseUrl(a, "", null));
    try std.testing.expectError(error.HostBridgeInvalidHost, resolveBaseUrl(a, "", "bad/host"));
}
