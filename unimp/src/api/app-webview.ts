import { httpGet } from '@/http/http'

export interface IAppWebview {
  slug: string
  name: string
  title: string
  url: string
  /** 多 module 的 App：入口所属 module（legacy 无 module 为空）。 */
  module?: string
}

/**
 * 小程序 web-view 容器入口：按 slug 取 App 的 H5 地址（后端校验租户订阅）。
 * 可选 module：取该 module 的 webview_url（未声明 → 404，未配置 → 400，停用 → 403）。
 */
export function getAppWebview(slug: string, module?: string) {
  const qs = module ? `?module=${encodeURIComponent(module)}` : ''
  return httpGet<IAppWebview>(`/api/v1/apps/${slug}/webview${qs}`, undefined, undefined, { hideErrorToast: true })
}

/** 当前租户已订阅且提供 web-view 入口的 App 列表。 */
export function listAppWebviews() {
  return httpGet<{ items: IAppWebview[] }>('/api/v1/app-webviews', undefined, undefined, { hideErrorToast: true })
}
