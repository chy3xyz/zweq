//! skills 子域模型 — 注入技能处理器的业务 store 引用（原在 AiService 宿主上，拆分后随技能域走）。
//! 这里对兄弟模块 service 公开面的 import 也是 ai 模块声明依赖（user / task / audit / tenant / notify）的实据。

const persist = @import("../../../ai_persistence.zig");
const user_persist = @import("../../user/service.zig");
const task_persist = @import("../../task/service.zig");
const audit_persist = @import("../../audit/service.zig");
const tenant_persist = @import("../../tenant/service.zig");
const notify_svc_mod = @import("../../notify/service.zig");

/// Business-store references injected into skill handlers via `SkillContext.userdata`.
pub const SkillsRefs = struct {
    user_store: *user_persist.UserStore,
    task_store: *task_persist.TaskStore,
    audit_store: *audit_persist.AuditStore,
    tenant_store: *tenant_persist.TenantStore,
    ai_store: *persist.AiStore,
    notify_svc: *notify_svc_mod.NotificationService,
};
