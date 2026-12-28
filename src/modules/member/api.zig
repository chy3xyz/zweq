//! Admin-facing fan API — list/query WeChat fans of an account.

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const mw = @import("../../middleware_auth.zig");
const user_svc = @import("../user/service.zig");
const audit_svc = @import("../audit/service.zig");

const service = @import("service.zig");
const db_error = @import("../../middleware_db_error.zig");
const wechat_log = @import("../../services_wechat_log.zig");

const FanDto = struct {
    id: i64,
    account_id: i64,
    openid: []const u8,
    unionid: []const u8,
    nickname: []const u8,
    avatar: []const u8,
    subscribed: bool,
    subscribe_time: i64,
    created_at: i64,
};

fn toFanDto(row: service.FanRow) FanDto {
    return .{
        .id = row.id,
        .account_id = row.account_id,
        .openid = row.openid,
        .unionid = row.unionid,
        .nickname = row.nickname,
        .avatar = row.avatar,
        .subscribed = row.subscribed,
        .subscribe_time = row.subscribe_time,
        .created_at = row.created_at,
    };
}

pub fn MemberApi(comptime Service: type, comptime UserService: type) type {
    return struct {
        const Self = @This();
        svc: *Service,
        user_svc: *UserService,
        audit: *audit_svc.AuditService,
        default_tenant_id: i64,

        pub const module_name = "member";
        pub const nest: []const []const u8 = &.{};
        pub const State = Self;

        pub const routes: []const http.RouteSpec(Self) = &.{
            .{ .method = .GET, .path = "fans", .handler = http.wrapHandler(Self, list), .meta = .{ .permission = "member:read" } },
            .{ .method = .GET, .path = "fans/{id}", .handler = http.wrapHandler(Self, get), .meta = .{ .permission = "member:read" } },
            .{ .method = .GET, .path = "accounts/{id}/fans/tags", .handler = http.wrapHandler(Self, listTags), .meta = .{ .permission = "member:read" } },
            .{ .method = .POST, .path = "accounts/{id}/fans/tags", .handler = http.wrapHandler(Self, createTag), .meta = .{ .permission = "member:write" } },
            .{ .method = .POST, .path = "fans/tag", .handler = http.wrapHandler(Self, tagFan), .meta = .{ .permission = "member:write" } },
        };

        pub fn init(svc: *Service, users: *UserService, audit: *audit_svc.AuditService, default_tenant_id: i64) Self {
            return .{ .svc = svc, .user_svc = users, .audit = audit, .default_tenant_id = default_tenant_id };
        }

        fn tenantScope(ctx: *http.Context, self: *Self) i64 {
            return mw.authTenantIdOrDefault(ctx, self.default_tenant_id);
        }

        fn setAuditActor(ctx: *http.Context, self: *Self) !void {
            if (ctx.getAttr("audit_actor")) |a| {
                if (a.len > 0) return; // tokenVersionGuard 已查到同一行
            }
            const uid = ctx.userIdInt(i64) orelse return;
            const row_opt = self.user_svc.getUserById(uid) catch return;
            const row = row_opt orelse return;
            defer row.free(self.svc.allocator);
            try ctx.setAttr("audit_actor", row.name);
        }

        fn list(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            try setAuditActor(ctx, self);
            const tid = tenantScope(ctx, self);

            const account_raw = ctx.queryParam("account_id") orelse {
                try ctx.sendErrorResponse(400, 400, "缺少 account_id");
                return;
            };
            const account_id = std.fmt.parseInt(i64, account_raw, 10) catch {
                try ctx.sendErrorResponse(400, 400, "无效的 account_id");
                return;
            };
            const params = zigmodu.http.PageParams.parse(ctx, .{ .max_page_size = 100 });
            const keyword = ctx.queryParam("keyword");
            var subscribed_only = false;
            if (ctx.queryParam("subscribed")) |s| {
                subscribed_only = std.mem.eql(u8, s, "1") or std.mem.eql(u8, s, "true");
            }
            var result = self.svc.list(params.page, params.page_size, tid, account_id, keyword, subscribed_only) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            defer result.free(self.svc.allocator);

            const dtos = try zigmodu.http.Extract.toDtoList(ctx.allocator, result.items, FanDto, toFanDto);
            try zigmodu.http.sendPaged(ctx, dtos, @intCast(result.total), params, .ruoyi);
        }

        fn get(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            try setAuditActor(ctx, self);

            const id = ctx.paramInt(i64, "id") catch {
                try ctx.sendErrorResponse(400, 400, "无效的粉丝 ID");
                return;
            };
            const row_opt = self.svc.get(id) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            const row = row_opt orelse {
                try ctx.sendErrorResponse(404, 404, "粉丝不存在");
                return;
            };
            defer row.free(self.svc.allocator);
            try ctx.okValue(toFanDto(row));
        }

        fn listTags(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            try setAuditActor(ctx, self);
            const tid = mw.authTenantIdOrDefault(ctx, self.default_tenant_id);
            const account_id = ctx.paramInt(i64, "id") catch {
                try ctx.sendErrorResponse(400, 400, "无效的账号 ID");
                return;
            };
            const rows = self.svc.listWxTags(tid, account_id) catch |err| {
                var wechat_status: u16 = 400;
                const msg = switch (err) {
                    error.TagStoreUnavailable => "标签服务未就绪",
                    error.TokenCacheUnavailable => "access_token 缓存未就绪",
                    error.NotFound => "账号不存在",
                    error.WechatApiError => blk: {
                        wechat_status = wechat_log.statusForLastFailure();
                        break :blk "微信接口调用失败";
                    },
                    else => "操作失败",
                };
                if (wechat_status == 503) try ctx.setHeader("Retry-After", "1");
                try ctx.sendErrorResponse(wechat_status, wechat_status, msg);
                return;
            };
            // rows 的行/数组由 `TagStore.list` 用 store 分配器（进程 gpa）分配，`ctx.allocator` 是连接 arena（free 是 no-op）→ 用拥有者释放。
            defer {
                for (rows) |r| r.free(self.svc.allocator);
                self.svc.allocator.free(rows);
            }
            try ctx.okValue(.{ .items = rows });
        }

        fn createTag(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            try setAuditActor(ctx, self);
            const admin_id = ctx.userIdInt(i64) orelse return;
            const tid = mw.authTenantIdOrDefault(ctx, self.default_tenant_id);
            const account_id = ctx.paramInt(i64, "id") catch {
                try ctx.sendErrorResponse(400, 400, "无效的账号 ID");
                return;
            };
            const req = ctx.bindJson(struct { name: []const u8 }) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer ctx.allocator.free(req.name);
            const wx_tag_id = self.svc.createWxTag(tid, account_id, req.name) catch |err| {
                var wechat_status: u16 = 400;
                const msg = switch (err) {
                    error.InvalidName => "标签名不能为空",
                    error.TagStoreUnavailable => "标签服务未就绪",
                    error.TokenCacheUnavailable => "access_token 缓存未就绪",
                    error.NotFound => "账号不存在",
                    error.WechatApiError => blk: {
                        wechat_status = wechat_log.statusForLastFailure();
                        break :blk "微信接口调用失败";
                    },
                    else => "操作失败",
                };
                if (wechat_status == 503) try ctx.setHeader("Retry-After", "1");
                try ctx.sendErrorResponse(wechat_status, wechat_status, msg);
                return;
            };
            self.audit.log(admin_id, ctx.getAttr("audit_actor") orelse "", "member.tag.create", "member", account_id, "创建粉丝标签", zigmodu.http.RequestUtil.getRealIp(ctx), true, tid);
            try ctx.okValue(.{ .wx_tag_id = wx_tag_id });
        }

        fn tagFan(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            try setAuditActor(ctx, self);
            const admin_id = ctx.userIdInt(i64) orelse return;
            const tid = mw.authTenantIdOrDefault(ctx, self.default_tenant_id);
            const req = ctx.bindJson(struct { account_id: i64, openid: []const u8, tag_id: i64 }) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer ctx.allocator.free(req.openid);
            self.svc.tagFan(req.account_id, req.openid, req.tag_id) catch |err| {
                var wechat_status: u16 = 400;
                const msg = switch (err) {
                    error.InvalidOpenid => "openid 不能为空",
                    error.TokenCacheUnavailable => "access_token 缓存未就绪",
                    error.NotFound => "账号不存在",
                    error.WechatApiError => blk: {
                        wechat_status = wechat_log.statusForLastFailure();
                        break :blk "微信接口调用失败";
                    },
                    else => "操作失败",
                };
                if (wechat_status == 503) try ctx.setHeader("Retry-After", "1");
                try ctx.sendErrorResponse(wechat_status, wechat_status, msg);
                return;
            };
            self.audit.log(admin_id, ctx.getAttr("audit_actor") orelse "", "member.tag.fan", "member", req.account_id, "粉丝打标签", zigmodu.http.RequestUtil.getRealIp(ctx), true, tid);
            try ctx.ok("null");
        }
    };
}

pub const DefaultMemberApi = MemberApi(service.MemberService, user_svc.UserService);
