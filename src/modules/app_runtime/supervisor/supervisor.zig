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
const manifest_mod = @import("../../app_platform/kernel/service.zig");
const bridge = @import("../bridge/bridge.zig");

pub const Supervisor = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    entries: std.ArrayList(*Entry) = .empty,
    mutex: std.Io.Mutex = .init,
    stopping: std.atomic.Value(bool) = .init(false),
    /// sidecar stdout/stderr 日志目录（每次 spawn 追加到 <log_dir>/<slug>.log）。
    log_dir: []const u8 = "logs/apps",
    /// 被手动 stop 的 slug：scheduled 自动拉起（autoStart）跳过，直到显式 start。
    suppressed: std.ArrayList([]u8) = .empty,
    /// 健康探针间隔（毫秒，默认 15s；连续 3 次失败 → 杀 sidecar 重启）。
    health_interval_ms: u32 = 15_000,
    /// App 私有 SQLite 数据目录：spawn 时注入 ZWEQ_APP_DB=<data_dir>/<slug>.db。
    data_dir: []const u8 = "",
    /// 父进程环境（main 传 init.environ_map）：clone 后剥掉 ZWEQ_*（不泄漏宿主 DB/JWT 等）。
    environ: ?*const std.process.Environ.Map = null,
    /// 宿主自身 HTTP 入口（main 填 http://127.0.0.1:<http_port>）：spawn 时注入
    /// ZWEQ_APP_HOST_BASE，sidecar 调宿主 bridge 用（不信任客户端可伪造的 Host 头）。
    host_base_url: []const u8 = "",

    pub const Entry = struct {
        sup: *Supervisor,
        slug: []u8,
        cmd: []u8,
        argv: [][]const u8,
        pid: std.atomic.Value(i32) = .init(0),
        restarts: std.atomic.Value(u32) = .init(0),
        stop: std.atomic.Value(bool) = .init(false),
        thread: ?std.Thread = null,
        /// 健康探针用：{base_url}{health_path}（base_url 空 → 跳过探活）。
        base_url: []u8 = &.{},
        health_path: []u8 = &.{},
        /// 宿主注入给 sidecar 的安装 token（ZWEQ_APP_TOKEN）；spawn 时加入子进程 env。
        install_token: []u8 = &.{},
        monitor: ?std.Thread = null,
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
        for (self.suppressed.items) |s| self.allocator.free(s);
        self.suppressed.deinit(self.allocator);
        self.entries.deinit(self.allocator);
        self.* = undefined;
    }

    /// 解除「手动 stop 抑制」（status 改回 active / 重新注册时让 scheduled 自动拉起）。
    pub fn clearSuppression(self: *Supervisor, slug: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.clearSuppressedLocked(slug);
    }

    fn clearSuppressedLocked(self: *Supervisor, slug: []const u8) void {
        var i: usize = 0;
        while (i < self.suppressed.items.len) {
            if (std.mem.eql(u8, self.suppressed.items[i], slug)) {
                self.allocator.free(self.suppressed.items[i]);
                _ = self.suppressed.swapRemove(i);
            } else {
                i += 1;
            }
        }
    }

    /// 自动拉起（scheduled 领导锁 tick）：被手动 stop 过的 slug 跳过，直到显式 start。
    pub fn autoStart(self: *Supervisor, slug: []const u8, manifest_json: []const u8, base_url: []const u8, tenant_id: i64, secret: []const u8) !void {
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            for (self.suppressed.items) |s| {
                if (std.mem.eql(u8, s, slug)) return;
            }
        }
        return self.start(slug, manifest_json, base_url, tenant_id, secret);
    }

    fn findLocked(self: *Supervisor, slug: []const u8) ?*Entry {
        for (self.entries.items) |e| {
            if (std.mem.eql(u8, e.slug, slug)) return e;
        }
        return null;
    }

    /// 启动一个 App 的 sidecar。已在跑 → 直接返回；manifest 无 server.cmd → NoServerCmd。
    /// tenant_id + secret 用来生成安装 token（ZWEQ_APP_TOKEN，见 bridge.buildInstallToken）。
    pub fn start(self: *Supervisor, slug: []const u8, manifest_json: []const u8, base_url: []const u8, tenant_id: i64, secret: []const u8) !void {
        if (self.stopping.load(.monotonic)) return error.ShuttingDown;

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        // 显式 start：解除之前手动 stop 的抑制。
        self.clearSuppressedLocked(slug);
        if (self.findLocked(slug) != null) return;

        var parsed = manifest_mod.parse(self.allocator, manifest_json, slug) catch return error.InvalidManifest;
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

        const base_copy = try self.allocator.dupe(u8, base_url);
        errdefer self.allocator.free(base_copy);
        const health_path = try self.allocator.dupe(u8, srv.health);
        errdefer self.allocator.free(health_path);

        const install_token = try bridge.buildInstallToken(self.allocator, secret, tenant_id, slug);
        errdefer self.allocator.free(install_token);

        const entry = try self.allocator.create(Entry);
        errdefer self.allocator.destroy(entry);
        entry.* = .{
            .sup = self,
            .slug = try self.allocator.dupe(u8, slug),
            .cmd = cmd_copy,
            .argv = argv,
            .thread = null,
            .base_url = base_copy,
            .health_path = health_path,
            .install_token = install_token,
        };

        entry.thread = std.Thread.spawn(.{}, threadMain, .{entry}) catch |err| {
            self.allocator.free(entry.slug);
            return err;
        };
        entry.monitor = std.Thread.spawn(.{}, monitorMain, .{entry}) catch null;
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
            // 记录手动 stop：scheduled 自动拉起跳过该 slug（直到显式 start）。
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            var exists = false;
            for (self.suppressed.items) |s| {
                if (std.mem.eql(u8, s, slug)) exists = true;
            }
            if (!exists) {
                if (self.allocator.dupe(u8, slug)) |copy| {
                    self.suppressed.append(self.allocator, copy) catch self.allocator.free(copy);
                } else |_| {}
            }
        } else {
            self.mutex.unlock(self.io);
        }
    }

    fn stopEntry(_: *Supervisor, e: *Entry) void {
        e.stop.store(true, .monotonic);
        const pid = e.pid.load(.monotonic);
        // sidecar 以进程组启动（pgid=0 → setpgid(0,0)），kill 负 pid = 杀整组（含子进程）。
        if (pid > 0) {
            std.posix.kill(@intCast(-pid), std.posix.SIG.TERM) catch std.posix.kill(@intCast(pid), std.posix.SIG.TERM) catch {}; // audit: ignore b10 — best-effort 终止进程组，kill 失败（如进程已退出/无权限）忽略，收尾以 join 线程为准
        }
        if (e.thread) |t| t.join();
        e.thread = null;
        if (e.monitor) |t| t.join();
        e.monitor = null;
    }

    fn stopAndFree(self: *Supervisor, e: *Entry) void {
        self.stopEntry(e);
        self.allocator.free(e.slug);
        self.allocator.free(e.cmd);
        self.allocator.free(e.argv);
        if (e.base_url.len > 0) self.allocator.free(e.base_url);
        if (e.health_path.len > 0) self.allocator.free(e.health_path);
        if (e.install_token.len > 0) self.allocator.free(e.install_token);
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
    /// 读 sidecar 日志尾部（最多 max_bytes 字节）。文件不存在 → 空串。
    pub fn readLog(self: *Supervisor, allocator: std.mem.Allocator, slug: []const u8, max_bytes: usize) ![]u8 {
        const path = try std.fmt.allocPrint(allocator, "{s}/{s}.log", .{ self.log_dir, slug });
        defer allocator.free(path);
        var f = std.Io.Dir.cwd().openFile(self.io, path, .{}) catch return allocator.dupe(u8, "");
        defer f.close(self.io);
        const st = f.stat(self.io) catch return allocator.dupe(u8, "");
        const size = st.size;
        const off = if (size > max_bytes) size - max_bytes else 0;
        const want: usize = @intCast(size - off);
        if (want == 0) return allocator.dupe(u8, "");
        const buf = try allocator.alloc(u8, want);
        errdefer allocator.free(buf);
        _ = f.readPositionalAll(self.io, buf, off) catch return allocator.dupe(u8, "");
        return buf;
    }
};

