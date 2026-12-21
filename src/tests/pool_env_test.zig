//! zent BEST_PRACTICES §5f「Consumer env 约定」接线测试：ZENT_POOL_* 显式键
//! 覆盖、production 预设默认、:memory: 硬约束、尺寸夹取与别名，以及按 env
//! 打开的池真的按定稿参数工作、maintainPool 之后仍可用。

const std = @import("common.zig").std;
const db_mod = @import("common.zig").db_mod;
const schema = @import("common.zig").schema;
const all_infos = @import("common.zig").all_infos;
const user = @import("common.zig").user;

const EnvMap = std.process.Environ.Map;

fn envOf(allocator: std.mem.Allocator, pairs: []const [2][]const u8) !EnvMap {
    var m = EnvMap.init(allocator);
    errdefer m.deinit();
    for (pairs) |p| try m.put(p[0], p[1]);
    return m;
}

test "pool env: 无 env → 生产预设 + 本仓尺寸" {
    const t = db_mod.resolveTuning(db_mod.SqlitePool, .sqlite, "zweq.db", .{});
    try std.testing.expect(t.production);
    try std.testing.expectEqual(@as(usize, 1), t.min_connections);
    try std.testing.expectEqual(@as(usize, 8), t.max_connections);
    try std.testing.expectEqual(@as(u32, 2_000), t.max_wait_ms);
    try std.testing.expect(t.health_check_on_borrow);
    try std.testing.expectEqual(@as(u32, 300), t.max_idle_secs);
    try std.testing.expectEqual(@as(u32, 3_600), t.max_lifetime_secs);
    try std.testing.expectEqual(db_mod.slow_query_threshold_ms, t.slow_query_threshold_ms);
    try std.testing.expect(t.query_timeout_ms == null);
    try std.testing.expect(t.statement_cache);

    // PG 侧默认多预热一条连接。
    const pg = db_mod.resolveTuning(db_mod.PgPool, .postgres, "host=localhost dbname=zweq", .{});
    try std.testing.expectEqual(@as(usize, 2), pg.min_connections);
    try std.testing.expectEqual(@as(usize, 8), pg.max_connections);
}

test "pool env: 显式 ZENT_POOL_* 键覆盖预设" {
    const allocator = std.testing.allocator;
    var env = try envOf(allocator, &.{
        .{ "ZENT_POOL_MIN", "3" },
        .{ "ZENT_POOL_MAX", "12" },
        .{ "ZENT_POOL_MAX_WAIT_MS", "500" },
        .{ "ZENT_POOL_MAX_IDLE_SECS", "60" },
        .{ "ZENT_POOL_MAX_LIFETIME_SECS", "600" },
        .{ "ZENT_POOL_HEALTH_CHECK_ON_BORROW", "false" },
        .{ "ZENT_POOL_QUERY_TIMEOUT_MS", "1500" },
        .{ "ZENT_POOL_STATEMENT_CACHE", "false" },
    });
    defer env.deinit();

    const pe = db_mod.PoolEnv.fromEnv(&env);
    const t = db_mod.resolveTuning(db_mod.PgPool, .postgres, "host=localhost dbname=zweq", pe);
    try std.testing.expect(t.production);
    try std.testing.expectEqual(@as(usize, 3), t.min_connections);
    try std.testing.expectEqual(@as(usize, 12), t.max_connections);
    try std.testing.expectEqual(@as(u32, 500), t.max_wait_ms);
    try std.testing.expectEqual(@as(u32, 60), t.max_idle_secs);
    try std.testing.expectEqual(@as(u32, 600), t.max_lifetime_secs);
    try std.testing.expect(!t.health_check_on_borrow);
    try std.testing.expectEqual(@as(u32, 1_500), t.query_timeout_ms.?);
    try std.testing.expect(!t.statement_cache);
}

test "pool env: ZENT_POOL_PRESET=default → 非阻塞默认（wait 0）" {
    const allocator = std.testing.allocator;
    var env = try envOf(allocator, &.{.{ "ZENT_POOL_PRESET", "default" }});
    defer env.deinit();
    const pe = db_mod.PoolEnv.fromEnv(&env);
    try std.testing.expect(!pe.production());

    const t = db_mod.resolveTuning(db_mod.SqlitePool, .sqlite, "zweq.db", pe);
    try std.testing.expect(!t.production);
    // 与预设的唯一实质差异是排队：0 = 饱和即 PoolExhausted。
    try std.testing.expectEqual(@as(u32, 0), t.max_wait_ms);
    // 借出前 ping 是 zent `Options` 的**结构体默认**（true），预设也设 true——
    // BEST_PRACTICES 里「默认关」的说法与 0.99.1 代码不符；真要关只能显式设
    // ZENT_POOL_HEALTH_CHECK_ON_BORROW=false（见下一例）。
    try std.testing.expect(t.health_check_on_borrow);
    // 尺寸仍取本仓默认，不随预设开关变化。
    try std.testing.expectEqual(@as(usize, 8), t.max_connections);

    // 显式 production / prod 仍走预设。
    var prod = try envOf(allocator, &.{.{ "ZENT_POOL_PRESET", "prod" }});
    defer prod.deinit();
    try std.testing.expect(db_mod.PoolEnv.fromEnv(&prod).production());
}

