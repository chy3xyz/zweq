//! withdraw 子域模型：提现申请 schema。

const zent = @import("zent");
const field = zent.core.field;
const index = zent.core.index;
const Schema = zent.core.schema.Schema;

pub const Withdraw = Schema("Withdraw", .{
    .fields = &.{
        field.Int("tenant_id").Default(1),
        field.Int("account_id"),
        field.Int("fan_id"),
        field.Decimal("amount").Default("0"),
        // status: pending | approved | rejected | paid
        field.String("status").Default("pending"),
    },
    .indexes = &.{
        index.Named("idx_withdraw_tenant_account", &.{ "tenant_id", "account_id" }),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});
