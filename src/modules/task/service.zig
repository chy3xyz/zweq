//! Task service + dispatcher — durable background task queue.
//!
//! `TaskService` is the write/query API (enqueue, retry, cancel, purge);
//! `Dispatcher` is the background loop that claims due tasks, runs their
//! registered handler and finalizes them (done / failed / scheduled retry).

const std = @import("std");
const zigmodu = @import("zmodu");
const persist = @import("persistence.zig");

/// 跨模块公开面（zmodu Module.public）：其他模块只借用 Store 的**类型**（DI 字段），
/// 不直接调 persistence；查询/写仍走本模块的 service 方法。
pub const TaskStore = persist.TaskStore;
const scheduled = @import("../../scheduled.zig");

pub const TaskRow = persist.TaskRow;
pub const TaskListResult = persist.TaskListResult;
pub const StatusCounts = persist.StatusCounts;

pub const TaskService = struct {
    store: *persist.TaskStore,
    io: std.Io,
    max_attempts: i64,

    pub fn init(store: *persist.TaskStore, io: std.Io, max_attempts: i64) TaskService {
        return .{ .store = store, .io = io, .max_attempts = max_attempts };
    }

    /// Enqueue a task for immediate or delayed execution. Returns the new id.
    pub fn enqueue(self: *TaskService, name: []const u8, payload: []const u8, available_at: i64, tenant_id: i64) !i64 {
        const now = self.nowSeconds();
        return self.store.createTask(name, payload, "pending", tenant_id, 0, self.max_attempts, "", available_at, now);
    }

    pub fn enqueueNow(self: *TaskService, name: []const u8, payload: []const u8, tenant_id: i64) !i64 {
        return self.enqueue(name, payload, 0, tenant_id);
    }

    pub fn list(self: *TaskService, page: usize, page_size: usize, status: ?[]const u8) !TaskListResult {
        return self.store.listTasks(page, page_size, status);
    }

    pub fn get(self: *TaskService, id: i64) !?TaskRow {
        return self.store.getTaskById(id);
    }

    pub fn retry(self: *TaskService, id: i64) !bool {
        return self.store.retryTask(id, self.nowSeconds());
    }

    pub fn cancel(self: *TaskService, id: i64) !bool {
        return self.store.cancelTask(id, self.nowSeconds());
    }

    pub fn purge(self: *TaskService) !usize {
        return self.store.purgeFinished();
    }

    pub fn counts(self: *TaskService) !StatusCounts {
        return self.store.countByStatus();
    }

    pub fn delete(self: *TaskService, id: i64) !void {
        try self.store.deleteTask(id);
    }

    fn nowSeconds(self: *TaskService) i64 {
        return zigmodu.time.wallClockSeconds(self.io);
    }
};

// ── Dispatcher ─────────────────────────────────────────────────────

/// Task handler: `ctx` is the registered handler context (e.g. the Mailer),
/// `payload` is the JSON/plain string stored on the task row. Returning an
/// error marks the task failed/retryable via `markFailedOrRetry` instead of
/// silently treating it as done. `anyerror` because the registry is open to
/// future handlers whose failure modes this queue cannot enumerate.
pub const TaskHandler = *const fn (ctx: ?*anyopaque, allocator: std.mem.Allocator, io: std.Io, payload: []const u8) anyerror!void;

pub const Handler = struct {
    name: []const u8,
    ctx: ?*anyopaque,
    run: TaskHandler,
};

