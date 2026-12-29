//! zent 错误分类（BEST_PRACTICES「From an error to a status code」）。两层：
//!
//! 1. `sendDbError(ctx, err)` —— handler 兜底 500 的统一出口（全仓 218 处已
//!    改写过来）：按 zent `driver.classify` 的分类回响应（0.99.3 起六类）——
//!      `.capacity` → 503 + `Retry-After: 1`（连接不可用 / 池满 / 池等待超时 /
//!                      OOM / 查询超时）
//!      `.transient` → 409（死锁 / 串行化冲突 / 锁超时 / 乐观锁：重试同样的活）
//!      `.constraint` → 4xx（`UniqueViolation` 409 / 外键 400 / 非空 400）
//!      `.statement` → **500**（语法 / 缺列 / 绑定数不符——我们自己的 SQL 或
//!                       schema 漂移，不能伪装成「用户传错」）
//!      `.client` → `NotFound` 404
//!      `.bug` → 500（预编译 / 协议 / 驱动缺陷与**未知错误**）
//!    分类直接用 zent 的实现，不自己枚举错误集（上游加成员自动跟随）。
//! 2. `dbErrorGate()` —— 兜底闸门：handler **上抛**（自己没 catch）的容量类
//!    错误改判 503，其余原样上抛给框架。
//!
//! 挂载顺序：闸门放在 `request_budget` **外面**（先 addMiddleware），让
//! 「预算已耗尽 → 408」优先于「容量类 → 503」。
//!
//! 没有错误值可分类的地方仍是 500：比如 `orelse`（查不到行）——那不是错误。
//!
//! 计数：两条路径都按分类累加 `zweq_db_errors_total{class=…}`（进程级原子，
//! 口径同 rate_limit，多实例由 Prometheus `sum()` 聚合），metrics.zig 只读导出。

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const db_mod = @import("db.zig");

/// 分类 → HTTP 状态 + 文案（BEST_PRACTICES「From an error to a status code」）。
pub const Http = struct { status: u16, message: []const u8 };

/// 分类：先认服务层保类映射出来的应用层错误名（`db_mod.toServiceError`），
/// 其余走 `db_mod.httpClass`（zent 0.99.3 的六分类）。
pub fn classOf(err: anyerror) db_mod.ErrorClass {
    return switch (err) {
        error.ServiceUnavailable => .capacity,
        error.Conflict => .transient,
        // 服务层把约束冲突与 NotFound 都压成 InvalidRequest，计数归 constraint。
        error.InvalidRequest => .constraint,
        else => db_mod.httpClass(err),
    };
}

pub fn httpFor(err: anyerror) Http {
    return httpForClass(classOf(err), err);
}

fn httpForClass(class: db_mod.ErrorClass, err: anyerror) Http {
    return switch (class) {
        // 连接不可用 / 池满 / 池等待超时 / OOM / 查询超时：503 + 退避。
        .capacity => .{ .status = 503, .message = "服务繁忙，请稍后重试" },
        // 死锁 / 串行化冲突 / 锁超时 / 乐观锁：请求输了一场竞态，重试同样的活 → 409。
        .transient => .{ .status = 409, .message = "数据冲突，请重试" },
        // 约束冲突：调用方改得了，改了再来。
        .constraint => switch (err) {
            error.UniqueViolation => .{ .status = 409, .message = "数据已存在" },
            error.ForeignKeyViolation => .{ .status = 400, .message = "关联数据不存在" },
            error.NotNullViolation => .{ .status = 400, .message = "必填字段缺失" },
            else => .{ .status = 400, .message = "请求参数有误" },
        },
        // 语句级失败（语法 / 缺列 / 绑定数不符）：我们自己的 SQL 或 schema 漂移，500。
        .statement => .{ .status = 500, .message = "服务器错误" },
        // 查不到：404。
        .client => switch (err) {
            error.NotFound => .{ .status = 404, .message = "资源不存在" },
            else => .{ .status = 400, .message = "请求参数有误" },
        },
        // 预编译 / 协议 / 驱动缺陷与**未知错误**：500。
        .bug => .{ .status = 500, .message = "服务器错误" },
    };
}

