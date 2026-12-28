//! 用户凭证版本缓存（src/middleware_user_cache.zig + tokenVersionGuard）：
//! 命中免 DB；bumpTokenVersion 后同进程立即失效。

const std = @import("common.zig").std;
const zigmodu = @import("common.zig").zigmodu;
const user = @import("common.zig").user;
const openMemory = @import("common.zig").openMemory;
const user_cache = @import("../middleware_user_cache.zig");

test "user cache: tokenVersionGuard 命中缓存不查库，bump 后立即 401" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = user.persistence.UserStore.init(allocator, env.client);
    var sec = zigmodu.security.AppSecurity.init(allocator, std.testing.io, .{ .jwt_secret = "testkit-secret" });
    const uid = try store.createUser("Cache Alice", "cache@x.com", "hash", false, false, 1, 100);
    user_cache.enable(std.testing.io);
    defer user_cache.disable();
    user_cache.put(uid, 0, "Cache Alice");

    const Whoami = struct {
        fn h(ctx: *zigmodu.http.Context) !void {
            try ctx.jsonStruct(200, .{ .code = 0, .msg = "", .data = .{ .actor = ctx.getAttr("audit_actor") orelse "" } });
        }
    };
    var server = zigmodu.http.Server.init(std.testing.io, allocator, 0);
    defer server.deinit();
    var app_state: void = {};
    var router = zigmodu.http.Router(void).init(std.testing.io, allocator, &server, &app_state);
    defer router.deinit();
    var v1 = router.scope("/api/v1");
    var guarded = try v1.use(zigmodu.http.http_middleware.jwtAuthWithSecurity(&sec.module));
    guarded = try guarded.use(@import("../middleware_auth.zig").tokenVersionGuard(&sec, &store));
    try guarded.get("whoami", Whoami.h, null);

    var uid_buf: [32]u8 = undefined;
    const token = try sec.module.generateTokenWithTenantAndVersion(try std.fmt.bufPrint(&uid_buf, "{d}", .{uid}), &.{}, "1", 0);
    defer allocator.free(token);
    var hdr: [512]u8 = undefined;
    const auth_header = try std.fmt.bufPrint(&hdr, "Bearer {s}", .{token});

    var ok = try zigmodu.http.Testkit.dispatchOpts(&server, .GET, "/api/v1/whoami", .{ .headers = &.{.{ "authorization", auth_header }} });
    defer ok.deinit(allocator);
    try std.testing.expectEqual(@as(u16, 200), ok.status_code);
    try std.testing.expect(std.mem.indexOf(u8, ok.body, "Cache Alice") != null);

    const now = zigmodu.time.wallClockSeconds(std.testing.io);
    try store.bumpTokenVersion(uid, now);
    var denied = try zigmodu.http.Testkit.dispatchOpts(&server, .GET, "/api/v1/whoami", .{ .headers = &.{.{ "authorization", auth_header }} });
    defer denied.deinit(allocator);
    try std.testing.expectEqual(@as(u16, 401), denied.status_code);
}
