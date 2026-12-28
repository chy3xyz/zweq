//! 用户凭证版本 + 名字的短 TTL 进程内缓存（per user_id）。
//!
//! 背景：每个已认证请求 `tokenVersionGuard` 都要 `getUserById(uid)` 校验 JWT 的 `ver`
//! claim（PG 下是一次 DB round-trip，占 /api/v1/users 3 条 SQL 中的 1 条）。
//! 同进程内 5s TTL 缓存 token_version + name：命中 0 SQL。
//!
//! 正确性：
//! - 改密 / 踢下线（`UserStore.bumpTokenVersion`）与改名（`updateProfile`）/ 删号
//!   （`deleteUser`）在同进程内同步 `invalidate(uid)` → 旧 JWT 立即失效、名字立即更新。
//! - 多实例部署：别的实例改了 token_version 后，本实例最多 5s 内仍接受旧 token
//!   （与 permission_cache 的 5s TTL 同一口径）；如需严格立即失效可 `disable()`。
//! - 仅在 wiring 调 `enable(io)` 后生效；单测默认不启用 → 行为不变。

const std = @import("std");
const zigmodu = @import("zmodu");

pub const ttl_ms: i64 = 5_000;
const max_entries: usize = 4096;

pub const Entry = struct {
    token_version: i64,
    name: []u8,
    expires_ms: i64,
};

const Cache = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    entries: std.AutoHashMapUnmanaged(i64, Entry) = .empty,
};

var g_cache: ?*Cache = null;

pub fn enable(io: std.Io) void {
    if (g_cache != null) return;
    // `ZWEQ_USER_CACHE=0/false/off` 关闭（测试/压测/多实例严格吊销场景）。
    if (std.c.getenv("ZWEQ_USER_CACHE")) |raw| {
        const v = std.mem.span(raw);
        if (std.mem.eql(u8, v, "0") or std.mem.eql(u8, v, "false") or std.mem.eql(u8, v, "off") or std.mem.eql(u8, v, "no")) return;
    }
    const c = std.heap.c_allocator.create(Cache) catch return;
    c.* = .{ .io = io };
    g_cache = c;
}

pub fn disable() void {
    const c = g_cache orelse return;
    c.mutex.lockUncancelable(c.io);
    clearLocked(c);
    c.mutex.unlock(c.io);
    g_cache = null;
    std.heap.c_allocator.destroy(c);
}

/// 丢弃某个用户的缓存（改密 / 踢下线 / 改名 / 删号后调用）。
pub fn invalidate(user_id: i64) void {
    const c = g_cache orelse return;
    c.mutex.lockUncancelable(c.io);
    defer c.mutex.unlock(c.io);
    if (c.entries.fetchRemove(user_id)) |kv| std.heap.c_allocator.free(kv.value.name);
}

fn clearLocked(c: *Cache) void {
    var it = c.entries.valueIterator();
    while (it.next()) |e| std.heap.c_allocator.free(e.name);
    c.entries.clearRetainingCapacity();
}

pub const Lookup = struct { token_version: i64, name: []u8 };

/// 命中返回 owned 副本（caller 用 allocator 释放 name），miss 返回 null。
pub fn get(allocator: std.mem.Allocator, user_id: i64) ?Lookup {
    const c = g_cache orelse return null;
    c.mutex.lockUncancelable(c.io);
    defer c.mutex.unlock(c.io);
    const e = c.entries.get(user_id) orelse return null;
    if (e.expires_ms <= zigmodu.time.monotonicNowMilliseconds()) return null;
    const name_copy = allocator.dupe(u8, e.name) catch return null;
    return .{ .token_version = e.token_version, .name = name_copy };
}

pub fn put(user_id: i64, token_version: i64, name: []const u8) void {
    const c = g_cache orelse return;
    if (c.entries.count() >= max_entries and !c.entries.contains(user_id)) return;
    const copy = std.heap.c_allocator.dupe(u8, name) catch return;
    c.mutex.lockUncancelable(c.io);
    defer c.mutex.unlock(c.io);
    const expires = zigmodu.time.monotonicNowMilliseconds() + ttl_ms;
    if (c.entries.getPtr(user_id)) |e| {
        std.heap.c_allocator.free(e.name);
        e.* = .{ .token_version = token_version, .name = copy, .expires_ms = expires };
        return;
    }
    c.entries.put(std.heap.c_allocator, user_id, .{ .token_version = token_version, .name = copy, .expires_ms = expires }) catch {
        std.heap.c_allocator.free(copy);
        return;
    };
}

pub fn count() usize {
    const c = g_cache orelse return 0;
    c.mutex.lockUncancelable(c.io);
    defer c.mutex.unlock(c.io);
    return c.entries.count();
}

test "user cache: miss, put, hit, invalidate" {
    const allocator = std.testing.allocator;
    enable(std.testing.io);
    defer disable();
    try std.testing.expect(get(allocator, 7) == null);
    put(7, 3, "alice");
    const hit = get(allocator, 7) orelse return error.TestUnexpectedResult;
    defer allocator.free(hit.name);
    try std.testing.expectEqual(@as(i64, 3), hit.token_version);
    try std.testing.expectEqualStrings("alice", hit.name);
    invalidate(7);
    try std.testing.expect(get(allocator, 7) == null);
}
