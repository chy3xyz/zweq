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
};
