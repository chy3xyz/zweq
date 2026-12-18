export interface AppItem {
  id: number
  slug: string
  name: string
  version: string
  description: string
  base_url: string
  status: string
  trial_days: number
  subscription_status: string
  plan_code: string
  expires_at: number
  active: boolean
  install_state?: string
  install_error?: string
}

export interface AppPlanItem {
  id: number
  slug: string
  code: string
  title: string
  price_cents: number
  days: number
  /** 逗号分隔的 module 名；空 = 全部 */
  modules?: string
}

export interface AppSubscription {
  slug: string
  plan_code: string
  status: string
  started_at: number
  expires_at: number
  trial: boolean
  active: boolean
  install_state?: string
  install_error?: string
}

export interface AppDetail {
  id: number
  slug: string
  name: string
  version: string
  description: string
  base_url: string
  status: string
  trial_days: number
  manifest: string
  plans: AppPlanItem[]
  subscription: AppSubscription | null
}

export interface AppReceipt {
  id: number
  slug: string
  plan_code: string
  amount_cents: number
  days: number
  note: string
  created_at: number
}

export interface AppConfigSetting {
  key: string
  label: string
  type: string
}

export interface AppConfigValue {
  key: string
  value: string
}

export interface AppConfigResponse {
  settings: AppConfigSetting[]
  values: AppConfigValue[]
}

export interface AppRuntime {
  slug: string
  running: boolean
  pid: number
  restarts: number
  cmd: string
}

export interface AppHealth {
  ok: boolean
  status: number
  url: string
  err?: string
}

export interface RegisterAppRequest {
  slug: string
  name: string
  version?: string
  description?: string
  base_url?: string
  secret?: string
  trial_days?: number
  manifest?: string
}

export interface UpsertPlanRequest {
  code: string
  title?: string
  price_cents: number
  days: number
  /** 逗号分隔的 module 名；"" = 全部 module */
  modules?: string
}

export interface AppModuleItem {
  name: string
  title: string
  enabled: boolean
  webview_url?: string
}

export interface AppPreflightCheck {
  name: string;
  ok: boolean;
  detail: string;
}

export interface AppPreflight {
  ok: boolean;
  checks: AppPreflightCheck[];
}

export interface AppInstallResult {
  slug: string
  files: number
  migrations: number
  install_state: string
}

export interface AppMarketItem {
  slug: string
  name: string
  summary: string
  description: string
  category: string
  author: string
  version: string
  icon: string
  homepage: string
  price_cents: number
  installs: number
  rating_sum: number
  rating_count: number
  rating: number
  installed?: boolean
  published: boolean
  created_at: number
  updated_at: number
}

export interface AppMarketRating {
  id: number
  stars: number
  comment: string
  reply: string
  reply_at: number
  hidden: boolean
  created_at: number
}

export interface AppMarketDetail {
  item: AppMarketItem
  ratings: AppMarketRating[]
  my_rating: AppMarketRating | null
}
