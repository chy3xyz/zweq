//! Process-wide configuration shared by the HTTP handlers.
//! Populated once from argv / env in main.zig and passed by pointer to each
//! module's API state (no globals for normal request handling).

const std = @import("std");

pub const Shared = struct {
    io: std.Io,
    /// ZWEQ_APP_DB — path to the app-private sqlite file ("" when not injected).
    db_path: []const u8,
    /// ZWEQ_APP_SECRET override, else the manifest default.
    secret: []const u8,
    /// ZWEQ_APP_TOKEN — 宿主 supervisor 注入的安装 token（zqt.*）。
    app_token: []const u8 = "",
    /// ZWEQ_APP_SLUG — 宿主注入的 App slug（默认 shop）。
    slug: []const u8 = "shop",
    /// ZWEQ_APP_HOST_BASE — supervisor 注入的宿主 HTTP 入口（可选；没有则用 X-Zweq-Host）。
    host_base: []const u8 = "",
};
