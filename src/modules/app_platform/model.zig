//! zent schema-as-code — 热插拔 App 注册表 + SaaS 订阅计费。
//!
//! App 是「编译期模块」之外的第二层：它由租户登记（slug 唯一），通过 base_url
//! 指向一个 sidecar HTTP 服务，宿主做鉴权/订阅闸门/反向代理。订阅按 tenant
//! 记账（AppSubscription），每次开通写一张 AppReceipt（金额 + 天数）。

const zent = @import("zent");
const field = zent.core.field;
const index = zent.core.index;
const Schema = zent.core.schema.Schema;

/// 已登记的 App。slug 在租户内唯一（服务层 upsert 保证）。
pub const App = Schema("App", .{
    .fields = &.{
        field.Int("tenant_id").Default(1),
        field.String("slug"),
        field.String("name"),
        field.String("version").Default("1.0.0"),
        field.String("description").Default(""),
        // sidecar 根地址（http://127.0.0.1:9100）。空 = 未接后端。
        field.String("base_url").Default(""),
        // 转发到 sidecar 时用于 HMAC 签名的共享密钥（空 = 不签）。
        field.String("secret").Default(""),
        field.String("status").Default("active"), // active | disabled
        field.Int("trial_days").Default(0),
        // 原始 manifest JSON（原样存档，供审计/前端展示）。
        field.String("manifest").Default("{}"),
        // 安装状态机：installing → installed | failed（手工 register 的 App 默认 installed）。
        field.String("install_state").Default("installed"),
        field.String("install_error").Default(""),
    },
    .indexes = &.{
        index.Named("idx_app_tenant_slug", &.{ "tenant_id", "slug" }),
        index.Named("idx_app_tenant_status", &.{ "tenant_id", "status" }),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});

/// 订阅套餐：每个 App 可以有多个 plan（month/year…）。
pub const AppPlan = Schema("AppPlan", .{
    .fields = &.{
        field.Int("tenant_id").Default(1),
        field.String("slug"),
        field.String("code"),
        field.String("title").Default(""),
        field.Int("price_cents").Default(0),
        field.Int("days").Default(30),
        // 逗号分隔的 module 名（"session,course"）；空 = 该套餐包含全部 module。
        field.String("modules").Default(""),
    },
    .indexes = &.{
        index.Named("idx_app_plan_tenant_slug_code", &.{ "tenant_id", "slug", "code" }),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});

/// 租户 × App 的订阅（一租户一 App 一行，续期原地延长）。
pub const AppSubscription = Schema("AppSubscription", .{
    .fields = &.{
        field.Int("tenant_id").Default(1),
        field.String("slug"),
        field.String("plan_code").Default(""),
        field.String("status").Default("active"), // active | cancelled
        field.Int("started_at").Default(0),
        // Unix 秒；0 = 永久。
        field.Int("expires_at").Default(0),
        field.Bool("trial").Default(false),
    },
    .indexes = &.{
        index.Named("idx_app_subscription_tenant_slug", &.{ "tenant_id", "slug" }),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});

/// 开通/续费的记账凭证（金额、天数、备注）。
pub const AppReceipt = Schema("AppReceipt", .{
    .fields = &.{
        field.Int("tenant_id").Default(1),
        field.String("slug"),
        field.String("plan_code").Default(""),
        field.Int("amount_cents").Default(0),
        field.Int("days").Default(0),
        field.String("note").Default(""),
    },
    .indexes = &.{
        index.Named("idx_app_receipt_tenant_slug", &.{ "tenant_id", "slug" }),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});

/// 租户 × App 的配置项（manifest.settings 声明的 key 落库，这里存值）。
pub const AppConfig = Schema("AppConfig", .{
    .fields = &.{
        field.Int("tenant_id").Default(1),
        field.String("slug"),
        field.String("config_key"),
        field.String("config_value").Default(""),
    },
    .indexes = &.{
        index.Named("idx_app_config_tenant_slug_key", &.{ "tenant_id", "slug", "config_key" }),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});

/// 在线订阅订单（微信支付 v3 JSAPI / mock 支付）。
/// 状态机：pending → paid（回调 / mock complete）→ 触发 subscribe() 写订阅 + 凭证。
pub const AppOrder = Schema("AppOrder", .{
    .fields = &.{
        field.Int("tenant_id").Default(1),
        field.String("slug"),
        field.String("plan_code"),
        field.String("order_no"),
        field.Int("amount_cents").Default(0),
        field.Int("days").Default(0),
        field.String("status").Default("pending"), // pending | paid | closed
        field.String("openid").Default(""),
        field.Int("paid_at").Default(0),
        // 订单有效期（Unix 秒；0 = 不过期）。默认 2h，与微信 JSAPI 订单默认有效期一致。
        field.Int("expires_at").Default(0),
    },
    .indexes = &.{
        index.Named("idx_app_order_tenant_slug", &.{ "tenant_id", "slug" }),
        index.Named("idx_app_order_order_no", &.{"order_no"}),
        index.Named("idx_app_order_status", &.{"status"}),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});

/// 包安装时跑的 SQL 迁移记录（每个 App 的 migrations/*.sql 只跑一次）。
pub const AppMigration = Schema("AppMigration", .{
    .fields = &.{
        field.Int("tenant_id").Default(1),
        field.String("slug"),
        field.String("name"),
        // 归属的 app module（migrations/<module>/*.sql 的目录名；顶层 flat 迁移 = ""）。
        field.String("module").Default(""),
        field.Int("applied_at").Default(0),
    },
    .indexes = &.{
        index.Named("idx_app_migration_tenant_slug_name", &.{ "tenant_id", "slug", "name" }),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});

/// App 市场上架条目（平台全局目录，tenant_id=0 代表全局）。
pub const AppMarketItem = Schema("AppMarketItem", .{
    .fields = &.{
        field.Int("tenant_id").Default(0),
        field.String("slug"),
        field.String("name"),
        field.String("summary").Default(""),
        field.String("description").Default(""),
        field.String("category").Default("general"),
        field.String("author").Default(""),
        field.String("version").Default("1.0.0"),
        field.String("icon").Default(""),
        field.String("homepage").Default(""),
        field.Int("price_cents").Default(0),
        field.Int("installs").Default(0),
        field.Int("rating_sum").Default(0),
        field.Int("rating_count").Default(0),
        field.Bool("published").Default(true),
    },
    .indexes = &.{
        index.Named("idx_app_market_item_slug", &.{"slug"}),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});

/// 租户对市场上 App 的评分（1–5 星，一租户一 App 一条，可改）。
pub const AppMarketRating = Schema("AppMarketRating", .{
    .fields = &.{
        field.Int("tenant_id").Default(1),
        field.String("slug"),
        field.Int("stars").Default(5),
        field.String("comment").Default(""),
        // 管理员回复 / 回复时间。
        field.String("reply").Default(""),
        field.Int("reply_at").Default(0),
        // 审核：true = 被屏蔽（不计入平均分、列表里标 hidden）。
        field.Bool("hidden").Default(false),
    },
    .indexes = &.{
        index.Named("idx_app_market_rating_tenant_slug", &.{ "tenant_id", "slug" }),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});

/// App module（manifest.modules[]）的租户级启停状态：无行 = 默认启用。
pub const AppModuleState = Schema("AppModuleState", .{
    .fields = &.{
        field.Int("tenant_id").Default(1),
        field.String("slug"),
        field.String("module"),
        field.String("status").Default("active"), // active | disabled
    },
    .indexes = &.{
        index.Named("idx_app_module_state_tenant_slug_module", &.{ "tenant_id", "slug", "module" }),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});

/// 宿主事件 durable outbox（docs/APP_PLATFORM.md §27）。
///
/// emitHostEvent 先写一行（status=pending）再尝试投递；task enqueue 失败或
/// crash 后由 poller 用 claim_owner/claimed_until 租约认领重试。status:
/// pending → claimed → dispatched（已入队 apps.event.deliver）/ skipped
/// （App 未订阅、停用或缺 base_url）/ failed（超过 max_attempts）。
/// attempts/available_at 实现指数退避；稳定主键 id 即投递幂等键（event_id）。
pub const AppEventOutbox = Schema("AppEventOutbox", .{
    .fields = &.{
        field.String("event"),
        field.Int("tenant_id").Default(0),
        field.String("slug"),
        field.String("data_json").Default("{}"),
        field.String("status").Default("pending"),
        field.Int("attempts").Default(0),
        field.Int("max_attempts").Default(8),
        field.Int("available_at").Default(0),
        field.String("claim_owner").Default(""),
        field.Int("claimed_until").Default(0),
        field.String("last_error").Default(""),
        // apps.event.deliver task id（已入队后写回，便于排障 / 对账）。
        field.Int("task_id").Default(0),
    },
    .indexes = &.{
        index.Named("idx_app_event_outbox_status_available", &.{ "status", "available_at" }),
        index.Named("idx_app_event_outbox_status_claimed_until", &.{ "status", "claimed_until" }),
        index.Named("idx_app_event_outbox_tenant_slug_status", &.{ "tenant_id", "slug", "status" }),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});

/// App Bridge 写能力的 Idempotency-Key 缓存。
///
/// 一条 (tenant_id, slug, capability, key) 对应第一次成功执行的响应 data JSON；
/// 同 key 再次调用直接回放，不再执行副作用。查找/写入在 bridge.zig 里做
/// （先查后写，唯一性由代码保证，不加 DB 唯一索引）。
pub const AppBridgeIdempotency = Schema("AppBridgeIdempotency", .{
    .fields = &.{
        field.Int("tenant_id").Default(1),
        field.String("slug"),
        field.String("capability"),
        field.String("key"),
        field.String("result_json").Default("{}"),
    },
    .indexes = &.{
        index.Named("idx_app_bridge_idem_lookup", &.{ "tenant_id", "slug", "capability", "key" }),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});
