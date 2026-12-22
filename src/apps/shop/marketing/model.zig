//! 营销域模型：余额套餐 / 拼团 / 邀请有礼的 zent schema、持久层行类型与 API DTO。

const std = @import("std");
const zent = @import("zent");
const field = zent.core.field;
const index = zent.core.index;
const Schema = zent.core.schema.Schema;
const service = @import("../../../shop_service.zig");

// ── zent schema ─────────────────────────────────────────

/// 储值卡套餐（充 amount 送 bonus，钱包入账 amount+bonus）。
pub const ShopBalancePlan = Schema("ShopBalancePlan", .{
    .fields = &.{
        field.Int("tenant_id").Default(1),
        field.Int("account_id"),
        field.String("name"),
        field.Decimal("amount").Default("0"),
        field.Decimal("bonus").Default("0"),
        field.Int("status").Default(1),
    },
    .indexes = &.{
        index.Named("idx_shop_balance_plan_tenant_account", &.{ "tenant_id", "account_id" }),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});

/// 拼团活动（团价 < 售价，N 人成团）。
pub const ShopGroupon = Schema("ShopGroupon", .{
    .fields = &.{
        field.Int("tenant_id").Default(1),
        field.Int("account_id"),
        field.Int("product_id"),
        field.Decimal("group_price").Default("0"),
        field.Int("group_size").Default(2),
        field.Int("start_at").Default(0),
        field.Int("end_at").Default(0),
        field.Int("status").Default(1),
    },
    .indexes = &.{
        index.Named("idx_shop_groupon_tenant_account", &.{ "tenant_id", "account_id" }),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});

/// 拼团（team）：leader 开团，current 参团数；status 0=拼团中 1=成功 2=失败。
pub const ShopGrouponTeam = Schema("ShopGrouponTeam", .{
    .fields = &.{
        field.Int("tenant_id").Default(1),
        field.Int("account_id"),
        field.Int("activity_id"),
        field.String("leader_openid"),
        field.Int("current").Default(1),
        field.Int("status").Default(0),
    },
    .indexes = &.{
        index.Named("idx_shop_groupon_team_activity", &.{"activity_id"}),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});

/// 邀请奖励配置（邀请 target_count 人 → 发 points 或 coupon）。
pub const ShopInviteGift = Schema("ShopInviteGift", .{
    .fields = &.{
        field.Int("tenant_id").Default(1),
        field.Int("account_id"),
        field.Int("target_count").Default(1),
        field.String("reward_type").Default("points"), // points | coupon
        field.Int("reward_value").Default(0),
        field.Int("status").Default(1),
    },
    .indexes = &.{
        index.Named("idx_shop_invite_gift_tenant_account", &.{ "tenant_id", "account_id" }),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});

/// 邀请关系（invitee 唯一）。
/// UNIQUE (tenant_id, invitee_openid) — 供 bindInvite 的 INSERT OR IGNORE
/// 原子去重：并发绑定同一 invitee 时只落一条，重复回调不会超额发奖。
pub const ShopInviteRecord = Schema("ShopInviteRecord", .{
    .fields = &.{
        field.Int("tenant_id").Default(1),
        field.Int("account_id"),
        field.String("inviter_openid"),
        field.String("invitee_openid"),
    },
    .indexes = &.{
        index.Fields(&.{ "tenant_id", "invitee_openid" }).Unique(),
        index.Named("idx_shop_invite_record_inviter", &.{ "tenant_id", "inviter_openid" }),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});

// ── 持久层行类型（Row / ListResult）────────────────────

pub const ShopBalancePlanRow = struct {
    id: i64,
    account_id: i64,
    name: []const u8,
    amount: []const u8,
    bonus: []const u8,
    status: i64,
    created_at: i64,

    pub fn free(self: ShopBalancePlanRow, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.amount);
        allocator.free(self.bonus);
    }
};

pub const ShopGrouponRow = struct {
    id: i64,
    account_id: i64,
    product_id: i64,
    group_price: []const u8,
    group_size: i64,
    start_at: i64,
    end_at: i64,
    status: i64,
    created_at: i64,

    pub fn free(self: ShopGrouponRow, allocator: std.mem.Allocator) void {
        allocator.free(self.group_price);
    }
};

pub const ShopGrouponTeamRow = struct {
    id: i64,
    account_id: i64,
    activity_id: i64,
    leader_openid: []const u8,
    current: i64,
    status: i64,
    created_at: i64,

    pub fn free(self: ShopGrouponTeamRow, allocator: std.mem.Allocator) void {
        allocator.free(self.leader_openid);
    }
};

pub const ShopInviteGiftRow = struct {
    id: i64,
    account_id: i64,
    target_count: i64,
    reward_type: []const u8,
    reward_value: i64,
    status: i64,
    created_at: i64,

    pub fn free(self: ShopInviteGiftRow, allocator: std.mem.Allocator) void {
        allocator.free(self.reward_type);
    }
};

pub const ShopInviteRecordRow = struct {
    id: i64,
    account_id: i64,
    inviter_openid: []const u8,
    invitee_openid: []const u8,
    created_at: i64,

    pub fn free(self: ShopInviteRecordRow, allocator: std.mem.Allocator) void {
        allocator.free(self.inviter_openid);
        allocator.free(self.invitee_openid);
    }
};

// ── API DTO 与行 → DTO 映射器 ─────────────────────────

pub const PlanReq = struct {
    account_id: i64,
    name: []const u8,
    amount: i64,
    bonus: i64 = 0,
};

pub const RechargeReq = struct {
    account_id: i64,
    openid: []const u8,
};

pub const PlanDto = struct {
    id: i64,
    account_id: i64,
    name: []const u8,
    amount: i64,
    bonus: i64,
    status: i64,
};

pub fn toPlanDto(row: service.ShopBalancePlanRow) PlanDto {
    return .{
        .id = row.id,
        .account_id = row.account_id,
        .name = row.name,
        .amount = std.fmt.parseInt(i64, row.amount, 10) catch 0,
        .bonus = std.fmt.parseInt(i64, row.bonus, 10) catch 0,
        .status = row.status,
    };
}

pub const GrouponReq = struct {
    account_id: i64,
    product_id: i64,
    group_price: i64,
    group_size: i64 = 2,
    start_at: i64 = 0,
    end_at: i64 = 0,
};

pub const GrouponOpenReq = struct {
    account_id: i64,
    openid: []const u8,
    address_id: i64,
    sku_id: i64,
};

pub const GrouponJoinReq = struct {
    account_id: i64,
    openid: []const u8,
    address_id: i64,
    sku_id: i64,
};

pub const GrouponDto = struct {
    id: i64,
    account_id: i64,
    product_id: i64,
    group_price: i64,
    group_size: i64,
    status: i64,
};

pub fn toGrouponDto(row: service.ShopGrouponRow) GrouponDto {
    return .{
        .id = row.id,
        .account_id = row.account_id,
        .product_id = row.product_id,
        .group_price = std.fmt.parseInt(i64, row.group_price, 10) catch 0,
        .group_size = row.group_size,
        .status = row.status,
    };
}

pub const InviteGiftReq = struct {
    account_id: i64,
    target_count: i64,
    reward_type: []const u8,
    reward_value: i64,
};

pub const InviteBindReq = struct {
    account_id: i64,
    inviter_openid: []const u8,
    invitee_openid: []const u8,
};

pub const InviteGiftDto = struct {
    id: i64,
    account_id: i64,
    target_count: i64,
    reward_type: []const u8,
    reward_value: i64,
};

pub fn toInviteGiftDto(row: service.ShopInviteGiftRow) InviteGiftDto {
    return .{ .id = row.id, .account_id = row.account_id, .target_count = row.target_count, .reward_type = row.reward_type, .reward_value = row.reward_value };
}
