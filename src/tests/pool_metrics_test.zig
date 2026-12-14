//! zent 池指标桥（zent 0.98+ `sql_pool_metrics.Bridge`）接线测试：
//! StoreEnv 的池走 `productionRecommended()` 预设并挂上指标回调，
//! `/metrics` 能拿到 `zent_pool_*` 文本，且借出/归还真的被计数。

const std = @import("common.zig").std;
const db_mod = @import("common.zig").db_mod;
const schema = @import("common.zig").schema;
const all_infos = @import("common.zig").all_infos;
const user = @import("common.zig").user;
const openMemory = @import("common.zig").openMemory;
const metrics_mod = @import("../middleware/metrics.zig");

const Env = db_mod.StoreEnv(schema.infos, all_infos);

/// 从 `<marker><整数>` 里取出那个整数（指标行尾是 `\n`）。
fn metricValue(text: []const u8, marker: []const u8) !u64 {
    const idx = std.mem.indexOf(u8, text, marker) orelse return error.MarkerNotFound;
    const rest = text[idx + marker.len ..];
    const end = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
    return std.fmt.parseInt(u64, std.mem.trim(u8, rest[0..end], " \t"), 10);
}

test "pool metrics: 借出/归还计入 zent_pool_* 文本" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();

    var store = user.persistence.UserStore.init(allocator, env.client);
    _ = try store.createUser("Alice", "alice@example.com", "hash", false, false, 1, 100);

    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try env.writePoolPrometheus(&aw.writer);
    const text = aw.writer.buffered();

    // :memory: 池钉死 1 条连接，查询全部归还后：在用 0、空闲 1。
    try std.testing.expect(std.mem.indexOf(u8, text, "zent_pool_in_use{pool=\"sqlite\"} 0") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "zent_pool_available{pool=\"sqlite\"} 1") != null);

    // 迁移借出 1 次 + createUser 至少 1 次 → 借出计数非零，且直方图 _count
    // 与 borrow_total 同源（同一个 bridge 快照）。
    const borrows = try metricValue(text, "zent_pool_borrow_total{pool=\"sqlite\"} ");
    try std.testing.expect(borrows >= 2);
    const hist_count = try metricValue(text, "zent_pool_borrow_wait_ms_count{pool=\"sqlite\"} ");
    try std.testing.expectEqual(borrows, hist_count);
    // 归还计数不小于借出计数（defer release 的迁移连接也算一次）。
    const releases = try metricValue(text, "zent_pool_release_total{pool=\"sqlite\"} ");
    try std.testing.expect(releases >= borrows);

    // 兼容面：驱动无关快照（zweq_db_pool_* 的来源）仍可用。
    const stats = env.poolStats().?;
    try std.testing.expectEqual(@as(usize, 1), stats.total);
    try std.testing.expectEqual(@as(usize, 0), stats.in_use);
}

test "pool metrics: /metrics 渲染拼接 zent_pool_* 段" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();

    const Source = struct {
        var env_ref: *Env = undefined;
        fn writePool(w: *std.Io.Writer) anyerror!void {
            return env_ref.writePoolPrometheus(w);
        }
    };
    Source.env_ref = &env;

    var m = metrics_mod.Metrics.init(std.testing.io);
    m.pool_prometheus_fn = Source.writePool;
    const body = try m.renderPrometheus(allocator, 0);
    defer allocator.free(body);

    try std.testing.expect(std.mem.indexOf(u8, body, "zweq_http_requests_total") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "zent_pool_in_use{pool=\"sqlite\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "# TYPE zent_pool_borrow_wait_ms histogram") != null);

    // 未注入来源时整段不出现（可选注入的语义）。
    var bare = metrics_mod.Metrics.init(std.testing.io);
    const plain = try bare.renderPrometheus(allocator, 0);
    defer allocator.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "zent_pool_") == null);
}
