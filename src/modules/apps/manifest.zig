//! App manifest —— 类型化 + 校验 + 归一化。
//!
//! 登记 App 时 manifest 字段是一段 JSON（原样存档）；这里把它解析成有类型的
//! Manifest 并做结构校验，坏 manifest 在 register 时就 400，而不是等到
//! 渲染菜单 / 起 sidecar 时才炸。未知字段忽略（向前兼容）。
//!
//! 多 module（manifest.modules[]，App 内能力单元）：此时顶层 menus / settings /
//! events / permissions 必须为空（混写 → 400）。parse 会把 modules 展平成顶层
//! 扁平视图，供现有代码照旧读：
//!   - menus：合并 + 每个 menu.module 填上归属；menu.permission 若是相对动作名
//!     （不含 ':'）→ 展开成 {slug}:{module}:{action}，含 ':' 的当作绝对码；
//!   - permissions：{slug}:{module}:{action}（action 来自 module.permissions）；
//!   - settings / events：合并。
//! 没有 modules 的老 manifest 原样通过（隐式单 module，不做 module gate）。

const std = @import("std");

pub const Menu = struct {
    group: []const u8 = "应用",
    subgroup: []const u8 = "",
    label: []const u8,
    href: []const u8,
    permission: []const u8 = "",
    order: u16 = 500,
    /// 归一化时填入：菜单归属的 app module（legacy manifest 为空）。
    module: []const u8 = "",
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

/// App 内的一个能力单元（manifest.modules[] 的元素）。
pub const Module = struct {
    name: []const u8,
    title: []const u8 = "",
    menus: []const Menu = &.{},
    /// 相对动作名（如 "read" / "write"，不含 ':'）→ 归一化成 {slug}:{module}:{action}。
    permissions: []const []const u8 = &.{},
    settings: []const Setting = &.{},
    events: []const []const u8 = &.{},
    webview_url: []const u8 = "",
    /// 依赖的其它 module 名（必须在 modules 里，且不能成环）。
    depends_on: []const []const u8 = &.{},
    /// 访问模型：tenant（默认，租户 JWT + apps:use）| user（登录即可）| public（C 端匿名，仍需订阅）。
    access: []const u8 = "tenant",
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
    modules: []const Module = &.{},
    /// 安装后若没有有效订阅 → 自动按此 plan 开通（plan 不存在则建 0 元 / days=0 的免费永久 plan）。
    default_plan: []const u8 = "",
    /// 过渡期旧路径别名前缀（如 "/api/v1/shop"）：<prefix>/<rest> 等价于 /x/<module>/<rest>。
    legacy_prefix: []const u8 = "",
    /// G2 App Bridge 能力白名单：sidecar 只能调用声明过的 capability（未声明 → 403）。
    bridge: []const []const u8 = &.{},
};

pub const ManifestError = error{ InvalidManifest, OutOfMemory };

/// 解析 + 校验 + 归一化（slug 参与 {slug}:{module}:{action} 权限码派生）。
/// 返回 std.json.Parsed(Manifest)——调用方 defer deinit。
pub fn parse(allocator: std.mem.Allocator, json_text: []const u8, slug: []const u8) ManifestError!std.json.Parsed(Manifest) {
    var text = json_text;
    if (std.mem.trim(u8, text, " \t\n\r").len == 0) text = "{}";
    var parsed = std.json.parseFromSlice(Manifest, allocator, text, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidManifest,
    };
    errdefer parsed.deinit();
    try validate(parsed.value);
    try normalize(&parsed, slug);
    return parsed;
}

fn validModuleName(name: []const u8) bool {
    if (name.len == 0 or name.len > 32) return false;
    if (!(name[0] >= 'a' and name[0] <= 'z')) return false;
    for (name[1..]) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '-' or c == '_';
        if (!ok) return false;
    }
    return true;
}

fn validateMenus(menus: []const Menu) ManifestError!void {
    for (menus) |menu| {
        if (std.mem.trim(u8, menu.label, " \t").len == 0) return error.InvalidManifest;
        if (menu.href.len == 0 or menu.href[0] != '/') return error.InvalidManifest;
    }
}

fn validateSettings(settings: []const Setting) ManifestError!void {
    for (settings) |s| {
        if (std.mem.trim(u8, s.key, " \t").len == 0) return error.InvalidManifest;
    }
}

fn validateEvents(events: []const []const u8) ManifestError!void {
    for (events) |e| {
        if (std.mem.trim(u8, e, " \t").len == 0) return error.InvalidManifest;
    }
}

/// G2 bridge capability token：^[a-z][a-z0-9_.-]{0,63}$。
pub fn validBridgeCapability(token: []const u8) bool {
    if (token.len == 0 or token.len > 64) return false;
    if (!(token[0] >= 'a' and token[0] <= 'z')) return false;
    for (token[1..]) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '_' or c == '.' or c == '-';
        if (!ok) return false;
    }
    return true;
}

fn validateBridge(bridge: []const []const u8) ManifestError!void {
    if (bridge.len > 32) return error.InvalidManifest;
    for (bridge, 0..) |cap, i| {
        if (!validBridgeCapability(cap)) return error.InvalidManifest;
        for (bridge[0..i]) |prev| {
            if (std.mem.eql(u8, prev, cap)) return error.InvalidManifest;
        }
    }
}

