//! `/health/live` 快速通道：作为链上第一个中间件，直接 200 返回（`{"code":0,
//! "msg":"success","data":{"status":"UP"}}`），跳过其余 17 层中间件
//! （tracing/real_ip/request_log/metrics/envelope/db_error/lease/budget/access_log/
//! cors/license/app_proxy/jwt/permission/tokenVersion/subscription/module/appProxy）。
//!
//! 语义：liveness 探针只回答「进程还活着」，不触库、不鉴权、不记录指标。
//! body 与原来 `ctx.okValue(.{ .status = "UP" })` 逐字节一致（49 字节）。
//! `/api/v1/health/ready` 仍走完整链（它要探库）。

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;

const body = "{\"code\":0,\"msg\":\"success\",\"data\":{\"status\":\"UP\"}}";

pub fn middleware() http.Middleware {
    return .{ .func = handle };
}

fn handle(ctx: *http.Context, next: http.HandlerFn, _: ?*anyopaque) anyerror!void {
    if (ctx.method == .GET) {
        const raw = ctx.raw_path;
        if (std.mem.eql(u8, raw, "/health/live") or std.mem.eql(u8, raw, "/api/v1/health/live")) {
            try ctx.json(200, body);
            return;
        }
    }
    try next(ctx);
}
