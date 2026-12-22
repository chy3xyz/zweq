//! Persistence over the zent Client — 会员卡等级 + 会员积分账户。

const std = @import("std");
const zent = @import("zent");
const crud = zent.crud_helpers;
const model = @import("model.zig");
const schema = @import("../../apps_core.zig").schema;
const db_mod = @import("../../apps_core.zig").db;

const graph = zent.codegen.graph.buildGraph(&.{ model.MemberCardLevel, model.MemberAccount });
pub const infos = graph.types;
pub const Client = schema.Client;
pub const MemberCardLevelInfo = infos[0];
pub const MemberAccountInfo = infos[1];

pub const MemberCardLevelRow = struct {
    id: i64,
    account_id: i64,
    name: []const u8,
    level: i64,
    discount: i64,
    points_ratio: i64,
    threshold: i64,
    status: i64,
    created_at: i64,

    pub fn free(self: MemberCardLevelRow, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
    }
};

pub const MemberAccountRow = struct {
    id: i64,
    account_id: i64,
    openid: []const u8,
    level_id: i64,
    points: i64,
    total_points: i64,
    created_at: i64,

    pub fn free(self: MemberAccountRow, allocator: std.mem.Allocator) void {
        allocator.free(self.openid);
    }
};

pub const LevelListResult = struct {
    items: []MemberCardLevelRow,
    total: i64,

    pub fn free(self: *LevelListResult, allocator: std.mem.Allocator) void {
        for (self.items) |r| r.free(allocator);
        allocator.free(self.items);
    }
};

pub const MemberAccountListResult = struct {
    items: []MemberAccountRow,
    total: i64,

    pub fn free(self: *MemberAccountListResult, allocator: std.mem.Allocator) void {
        for (self.items) |r| r.free(allocator);
        allocator.free(self.items);
    }
};

