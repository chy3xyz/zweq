//! 出站 URL 白名单校验（OWASP API4 SSRF 基线）——从主仓
//! src/http/url_guard.zig 原样搬来的子集（apps/shop 不 import 主仓）。
//! 接入点：POST /content/admin/webhooks（旧 shop/handlers/content.zig webhookCreate
//! 在 service 校验前先跑 isAcceptableOutboundUrl）。

const std = @import("std");

/// 判断 URL 是否允许作为服务端出站请求目标：
/// scheme 必须 http/https、host 非空、且不是字面回环/内网地址。
///
/// 局限（按字面判断，仅作基线防护）：
/// - 不做 DNS 解析：域名解析到内网 IP（含 DNS rebinding）的情况防不住；
/// - 不识别 IP 的等价写法（十进制/十六进制整数形式、IPv6 映射地址等）；
/// - 完整防护需在出站连接层按解析后的真实 IP 二次拦截（egress 代理/网络策略）。
/// 只校验 URL 形状：scheme 必须 http/https、host 非空（不看是否内网地址）。
/// 给「显式允许本机 sidecar」的场景用（配合开关 ZWEQ_APPS_ALLOW_PRIVATE_BASE_URL）。
pub fn isHttpUrl(url: []const u8) bool {
    return parseHost(url) != null;
}

pub fn isAcceptableOutboundUrl(url: []const u8) bool {
    const host = parseHost(url) orelse return false;
    return !isLiteralPrivateHost(host);
}

/// 解析 authority 里的 host；scheme 不是 http/https 或 host 为空 → null。
fn parseHost(url: []const u8) ?[]const u8 {
    const rest = if (std.ascii.startsWithIgnoreCase(url, "https://"))
        url["https://".len..]
    else if (std.ascii.startsWithIgnoreCase(url, "http://"))
        url["http://".len..]
    else
        return null;

    const authority_end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    var authority = rest[0..authority_end];
    if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| authority = authority[at + 1 ..];

    var host: []const u8 = undefined;
    if (authority.len > 0 and authority[0] == '[') {
        const close = std.mem.indexOfScalar(u8, authority, ']') orelse return null;
        host = authority[0 .. close + 1];
    } else {
        const colon = std.mem.indexOfScalar(u8, authority, ':') orelse authority.len;
        host = authority[0..colon];
    }
    if (host.len == 0) return null;
    return host;
}

/// 字面回环/内网地址判断（不解析、不做 DNS）：
/// localhost、::1 与 [::1]、127. / 10. / 192.168. / 169.254. 前缀、172.16.–172.31. 段。
fn isLiteralPrivateHost(host: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return true;
    if (std.mem.eql(u8, host, "::1") or std.mem.eql(u8, host, "[::1]")) return true;
    if (std.ascii.startsWithIgnoreCase(host, "127.")) return true;
    if (std.ascii.startsWithIgnoreCase(host, "10.")) return true;
    if (std.ascii.startsWithIgnoreCase(host, "192.168.")) return true;
    if (std.ascii.startsWithIgnoreCase(host, "169.254.")) return true;
    // 172.16.0.0 – 172.31.255.255：解析 "172." 后的第一段八位组。
    if (std.ascii.startsWithIgnoreCase(host, "172.")) {
        const second_end = std.mem.indexOfScalarPos(u8, host, 4, '.') orelse return false;
        const second = std.fmt.parseInt(u16, host[4..second_end], 10) catch return false;
        if (second >= 16 and second <= 31) return true;
    }
    return false;
}

test "url_guard: 出站 URL 校验（SSRF 基线）" {
    // 合法：https / http / 带端口。
    try std.testing.expect(isAcceptableOutboundUrl("https://api.openai.com/v1/chat"));
    try std.testing.expect(isAcceptableOutboundUrl("http://example.com/webhook"));
    try std.testing.expect(isAcceptableOutboundUrl("https://api.example.com:8443/hook"));
    // 拒绝：非 http(s) scheme 与空 host。
    try std.testing.expect(!isAcceptableOutboundUrl("ftp://example.com/file"));
    try std.testing.expect(!isAcceptableOutboundUrl("file:///etc/passwd"));
    try std.testing.expect(!isAcceptableOutboundUrl(""));
    try std.testing.expect(!isAcceptableOutboundUrl("http://"));
    try std.testing.expect(!isAcceptableOutboundUrl("https:///path"));
    // 拒绝：字面回环/内网地址。
    try std.testing.expect(!isAcceptableOutboundUrl("http://localhost/hook"));
    try std.testing.expect(!isAcceptableOutboundUrl("http://localhost:9000/hook"));
    try std.testing.expect(!isAcceptableOutboundUrl("http://127.0.0.1/hook"));
    try std.testing.expect(!isAcceptableOutboundUrl("http://10.1.2.3/hook"));
    try std.testing.expect(!isAcceptableOutboundUrl("http://172.16.0.9/hook"));
    try std.testing.expect(!isAcceptableOutboundUrl("http://172.31.255.255/hook"));
    try std.testing.expect(!isAcceptableOutboundUrl("http://192.168.1.4/hook"));
    try std.testing.expect(!isAcceptableOutboundUrl("http://169.254.169.254/latest/meta-data"));
    try std.testing.expect(!isAcceptableOutboundUrl("http://[::1]/hook"));
    try std.testing.expect(!isAcceptableOutboundUrl("http://[::1]:8080/hook"));
    // 边界：172.15 / 172.32 不在私网段，字面判断下放行。
    try std.testing.expect(isAcceptableOutboundUrl("http://172.15.0.1/hook"));
    try std.testing.expect(isAcceptableOutboundUrl("http://172.32.0.1/hook"));
    // isHttpUrl：只校验 http(s) 形状，允许内网/回环。
    try std.testing.expect(isHttpUrl("http://127.0.0.1:9100"));
    try std.testing.expect(isHttpUrl("http://localhost:9100/x"));
    try std.testing.expect(isHttpUrl("https://example.com"));
    try std.testing.expect(!isHttpUrl("ftp://example.com"));
    try std.testing.expect(!isHttpUrl("http://"));
    try std.testing.expect(!isHttpUrl(""));
}
