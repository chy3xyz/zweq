//! 进程内短 TTL 的 RBAC 权限码缓存（per user_id）。
//!
//! jwtAuthFromCatalogWithPermissions 对每个非 public 请求调用一次
//! catalog_permissions.load()；一次 collectPermissionCodes 要查
//! user / user_role / role_permission / permission 数张表。命中缓存后 0 SQL。
//!
//! - 5s TTL；任何 RBAC 写操作（RoleService.* / user.admin 变化）调 invalidate()
//!   立即清空。
//! - 只在 wiring 调 enable(io) 后才生效；单测默认不启用 → 行为不变。
//! - 缓存键是 user_id（collectPermissionCodes 的入参只有 user_id）。

const std = @import("std");
const zigmodu = @import("zmodu");

pub const ttl_ms: i64 = 5_000;
const max_entries: usize = 4096;

const Entry = struct { codes: []u8, expires_ms: i64 };

const Cache = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    entries: std.AutoHashMapUnmanaged(i64, Entry) = .empty,
};

var g_cache: ?*Cache = null;

/// Enable the cache (call once at startup from wiring, after permission init).
pub fn enable(io: std.Io) void {
    if (g_cache != null) return;
    const c = std.heap.c_allocator.create(Cache) catch return;
    c.* = .{ .io = io };
    g_cache = c;
}

/// Disable + free the cache (tests / shutdown).
pub fn disable() void {
    const c = g_cache orelse return;
    c.mutex.lockUncancelable(c.io);
    clearLocked(c);
    c.mutex.unlock(c.io);
    g_cache = null;
    std.heap.c_allocator.destroy(c);
}

/// Drop all cached permission codes. Call after every RBAC mutation.
pub fn invalidate() void {
    const c = g_cache orelse return;
    c.mutex.lockUncancelable(c.io);
    defer c.mutex.unlock(c.io);
    clearLocked(c);
}

fn clearLocked(c: *Cache) void {
    var it = c.entries.valueIterator();
    while (it.next()) |e| std.heap.c_allocator.free(e.codes);
    c.entries.clearRetainingCapacity();
}

/// Return an owned copy (caller frees with "allocator"), or null on miss.
pub fn get(allocator: std.mem.Allocator, user_id: i64) ?[]u8 {
    const c = g_cache orelse return null;
    c.mutex.lockUncancelable(c.io);
    defer c.mutex.unlock(c.io);
    const e = c.entries.get(user_id) orelse return null;
    if (e.expires_ms <= zigmodu.time.monotonicNowMilliseconds()) return null;
    return allocator.dupe(u8, e.codes) catch null;
}

/// Store a copy of the CSV codes for user_id.
pub fn put(user_id: i64, codes: []const u8) void {
    const c = g_cache orelse return;
    const copy = std.heap.c_allocator.dupe(u8, codes) catch return;
    c.mutex.lockUncancelable(c.io);
    defer c.mutex.unlock(c.io);
    const expires = zigmodu.time.monotonicNowMilliseconds() + ttl_ms;
    if (c.entries.getPtr(user_id)) |e| {
        std.heap.c_allocator.free(e.codes);
        e.* = .{ .codes = copy, .expires_ms = expires };
        return;
    }
    if (c.entries.count() >= max_entries) clearLocked(c);
    c.entries.put(std.heap.c_allocator, user_id, .{ .codes = copy, .expires_ms = expires }) catch {
        std.heap.c_allocator.free(copy);
    };
}
