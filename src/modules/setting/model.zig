//! zent schema-as-code — site settings (key-value, per tenant).

const zent = @import("zent");
const field = zent.core.field;
const index = zent.core.index;
const Schema = zent.core.schema.Schema;

pub const SiteSetting = Schema("SiteSetting", .{
    .fields = &.{
        field.Int("tenant_id").Default(1),
        field.String("key"),
        field.String("value").Default(""),
    },
    .indexes = &.{
        index.Named("idx_site_setting_tenant_key", &.{ "tenant_id", "key" }),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});