// ── 按分类计数（/metrics 的 zweq_db_errors_total{class=…}）────────────

/// 下标与 `zent.sql_driver.Class` 的枚举序一致
/// （capacity / transient / constraint / statement / client / bug）。
pub const class_names = [_][]const u8{ "capacity", "transient", "constraint", "statement", "client", "bug" };

var class_totals = [_]std.atomic.Value(u64){ .init(0), .init(0), .init(0), .init(0), .init(0), .init(0) };

/// 第 `index` 个分类的累计值（只读导出用）。
pub fn classTotal(index: usize) u64 {
    return class_totals[index].load(.monotonic);
}

fn bump(class: db_mod.ErrorClass) void {
    _ = class_totals[@backingInt(class)].fetchAdd(1, .monotonic);
}

/// 按分类回响应（信封沿用 ctx 上已设的方言）。全仓 handler 的兜底 500 统一走这里。
/// 5xx 打 err 日志，其余打 debug（4xx 是请求侧的事，别刷日志）。
pub fn sendDbError(ctx: *http.Context, err: anyerror) !void {
    const class = classOf(err);
    bump(class);
    const h = httpForClass(class, err);
    if (h.status >= 500) {
        std.log.err("[db] {s} {s}: {s} → {d}", .{ ctx.method.toString(), ctx.raw_path, @errorName(err), h.status }); // harden: ignore hot-path-log — DB 错误路径（非正常链路）；容量类只按失败计数
    } else {
        std.log.debug("[db] {s} {s}: {s} → {d}", .{ ctx.method.toString(), ctx.raw_path, @errorName(err), h.status }); // harden: ignore hot-path-log — DB 错误路径（非正常链路）；debug 级且 release 默认不输出
    }
    // 503 带上 Retry-After，客户端 / 负载均衡据此退避，别立刻重试打回来。
    if (h.status == 503) try ctx.setHeader("Retry-After", "1");
    try ctx.sendErrorResponse(h.status, h.status, h.message);
}

pub fn dbErrorGate() http.Middleware {
    return .{ .func = dbErrorGateFn };
}

fn dbErrorGateFn(ctx: *http.Context, next: http.HandlerFn, _: ?*anyopaque) anyerror!void {
    next(ctx) catch |err| {
        // 下游已经写过响应（哪怕随后又抛错）——不二次写。
        if (ctx.responded) return err;
        const class = classOf(err);
        if (class != .capacity) return err;
        bump(class);
        std.log.warn("[db] 容量类错误 {s} {s}: {s} → 503", .{ ctx.method.toString(), ctx.raw_path, @errorName(err) }); // harden: ignore hot-path-log — 容量类 503 的降级告警（失败路径）
        try ctx.setHeader("Retry-After", "1");
        try ctx.sendErrorResponse(503, 503, "服务繁忙，请稍后重试");
        return;
    };
    // 上游 zmodu 的权限加载器把「loader 失败」固定写成 500（Failed to load
    // permissions）。若此刻刚发生过容量故障，这个 500 其实是 503 语义——纠正它，
    // 否则客户端会放弃重试、告警也会指向我们。只认这一句固定文案，别误伤真 500。
    if (ctx.status_code == 500 and
        db_mod.recentCapacityFailure(2_000) and
        std.mem.indexOf(u8, ctx.response_body.items, "Failed to load permissions") != null)
    {
        ctx.response_body.clearRetainingCapacity();
        bump(.capacity);
        std.log.warn("[db] 权限加载遇容量故障 {s} {s} → 503（上游固定回 500，此处纠正）", .{ ctx.method.toString(), ctx.raw_path }); // harden: ignore hot-path-log — 权限加载容量故障的纠正告警（失败路径）
        try ctx.setHeader("Retry-After", "1");
        try ctx.sendErrorResponse(503, 503, "服务繁忙，请稍后重试");
    }
}
