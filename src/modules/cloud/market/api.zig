//! market 子域 API：应用市场列表 / 发布 / 安装 + 远端同步 + 动态表查询路由处理器
//! （拆分自原 CloudApi 单体，处理函数正文逐字搬运；共享辅助经 ApiT 调用）。

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const db_error = @import("../../../middleware_db_error.zig");
const db_mod = @import("../../../db.zig");
const host = @import("../../../cloud_service.zig");

const MarketPackageRow = host.MarketPackageRow;

const MarketDto = struct {
    id: i64,
    name: []const u8,
    title: []const u8,
    version: []const u8,
    description: []const u8,
    download_url: []const u8,
    updated_at: i64,
};

fn toMarketDto(row: MarketPackageRow) MarketDto {
    return .{
        .id = row.id,
        .name = row.name,
        .title = row.title,
        .version = row.version,
        .description = row.description,
        .download_url = row.download_url,
        .updated_at = row.updated_at,
    };
}

const PublishPackageReq = struct {
    name: []const u8,
    title: []const u8,
    version: []const u8,
    description: []const u8,
    download_url: []const u8,
    checksum: []const u8 = "",
};

const InstallPackageReq = struct {
    account_id: i64,
};

const DynamicTableDto = struct {
    id: i64,
    module: []const u8,
    table_name: []const u8,
    title: []const u8,
    columns_json: []const u8,
};

