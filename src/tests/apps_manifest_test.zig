//! apps 测试：manifest 校验 / 套餐 / 市场 / 模块声明（自 apps_test.zig 拆分，测试正文逐字搬运）。

const std = @import("common.zig").std;
const zigmodu = @import("common.zig").zigmodu;
const apps = @import("common.zig").apps;
const openMemory = @import("common.zig").openMemory;
const task = @import("common.zig").task;
const permission = @import("common.zig").permission;
const event_hub = apps.event_hub;
const zent = @import("common.zig").zent;

test "apps: manifest 解析 + 校验（合法/坏 menus/坏 permission/坏 JSON）" {
    const allocator = std.testing.allocator;
    var p = try apps.manifest.parse(allocator, "{\"permissions\":[\"sanyuan:session:read\"],\"menus\":[{\"label\":\"三源疗愈\",\"href\":\"/apps/sanyuan-healing\",\"permission\":\"sanyuan:session:read\"}],\"server\":{\"cmd\":\"bin/x\",\"health\":\"/healthz\"}}", "sanyuan-healing");
    defer p.deinit();
    try std.testing.expectEqual(@as(usize, 1), p.value.menus.len);
    try std.testing.expectEqualStrings("/apps/sanyuan-healing", p.value.menus[0].href);
    try std.testing.expect(p.value.server != null);

    try std.testing.expectError(error.InvalidManifest, apps.manifest.parse(allocator, "{\"menus\":[{\"label\":\"x\",\"href\":\"nope\"}]}", "sanyuan-healing"));
    try std.testing.expectError(error.InvalidManifest, apps.manifest.parse(allocator, "{\"permissions\":[\"bad\"]}", "sanyuan-healing"));
    try std.testing.expectError(error.InvalidManifest, apps.manifest.parse(allocator, "not json", "sanyuan-healing"));

    var p2 = try apps.manifest.parse(allocator, "", "sanyuan-healing");
    defer p2.deinit();
    try std.testing.expectEqual(@as(usize, 0), p2.value.menus.len);
}

test "apps: register 校验 manifest（坏 manifest → InvalidManifest）" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = apps.persistence.AppsStore.init(allocator, env.client);
    var svc = apps.service.AppsService.init(allocator, std.testing.io, &store);

    try std.testing.expectError(error.InvalidManifest, svc.register(1, .{
        .slug = "bad",
        .name = "x",
        .manifest = "{\"menus\":[{\"label\":\"x\",\"href\":\"nope\"}]}",
    }));
    const id = try svc.register(1, .{ .slug = "ok", .name = "ok", .manifest = "{\"menus\":[{\"label\":\"ok\",\"href\":\"/apps/ok\"}]}" });
    try std.testing.expect(id > 0);
}

test "apps: package 条目名安全校验 + SQL 迁移拆分" {
    const pkg = @import("../modules/app_platform/kernel/package.zig");
    try std.testing.expect(pkg.isSafeEntryName("manifest.json"));
    try std.testing.expect(pkg.isSafeEntryName("migrations/001_init.sql"));
    try std.testing.expect(!pkg.isSafeEntryName("../evil.txt"));
    try std.testing.expect(!pkg.isSafeEntryName("a/../../evil"));
    try std.testing.expect(!pkg.isSafeEntryName("/etc/passwd"));
    try std.testing.expect(!pkg.isSafeEntryName("a\\b"));
    try std.testing.expect(!pkg.isSafeEntryName(""));

    const stmts = try pkg.splitStatements(std.testing.allocator, "CREATE TABLE t (a TEXT); INSERT INTO t VALUES ('x;y'); -- c;\nUPDATE t SET a = 'z';\n");
    defer std.testing.allocator.free(stmts);
    try std.testing.expectEqual(@as(usize, 3), stmts.len);
    try std.testing.expectEqualStrings("CREATE TABLE t (a TEXT)", stmts[0]);
    try std.testing.expect(std.mem.indexOf(u8, stmts[1], "'x;y'") != null);
    try std.testing.expect(std.mem.indexOf(u8, stmts[2], "UPDATE t SET a = 'z'") != null);
}

test "apps: package.compareVersions" {
    const pkg = @import("../modules/app_platform/kernel/package.zig");
    try std.testing.expectEqual(@as(i32, 0), pkg.compareVersions("1.0.0", "1.0"));
    try std.testing.expectEqual(@as(i32, -1), pkg.compareVersions("1.0.0", "1.2.0"));
    try std.testing.expectEqual(@as(i32, 1), pkg.compareVersions("2.0.0", "1.9.9"));
    try std.testing.expectEqual(@as(i32, -1), pkg.compareVersions("1.0.0", "v1.0.1"));
    try std.testing.expectEqual(@as(i32, 1), pkg.compareVersions("1.10", "1.9"));
}

