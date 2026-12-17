//! App sidecar 进程托管：按 manifest.server.cmd 起 sidecar，崩了自动重拉。
//!
//! 每个 App 一个线程：spawn → child.wait → 退出且未要求停 → 等 3s → 再 spawn。
//! 主线程通过 Supervisor.start/stop/status 控制；停机时 stopAll（SIGTERM + join）。
//!
//! 为什么是线程不是 tick：Zig 0.17 给了 Child 阻塞 wait(io)（没有非阻塞
//! waitpid 包装），一个 App 一条线程最直白；数量是「装了 sidecar 的 App 数」，
//! 不是请求数。

const std = @import("std");
const zigmodu = @import("zmodu");
const manifest_mod = @import("manifest.zig");

pub const Supervisor = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    entries: std.ArrayList(*Entry) = .empty,
    mutex: std.Io.Mutex = .init,
    stopping: std.atomic.Value(bool) = .init(false),

    pub const Entry = struct {
        sup: *Supervisor,
        slug: []u8,
        cmd: []u8,
        argv: [][]const u8,
        pid: std.atomic.Value(i32) = .init(0),
        restarts: std.atomic.Value(u32) = .init(0),
        stop: std.atomic.Value(bool) = .init(false),
        thread: ?std.Thread = null,
    };

    pub const Status = struct {
        running: bool,
        pid: i32,
        restarts: u32,
        cmd: []const u8,
    };

    pub fn init(allocator: std.mem.Allocator, io: std.Io) Supervisor {
        return .{ .allocator = allocator, .io = io };
    }

    pub fn deinit(self: *Supervisor) void {
        self.stopAll();
        self.entries.deinit(self.allocator);
        self.* = undefined;
    }

    fn findLocked(self: *Supervisor, slug: []const u8) ?*Entry {
        for (self.entries.items) |e| {
            if (std.mem.eql(u8, e.slug, slug)) return e;
        }
        return null;
    }

    /// 启动一个 App 的 sidecar。已在跑 → 直接返回；manifest 无 server.cmd → NoServerCmd。
    pub fn start(self: *Supervisor, slug: []const u8, manifest_json: []const u8) !void {
        if (self.stopping.load(.monotonic)) return error.ShuttingDown;

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.findLocked(slug) != null) return;

        var parsed = manifest_mod.parse(self.allocator, manifest_json) catch return error.InvalidManifest;
        defer parsed.deinit();
        const srv = parsed.value.server orelse return error.NoServerCmd;
        if (std.mem.trim(u8, srv.cmd, " \t").len == 0) return error.NoServerCmd;

        const cmd_copy = try self.allocator.dupe(u8, std.mem.trim(u8, srv.cmd, " \t"));
        errdefer self.allocator.free(cmd_copy);

        var toks = std.ArrayList([]const u8).empty;
        defer toks.deinit(self.allocator);
        var it = std.mem.tokenizeScalar(u8, cmd_copy, ' ');
        while (it.next()) |t| try toks.append(self.allocator, t);
        if (toks.items.len == 0) return error.NoServerCmd;
        const argv = try self.allocator.dupe([]const u8, toks.items);
        errdefer self.allocator.free(argv);

        const entry = try self.allocator.create(Entry);
        errdefer self.allocator.destroy(entry);
        entry.* = .{
            .sup = self,
            .slug = try self.allocator.dupe(u8, slug),
            .cmd = cmd_copy,
            .argv = argv,
            .thread = null,
        };

        entry.thread = std.Thread.spawn(.{}, threadMain, .{entry}) catch |err| {
            self.allocator.free(entry.slug);
            self.allocator.destroy(entry);
            return err;
        };
        try self.entries.append(self.allocator, entry);
        std.log.info("[apps] supervisor 启动 sidecar slug={s}", .{slug});
    }

    /// 停止一个 App 的 sidecar（SIGTERM → 等线程 join）并摘掉 entry。
    /// 不在跑 → no-op。摘 entry 是为了 stop 之后还能再 start（否则 start 见
    /// 已有 entry 会直接 return）。
    pub fn stop(self: *Supervisor, slug: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        var idx: ?usize = null;
        for (self.entries.items, 0..) |e, i| {
            if (std.mem.eql(u8, e.slug, slug)) {
                idx = i;
                break;
            }
        }
        if (idx) |i| {
            const e = self.entries.orderedRemove(i);
            self.mutex.unlock(self.io);
            self.stopAndFree(e);
        } else {
            self.mutex.unlock(self.io);
        }
    }

    fn stopEntry(_: *Supervisor, e: *Entry) void {
        e.stop.store(true, .monotonic);
        const pid = e.pid.load(.monotonic);
        if (pid > 0) std.posix.kill(@intCast(pid), std.posix.SIG.TERM) catch {};
        if (e.thread) |t| t.join();
        e.thread = null;
    }

    fn stopAndFree(self: *Supervisor, e: *Entry) void {
        self.stopEntry(e);
        self.allocator.free(e.slug);
        self.allocator.free(e.cmd);
        self.allocator.free(e.argv);
        self.allocator.destroy(e);
    }

    pub fn stopAll(self: *Supervisor) void {
        self.stopping.store(true, .monotonic);
        for (self.entries.items) |e| self.stopAndFree(e);
        self.entries.clearRetainingCapacity();
    }

    pub fn isRunning(self: *Supervisor, slug: []const u8) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const e = self.findLocked(slug) orelse return false;
        return e.pid.load(.monotonic) > 0;
    }

    /// 状态快照（无 entry → running=false, pid=0, restarts=0）。
    pub fn status(self: *Supervisor, slug: []const u8, buf: []u8) Status {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.findLocked(slug)) |e| {
            return .{
                .running = e.pid.load(.monotonic) > 0,
                .pid = e.pid.load(.monotonic),
                .restarts = e.restarts.load(.monotonic),
                .cmd = std.fmt.bufPrint(buf, "{s}", .{e.cmd}) catch "",
            };
        }
        return .{ .running = false, .pid = 0, .restarts = 0, .cmd = "" };
    }
};