pub const Dispatcher = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    store: *persist.TaskStore,
    handlers: []const Handler,
    retry_interval_seconds: i64,
    stale_after_seconds: i64,
    scheduled: ?*scheduled.ScheduledRunner = null,
    running: std.atomic.Value(bool),
    threads: []std.Thread = &.{},
    tick_interval_ms: u64 = 1000,
    processed: std.atomic.Value(u64),
    failed: std.atomic.Value(u64),
    /// 并发 worker 数（main 里由 ZWEQ_TASK_WORKERS 注入；默认 1）。
    /// worker 0 额外负责调度（requeueStale + scheduled tick，只跑一份）；
    /// 所有 worker 都靠 claimNext 的条件 UPDATE 抢单，fencing token 防重复执行。
    worker_count: usize = 1,
    /// fencing token 计数:每次 claim 自增,owner = "disp-{tag}-w{worker}-{seq}"。
    claim_seq: std.atomic.Value(u64),
    /// 实例标识(进程级唯一),惰性生成。
    instance_tag: u64 = 0,

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        store: *persist.TaskStore,
        handlers: []const Handler,
        retry_interval_seconds: i64,
        stale_after_seconds: i64,
    ) Dispatcher {
        return .{
            .allocator = allocator,
            .io = io,
            .store = store,
            .handlers = handlers,
            .retry_interval_seconds = retry_interval_seconds,
            .stale_after_seconds = stale_after_seconds,
            .running = std.atomic.Value(bool).init(false),
            .processed = std.atomic.Value(u64).init(0),
            .failed = std.atomic.Value(u64).init(0),
            .claim_seq = std.atomic.Value(u64).init(0),
        };
    }

    pub fn deinit(self: *Dispatcher) void {
        self.stop();
        self.* = undefined;
    }

    pub fn start(self: *Dispatcher) !void {
        if (self.running.load(.monotonic)) return;
        const n = @max(1, self.worker_count);
        const threads = try self.allocator.alloc(std.Thread, n);
        errdefer self.allocator.free(threads);
        _ = self.ensureInstanceTag();
        self.running.store(true, .monotonic);
        var started: usize = 0;
        errdefer {
            self.running.store(false, .monotonic);
            for (threads[0..started]) |t| t.join();
        }
        while (started < n) : (started += 1) {
            threads[started] = try std.Thread.spawn(.{}, workerLoop, .{ self, started });
        }
        self.threads = threads;
    }

    pub fn stop(self: *Dispatcher) void {
        self.running.store(false, .monotonic);
        for (self.threads) |t| t.join();
        if (self.threads.len > 0) {
            self.allocator.free(self.threads);
            self.threads = &.{};
        }
    }

    /// Worker loop: worker 0 also runs the one-per-instance scheduling pass
    /// (requeueStale + scheduled jobs, via tick); every worker then claims and
    /// runs due tasks — claimNext's conditional UPDATE guarantees a task is
    /// claimed by exactly one worker (claim fencing).
    fn workerLoop(self: *Dispatcher, worker_id: usize) void {
        while (self.running.load(.monotonic)) {
            if (worker_id == 0) {
                self.tick();
            } else {
                _ = self.drainDue(worker_id);
            }
            // 节拍:std.Io.sleep 只可能返回 error.Canceled,睡眠失败不影响
            // 任务处理正确性,循环是否继续只由 running 标志决定,故直接吞掉。
            std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(@intCast(self.tick_interval_ms)), .real) catch {}; // audit: ignore b10 — sleep 仅可能返回 Canceled，循环是否继续只由 running 标志决定（见上方注释）
        }
    }

    /// One scheduling pass: requeue stale claims + scheduled jobs (coordinator
    /// only), then run every due task sequentially on this thread.
    pub fn tick(self: *Dispatcher) void {
        const tick_start = @import("zmodu").time.monotonicNow();
        const now = @import("zmodu").time.wallClockSeconds(self.io);
        _ = self.store.requeueStale(now, self.stale_after_seconds) catch |err| {
            std.log.err("[task] requeueStale 失败: {s}", .{@errorName(err)});
        };
        if (self.scheduled) |s| {
            // scheduled.zig 只读:其内部 job 耗时不可见,只能对整个 s.tick
            // 计时——某 cleanup job 挂起时会体现为这里的耗时飙升。
            const sched_start = @import("zmodu").time.monotonicNow();
            s.tick(now);
            const sched_ms = @divTrunc(@import("zmodu").time.monotonicNow() - sched_start, std.time.ns_per_ms);
            std.log.info("[task] scheduled tick 完成,耗时 {d}ms", .{sched_ms});
        }
        const ran = self.drainDue(0);
        const tick_ms = @divTrunc(@import("zmodu").time.monotonicNow() - tick_start, std.time.ns_per_ms);
        std.log.info("[task] tick 完成: {d} 个任务,总耗时 {d}ms", .{ ran, tick_ms });
    }

    /// Claim and run due tasks until the queue is empty. worker_id only
    /// labels the fencing owner token; on a multi-worker process each worker
    /// drains concurrently (the claim UPDATE decides the winner).
    fn drainDue(self: *Dispatcher, worker_id: usize) usize {
        const now = @import("zmodu").time.wallClockSeconds(self.io);
        var ran: usize = 0;
        while (true) {
            var owner_buf: [80]u8 = undefined;
            const owner = self.nextOwner(&owner_buf, worker_id);
            const task_opt = self.store.claimNext(now, owner, self.stale_after_seconds) catch |err| {
                std.log.err("[task] claimNext 失败,本 tick 提前结束: {s}", .{@errorName(err)});
                break;
            };
            const task = task_opt orelse break;
            defer task.free(self.allocator);
            self.runTask(task);
            ran += 1;
        }
        return ran;
    }

    fn ensureInstanceTag(self: *Dispatcher) u64 {
        if (self.instance_tag == 0) {
            const ns: u64 = @bitCast(@import("zmodu").time.monotonicNow());
            self.instance_tag = ns ^ @as(u64, @truncate(@intFromPtr(self)));
        }
        return self.instance_tag;
    }

    fn nextOwner(self: *Dispatcher, buf: []u8, worker_id: usize) []const u8 {
        const tag = self.ensureInstanceTag();
        const seq = self.claim_seq.fetchAdd(1, .monotonic);
        return std.fmt.bufPrint(buf, "disp-{x}-w{d}-{d}", .{ tag, worker_id, seq }) catch unreachable; // audit: ignore b19 — 内部不变式：唯一调用方传入固定 80 字节 owner_buf，最大格式长度约 64 字节，bufPrint 不会溢出
    }

    fn runTask(self: *Dispatcher, task: TaskRow) void {
        var found: ?Handler = null;
        for (self.handlers) |h| {
            if (std.mem.eql(u8, h.name, task.name)) {
                found = h;
                break;
            }
        }
        const handler = found orelse {
            // Unknown handler — fail so the row does not spin forever.
            const ok = self.store.markFailedOrRetry(task.id, task.claim_owner, task.attempts, task.max_attempts, "no handler registered", wallNow(self), 0) catch |mark_err| {
                std.log.err("[task] {s}#{d} 无 handler 标记失败写入失败: {s}", .{ task.name, task.id, @errorName(mark_err) });
                _ = self.failed.fetchAdd(1, .monotonic);
                return;
            };
            if (!ok) std.log.warn("[task] {s}#{d} 无 handler,但认领已易主(fencing 拒写)", .{ task.name, task.id });
            _ = self.failed.fetchAdd(1, .monotonic);
            return;
        };

        const run_start = @import("zmodu").time.monotonicNow();
        handler.run(handler.ctx, self.allocator, self.io, task.payload) catch |err| {
            // handler 失败(如 mail.send 的 SMTP 投递失败、payload 非法)走
            // 既有 markFailedOrRetry 重试链路:未达 max_attempts 重新排队,
            // 超限标记 failed,任务不再被静默记成功而丢信。
            const elapsed_ms = @divTrunc(@import("zmodu").time.monotonicNow() - run_start, std.time.ns_per_ms);
            std.log.err("[task] {s}#{d} 执行失败: {s} (耗时 {d}ms)", .{ task.name, task.id, @errorName(err), elapsed_ms });
            const ok = self.store.markFailedOrRetry(task.id, task.claim_owner, task.attempts, task.max_attempts, @errorName(err), wallNow(self), self.retry_interval_seconds) catch |mark_err| {
                std.log.err("[task] {s}#{d} 重试/失败标记写入失败: {s}", .{ task.name, task.id, @errorName(mark_err) });
                _ = self.failed.fetchAdd(1, .monotonic);
                return;
            };
            if (!ok) std.log.warn("[task] {s}#{d} 执行失败后写标记被 fencing 拒绝(认领已易主)", .{ task.name, task.id });
            _ = self.failed.fetchAdd(1, .monotonic);
            return;
        };
        const elapsed_ms = @divTrunc(@import("zmodu").time.monotonicNow() - run_start, std.time.ns_per_ms);
        const done = self.store.markDone(task.id, task.claim_owner, wallNow(self)) catch {
            const fb = self.store.markFailedOrRetry(task.id, task.claim_owner, task.attempts, task.max_attempts, "store error", wallNow(self), self.retry_interval_seconds) catch |mark_err| {
                std.log.err("[task] {s}#{d} markDone 失败后的兜底标记同样失败: {s}", .{ task.name, task.id, @errorName(mark_err) });
                _ = self.failed.fetchAdd(1, .monotonic);
                return;
            };
            if (!fb) std.log.warn("[task] {s}#{d} markDone 失败后的兜底标记被 fencing 拒绝", .{ task.name, task.id });
            _ = self.failed.fetchAdd(1, .monotonic);
            return;
        };
        if (!done) {
            // 认领已被 requeue 走并易主(本 handler 跑过了 stale 期限):
            // 收尾写穿被 fencing 拦下,结果以新 owner's 为准。
            std.log.warn("[task] {s}#{d} markDone 被 fencing 拒绝(认领已易主)", .{ task.name, task.id });
            return;
        }
        std.log.debug("[task] {s}#{d} 执行完成,耗时 {d}ms", .{ task.name, task.id, elapsed_ms });
        _ = self.processed.fetchAdd(1, .monotonic);
    }

    fn wallNow(self: *Dispatcher) i64 {
        return @import("zmodu").time.wallClockSeconds(self.io);
    }
};