test "apps: 市场 列表/搜索/排序/评分/安装量" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = apps.persistence.AppsStore.init(allocator, env.client);
    var svc = apps.service.AppsService.init(allocator, std.testing.io, &store);

    _ = try svc.publishMarketItem(.{ .slug = "healing", .name = "三源疗愈", .summary = "健康理疗", .category = "健康" });
    _ = try svc.publishMarketItem(.{ .slug = "chatbot", .name = "聊天机器人", .summary = "AI 回复", .category = "AI" });

    const p1 = try svc.listMarket(.{ .q = "疗愈" });
    defer {
        for (p1.items) |r| r.free(allocator);
        allocator.free(p1.items);
    }
    try std.testing.expectEqual(@as(usize, 1), p1.total);
    try std.testing.expectEqualStrings("healing", p1.items[0].slug);

    const p2 = try svc.listMarket(.{ .category = "AI" });
    defer {
        for (p2.items) |r| r.free(allocator);
        allocator.free(p2.items);
    }
    try std.testing.expectEqual(@as(usize, 1), p2.total);
    try std.testing.expectEqualStrings("chatbot", p2.items[0].slug);

    try svc.rateMarket(1, "healing", 5, "好");
    try svc.rateMarket(1, "healing", 3, "改");
    try std.testing.expectError(error.InvalidRating, svc.rateMarket(1, "healing", 6, ""));
    try std.testing.expectError(error.NotFound, svc.rateMarket(1, "nope", 5, ""));

    const item = (try svc.getMarketItem("healing")).?;
    defer item.free(allocator);
    try std.testing.expectEqual(@as(i64, 1), item.rating_count);
    try std.testing.expectEqual(@as(i64, 3), item.rating_sum);

    svc.bumpMarketInstall("healing");
    svc.bumpMarketInstall("healing");
    const item2 = (try svc.getMarketItem("healing")).?;
    defer item2.free(allocator);
    try std.testing.expectEqual(@as(i64, 2), item2.installs);

    const p3 = try svc.listMarket(.{ .sort = "rating" });
    defer {
        for (p3.items) |r| r.free(allocator);
        allocator.free(p3.items);
    }
    try std.testing.expectEqualStrings("healing", p3.items[0].slug);
}

test "apps: manifest.modules 归一化 + 校验" {
    const allocator = std.testing.allocator;
    const j =
        \\{
        \\  "modules": [
        \\    {"name": "session", "title": "疗程",
        \\     "menus": [{"label": "疗程管理", "href": "/apps/x/session", "permission": "read"}],
        \\     "permissions": ["read", "write"],
        \\     "settings": [{"key": "api_key"}],
        \\     "events": ["session.created"]},
        \\    {"name": "course", "title": "课程"}
        \\  ],
        \\  "server": {"cmd": "bin/x"}
        \\}
    ;
    var p = try apps.manifest.parse(allocator, j, "sanyuan-healing");
    defer p.deinit();
    try std.testing.expectEqual(@as(usize, 2), p.value.modules.len);
    try std.testing.expectEqual(@as(usize, 1), p.value.menus.len);
    try std.testing.expectEqualStrings("session", p.value.menus[0].module);
    try std.testing.expectEqualStrings("sanyuan-healing:session:read", p.value.menus[0].permission);
    try std.testing.expectEqual(@as(usize, 2), p.value.permissions.len);
    try std.testing.expectEqualStrings("sanyuan-healing:session:write", p.value.permissions[1]);
    try std.testing.expectEqual(@as(usize, 1), p.value.settings.len);
    try std.testing.expectEqual(@as(usize, 1), p.value.events.len);

    // 重复 module 名、顶层混写、非法名、空 title、带 ':' 的 action → InvalidManifest
    try std.testing.expectError(error.InvalidManifest, apps.manifest.parse(allocator, "{\"modules\":[{\"name\":\"a\",\"title\":\"A\"},{\"name\":\"a\",\"title\":\"B\"}]}", "x"));
    try std.testing.expectError(error.InvalidManifest, apps.manifest.parse(allocator, "{\"menus\":[{\"label\":\"m\",\"href\":\"/x\"}],\"modules\":[{\"name\":\"a\",\"title\":\"A\"}]}", "x"));
    try std.testing.expectError(error.InvalidManifest, apps.manifest.parse(allocator, "{\"modules\":[{\"name\":\"Bad Name\",\"title\":\"A\"}]}", "x"));
    try std.testing.expectError(error.InvalidManifest, apps.manifest.parse(allocator, "{\"modules\":[{\"name\":\"a\",\"title\":\"\"}]}", "x"));
    try std.testing.expectError(error.InvalidManifest, apps.manifest.parse(allocator, "{\"modules\":[{\"name\":\"a\",\"title\":\"A\",\"permissions\":[\"has:colon\"]}]}", "x"));
}

