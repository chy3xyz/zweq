//! zent schema-as-code — per-user notifications (flash messaging, task
//! completion events, system alerts).

const zent = @import("zent");
const field = zent.core.field;
const index = zent.core.index;
const Schema = zent.core.schema.Schema;

pub const Notification = Schema("Notification", .{
    .fields = &.{
        field.Int("user_id"),
        field.String("title"),
        field.String("body").Default(""),
        field.Bool("read").Default(false),
        field.String("kind").Default("info"),
    },
    .indexes = &.{
        index.Named("idx_notification_user_read", &.{ "user_id", "read" }),
        index.Named("idx_notification_user_created", &.{ "user_id", "created_at" }),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});
