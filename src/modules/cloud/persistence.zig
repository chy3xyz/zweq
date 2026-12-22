//! cloud persistence — compatibility facade：正身已移到 composition root（src/cloud_persistence.zig，zmodu 0.43.21：子域不能 import 组合层；共享内核放在 src/ 顶层）。
//! 外部调用面（cloud.persistence.*）不变。
const impl = @import("../../cloud_persistence.zig");

pub const infos = impl.infos;
pub const Client = impl.Client;
pub const LicenseInfo = impl.LicenseInfo;
pub const MarketPackageInfo = impl.MarketPackageInfo;
pub const DynamicTableInfo = impl.DynamicTableInfo;
pub const LicenseRow = impl.LicenseRow;
pub const LicenseListResult = impl.LicenseListResult;
pub const MarketPackageRow = impl.MarketPackageRow;
pub const MarketListResult = impl.MarketListResult;
pub const CloudStore = impl.CloudStore;
pub const DynamicTableStore = impl.DynamicTableStore;
