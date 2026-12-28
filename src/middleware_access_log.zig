//! Access-log middleware — structured per-request logs backed by zigmodu's
//! AccessLogger (which redacts Authorization/Cookie headers).

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;

/// 环形访问日志默认关闭：4096 条 ring 每个请求 mutex + 5 次 dupe，但没有任何读路径
/// （getEntries 未被消费）——纯热路径成本。`ZWEQ_ACCESS_LOG=1` 开启。
var access_log_enabled_cache: ?bool = null;
fn accessLogEnabled() bool {
    if (access_log_enabled_cache) |v| return v;
    const raw = std.c.getenv("ZWEQ_ACCESS_LOG") orelse {
        access_log_enabled_cache = false;
        return false;
    };
    const v = std.mem.span(raw);
    const on = std.mem.eql(u8, v, "1") or std.mem.eql(u8, v, "true") or std.mem.eql(u8, v, "yes");
    access_log_enabled_cache = on;
    return on;
}

pub const AccessLog = struct {
    logger: http.AccessLogger,

    pub fn init(allocator: std.mem.Allocator, max_entries: usize) AccessLog {
        return .{ .logger = http.AccessLogger.init(allocator, max_entries) };
    }

    pub fn deinit(self: *AccessLog) void {
        self.logger.deinit();
    }

    pub fn middleware(self: *AccessLog) http.Middleware {
        if (!accessLogEnabled()) return .{ .func = passThrough };
        return .{
            .func = http.accessLogMiddleware(&self.logger),
            .user_data = &self.logger,
        };
    }

    fn passThrough(ctx: *http.Context, next: http.HandlerFn, _: ?*anyopaque) anyerror!void {
        try next(ctx);
    }
};