/// 日志超过 limit 就截断（简易轮转；避免 logs/apps/<slug>.log 无限增长）。
fn rotateLogIfLarge(io: std.Io, path: []const u8, limit: u64) void {
    var f = std.Io.Dir.cwd().openFile(io, path, .{}) catch return;
    defer f.close(io);
    const st = f.stat(io) catch return;
    if (st.size > limit) {
        f.setLength(io, 0) catch {}; // audit: ignore b10 — 日志截断失败最多让文件继续增长，不阻断 sidecar 启动
        std.log.info("[apps] sidecar 日志超过 {d} 字节，已截断: {s}", .{ limit, path });
    }
}

fn openAppendFile(path: []const u8) ?std.Io.File {
    const fd = std.posix.openat(std.posix.AT.FDCWD, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true }, 0o644) catch return null;
    return .{ .handle = fd, .flags = .{ .nonblocking = false } };
}

/// 健康探针线程：每 15s GET {base_url}{health_path}；连续 3 次失败 → SIGTERM
/// 杀 sidecar（进程组），由 threadMain 走正常重启路径（带退避）。
fn monitorMain(entry: *Supervisor.Entry) void {
    const sup = entry.sup;
    if (entry.base_url.len == 0) return;
    var fails: u32 = 0;
    while (!entry.stop.load(.monotonic) and !sup.stopping.load(.monotonic)) {
        var slept_ms: u32 = 0;
        while (slept_ms < sup.health_interval_ms) : (slept_ms += 500) {
            if (entry.stop.load(.monotonic) or sup.stopping.load(.monotonic)) return;
            std.Io.sleep(sup.io, std.Io.Duration.fromMilliseconds(500), .real) catch {}; // audit: ignore b10 — sleep 仅可能返回 Canceled，探针循环由 stop/stopping 标志控制
        }
        if (entry.pid.load(.monotonic) <= 0) continue;
        if (probeHealth(sup, entry)) {
            fails = 0;
            continue;
        }
        fails += 1;
        std.log.warn("[apps] sidecar 健康检查失败 ({d}/3) slug={s}", .{ fails, entry.slug });
        if (fails >= 3) {
            fails = 0;
            const pid = entry.pid.load(.monotonic);
            if (pid > 0) {
                std.log.warn("[apps] sidecar 连续 3 次健康检查失败 → SIGTERM 重启 slug={s}", .{entry.slug});
                std.posix.kill(@intCast(-pid), std.posix.SIG.TERM) catch std.posix.kill(@intCast(pid), std.posix.SIG.TERM) catch {}; // audit: ignore b10 — best-effort 终止 sidecar，kill 失败（如进程已退出）由后续探针循环兜底
            }
        }
    }
}

