//! App Bridge handler 共用的小工具：统一错误响应（原 bridge.zig 内的 reject）。

const zigmodu = @import("zmodu");
const http = zigmodu.http;

pub fn reject(ctx: *http.Context, status: u16, msg: []const u8) !void {
    try ctx.sendErrorResponse(status, status, msg);
}