pub const MemberCardStore = struct {
    allocator: std.mem.Allocator,
    client: Client,

    pub fn init(allocator: std.mem.Allocator, client: Client) MemberCardStore {
        return .{ .allocator = allocator, .client = client };
    }

    fn dupLevel(self: *MemberCardStore, e: anytype) !MemberCardLevelRow {
        const name = try self.allocator.dupe(u8, e.name);
        errdefer self.allocator.free(name);
        return .{
            .id = e.id,
            .account_id = e.account_id,
            .name = name,
            .level = e.level,
            .discount = e.discount,
            .points_ratio = e.points_ratio,
            .threshold = e.threshold,
            .status = e.status,
            .created_at = e.created_at orelse 0,
        };
    }

    fn dupAccount(self: *MemberCardStore, e: anytype) !MemberAccountRow {
        const openid = try self.allocator.dupe(u8, e.openid);
        errdefer self.allocator.free(openid);
        return .{
            .id = e.id,
            .account_id = e.account_id,
            .openid = openid,
            .level_id = e.level_id,
            .points = e.points,
            .total_points = e.total_points,
            .created_at = e.created_at orelse 0,
        };
    }

    // ── 卡等级 ───────────────────────────────────────────────

    pub fn createLevel(self: *MemberCardStore, tenant_id: i64, account_id: i64, name: []const u8, level: i64, discount: i64, points_ratio: i64, threshold: i64, status: i64, now: i64) !i64 {
        var row = try crud.create(self.client.member_card_level, .{
            .tenant_id = tenant_id,
            .account_id = account_id,
            .name = name,
            .level = level,
            .discount = discount,
            .points_ratio = points_ratio,
            .threshold = threshold,
            // 显式写入，不依赖 DB 默认值（迁移加的列在老库上是 nullable）。
            .status = status,
            .created_at = now,
            .updated_at = now,
        });
        defer self.client.member_card_level.deinitRow(&row);
        return row.id;
    }

    /// 启停等级：1 启用 / 0 停用。
    pub fn setLevelStatus(self: *MemberCardStore, id: i64, status: i64, now: i64) !bool {
        const preds = self.client.member_card_level.predicates;
        const affected = try crud.update(self.client.member_card_level, .{
            .status = status,
            .updated_at = now,
        }, .{preds.idEQ(.{ .int = id })});
        return affected > 0;
    }

    pub fn getLevel(self: *MemberCardStore, id: i64) !?MemberCardLevelRow {
        const preds = self.client.member_card_level.predicates;
        var entity = (try crud.first(self.client.member_card_level, .{preds.idEQ(.{ .int = id })})) orelse return null;
        defer self.client.member_card_level.deinitRow(&entity);
        return try self.dupLevel(entity);
    }

    /// 当前累计积分对应的最高等级（升级依据 threshold）。
    pub fn levelForPoints(self: *MemberCardStore, tenant_id: i64, account_id: i64, total_points: i64) !?MemberCardLevelRow {
        var q = self.client.member_card_level.Query();
        defer q.deinit();
        const preds = self.client.member_card_level.predicates;
        _ = try q.Where(.{preds.tenant_idEQ(.{ .int = tenant_id })});
        _ = try q.Where(.{preds.account_idEQ(.{ .int = account_id })});
        _ = try q.Where(.{preds.thresholdLTE(.{ .int = total_points })});
        _ = try q.OrderBy(&[_]zent.sql.Order{zent.sql.OrderDesc("threshold")});
        _ = q.Limit(1);
        const entity_opt = try q.First();
        var entity = entity_opt orelse return null;
        defer self.client.member_card_level.deinitRow(&entity);
        return try self.dupLevel(entity);
    }

    /// `status` 为 -1 表示不过滤；0 停用 / 1 启用。
    pub fn listLevels(self: *MemberCardStore, page: usize, page_size: usize, tenant_id: i64, account_id: i64, keyword: []const u8, status: i64) !LevelListResult {
        var q = self.client.member_card_level.Query();
        defer q.deinit();
        const preds = self.client.member_card_level.predicates;
        _ = try q.Where(.{preds.tenant_idEQ(.{ .int = tenant_id })});
        _ = try q.Where(.{preds.account_idEQ(.{ .int = account_id })});
        if (keyword.len > 0) _ = try q.Where(.{preds.nameContainsEscaped(keyword)});
        if (status >= 0) _ = try q.Where(.{preds.statusEQ(.{ .int = status })});
        _ = try q.OrderBy(&[_]zent.sql.Order{zent.sql.OrderAsc("level")});
        var paged = try q.paged(page, page_size);
        defer paged.deinit();
        var out = try self.allocator.alloc(MemberCardLevelRow, paged.items.items.len);
        var n: usize = 0;
        errdefer {
            for (out[0..n]) |r| r.free(self.allocator);
            self.allocator.free(out);
        }
        for (paged.items.items) |e| {
            out[n] = try self.dupLevel(e);
            n += 1;
        }
        return .{ .items = out, .total = paged.total };
    }

    // ── 管理端更新/删除 ─────────────────────────────────────

    /// 按 id 取单条（tenant 过滤），供 service 校验存在性与管理端更新/删除
    /// （跨租户不可见，效果同 NotFound）。
    pub fn getById(self: *MemberCardStore, tenant_id: i64, id: i64) !?MemberCardLevelRow {
        const preds = self.client.member_card_level.predicates;
        var entity = (try crud.first(self.client.member_card_level, .{ preds.tenant_idEQ(.{ .int = tenant_id }), preds.idEQ(.{ .int = id }) })) orelse return null;
        defer self.client.member_card_level.deinitRow(&entity);
        return try self.dupLevel(entity);
    }

    /// 整体更新等级（account 作用域不变：account_id 不参与更新）。
    /// 返回受影响行数（调用方已先经 `getById` 校验存在性，0 行视为幂等成功）。
    pub fn updateLevel(self: *MemberCardStore, id: i64, name: []const u8, level: i64, discount: i64, points_ratio: i64, threshold: i64, status: i64, now: i64) !usize {
        const preds = self.client.member_card_level.predicates;
        return crud.update(self.client.member_card_level, .{
            .name = name,
            .level = level,
            .discount = discount,
            .points_ratio = points_ratio,
            .threshold = threshold,
            // 显式写入，不依赖 DB 默认值（迁移加的列在老库上是 nullable）。
            .status = status,
            .updated_at = now,
        }, .{preds.idEQ(.{ .int = id })});
    }

    /// 删除等级（不级联）。调用方应先确认无会员引用（`countMembersByLevel`）。
    pub fn deleteLevel(self: *MemberCardStore, id: i64) !void {
        const preds = self.client.member_card_level.predicates;
        _ = try crud.delete(self.client.member_card_level, .{preds.idEQ(.{ .int = id })});
    }

    /// 引用该等级的会员账户数（删除守卫：>0 时禁止删除）。
    pub fn countMembersByLevel(self: *MemberCardStore, level_id: i64) !i64 {
        var q = self.client.member_account.Query();
        defer q.deinit();
        const preds = self.client.member_account.predicates;
        _ = try q.Where(.{preds.level_idEQ(.{ .int = level_id })});
        return try q.Count();
    }

    // ── 会员账户 ─────────────────────────────────────────────

    pub fn getAccountByOpenid(self: *MemberCardStore, tenant_id: i64, account_id: i64, openid: []const u8) !?MemberAccountRow {
        var q = self.client.member_account.Query();
        defer q.deinit();
        const preds = self.client.member_account.predicates;
        _ = try q.Where(.{preds.tenant_idEQ(.{ .int = tenant_id })});
        _ = try q.Where(.{preds.account_idEQ(.{ .int = account_id })});
        _ = try q.Where(.{preds.openidEQ(.{ .string = openid })});
        const entity_opt = try q.First();
        var entity = entity_opt orelse return null;
        defer self.client.member_account.deinitRow(&entity);
        return try self.dupAccount(entity);
    }

    pub fn createAccount(self: *MemberCardStore, tenant_id: i64, account_id: i64, openid: []const u8, level_id: i64, now: i64) !i64 {
        var row = try crud.create(self.client.member_account, .{
            .tenant_id = tenant_id,
            .account_id = account_id,
            .openid = openid,
            .level_id = level_id,
            .points = 0,
            .total_points = 0,
            .created_at = now,
            .updated_at = now,
        });
        defer self.client.member_account.deinitRow(&row);
        return row.id;
    }

    /// 原子积分增减（单条 UPDATE）：points += delta，total_points += max(delta,0)。
    /// delta<0 时带 `points >= ?` 下限守卫（points + delta >= 0 ⇔ points >= -delta），
    /// 并发消耗不会扣穿 0；两个字段同条语句更新，不存在部分成功。
    pub fn adjustPoints(self: *MemberCardStore, account_id: i64, delta: i64) !bool {
        const preds = self.client.member_account.predicates;
        var upd = self.client.member_account.Update();
        defer upd.deinit();
        _ = try upd.setExprArgs("points", "points + ?", &.{.{ .int = delta }});
        _ = try upd.setExprArgs("total_points", "total_points + ?", &.{.{ .int = @max(delta, 0) }});
        if (delta < 0) {
            _ = try upd.Where(.{
                preds.idEQ(.{ .int = account_id }),
                zent.sql.RawArgs("points >= ?", &.{.{ .int = -delta }}),
            });
        } else {
            _ = try upd.Where(.{preds.idEQ(.{ .int = account_id })});
        }
        const affected = try upd.Save();
        return affected > 0;
    }

    /// 设置等级（升级/降级）。
    pub fn setLevel(self: *MemberCardStore, account_id: i64, level_id: i64) !void {
        const preds = self.client.member_account.predicates;
        var upd = self.client.member_account.Update();
        defer upd.deinit();
        _ = try upd.set("level_id", .{ .int = level_id });
        _ = try upd.Where(.{preds.idEQ(.{ .int = account_id })});
        _ = try upd.Save();
    }

    pub fn listAccounts(self: *MemberCardStore, page: usize, page_size: usize, tenant_id: i64, account_id: i64, keyword: []const u8) !MemberAccountListResult {
        return self.listAccountsBudget(page, page_size, tenant_id, account_id, keyword, null);
    }

    /// listAccounts 的请求预算版（budget_ms = ctx.deadline_ms，null = 无界）。
    pub fn listAccountsBudget(self: *MemberCardStore, page: usize, page_size: usize, tenant_id: i64, account_id: i64, keyword: []const u8, budget_ms: ?i64) !MemberAccountListResult {
        var q = self.client.member_account.Query();
        defer q.deinit();
        db_mod.applyDeadline(&q, budget_ms);
        const preds = self.client.member_account.predicates;
        _ = try q.Where(.{preds.tenant_idEQ(.{ .int = tenant_id })});
        _ = try q.Where(.{preds.account_idEQ(.{ .int = account_id })});
        if (keyword.len > 0) _ = try q.Where(.{preds.openidContainsEscaped(keyword)});
        _ = try q.OrderBy(&[_]zent.sql.Order{zent.sql.OrderDesc("created_at")});
        var paged = try q.paged(page, page_size);
        defer paged.deinit();
        var out = try self.allocator.alloc(MemberAccountRow, paged.items.items.len);
        var n: usize = 0;
        errdefer {
            for (out[0..n]) |r| r.free(self.allocator);
            self.allocator.free(out);
        }
        for (paged.items.items) |e| {
            out[n] = try self.dupAccount(e);
            n += 1;
        }
        return .{ .items = out, .total = paged.total };
    }
};
