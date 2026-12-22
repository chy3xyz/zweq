//! zent schema-as-code — RBAC for zweq.
//!
//! WeEngine roles: founder (创始人) / admin (管理员) / operator (操作员).
//! `Permission` grants a module+action on a site account (account_id 0 =
//! platform-wide). `UserRole` binds a user to a role within a site.

const zent = @import("zent");
const field = zent.core.field;
const index = zent.core.index;
const Schema = zent.core.schema.Schema;

pub const Role = Schema("Role", .{
    .fields = &.{
        field.Int("tenant_id").Default(1),
        field.String("name"),
        // code: founder | admin | operator
        field.String("code").Default("operator"),
        field.String("description").Default(""),
    },
    .indexes = &.{
        index.Named("idx_role_tenant_code", &.{ "tenant_id", "code" }),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});

pub const Permission = Schema("Permission", .{
    .fields = &.{
        field.Int("tenant_id").Default(1),
        field.Int("account_id").Default(0),
        field.String("module"),
        field.String("action"),
    },
    .indexes = &.{
        index.Named("idx_permission_tenant_module_action", &.{ "tenant_id", "module", "action" }),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});

pub const UserRole = Schema("UserRole", .{
    .fields = &.{
        field.Int("tenant_id").Default(1),
        field.Int("user_id"),
        field.Int("role_id"),
    },
    .indexes = &.{
        index.Named("idx_user_role_user", &.{"user_id"}),
        index.Named("idx_user_role_role", &.{"role_id"}),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});

/// Join table: role ↔ permission (module:action grants).
pub const RolePermission = Schema("RolePermission", .{
    .fields = &.{
        field.Int("tenant_id").Default(1),
        field.Int("role_id"),
        field.Int("permission_id"),
    },
    .indexes = &.{
        index.Named("idx_role_permission_role", &.{"role_id"}),
        index.Named("idx_role_permission_permission", &.{"permission_id"}),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});
