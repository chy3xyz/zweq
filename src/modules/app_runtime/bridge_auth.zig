//! App Bridge 认证辅助（自 bridge.zig 拆出；函数体逐字未改）：HMAC 四头签名 /
//! 安装 token 的构建-解析-校验 / 时间窗 / manifest.bridge 能力判定。
//!
//!   X-Zweq-App-Slug / X-Zweq-Tenant / X-Zweq-Ts / X-Zweq-Signature
//!   signature = hex(HMAC-SHA256(app.secret, "{METHOD}\n{path}\n{ts}\n{tenant}"))
//!
//!   Authorization: Bearer zqt.<tenant_id>.<slug>.<hex>
//!   hex = hex(HMAC-SHA256(app.secret, "zqt\n<tenant_id>\n<slug>"))

const std = @import("std");

pub const MAX_SKEW_SECONDS: i64 = 300;

/// 规范签名原文：METHOD\npath\nts\ntenant（message 即此 4 段用 \n 连接）。
pub fn mac(secret: []const u8, method: []const u8, path: []const u8, ts: []const u8, tenant: []const u8) [32]u8 {
    var h = std.crypto.auth.hmac.sha2.HmacSha256.init(secret);
    h.update(method);
    h.update("\n");
    h.update(path);
    h.update("\n");
    h.update(ts);
    h.update("\n");
    h.update(tenant);
    var out: [32]u8 = undefined;
    h.final(&out);
    return out;
}

pub fn signHex(secret: []const u8, method: []const u8, path: []const u8, ts: []const u8, tenant: []const u8) [64]u8 {
    return std.fmt.bytesToHex(mac(secret, method, path, ts, tenant), .lower);
}

/// 常量时间比较（先解 hex 再逐字节比较）；secret 为空一律失败。
pub fn verifySignature(secret: []const u8, method: []const u8, path: []const u8, ts: []const u8, tenant: []const u8, signature_hex: []const u8) bool {
    if (secret.len == 0 or signature_hex.len != 64) return false;
    var given: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&given, signature_hex) catch return false;
    return std.crypto.timing_safe.eql([32]u8, mac(secret, method, path, ts, tenant), given);
}

/// 安装 token 前缀：`zqt.<tenant_id>.<slug>.<hex>`。
pub const INSTALL_TOKEN_PREFIX = "zqt.";

/// 安装 token 的签名原文：`zqt\n<tenant_id>\n<slug>`（tenant_id 十进制）。
pub fn installTokenMac(secret: []const u8, tenant_id: i64, slug: []const u8) [32]u8 {
    var tbuf: [24]u8 = undefined;
    const tenant_text = std.fmt.bufPrint(&tbuf, "{d}", .{tenant_id}) catch unreachable;
    var h = std.crypto.auth.hmac.sha2.HmacSha256.init(secret);
    h.update("zqt\n");
    h.update(tenant_text);
    h.update("\n");
    h.update(slug);
    var out: [32]u8 = undefined;
    h.final(&out);
    return out;
}

/// 确定性、无过期：`zqt.<tenant_id>.<slug>.<hex>`，
/// hex = hex(HMAC-SHA256(app.secret, "zqt\n<tenant_id>\n<slug>"))。
/// 改 secret / 卸载 App（删行）后旧 token 自然验不过。
pub fn buildInstallToken(allocator: std.mem.Allocator, secret: []const u8, tenant_id: i64, slug: []const u8) ![]u8 {
    var tbuf: [24]u8 = undefined;
    const tenant_text = std.fmt.bufPrint(&tbuf, "{d}", .{tenant_id}) catch return error.InvalidInstallToken;
    const hex = std.fmt.bytesToHex(installTokenMac(secret, tenant_id, slug), .lower);
    return std.fmt.allocPrint(allocator, "{s}{s}.{s}.{s}", .{ INSTALL_TOKEN_PREFIX, tenant_text, slug, &hex });
}

pub const InstallToken = struct {
    tenant_id: i64,
    slug: []const u8,
    mac_hex: []const u8,
};

/// 拆 `zqt.<tenant_id>.<slug>.<hex>`（hex 用 lastIndexOf 切，slug 含 '.' 也不歧义）。
/// tenant_id 只认规范十进制（"01" 不接受）；hex 必须 64 位十六进制。
pub fn parseInstallToken(token: []const u8) ?InstallToken {
    if (!std.mem.startsWith(u8, token, INSTALL_TOKEN_PREFIX)) return null;
    const rest = token[INSTALL_TOKEN_PREFIX.len..];
    const first_dot = std.mem.indexOfScalar(u8, rest, '.') orelse return null;
    const tenant_text = rest[0..first_dot];
    if (tenant_text.len == 0 or tenant_text.len > 20) return null;
    const after_tenant = rest[first_dot + 1 ..];
    const last_dot = std.mem.lastIndexOfScalar(u8, after_tenant, '.') orelse return null;
    const slug = after_tenant[0..last_dot];
    const mac_hex = after_tenant[last_dot + 1 ..];
    if (slug.len == 0 or slug.len > 128 or mac_hex.len != 64) return null;
    for (mac_hex) |c| {
        if (!std.ascii.isHex(c)) return null;
    }
    const tenant_id = std.fmt.parseInt(i64, tenant_text, 10) catch return null;
    if (tenant_id < 0) return null;
    var tbuf: [24]u8 = undefined;
    const canon = std.fmt.bufPrint(&tbuf, "{d}", .{tenant_id}) catch return null;
    if (!std.mem.eql(u8, canon, tenant_text)) return null;
    return .{ .tenant_id = tenant_id, .slug = slug, .mac_hex = mac_hex };
}

/// 用 app.secret 重算并常量时间比较 hex；slug 必须等于请求路径里的 slug；secret 空一律失败。
pub fn verifyInstallToken(secret: []const u8, token: []const u8, slug: []const u8) bool {
    if (secret.len == 0) return false;
    const parsed = parseInstallToken(token) orelse return false;
    if (!std.mem.eql(u8, parsed.slug, slug)) return false;
    var given: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&given, parsed.mac_hex) catch return false;
    return std.crypto.timing_safe.eql([32]u8, installTokenMac(secret, parsed.tenant_id, parsed.slug), given);
}

/// 从 Authorization 头里取安装 token：`Bearer zqt....`（scheme 大小写不敏感）。
/// 不是 zqt. 前缀的 Bearer 返回 null —— 那是别的凭据（如管理端 JWT），照旧走 HMAC 头。
pub fn bearerInstallToken(header: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, header, " \t");
    const scheme = "bearer ";
    if (trimmed.len <= scheme.len) return null;
    if (!std.ascii.eqlIgnoreCase(trimmed[0..scheme.len], scheme)) return null;
    const token = std.mem.trim(u8, trimmed[scheme.len..], " \t");
    if (!std.mem.startsWith(u8, token, INSTALL_TOKEN_PREFIX)) return null;
    return token;
}

/// ts 必须是整数（秒），与 now 的差在 ±MAX_SKEW_SECONDS 内。
pub fn timestampFresh(now: i64, ts_text: []const u8) bool {
    if (ts_text.len == 0 or ts_text.len > 20) return false;
    const ts = std.fmt.parseInt(i64, ts_text, 10) catch return false;
    const diff = @as(i128, now) - @as(i128, ts);
    return diff >= -MAX_SKEW_SECONDS and diff <= MAX_SKEW_SECONDS;
}

pub fn hasCapability(bridge: []const []const u8, capability: []const u8) bool {
    for (bridge) |c| {
        if (std.mem.eql(u8, c, capability)) return true;
    }
    return false;
}