fn probeHealth(sup: *Supervisor, entry: *Supervisor.Entry) bool {
    const url = std.fmt.allocPrint(sup.allocator, "{s}{s}", .{ std.mem.trimEnd(u8, entry.base_url, "/"), entry.health_path }) catch return true;
    defer sup.allocator.free(url);
    var client = zigmodu.http.HttpClient.init(sup.allocator, sup.io, 2, 3_000);
    defer client.deinit();
    var req = zigmodu.http.HttpClient.HttpRequest.init(sup.allocator, "GET", url);
    defer req.deinit();
    var resp = client.request(req) catch return false;
    defer resp.deinit();
    return resp.status_code >= 200 and resp.status_code < 300;
}

fn threadMain(entry: *Supervisor.Entry) void {
    const sup = entry.sup;
    const max_backoff_ms: u64 = 60_000;
    const stable_ms: i64 = 60_000;
    var backoff_ms: u64 = 1_000;
    while (true) {
        if (entry.stop.load(.monotonic) or sup.stopping.load(.monotonic)) break;

        // 日志：stdout/stderr 追加到 <log_dir>/<slug>.log（每次 spawn 重新 open，APPEND）。
        std.Io.Dir.cwd().createDirPath(sup.io, sup.log_dir) catch {}; // audit: ignore b10 — 建日志目录失败时 log_file 置空，子进程退化为继承 stdout/stderr
        const log_path = std.fmt.allocPrint(sup.allocator, "{s}/{s}.log", .{ sup.log_dir, entry.slug }) catch null;
        var log_file: ?std.Io.File = null;
        if (log_path) |p| {
            defer sup.allocator.free(p);
            rotateLogIfLarge(sup.io, p, 4 * 1024 * 1024);
            log_file = openAppendFile(p);
        }

        // 数据面 env：ZWEQ_APP_DB / ZWEQ_APP_SLUG / ZWEQ_APP_TOKEN；
        // 剥掉父进程所有 ZWEQ_*（宿主 DB 路径等）。
        var child_env: ?std.process.Environ.Map = null;
        defer if (child_env) |*e| e.deinit();
        if (sup.data_dir.len > 0 and sup.environ != null) {
            if (sup.environ.?.clone(sup.allocator)) |cloned| {
                var envp = cloned;
                var ei: usize = 0;
                while (ei < envp.keys().len) {
                    if (std.mem.startsWith(u8, envp.keys()[ei], "ZWEQ_")) {
                        _ = envp.swapRemove(envp.keys()[ei]);
                    } else ei += 1;
                }
                if (std.fmt.allocPrint(sup.allocator, "{s}/{s}.db", .{ sup.data_dir, entry.slug })) |db_path| {
                    defer sup.allocator.free(db_path);
                    envp.put("ZWEQ_APP_DB", db_path) catch {}; // audit: ignore b10 — 数据面 env 注入是 best-effort，写入失败（OOM）仅缺该变量
                } else |_| {}
                envp.put("ZWEQ_APP_SLUG", entry.slug) catch {}; // audit: ignore b10 — 数据面 env 注入是 best-effort，写入失败（OOM）仅缺该变量
                if (entry.install_token.len > 0) envp.put("ZWEQ_APP_TOKEN", entry.install_token) catch {}; // audit: ignore b10 — 数据面 env 注入是 best-effort，写入失败（OOM）仅缺该变量
                if (sup.host_base_url.len > 0) envp.put("ZWEQ_APP_HOST_BASE", sup.host_base_url) catch {}; // audit: ignore b10 — 数据面 env 注入是 best-effort，写入失败（OOM）仅缺该变量
                child_env = envp;
            } else |_| {}
        }

        const spawned_at = zigmodu.time.monotonicNowMilliseconds();
        var child = std.process.spawn(sup.io, .{
            .argv = entry.argv,
            .pgid = 0, // 自成进程组：stop 时 kill(-pid) 连子进程一起收
            .environ_map = if (child_env) |*e| e else null,
            .stdout = if (log_file) |f| .{ .file = f } else .inherit,
            .stderr = if (log_file) |f| .{ .file = f } else .inherit,
        }) catch |err| {
            if (log_file) |f| f.close(sup.io);
            std.log.err("[apps] sidecar spawn 失败 slug={s} err={s} → {d}ms 后重试", .{ entry.slug, @errorName(err), backoff_ms });
            std.Io.sleep(sup.io, std.Io.Duration.fromMilliseconds(@intCast(backoff_ms)), .real) catch {}; // audit: ignore b10 — sleep 仅可能返回 Canceled，失败仍继续退避重试
            backoff_ms = @min(backoff_ms * 2, max_backoff_ms);
            continue;
        };
        // 子进程已拿到 fd 的副本，父侧关闭。
        if (log_file) |f| f.close(sup.io);

        const pid: i32 = if (child.id) |id| @intCast(id) else 0;
        entry.pid.store(pid, .monotonic);
        std.log.info("[apps] sidecar pid={d} slug={s}", .{ pid, entry.slug });

        const term = child.wait(sup.io) catch |err| blk: {
            std.log.err("[apps] sidecar wait 失败 slug={s} err={s}", .{ entry.slug, @errorName(err) });
            break :blk std.process.Child.Term{ .unknown = 0 };
        };
        entry.pid.store(0, .monotonic);
        if (entry.stop.load(.monotonic) or sup.stopping.load(.monotonic)) break;

        // 退避：稳定运行 ≥60s 就重置；否则 1s → 2s → 4s … 封顶 60s。
        const ran_ms = zigmodu.time.monotonicNowMilliseconds() - spawned_at;
        if (ran_ms >= stable_ms) backoff_ms = 1_000;
        const wait_ms = backoff_ms;
        backoff_ms = @min(backoff_ms * 2, max_backoff_ms);
        const n = entry.restarts.fetchAdd(1, .monotonic) + 1;
        std.log.warn("[apps] sidecar 退出 slug={s} term={s} ran={d}ms → {d}ms 后重启（第 {d} 次）", .{ entry.slug, @tagName(term), ran_ms, wait_ms, n });
        std.Io.sleep(sup.io, std.Io.Duration.fromMilliseconds(@intCast(wait_ms)), .real) catch {}; // audit: ignore b10 — sleep 仅可能返回 Canceled，失败仍继续退避重试
    }
    std.log.info("[apps] sidecar 线程结束 slug={s}", .{entry.slug});
}
