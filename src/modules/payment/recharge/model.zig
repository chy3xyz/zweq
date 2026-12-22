//! recharge 子域模型：充值订单 schema。

const zent = @import("zent");
const field = zent.core.field;
const index = zent.core.index;
const Schema = zent.core.schema.Schema;

pub const RechargeOrder = Schema("RechargeOrder", .{
    .fields = &.{
        field.Int("tenant_id").Default(1),
        field.Int("account_id"),
        field.String("order_no"),
        field.Int("fan_id").Default(0),
        field.Decimal("amount").Default("0"),
        // channel: mock | wxpay_v3
        field.String("channel").Default("mock"),
        // status: pending | paid | closed
        field.String("status").Default("pending"),
        field.Int("paid_at").Default(0),
    },
    .indexes = &.{
        index.Named("idx_recharge_order_order_no", &.{"order_no"}),
        index.Named("idx_recharge_order_tenant_account", &.{ "tenant_id", "account_id" }),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});
