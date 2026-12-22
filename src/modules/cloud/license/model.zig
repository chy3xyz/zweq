//! license 子域模型：站点授权码 schema（授权码校验通过后才允许安装模块）。

const zent = @import("zent");
const field = zent.core.field;
const index = zent.core.index;
const Schema = zent.core.schema.Schema;

/// 站点授权码（微擎授权码）。
pub const License = Schema("License", .{
    .fields = &.{
        field.Int("tenant_id").Default(1),
        field.String("license_key"),
        // status: active | expired | revoked
        field.String("status").Default("active"),
        field.Int("expires_at").Default(0),
    },
    .indexes = &.{
        index.Named("idx_license_tenant", &.{"tenant_id"}),
        index.Named("idx_license_license_key", &.{"license_key"}),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});