test "apps: module 启停状态（AppModuleState）" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = apps.persistence.AppsStore.init(allocator, env.client);
    var svc = apps.service.AppsService.init(allocator, std.testing.io, &store);

    _ = try svc.register(1, .{
        .slug = "modx",
        .name = "ModX",
        .manifest = "{\"modules\":[{\"name\":\"alpha\",\"title\":\"Alpha\",\"permissions\":[\"read\"]},{\"name\":\"beta\",\"title\":\"Beta\"}]}",
    });
    try std.testing.expect(try svc.isModuleEnabled(1, "modx", "alpha"));
    try svc.setModuleEnabled(1, "modx", "alpha", false);
    try std.testing.expect(!try svc.isModuleEnabled(1, "modx", "alpha"));
    try std.testing.expect(try svc.isModuleEnabled(1, "modx", "beta"));
    try svc.setModuleEnabled(1, "modx", "alpha", true);
    try std.testing.expect(try svc.isModuleEnabled(1, "modx", "alpha"));
    try std.testing.expectError(error.ModuleNotFound, svc.setModuleEnabled(1, "modx", "nope", false));
}

test "apps: plan.modules 写入 / listPlans 返回" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = apps.persistence.AppsStore.init(allocator, env.client);
    var svc = apps.service.AppsService.init(allocator, std.testing.io, &store);

    _ = try svc.register(1, .{ .slug = "pm", .name = "PM" });
    _ = try svc.upsertPlan(1, "pm", "basic", "基础", 0, 30);
    try svc.setPlanModules(1, "pm", "basic", "alpha,beta");
    const plans = try svc.listPlans(1, "pm");
    defer {
        for (plans) |pl| pl.free(allocator);
        allocator.free(plans);
    }
    try std.testing.expectEqual(@as(usize, 1), plans.len);
    try std.testing.expectEqualStrings("alpha,beta", plans[0].modules);
}

test "apps: manifest.modules depends_on 校验" {
    const allocator = std.testing.allocator;
    const j =
        \\{"modules": [
        \\  {"name": "a", "title": "A"},
        \\  {"name": "b", "title": "B", "depends_on": ["a"]}
        \\]}
    ;
    var p = try apps.manifest.parse(allocator, j, "depapp");
    defer p.deinit();
    try std.testing.expectEqual(@as(usize, 1), p.value.modules[1].depends_on.len);

    try std.testing.expectError(error.InvalidManifest, apps.manifest.parse(allocator, "{\"modules\":[{\"name\":\"a\",\"title\":\"A\",\"depends_on\":[\"nope\"]}]}", "x"));
    try std.testing.expectError(error.InvalidManifest, apps.manifest.parse(allocator, "{\"modules\":[{\"name\":\"a\",\"title\":\"A\",\"depends_on\":[\"a\"]}]}", "x"));
    try std.testing.expectError(error.InvalidManifest, apps.manifest.parse(allocator, "{\"modules\":[{\"name\":\"a\",\"title\":\"A\",\"depends_on\":[\"b\"]},{\"name\":\"b\",\"title\":\"B\",\"depends_on\":[\"a\"]}]}", "x"));
}

test "apps: manifest.modules webview_url 归一化（顶层回退第一个 module）" {
    const allocator = std.testing.allocator;
    const j =
        \\{"modules": [
        \\  {"name": "alpha", "title": "Alpha", "webview_url": "https://h5.example/a"},
        \\  {"name": "beta", "title": "Beta", "webview_url": "https://h5.example/b"}
        \\]}
    ;
    var p = try apps.manifest.parse(allocator, j, "wv");
    defer p.deinit();
    try std.testing.expectEqualStrings("https://h5.example/a", p.value.webview_url);
    try std.testing.expectEqualStrings("https://h5.example/a", p.value.modules[0].webview_url);
}

test "apps: manifest.modules access 校验（tenant|user|public）" {
    const allocator = std.testing.allocator;
    var p = try apps.manifest.parse(allocator, "{\"modules\":[{\"name\":\"a\",\"title\":\"A\",\"access\":\"public\"}]}", "x");
    defer p.deinit();
    try std.testing.expectEqualStrings("public", p.value.modules[0].access);
    var p2 = try apps.manifest.parse(allocator, "{\"modules\":[{\"name\":\"a\",\"title\":\"A\"}]}", "x");
    defer p2.deinit();
    try std.testing.expectEqualStrings("tenant", p2.value.modules[0].access);
    try std.testing.expectError(error.InvalidManifest, apps.manifest.parse(allocator, "{\"modules\":[{\"name\":\"a\",\"title\":\"A\",\"access\":\"root\"}]}", "x"));
}
