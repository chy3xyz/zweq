//! 每请求 DB lease scope（zent 0.99.5 pool.lease()，见 src/db.zig 的 LeaseScope）。
//! 挂在 dbErrorGate 之后：lease 借出失败（池满 / 等待超时）要由它归类成 503 + Retry-After。
//! 只挂 threadlocal 标记（不借连接）；第一次 DB 操作才 borrow —— 无 DB 的请求不占连接。

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const db = @import("../db.zig");

pub fn leaseScope() http.Middleware {
    return .{ .func = leaseScopeFn };
}

fn leaseScopeFn(ctx: *http.Context, next: http.HandlerFn, _: ?*anyopaque) anyerror!void {
    var scope: db.LeaseScope = .{};
    db.beginLeaseScope(&scope);
    defer db.endLeaseScope(&scope);
    return next(ctx);
}