fn threadMain(entry: *Supervisor.Entry) void {
    const sup = entry.sup;
    while (true) {
        if (entry.stop.load(.monotonic) or sup.stopping.load(.monotonic)) break;
        var child = std.process.spawn(sup.io, .{ .argv = entry.argv }) catch |err| {
            std.log.err("[apps] sidecar spawn 失败 slug={s} err={s} → 1s 后重试", .{ entry.slug, @errorName(err) });
            std.Io.sleep(sup.io, std.Io.Duration.fromMilliseconds(1_000), .real) catch {};
            continue;
        };
        const pid: i32 = if (child.id) |id| @intCast(id) else 0;
        entry.pid.store(pid, .monotonic);
        std.log.info("[apps] sidecar pid={d} slug={s}", .{ pid, entry.slug });

        const term = child.wait(sup.io) catch |err| blk: {
            std.log.err("[apps] sidecar wait 失败 slug={s} err={s}", .{ entry.slug, @errorName(err) });
            break :blk std.process.Child.Term{ .unknown = 0 };
        };
        entry.pid.store(0, .monotonic);
        if (entry.stop.load(.monotonic) or sup.stopping.load(.monotonic)) break;

        const n = entry.restarts.fetchAdd(1, .monotonic) + 1;
        std.log.warn("[apps] sidecar 退出 slug={s} term={s} → 3s 后重启（第 {d} 次）", .{ entry.slug, @tagName(term), n });
        std.Io.sleep(sup.io, std.Io.Duration.fromMilliseconds(3_000), .real) catch {};
    }
    std.log.info("[apps] sidecar 线程结束 slug={s}", .{entry.slug});
}
