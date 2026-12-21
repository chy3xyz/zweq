//! zent 错误分类（BEST_PRACTICES「From an error to a status code」）与
//! `middleware/db_error.zig` 兜底闸门的测试：容量类上抛 → 503，其余原样上抛。

const std = @import("common.zig").std;
const zigmodu = @import("common.zig").zigmodu;
const db_mod = @import("common.zig").db_mod;
const db_error = @import("../middleware/db_error.zig");
const http = zigmodu.http;

test "db_error: 分类映射（zent 0.99.4 六类）" {
    // 容量：连接不可用 / 池满 / 池等待超时 / 查询超时 / OOM。
    try std.testing.expectEqual(db_mod.ErrorClass.capacity, db_mod.classifyDbError(error.ConnectionFailed));
    try std.testing.expectEqual(db_mod.ErrorClass.capacity, db_mod.classifyDbError(error.PingFailed));
    try std.testing.expectEqual(db_mod.ErrorClass.capacity, db_mod.classifyDbError(error.PoolExhausted));
    try std.testing.expectEqual(db_mod.ErrorClass.capacity, db_mod.classifyDbError(error.PoolWaitTimeout));
    try std.testing.expectEqual(db_mod.ErrorClass.capacity, db_mod.classifyDbError(error.QueryTimeout));
    try std.testing.expectEqual(db_mod.ErrorClass.capacity, db_mod.classifyDbError(error.OutOfMemory));
    // 瞬时：死锁 / 串行化冲突。
    try std.testing.expectEqual(db_mod.ErrorClass.transient, db_mod.classifyDbError(error.DeadlockDetected));
    try std.testing.expectEqual(db_mod.ErrorClass.transient, db_mod.classifyDbError(error.SerializationFailure));
    // 约束冲突（zent#11 从 .client 拆出）：唯一键 / 非空 / 外键。
    try std.testing.expectEqual(db_mod.ErrorClass.constraint, db_mod.classifyDbError(error.UniqueViolation));
    try std.testing.expectEqual(db_mod.ErrorClass.constraint, db_mod.classifyDbError(error.NotNullViolation));
    try std.testing.expectEqual(db_mod.ErrorClass.constraint, db_mod.classifyDbError(error.ForeignKeyViolation));
    // 语句级失败（同上拆分）：语法 / 缺列 / 绑定数不符 → 500 家族。
    try std.testing.expectEqual(db_mod.ErrorClass.statement, db_mod.classifyDbError(error.ExecFailed));
    try std.testing.expectEqual(db_mod.ErrorClass.statement, db_mod.classifyDbError(error.QueryFailed));
    try std.testing.expectEqual(db_mod.ErrorClass.statement, db_mod.classifyDbError(error.ParamCountMismatch));
    // 查不到仍是 client（404）。
    try std.testing.expectEqual(db_mod.ErrorClass.client, db_mod.classifyDbError(error.NotFound));
    // httpClass 在 0.99.3 起基本是直通（上游已拆分）。
    try std.testing.expectEqual(db_mod.ErrorClass.statement, db_mod.httpClass(error.QueryFailed));
    // 未知错误归 bug（zent 的 else 分支）。
    try std.testing.expectEqual(db_mod.ErrorClass.bug, db_mod.classifyDbError(error.Boom));

    try std.testing.expect(db_mod.isCapacityError(error.PoolExhausted));
    try std.testing.expect(!db_mod.isCapacityError(error.UniqueViolation));
    try std.testing.expect(!db_mod.isCapacityError(error.Boom));

    // zent 0.99.4 (#12) 起：连接级失败经 sql_driver.asDriverError 保留为
    // ConnectionFailed（classify == .capacity → 503）。但 chaos 实测还有一条
    // 残余路径（PGresult 没有 SQLSTATE 字段的 "server closed..."）仍回
    // DriverFailed（原始 classify == .bug）——本仓在 httpClass 保留
    // DriverFailed → capacity 的折算，isCapacityError/httpFor 都要给 503。
    try std.testing.expectEqual(db_mod.ErrorClass.capacity, db_mod.classifyDbError(error.ConnectionFailed));
    try std.testing.expectEqual(db_mod.ErrorClass.capacity, db_mod.httpClass(error.ConnectionFailed));
    try std.testing.expect(db_mod.isCapacityError(error.ConnectionFailed));
    try std.testing.expectEqual(@as(u16, 503), db_error.httpFor(error.ConnectionFailed).status);
    try std.testing.expectEqual(db_mod.ErrorClass.bug, db_mod.classifyDbError(error.DriverFailed));
    try std.testing.expectEqual(db_mod.ErrorClass.capacity, db_mod.httpClass(error.DriverFailed));
    try std.testing.expect(db_mod.isCapacityError(error.DriverFailed));
    try std.testing.expectEqual(@as(u16, 503), db_error.httpFor(error.DriverFailed).status);
}

