//! 交易域 · 收货地址子域处理器：新增 / 列表 / 修改 / 删除 / 设默认。

const zigmodu = @import("zmodu");
const http = zigmodu.http;
const dto = @import("model.zig");
const db_error = @import("../../../../apps_core.zig").middleware.db_error;
const AddressReq = dto.AddressReq;
const AddressDto = dto.AddressDto;
const toAddressDto = dto.toAddressDto;

pub fn Mixin(comptime ApiT: type) type {
    return struct {
        const Self = ApiT;

        pub fn addressCreate(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = ApiT.tenantScope(ctx, self);
            const req = ctx.bindJson(AddressReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer {
                ctx.allocator.free(req.openid);
                ctx.allocator.free(req.name);
                ctx.allocator.free(req.mobile);
                ctx.allocator.free(req.region);
                ctx.allocator.free(req.detail);
            }
            const id = self.svc.createAddress(tid, 0, .{ .openid = req.openid, .name = req.name, .mobile = req.mobile, .region = req.region, .detail = req.detail, .is_default = req.is_default }) catch |err| {
                try ctx.sendErrorResponse(400, 400, @errorName(err));
                return;
            };
            try ctx.okValue(.{ .id = id });
        }

        pub fn addressList(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = ApiT.tenantScope(ctx, self);
            const openid = ctx.query.get("openid") orelse {
                try ctx.sendErrorResponse(400, 400, "缺少 openid");
                return;
            };
            const rows = self.svc.listAddresses(tid, openid) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            defer {
                for (rows) |r| r.free(self.svc.allocator);
                if (rows.len > 0) self.svc.allocator.free(rows);
            }
            const dtos = try zigmodu.http.Extract.toDtoList(ctx.allocator, rows, AddressDto, toAddressDto);
            try ctx.okValue(dtos);
        }

        pub fn addressDelete(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = ApiT.tenantScope(ctx, self);
            const id = ctx.paramInt(i64, "id") catch {
                try ctx.sendErrorResponse(400, 400, "无效的地址 ID");
                return;
            };
            const buyer_owned = ApiT.cOpenid(ctx, self);
            defer if (buyer_owned) |b| self.svc.allocator.free(b);
            const openid_query = ctx.query.get("openid") orelse "";
            const openid = buyer_owned orelse openid_query;
            if (openid.len == 0) {
                try ctx.sendErrorResponse(400, 400, "缺少 openid");
                return;
            }
            self.svc.deleteAddress(tid, openid, id) catch |err| {
                const msg = switch (err) {
                    error.NotFound => "地址不存在",
                    else => @errorName(err),
                };
                try ctx.sendErrorResponse(400, 400, msg);
                return;
            };
            try ctx.ok("null");
        }

        pub fn addressUpdate(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = ApiT.tenantScope(ctx, self);
            const id = ctx.paramInt(i64, "id") catch {
                try ctx.sendErrorResponse(400, 400, "无效的地址 ID");
                return;
            };
            const req = ctx.bindJson(AddressReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer {
                ctx.allocator.free(req.openid);
                ctx.allocator.free(req.name);
                ctx.allocator.free(req.mobile);
                ctx.allocator.free(req.region);
                ctx.allocator.free(req.detail);
            }
            self.svc.updateAddress(tid, req.openid, id, .{
                .name = req.name,
                .mobile = req.mobile,
                .region = req.region,
                .detail = req.detail,
                .is_default = req.is_default,
            }) catch |err| {
                const msg = switch (err) {
                    error.NotFound => "地址不存在",
                    error.InvalidInput => "参数无效",
                    else => @errorName(err),
                };
                try ctx.sendErrorResponse(400, 400, msg);
                return;
            };
            try ctx.ok("null");
        }

        pub fn addressSetDefault(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            const tid = ApiT.tenantScope(ctx, self);
            const id = ctx.paramInt(i64, "id") catch {
                try ctx.sendErrorResponse(400, 400, "无效的地址 ID");
                return;
            };
            const openid_owned = ApiT.cOpenid(ctx, self);
            defer if (openid_owned) |o_| self.svc.allocator.free(o_);
            const openid = openid_owned orelse {
                try ctx.sendErrorResponse(401, 401, "缺少 openid");
                return;
            };
            self.svc.setAddressDefault(tid, openid, id) catch |err| {
                const msg = switch (err) {
                    error.NotFound => "地址不存在",
                    error.InvalidInput => "无权操作该地址",
                    else => @errorName(err),
                };
                try ctx.sendErrorResponse(400, 400, msg);
                return;
            };
            try ctx.ok("null");
        }
    };
}