test "pool env: :memory: 硬钉 1/1，env 盖不掉" {
    const allocator = std.testing.allocator;
    var env = try envOf(allocator, &.{ .{ "ZENT_POOL_MAX", "16" }, .{ "ZENT_POOL_MIN", "4" } });
    defer env.deinit();

    const t = db_mod.resolveTuning(db_mod.SqlitePool, .sqlite, ":memory:", db_mod.PoolEnv.fromEnv(&env));
    try std.testing.expectEqual(@as(usize, 1), t.min_connections);
    try std.testing.expectEqual(@as(usize, 1), t.max_connections);
}

test "pool env: 尺寸夹取（min≥1、min≤max、max≥1）" {
    const allocator = std.testing.allocator;
    var over = try envOf(allocator, &.{ .{ "ZENT_POOL_MIN", "20" }, .{ "ZENT_POOL_MAX", "8" } });
    defer over.deinit();
    const t = db_mod.resolveTuning(db_mod.PgPool, .postgres, "dsn", db_mod.PoolEnv.fromEnv(&over));
    try std.testing.expectEqual(@as(usize, 8), t.min_connections);
    try std.testing.expectEqual(@as(usize, 8), t.max_connections);

    var zero = try envOf(allocator, &.{ .{ "ZENT_POOL_MIN", "0" }, .{ "ZENT_POOL_MAX", "0" } });
    defer zero.deinit();
    const z = db_mod.resolveTuning(db_mod.PgPool, .postgres, "dsn", db_mod.PoolEnv.fromEnv(&zero));
    try std.testing.expectEqual(@as(usize, 1), z.min_connections);
    try std.testing.expectEqual(@as(usize, 1), z.max_connections);
}

test "pool env: 别名 DB_MAX_OPEN / ZENT_POOL_HEALTH_CHECK" {
    const allocator = std.testing.allocator;
    var env = try envOf(allocator, &.{ .{ "DB_MAX_OPEN", "5" }, .{ "ZENT_POOL_HEALTH_CHECK", "false" } });
    defer env.deinit();

    const pe = db_mod.PoolEnv.fromEnv(&env);
    try std.testing.expectEqual(@as(usize, 5), pe.max_connections.?);
    try std.testing.expectEqual(false, pe.health_check_on_borrow.?);
}

test "pool env: openWith 按定稿参数开池，maintainPool 后仍可用" {
    const allocator = std.testing.allocator;
    var env = try db_mod.StoreEnv(schema.infos, all_infos).openWith(
        allocator,
        .sqlite,
        ":memory:",
        .{ .max_connections = 4, .max_idle_secs = 300 },
    );
    defer env.deinit();

    // :memory: 硬约束赢过 env。
    try std.testing.expectEqual(@as(usize, 1), env.tuning.max_connections);
    try std.testing.expect(env.tuning.in_memory);

    // 池自维护对 :memory: 必须直接跳过：回收掉唯一那条连接等于把库销毁。
    env.maintainPool();
    const stats = env.poolStats().?;
    try std.testing.expectEqual(@as(usize, 1), stats.total);
    try std.testing.expectEqual(@as(usize, 1), stats.available);

    var store = user.persistence.UserStore.init(allocator, env.client);
    const existing = try store.getUserByEmail("nobody@example.com");
    try std.testing.expect(existing == null);
}

test "pool env: maintainPool 按 max_idle_secs 回收久置空闲连接，但保留 min_connections 下限" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/zweq.db", .{tmp.sub_path});
    defer allocator.free(path);

    var env = try db_mod.StoreEnv(schema.infos, all_infos).openWith(allocator, .sqlite, path, .{ .max_idle_secs = 1 });
    defer env.deinit();
    try std.testing.expect(!env.tuning.in_memory);
    try std.testing.expectEqual(@as(usize, 1), env.poolStats().?.total);

    // 闲置超过 max_idle_secs → 下一次自维护把它回收掉（文件库：重开不丢数据）。
    // 0.99.3（zent#10）起 reapIdleConnections 以 min_connections 为下限，热池不会被收到 0；
    // 这里断言"收到下限即止"，再断言池仍可用、且不需要冷连接重建。
    std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(1_300), .real) catch {};
    env.maintainPool();
    const reaped = env.poolStats().?;
    try std.testing.expectEqual(env.tuning.min_connections, reaped.total);
    try std.testing.expectEqual(reaped.total, reaped.available);

    // 回收后仍可用：下一次查询按需重开连接，迁移过的表还在。
    var store = user.persistence.UserStore.init(allocator, env.client);
    const existing = try store.getUserByEmail("nobody@example.com");
    try std.testing.expect(existing == null);
    try std.testing.expectEqual(@as(usize, 1), env.poolStats().?.total);
}