test "db_error: HTTP 映射——约束冲突 4xx，语句级失败仍 500" {
    // 容量 / 瞬时。
    try std.testing.expectEqual(@as(u16, 503), db_error.httpFor(error.PoolExhausted).status);
    try std.testing.expectEqual(@as(u16, 503), db_error.httpFor(error.ConnectionFailed).status);
    try std.testing.expectEqual(@as(u16, 409), db_error.httpFor(error.DeadlockDetected).status);
    // 约束冲突与查不到：调用方改得了 → 4xx。
    try std.testing.expectEqual(@as(u16, 409), db_error.httpFor(error.UniqueViolation).status);
    try std.testing.expectEqual(@as(u16, 404), db_error.httpFor(error.NotFound).status);
    try std.testing.expectEqual(@as(u16, 400), db_error.httpFor(error.ForeignKeyViolation).status);
    try std.testing.expectEqual(@as(u16, 400), db_error.httpFor(error.NotNullViolation).status);
    // 语句级失败：我们自己的 SQL / schema 漂移，不能伪装成「用户传错」→ 500。
    try std.testing.expectEqual(@as(u16, 500), db_error.httpFor(error.ExecFailed).status);
    try std.testing.expectEqual(@as(u16, 500), db_error.httpFor(error.QueryFailed).status);
    try std.testing.expectEqual(@as(u16, 500), db_error.httpFor(error.ParamCountMismatch).status);
    // 未知错误同样 500。
    try std.testing.expectEqual(@as(u16, 500), db_error.httpFor(error.Boom).status);
}

var next_calls: usize = 0;

fn okNext(ctx: *http.Context) anyerror!void {
    _ = ctx;
    next_calls += 1;
}

fn poolExhaustedNext(ctx: *http.Context) anyerror!void {
    _ = ctx;
    next_calls += 1;
    return error.PoolExhausted;
}

fn boomNext(ctx: *http.Context) anyerror!void {
    _ = ctx;
    next_calls += 1;
    return error.Boom;
}

fn respondedThenErrorNext(ctx: *http.Context) anyerror!void {
    next_calls += 1;
    try ctx.okValue(.{ .status = "UP" });
    return error.PoolExhausted;
}

fn initCtx(allocator: std.mem.Allocator) !http.Context {
    return http.Context.init(allocator, .GET, "/api/v1/payments");
}

test "db_error: 503 带 Retry-After，按分类计数" {
    const allocator = std.testing.allocator;

    // 闸门路径：容量类 → 503 + Retry-After。
    const mw = db_error.dbErrorGate();
    var ctx = try initCtx(allocator);
    defer ctx.deinit();
    try mw.func(&ctx, poolExhaustedNext, mw.user_data);
    try std.testing.expectEqual(@as(u16, 503), ctx.status_code);
    try std.testing.expectEqualStrings("1", ctx.response_headers.get("Retry-After").?);
    try std.testing.expect(db_error.classTotal(0) > 0);

    // sendDbError 路径：constraint 类只有本例会累加，断言增量不受并行影响。
    // （不用 5xx 的错误：sendDbError 对 5xx 打 err 日志，测试运行器会把
    //   「测试期间有 error 日志」判成失败。）
    const constraint_idx = @backingInt(db_mod.ErrorClass.constraint);
    const before_constraint = db_error.classTotal(constraint_idx);
    var ctx2 = try initCtx(allocator);
    defer ctx2.deinit();
    try db_error.sendDbError(&ctx2, error.UniqueViolation);
    try std.testing.expectEqual(@as(u16, 409), ctx2.status_code);
    try std.testing.expectEqual(before_constraint + 1, db_error.classTotal(constraint_idx));
    try std.testing.expect(ctx2.response_headers.get("Retry-After") == null);
}

test "db_error: 容量类错误上抛 → 503" {
    const allocator = std.testing.allocator;
    const mw = db_error.dbErrorGate();
    var ctx = try initCtx(allocator);
    defer ctx.deinit();

    next_calls = 0;
    try mw.func(&ctx, poolExhaustedNext, mw.user_data);
    try std.testing.expectEqual(@as(usize, 1), next_calls);
    try std.testing.expect(ctx.responded);
    try std.testing.expectEqual(@as(u16, 503), ctx.status_code);
    try std.testing.expect(std.mem.indexOf(u8, ctx.response_body.items, "服务繁忙") != null);
}

test "db_error: 非容量类错误原样上抛（框架 500 路径）" {
    const allocator = std.testing.allocator;
    const mw = db_error.dbErrorGate();
    var ctx = try initCtx(allocator);
    defer ctx.deinit();

    next_calls = 0;
    try std.testing.expectError(error.Boom, mw.func(&ctx, boomNext, mw.user_data));
    try std.testing.expectEqual(@as(usize, 1), next_calls);
    try std.testing.expect(!ctx.responded);
}

test "db_error: 正常路径直通" {
    const allocator = std.testing.allocator;
    const mw = db_error.dbErrorGate();
    var ctx = try initCtx(allocator);
    defer ctx.deinit();

    next_calls = 0;
    try mw.func(&ctx, okNext, mw.user_data);
    try std.testing.expectEqual(@as(usize, 1), next_calls);
    try std.testing.expect(!ctx.responded);
}

test "db_error: 下游已应答后抛错——不二次写" {
    const allocator = std.testing.allocator;
    const mw = db_error.dbErrorGate();
    var ctx = try initCtx(allocator);
    defer ctx.deinit();

    next_calls = 0;
    try std.testing.expectError(error.PoolExhausted, mw.func(&ctx, respondedThenErrorNext, mw.user_data));
    try std.testing.expectEqual(@as(usize, 1), next_calls);
    // 仍是下游写的 200，不是被改判的 503。
    try std.testing.expectEqual(@as(u16, 200), ctx.status_code);
}
