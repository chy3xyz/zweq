//! 租户级模块闸门（middleware/module_gate.zig）行为测试：
//! 无登记行放行、active 放行、disabled → 403 且不调用 next、核心模块禁止停用。

const std = @import("common.zig").std;
const zigmodu = @import("common.zig").zigmodu;
const appmod = @import("common.zig").appmod;
const openMemory = @import("common.zig").openMemory;
const module_gate = @import("../middleware/module_gate.zig");

var reached = false;

fn nextFn(_: *zigmodu.http.Context) anyerror!void {
    reached = true;
}

fn catalogFor(allocator: std.mem.Allocator, mod: []const u8) !zigmodu.http.comptime_router.CatalogSlot {
    const cr = zigmodu.http.comptime_router;
    const entries = try allocator.alloc(cr.CatalogEntry, 1);
    entries[0] = .{
        .method = .GET,
        .path = try allocator.dupe(u8, "api/v1/probe"),
        .auth = .jwt,
        .module = mod,
    };
    var slot: cr.CatalogSlot = .{};
    slot.set(.{ .allocator = allocator, .entries = entries });
    return slot;
}

test "module_gate: 无登记行 → 放行；active → 放行；disabled → 403 且不进 handler" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var module_store = appmod.persistence.ModuleStore.init(allocator, env.client);
    var svc = appmod.service.ModuleService.init(allocator, std.testing.io, &module_store);

    var slot = try catalogFor(allocator, "coupon");
    defer slot.deinit();
    const mw = module_gate.moduleGate(&slot, &svc, 1);

    // 1) 未登记（没有 AppModule 行）→ 默认启用，向后兼容。
    reached = false;
    var c1 = try zigmodu.http.Context.init(allocator, .GET, "/api/v1/probe");
    defer c1.deinit();
    try mw.func(&c1, nextFn, mw.user_data);
    try std.testing.expect(reached);

    // 2) 登记并保持 active → 放行。
    _ = try svc.register(1, "coupon", "优惠券", "1.0.0");
    reached = false;
    var c2 = try zigmodu.http.Context.init(allocator, .GET, "/api/v1/probe");
    defer c2.deinit();
    try mw.func(&c2, nextFn, mw.user_data);
    try std.testing.expect(reached);

    // 3) 停用 → 403，next 不被调用。
    const row = (try module_store.getModuleByName(1, "coupon")).?;
    defer row.free(allocator);
    try svc.updateModule(1, row.id, "优惠券", "1.0.0", "disabled");
    reached = false;
    var c3 = try zigmodu.http.Context.init(allocator, .GET, "/api/v1/probe");
    defer c3.deinit();
    try mw.func(&c3, nextFn, mw.user_data);
    try std.testing.expect(!reached);
    try std.testing.expectEqual(@as(u16, 403), c3.status_code);

    // 4) 重新启用 → 放行。
    try svc.updateModule(1, row.id, "优惠券", "1.0.0", "active");
    reached = false;
    var c4 = try zigmodu.http.Context.init(allocator, .GET, "/api/v1/probe");
    defer c4.deinit();
    try mw.func(&c4, nextFn, mw.user_data);
    try std.testing.expect(reached);
}

test "module_gate: 按租户隔离（tenant 2 的停用不影响 tenant 1）" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var module_store = appmod.persistence.ModuleStore.init(allocator, env.client);
    var svc = appmod.service.ModuleService.init(allocator, std.testing.io, &module_store);

    _ = try svc.register(2, "coupon", "优惠券", "1.0.0");
    const row = (try module_store.getModuleByName(2, "coupon")).?;
    defer row.free(allocator);
    try svc.updateModule(2, row.id, "优惠券", "1.0.0", "disabled");

    var slot = try catalogFor(allocator, "coupon");
    defer slot.deinit();
    const mw = module_gate.moduleGate(&slot, &svc, 1);

    // tenant 1 的请求：tenant 1 无登记行 → 放行。
    reached = false;
    var c1 = try zigmodu.http.Context.init(allocator, .GET, "/api/v1/probe");
    defer c1.deinit();
    try mw.func(&c1, nextFn, mw.user_data);
    try std.testing.expect(reached);

    // tenant 2 的请求：attr tenant_id=2 → disabled → 403。
    reached = false;
    var c2 = try zigmodu.http.Context.init(allocator, .GET, "/api/v1/probe");
    defer c2.deinit();
    try c2.setAttr("tenant_id", "2");
    try mw.func(&c2, nextFn, mw.user_data);
    try std.testing.expect(!reached);
    try std.testing.expectEqual(@as(u16, 403), c2.status_code);
}

test "module_gate: 核心模块不允许停用（防管理员把自己锁在门外）" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var module_store = appmod.persistence.ModuleStore.init(allocator, env.client);
    var svc = appmod.service.ModuleService.init(allocator, std.testing.io, &module_store);
    try svc.seedBuiltins(1);

    const auth_row = (try module_store.getModuleByName(1, "module")).?;
    defer auth_row.free(allocator);
    try std.testing.expectError(error.ModuleProtected, svc.updateModule(1, auth_row.id, "module", "1.0.0", "disabled"));
    // 非核心模块可以停用。
    _ = try svc.register(1, "coupon", "优惠券", "1.0.0");
    const coupon_row = (try module_store.getModuleByName(1, "coupon")).?;
    defer coupon_row.free(allocator);
    try svc.updateModule(1, coupon_row.id, "优惠券", "1.0.0", "disabled");
    try std.testing.expect(!try svc.isEnabled(1, "coupon"));
    try std.testing.expect(try svc.isEnabled(1, "module"));
}
