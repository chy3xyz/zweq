//! App manifest —— 类型化 + 校验。
//!
//! 登记 App 时 manifest 字段是一段 JSON（原样存档）；这里把它解析成有类型的
//! Manifest 并做结构校验，坏 manifest 在 register 时就 400，而不是等到
//! 渲染菜单 / 起 sidecar 时才炸。未知字段忽略（向前兼容）。

const std = @import("std");

pub const Menu = struct {
    group: []const u8 = "应用",
    subgroup: []const u8 = "",
    label: []const u8,
    href: []const u8,
    permission: []const u8 = "",
    order: u16 = 500,
};

pub const Setting = struct {
    key: []const u8,
    label: []const u8 = "",
    type: []const u8 = "string",
};

pub const Server = struct {
    cmd: []const u8 = "",
    health: []const u8 = "/healthz",
};

pub const Manifest = struct {
    description: []const u8 = "",
    /// H5 page url for the miniapp web-view container. Empty = not supported.
    webview_url: []const u8 = "",
    permissions: []const []const u8 = &.{},
    menus: []const Menu = &.{},
    settings: []const Setting = &.{},
    events: []const []const u8 = &.{},
    server: ?Server = null,
};

pub const ManifestError = error{ InvalidManifest, OutOfMemory };

/// 解析 + 校验。返回 std.json.Parsed(Manifest)——调用方 defer deinit。
pub fn parse(allocator: std.mem.Allocator, json_text: []const u8) ManifestError!std.json.Parsed(Manifest) {
    var text = json_text;
    if (std.mem.trim(u8, text, " \t\n\r").len == 0) text = "{}";
    var parsed = std.json.parseFromSlice(Manifest, allocator, text, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidManifest,
    };
    errdefer parsed.deinit();
    try validate(parsed.value);
    return parsed;
}

pub fn validate(m: Manifest) ManifestError!void {
    if (m.webview_url.len > 0) {
        if (!std.mem.startsWith(u8, m.webview_url, "http://") and !std.mem.startsWith(u8, m.webview_url, "https://")) return error.InvalidManifest;
    }
    for (m.permissions) |code| {
        const t = std.mem.trim(u8, code, " \t");
        if (t.len == 0 or std.mem.indexOfScalar(u8, t, ':') == null) return error.InvalidManifest;
    }
    for (m.menus) |menu| {
        if (std.mem.trim(u8, menu.label, " \t").len == 0) return error.InvalidManifest;
        if (menu.href.len == 0 or menu.href[0] != '/') return error.InvalidManifest;
    }
    for (m.settings) |s| {
        if (std.mem.trim(u8, s.key, " \t").len == 0) return error.InvalidManifest;
    }
    for (m.events) |e| {
        if (std.mem.trim(u8, e, " \t").len == 0) return error.InvalidManifest;
    }
    if (m.server) |srv| {
        if (srv.health.len == 0 or srv.health[0] != '/') return error.InvalidManifest;
    }
}
