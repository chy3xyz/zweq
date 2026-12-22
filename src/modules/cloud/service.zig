//! cloud service — compatibility facade：正身已移到 composition root（src/cloud_service.zig，zmodu 0.43.21：子域不能 import 组合层；共享内核放在 src/ 顶层）。
//! 外部调用面（cloud.service.*）不变。
const impl = @import("../../cloud_service.zig");

pub const LicenseRow = impl.LicenseRow;
pub const LicenseListResult = impl.LicenseListResult;
pub const MarketPackageRow = impl.MarketPackageRow;
pub const MarketListResult = impl.MarketListResult;
pub const CloudError = impl.CloudError;
pub const CloudService = impl.CloudService;
