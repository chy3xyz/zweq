//! wallet 子域 API：粉丝钱包余额查询（处理函数正文逐字搬运自原 PaymentApi 单体）。

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const db_error = @import("../../../middleware_db_error.zig");

const WalletDto = struct {
    account_id: i64,
    fan_id: i64,
    balance: i64,
};

pub fn Mixin(comptime ApiT: type) type {
    return struct {
        const Self = ApiT;

        pub fn wallet(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            try ApiT.setAuditActor(ctx, self);
            const tid = ApiT.tenantScope(ctx, self);

            const account_raw = ctx.queryParam("account_id") orelse {
                try ctx.sendErrorResponse(400, 400, "缺少 account_id");
                return;
            };
            const account_id = std.fmt.parseInt(i64, account_raw, 10) catch {
                try ctx.sendErrorResponse(400, 400, "无效的 account_id");
                return;
            };
            const fan_raw = ctx.queryParam("fan_id") orelse "0";
            const fan_id = std.fmt.parseInt(i64, fan_raw, 10) catch 0;
            const row_opt = self.svc.walletBalance(tid, account_id, fan_id) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            defer if (row_opt) |r| r.free(self.svc.allocator);
            const row = row_opt orelse {
                try ctx.okValue(WalletDto{ .account_id = account_id, .fan_id = fan_id, .balance = 0 });
                return;
            };
            try ctx.okValue(WalletDto{ .account_id = row.account_id, .fan_id = row.fan_id, .balance = std.fmt.parseInt(i64, row.balance, 10) catch 0 });
        }
    };
}