pub fn validate(m: Manifest) ManifestError!void {
    if (m.webview_url.len > 0) {
        if (!std.mem.startsWith(u8, m.webview_url, "http://") and !std.mem.startsWith(u8, m.webview_url, "https://")) return error.InvalidManifest;
    }
    if (m.default_plan.len > 64) return error.InvalidManifest;
    if (m.legacy_prefix.len > 0) {
        if (m.legacy_prefix.len > 128 or m.legacy_prefix[0] != '/' or m.legacy_prefix[m.legacy_prefix.len - 1] == '/') return error.InvalidManifest;
    }
    for (m.permissions) |code| {
        const t = std.mem.trim(u8, code, " \t");
        if (t.len == 0 or std.mem.indexOfScalar(u8, t, ':') == null) return error.InvalidManifest;
    }
    try validateMenus(m.menus);
    try validateSettings(m.settings);
    try validateEvents(m.events);
    try validateBridge(m.bridge);
    if (m.server) |srv| {
        if (srv.health.len == 0 or srv.health[0] != '/') return error.InvalidManifest;
    }

    if (m.modules.len > 0) {
        // 顶层扁平字段与 modules 只能二选一。
        if (m.menus.len > 0 or m.settings.len > 0 or m.events.len > 0 or m.permissions.len > 0) return error.InvalidManifest;
        if (m.modules.len > 32) return error.InvalidManifest;
        for (m.modules, 0..) |mod, i| {
            if (!validModuleName(mod.name)) return error.InvalidManifest;
            for (m.modules[0..i]) |prev| {
                if (std.mem.eql(u8, prev.name, mod.name)) return error.InvalidManifest;
            }
            if (std.mem.trim(u8, mod.title, " \t").len == 0) return error.InvalidManifest;
            if (!std.mem.eql(u8, mod.access, "tenant") and !std.mem.eql(u8, mod.access, "user") and !std.mem.eql(u8, mod.access, "public")) return error.InvalidManifest;
            try validateMenus(mod.menus);
            try validateSettings(mod.settings);
            try validateEvents(mod.events);
            for (mod.permissions) |action| {
                const t = std.mem.trim(u8, action, " \t");
                if (t.len == 0 or std.mem.indexOfScalar(u8, t, ':') != null) return error.InvalidManifest;
            }
            if (mod.webview_url.len > 0) {
                if (!std.mem.startsWith(u8, mod.webview_url, "http://") and !std.mem.startsWith(u8, mod.webview_url, "https://")) return error.InvalidManifest;
            }
            for (mod.depends_on) |dep| {
                if (std.mem.eql(u8, dep, mod.name)) return error.InvalidManifest;
                var dep_found = false;
                for (m.modules) |other| {
                    if (std.mem.eql(u8, other.name, dep)) {
                        dep_found = true;
                        break;
                    }
                }
                if (!dep_found) return error.InvalidManifest;
            }
        }
        if (hasDependencyCycle(m)) return error.InvalidManifest;
    }
}

fn hasDependencyCycle(m: Manifest) bool {
    for (m.modules, 0..) |mod, idx| {
        var path: [32][]const u8 = undefined;
        path[0] = mod.name;
        if (depDfs(m, idx, &path, 0)) return true;
    }
    return false;
}

fn depDfs(m: Manifest, idx: usize, path: *[32][]const u8, depth: usize) bool {
    if (depth >= 31) return true;
    for (m.modules[idx].depends_on) |dep| {
        for (path[0 .. depth + 1]) |p| {
            if (std.mem.eql(u8, p, dep)) return true;
        }
        for (m.modules, 0..) |other, oi| {
            if (std.mem.eql(u8, other.name, dep)) {
                path[depth + 1] = dep;
                if (depDfs(m, oi, path, depth + 1)) return true;
                break;
            }
        }
    }
    return false;
}

/// modules → 扁平视图（原地写入 parsed.value；数组分配在 parsed.arena）。
fn normalize(parsed: *std.json.Parsed(Manifest), slug: []const u8) ManifestError!void {
    const m = parsed.value;
    if (m.modules.len == 0) return;
    const aa = parsed.arena.allocator();

    var menus = std.ArrayList(Menu).empty;
    var settings = std.ArrayList(Setting).empty;
    var events = std.ArrayList([]const u8).empty;
    var perms = std.ArrayList([]const u8).empty;

    for (m.modules) |mod| {
        for (mod.menus) |menu| {
            var nm = menu;
            nm.module = mod.name;
            if (menu.permission.len > 0 and std.mem.indexOfScalar(u8, menu.permission, ':') == null) {
                nm.permission = std.fmt.allocPrint(aa, "{s}:{s}:{s}", .{ slug, mod.name, menu.permission }) catch return error.OutOfMemory;
            }
            menus.append(aa, nm) catch return error.OutOfMemory;
        }
        settings.appendSlice(aa, mod.settings) catch return error.OutOfMemory;
        events.appendSlice(aa, mod.events) catch return error.OutOfMemory;
        for (mod.permissions) |action| {
            const code = std.fmt.allocPrint(aa, "{s}:{s}:{s}", .{ slug, mod.name, action }) catch return error.OutOfMemory;
            perms.append(aa, code) catch return error.OutOfMemory;
        }
    }
    parsed.value.menus = menus.toOwnedSlice(aa) catch return error.OutOfMemory;
    parsed.value.settings = settings.toOwnedSlice(aa) catch return error.OutOfMemory;
    parsed.value.events = events.toOwnedSlice(aa) catch return error.OutOfMemory;
    parsed.value.permissions = perms.toOwnedSlice(aa) catch return error.OutOfMemory;

    // 顶层 webview_url 没写时，用第一个声明了 webview_url 的 module（旧客户端只传 slug 也能拿到入口）。
    if (parsed.value.webview_url.len == 0) {
        for (m.modules) |mod| {
            if (mod.webview_url.len > 0) {
                parsed.value.webview_url = mod.webview_url;
                break;
            }
        }
    }
}
