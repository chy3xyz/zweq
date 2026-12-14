//! zent 错误分类（BEST_PRACTICES「From an error to a status code」）。
//!
//! 与主站 `src/middleware/db_error.zig` 同口径——两个工程独立部署、不共享模块，
//! 所以这里各留一份小实现：
//!   - handler 兜底 500 统一走 `sendDbError(ctx, err)`；
//!   - 服务层抹错走 `db.toServiceError` 保类（否则 handler 只看到 Unexpected）。
//!
//! 云端没有 `/metrics`，故不做分类计数；503 仍带 `Retry-After: 1`。

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const db_mod = @import("db.zig");

/// 分类 → HTTP 状态 + 文案。
pub const Http = struct { status: u16, message: []const u8 };

/// 分类：先认服务层保类映射出来的应用层错误名，其余走 `db_mod.httpClass`。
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
    return switch (classOf(err)) {
        // 连接不可用 / 池满 / 池等待超时 / OOM / 查询超时：503 + 退避。
        .capacity => .{ .status = 503, .message = "服务繁忙，请稍后重试" },
        // 死锁 / 串行化冲突 / 锁超时 / 乐观锁：重试同样的活 → 409。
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
        // 预编译 / 协议 / 驱动缺陷与未知错误：500。
        .bug => .{ .status = 500, .message = "服务器错误" },
    };
}

/// 按分类回响应（信封沿用 ctx 上已设的方言）。5xx 打 err，其余 debug。
pub fn sendDbError(ctx: *http.Context, err: anyerror) !void {
    const h = httpFor(err);
    if (h.status >= 500) {
        std.log.err("[db] {s} {s}: {s} → {d}", .{ ctx.method.toString(), ctx.raw_path, @errorName(err), h.status });
    } else {
        std.log.debug("[db] {s} {s}: {s} → {d}", .{ ctx.method.toString(), ctx.raw_path, @errorName(err), h.status });
    }
    if (h.status == 503) try ctx.setHeader("Retry-After", "1");
    try ctx.sendErrorResponse(h.status, h.status, h.message);
}
