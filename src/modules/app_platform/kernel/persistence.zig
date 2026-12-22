//! Persistence over the zent Client — App 注册表 + 订阅 + 凭证。
//!
//! AppsStore 只保留 allocator/client 字段 + init；方法按 concern 搬到同目录的
//! persistence_*.zig（`Ops(comptime Store: type)` 泛型方法组），这里用同名
//! `pub const` 桥接，公开方法的名称与签名与拆分前一致。行类型在 persistence_rows.zig。

const std = @import("std");
const zent = @import("zent");
const model = @import("model.zig");
const schema = @import("../../../schema.zig");
const rows = @import("persistence_rows.zig");

const graph = zent.codegen.graph.buildGraph(&.{ model.App, model.AppPlan, model.AppSubscription, model.AppReceipt, model.AppConfig, model.AppOrder, model.AppMigration, model.AppMarketItem, model.AppMarketRating, model.AppModuleState, model.AppEventOutbox, model.AppBridgeIdempotency });
pub const infos = graph.types;
pub const Client = schema.Client;

// 行类型 re-export（定义已搬到 persistence_rows.zig）。
pub const AppRow = rows.AppRow;
pub const AppPlanRow = rows.AppPlanRow;
pub const AppSubscriptionRow = rows.AppSubscriptionRow;
pub const AppReceiptRow = rows.AppReceiptRow;
pub const AppConfigRow = rows.AppConfigRow;
pub const AppOrderRow = rows.AppOrderRow;
pub const MarketItemRow = rows.MarketItemRow;
pub const MarketRatingRow = rows.MarketRatingRow;
pub const MarketItemInput = rows.MarketItemInput;

pub const AppsStore = struct {
    allocator: std.mem.Allocator,
    client: Client,

    pub const AppPage = rows.AppPage;
    pub const IdempotencyRow = rows.IdempotencyRow;

    pub fn init(allocator: std.mem.Allocator, client: Client) AppsStore {
        return .{ .allocator = allocator, .client = client };
    }

    // ── apps — App 注册表 / 安装状态 / 迁移 / 清理 ────────────────────────────
    const apps_ops = @import("persistence_apps.zig").Ops(@This());
    pub const getApp = apps_ops.getApp;
    pub const getAppOn = apps_ops.getAppOn;
    pub const upsertApp = apps_ops.upsertApp;
    pub const setAppStatus = apps_ops.setAppStatus;
    pub const setInstallState = apps_ops.setInstallState;
    pub const isMigrationApplied = apps_ops.isMigrationApplied;
    pub const recordMigration = apps_ops.recordMigration;
    pub const execRaw = apps_ops.execRaw;
    pub const deleteApp = apps_ops.deleteApp;
    pub const purgeAppData = apps_ops.purgeAppData;
    pub const listApps = apps_ops.listApps;
    pub const listAppsPaged = apps_ops.listAppsPaged;

    // ── plans — 套餐 / 订阅 / 凭证 ────────────────────────────
    const plans_ops = @import("persistence_plans.zig").Ops(@This());
    pub const getPlan = plans_ops.getPlan;
    pub const getPlanOn = plans_ops.getPlanOn;
    pub const upsertPlan = plans_ops.upsertPlan;
    pub const setPlanModules = plans_ops.setPlanModules;
    pub const listPlans = plans_ops.listPlans;
    pub const getSubscription = plans_ops.getSubscription;
    pub const getSubscriptionOn = plans_ops.getSubscriptionOn;
    pub const upsertSubscription = plans_ops.upsertSubscription;
    pub const upsertSubscriptionOn = plans_ops.upsertSubscriptionOn;
    pub const insertReceipt = plans_ops.insertReceipt;
    pub const insertReceiptOn = plans_ops.insertReceiptOn;
    pub const listReceipts = plans_ops.listReceipts;

    // ── config — 租户级配置 + module 启停状态 ────────────────────────────
    const config_ops = @import("persistence_config.zig").Ops(@This());
    pub const listConfigs = config_ops.listConfigs;
    pub const setConfig = config_ops.setConfig;
    pub const getModuleState = config_ops.getModuleState;
    pub const isModuleEnabled = config_ops.isModuleEnabled;
    pub const setModuleState = config_ops.setModuleState;
    pub const deleteModuleStates = config_ops.deleteModuleStates;
    pub const listModuleStateNames = config_ops.listModuleStateNames;
    pub const deleteModuleState = config_ops.deleteModuleState;

    // ── orders — App 订阅订单 ────────────────────────────
    const orders_ops = @import("persistence_orders.zig").Ops(@This());
    pub const createAppOrder = orders_ops.createAppOrder;
    pub const getAppOrderByNoAny = orders_ops.getAppOrderByNoAny;
    pub const getAppOrderByNo = orders_ops.getAppOrderByNo;
    pub const getAppOrderByNoOn = orders_ops.getAppOrderByNoOn;
    pub const markAppOrderPaid = orders_ops.markAppOrderPaid;
    pub const markAppOrderPaidOn = orders_ops.markAppOrderPaidOn;
    pub const closeAppOrder = orders_ops.closeAppOrder;
    pub const listAppOrders = orders_ops.listAppOrders;

    // ── market — 市场条目 / 评分 ────────────────────────────
    const market_ops = @import("persistence_market.zig").Ops(@This());
    pub const listMarketItems = market_ops.listMarketItems;
    pub const getMarketItem = market_ops.getMarketItem;
    pub const upsertMarketItem = market_ops.upsertMarketItem;
    pub const bumpMarketInstalls = market_ops.bumpMarketInstalls;
    pub const addMarketRatingSum = market_ops.addMarketRatingSum;
    pub const getMarketRating = market_ops.getMarketRating;
    pub const insertMarketRating = market_ops.insertMarketRating;
    pub const updateMarketRating = market_ops.updateMarketRating;
    pub const listMarketRatings = market_ops.listMarketRatings;
    pub const setMarketPublished = market_ops.setMarketPublished;
    pub const getMarketRatingById = market_ops.getMarketRatingById;
    pub const setMarketRatingReply = market_ops.setMarketRatingReply;
    pub const setMarketRatingHidden = market_ops.setMarketRatingHidden;
    pub const deleteMarketRating = market_ops.deleteMarketRating;

    // ── idempotency — Bridge Idempotency-Key 缓存 ────────────────────────────
    const idempotency_ops = @import("persistence_idempotency.zig").Ops(@This());
    pub const getIdempotency = idempotency_ops.getIdempotency;
    pub const putIdempotency = idempotency_ops.putIdempotency;
};