/// 混入宿主：对宿主成员（setAuditActor / tenantScope）的跨文件调用改写为 ApiT.xxx 形式。
pub fn Mixin(comptime ApiT: type) type {
    return struct {
        const Self = ApiT;

        pub fn listMarket(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            try ApiT.setAuditActor(ctx, self);
            const tid = ApiT.tenantScope(ctx, self);

            const params = zigmodu.http.PageParams.parse(ctx, .{ .max_page_size = 100 });
            var result = self.svc.listMarket(params.page, params.page_size, tid) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            defer result.free(self.svc.allocator);
            const dtos = try zigmodu.http.Extract.toDtoList(ctx.allocator, result.items, MarketDto, toMarketDto);
            try zigmodu.http.sendPaged(ctx, dtos, @intCast(result.total), params, .ruoyi);
        }

        pub fn publishPackage(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            try ApiT.setAuditActor(ctx, self);
            const admin_id = ctx.userIdInt(i64) orelse return;
            const tid = ApiT.tenantScope(ctx, self);

            const req = ctx.bindJson(PublishPackageReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer {
                ctx.allocator.free(req.name);
                ctx.allocator.free(req.title);
                ctx.allocator.free(req.version);
                ctx.allocator.free(req.description);
                ctx.allocator.free(req.download_url);
                if (req.checksum.len > 0) ctx.allocator.free(req.checksum);
            }
            const id = self.svc.publishPackage(tid, req.name, req.title, req.version, req.description, req.download_url, req.checksum) catch |err| {
                const msg = switch (err) {
                    error.InvalidName => "包名不能为空",
                    error.InvalidUrl => "download_url 不允许（需 http(s) 且非内网地址）",
                    else => "操作失败",
                };
                try ctx.sendErrorResponse(400, 400, msg);
                return;
            };
            var d1: [128]u8 = undefined;
            const det1 = try std.fmt.bufPrint(&d1, "发布市场包 {s} v{s}", .{ req.name, req.version });
            self.audit.log(admin_id, ctx.getAttr("audit_actor") orelse "", "cloud.market.publish", "cloud", id, det1, zigmodu.http.RequestUtil.getRealIp(ctx), true, tid);
            try ctx.okValue(.{ .id = id });
        }

        pub fn installPackage(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            try ApiT.setAuditActor(ctx, self);
            const admin_id = ctx.userIdInt(i64) orelse return;
            const tid = ApiT.tenantScope(ctx, self);

            const name = ctx.pathParam("name") orelse {
                try ctx.sendErrorResponse(400, 400, "缺少包名");
                return;
            };
            const req = ctx.bindJson(InstallPackageReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            // 安装含远端产物下载（zwechat 同步阻塞 client）：投递远端 worker
            // 执行，handler 限时等待结果——前端要求同步拿到 module_id，这是
            // 该同步语义下的独立超时（见 CloudService.installPackageRemote）。
            const module_id = self.svc.installPackageRemote(tid, name, req.account_id, host.CloudService.install_remote_wait_ms) catch |err| {
                const msg = switch (err) {
                    error.InvalidName => "包名不能为空",
                    error.NotFound => "市场包不存在",
                    error.InvalidUrl => "市场包下载地址不允许（需 http(s) 且非内网地址）",
                    error.ChecksumMismatch => "产物校验失败（sha256 不匹配）",
                    error.DownloadFailed => "产物下载失败",
                    error.RemoteTimeout => "安装超时，请稍后在市场列表确认结果",
                    else => "操作失败",
                };
                try ctx.sendErrorResponse(400, 400, msg);
                return;
            };
            var d1: [128]u8 = undefined;
            const det1 = try std.fmt.bufPrint(&d1, "安装市场包 {s} → 模块 #{d}", .{ name, module_id });
            self.audit.log(admin_id, ctx.getAttr("audit_actor") orelse "", "cloud.market.install", "cloud", module_id, det1, zigmodu.http.RequestUtil.getRealIp(ctx), true, tid);
            try ctx.okValue(.{ .module_id = module_id });
        }

        pub fn remoteSyncMarket(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            try ApiT.setAuditActor(ctx, self);
            const admin_id = ctx.userIdInt(i64) orelse return;
            const tid = ApiT.tenantScope(ctx, self);

            if (!self.svc.isRemote()) {
                try ctx.sendErrorResponse(400, 400, "未配置远端云服务（ZWEQ_CLOUD_REMOTE_URL）");
                return;
            }
            // 异步化（202）：同步 zwechat client 的远端拉取投递后台 worker，
            // 立即返回；同步结果经市场列表可见，无前端调用点依赖 count。
            self.svc.syncMarketRemoteAsync(tid) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            self.audit.log(admin_id, ctx.getAttr("audit_actor") orelse "", "cloud.remote.sync", "cloud", 0, "提交云端市场同步任务", zigmodu.http.RequestUtil.getRealIp(ctx), true, tid);
            try ctx.respondEnvelope(202, 0, "ok", "{\"status\":\"accepted\"}");
        }

        pub fn listDynamicTables(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            try ApiT.setAuditActor(ctx, self);
            const tid = ApiT.tenantScope(ctx, self);

            const tables = self.svc.listDynamicTables(tid) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            defer {
                for (tables) |t| t.free(self.svc.allocator);
                self.svc.allocator.free(tables);
            }
            var dto_list = std.ArrayList(DynamicTableDto).empty;
            defer dto_list.deinit(ctx.allocator);
            for (tables) |t| {
                dto_list.append(ctx.allocator, .{
                    .id = t.id,
                    .module = t.module,
                    .table_name = t.table_name,
                    .title = t.title,
                    .columns_json = t.columns_json,
                }) catch |svc_err| return db_mod.toServiceError(svc_err);
            }
            try ctx.okValue(dto_list.items);
        }

        pub fn queryDynamicTable(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            try ApiT.setAuditActor(ctx, self);
            const tid = ApiT.tenantScope(ctx, self);
            const table = ctx.pathParam("table") orelse {
                try ctx.sendErrorResponse(400, 400, "缺少表名");
                return;
            };
            const params = zigmodu.http.PageParams.parse(ctx, .{ .max_page_size = 100 });
            var rows = self.svc.queryDynamicTable(ctx.allocator, tid, table, params.page, params.page_size) catch |err| {
                const msg = switch (err) {
                    error.NotFound => "动态表未注册",
                    error.InvalidName => "非法表名",
                    else => "操作失败",
                };
                try ctx.sendErrorResponse(400, 400, msg);
                return;
            };
            defer rows.free(ctx.allocator);

            // 把 cells 重排成 rows[row][col] 二维结构，便于 jsonStruct 序列化。
            var rows_2d = std.ArrayList([]const []const u8).empty;
            defer rows_2d.deinit(ctx.allocator);
            var i: usize = 0;
            while (i < rows.row_count) : (i += 1) {
                rows_2d.append(ctx.allocator, rows.cells[i * rows.column_count .. (i + 1) * rows.column_count]) catch |svc_err| return db_mod.toServiceError(svc_err);
            }
            try ctx.okValue(.{
                .columns = rows.columns,
                .rows = rows_2d.items,
                .total = rows.row_count,
            });
        }
    };
}
