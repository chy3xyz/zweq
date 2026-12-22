//! wallet 子域模型：成员钱包余额 schema（amounts 为整数分）。

const zent = @import("zent");
const field = zent.core.field;
const index = zent.core.index;
const Schema = zent.core.schema.Schema;

pub const Wallet = Schema("Wallet", .{
    .fields = &.{
        field.Int("tenant_id").Default(1),
        field.Int("account_id"),
        field.Int("fan_id"),
        field.Decimal("balance").Default("0"),
    },
    .indexes = &.{
        index.Named("idx_wallet_tenant_account_fan", &.{ "tenant_id", "account_id", "fan_id" }),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});
