import { deleteEnvelope, getEnvelope, http, postEnvelope, putEnvelope } from '#ui/api/client';
import { unwrapEnvelope, type ApiEnvelope } from '#ui/api/envelope';

import {
  appConfigPath,
  appHealthPath,
  appInstallPath,
  appMarketItemPath,
  appMarketPath,
  appUpgradePath,
  appLogsPath,
  appPath,
  appPlansPath,
  appPreflightPath,
  appReceiptsPath,
  appRuntimePath,
  appStartPath,
  appStatusPath,
  appStopPath,
  appSubscribePath,
  appSubscriptionPath,
  appCancelPath,
  appTrialPath,
  appsPath,
} from './path';
import type {
  AppConfigResponse,
  AppDetail,
  AppMarketDetail,
  AppMarketItem,
  AppHealth,
  AppInstallResult,
  AppItem,
  AppModuleItem,
  AppPlanItem,
  AppPreflight,
  AppReceipt,
  AppRuntime,
  AppSubscription,
  RegisterAppRequest,
  UpsertPlanRequest,
} from './types';

export async function listApps(page = 1, pageSize = 20): Promise<{ list: AppItem[]; total: number; page: number }> {
  const res = await getEnvelope<{ items: AppItem[]; total?: number; page?: number }>(
    `${appsPath()}?page=${page}&page_size=${pageSize}`,
  );
  const list = res.items ?? [];
  return { list, total: res.total ?? list.length, page: res.page ?? page };
}

export async function installAppPackage(zip: Blob | ArrayBuffer): Promise<AppInstallResult> {
  const { data } = await http.post<ApiEnvelope<AppInstallResult>>(appInstallPath(), zip, {
    headers: { 'Content-Type': 'application/zip' },
    timeout: 120_000,
  });
  return unwrapEnvelope(data);
}

export async function upgradeAppPackage(slug: string, zip: Blob | ArrayBuffer): Promise<AppInstallResult> {
  const { data } = await http.post<ApiEnvelope<AppInstallResult>>(appUpgradePath(slug), zip, {
    headers: { 'Content-Type': 'application/zip' },
    timeout: 120_000,
  });
  return unwrapEnvelope(data);
}

export async function getAppPreflight(slug: string): Promise<AppPreflight> {
  return getEnvelope<AppPreflight>(appPreflightPath(slug));
}

export async function getApp(slug: string): Promise<AppDetail> {
  return getEnvelope<AppDetail>(appPath(slug));
}

export async function registerApp(body: RegisterAppRequest): Promise<{ id: number; slug: string }> {
  return postEnvelope<{ id: number; slug: string }>(appsPath(), body);
}

export async function deleteApp(slug: string): Promise<void> {
  await deleteEnvelope<{ deleted: boolean }>(appPath(slug));
}

export async function setAppStatus(slug: string, status: string): Promise<void> {
  await postEnvelope<unknown>(appStatusPath(slug), { status });
}

export async function listAppPlans(slug: string): Promise<AppPlanItem[]> {
  const res = await getEnvelope<{ items: AppPlanItem[] }>(appPlansPath(slug));
  return res.items ?? [];
}

export async function listAppModules(slug: string): Promise<{ items: AppModuleItem[]; modular: boolean }> {
  const res = await getEnvelope<{ items: AppModuleItem[]; modular?: boolean }>(appPath(slug) + '/modules')
  return { items: res.items ?? [], modular: res.modular ?? (res.items?.length ?? 0) > 0 }
}

export async function setAppModuleEnabled(slug: string, module: string, enabled: boolean): Promise<unknown> {
  return postEnvelope<unknown>(appPath(slug) + '/modules/' + encodeURIComponent(module), { enabled })
}

export async function upsertAppPlan(slug: string, body: UpsertPlanRequest): Promise<{ id: number }> {
  return postEnvelope<{ id: number }>(appPlansPath(slug), body);
}

export async function subscribeApp(slug: string, planCode: string, note = ''): Promise<unknown> {
  return postEnvelope<unknown>(appSubscribePath(slug), { plan_code: planCode, note });
}

export async function trialApp(slug: string): Promise<unknown> {
  return postEnvelope<unknown>(appTrialPath(slug));
}

export async function cancelApp(slug: string): Promise<void> {
  await postEnvelope<unknown>(appCancelPath(slug));
}

export async function getAppSubscription(slug: string): Promise<AppSubscription | null> {
  const res = await getEnvelope<{ subscription: AppSubscription | null }>(appSubscriptionPath(slug));
  return res.subscription;
}

export async function listAppReceipts(slug: string): Promise<AppReceipt[]> {
  const res = await getEnvelope<{ items: AppReceipt[] }>(appReceiptsPath(slug));
  return res.items ?? [];
}

export async function getAppConfig(slug: string): Promise<AppConfigResponse> {
  return getEnvelope<AppConfigResponse>(appConfigPath(slug));
}

export async function setAppConfig(slug: string, key: string, value: string): Promise<void> {
  await putEnvelope<unknown>(appConfigPath(slug), { key, value });
}

export async function getAppHealth(slug: string): Promise<AppHealth> {
  return getEnvelope<AppHealth>(appHealthPath(slug));
}

export async function startApp(slug: string): Promise<void> {
  await postEnvelope<unknown>(appStartPath(slug));
}

export async function stopApp(slug: string): Promise<void> {
  await postEnvelope<unknown>(appStopPath(slug));
}

export async function getAppRuntime(slug: string): Promise<AppRuntime> {
  return getEnvelope<AppRuntime>(appRuntimePath(slug));
}

export async function getAppLogs(slug: string, bytes = 4096): Promise<string> {
  const res = await getEnvelope<{ slug: string; log: string }>(appLogsPath(slug, bytes));
  return res.log ?? '';
}

export async function listMarketApps(params: { q?: string; category?: string; sort?: string; page?: number; pageSize?: number; includeUnpublished?: boolean } = {}): Promise<{
  list: AppMarketItem[]
  total: number
  page: number
  categories: string[]
}> {
  const sp = new URLSearchParams()
  if (params.q)
    sp.set('q', params.q)
  if (params.category)
    sp.set('category', params.category)
  if (params.sort)
    sp.set('sort', params.sort)
  if (params.includeUnpublished)
    sp.set('include_unpublished', '1')
  sp.set('page', String(params.page ?? 1))
  sp.set('page_size', String(params.pageSize ?? 20))
  const res = await getEnvelope<{ items: AppMarketItem[]; total?: number; page?: number; categories?: string[] }>(
    `${appMarketPath()}?${sp.toString()}`,
  )
  return { list: res.items ?? [], total: res.total ?? 0, page: res.page ?? params.page ?? 1, categories: res.categories ?? [] }
}

export async function getMarketApp(slug: string): Promise<AppMarketDetail> {
  return getEnvelope<AppMarketDetail>(appMarketItemPath(slug))
}

export async function rateMarketApp(slug: string, stars: number, comment = ''): Promise<unknown> {
  return postEnvelope<unknown>(`${appMarketItemPath(slug)}/rate`, { stars, comment })
}

export async function installMarketApp(slug: string): Promise<AppInstallResult> {
  return postEnvelope<AppInstallResult>(appMarketItemPath(slug) + '/install', {})
}

export async function uploadMarketPackage(slug: string, zip: Blob | ArrayBuffer): Promise<{ slug: string; size: number }> {
  const { data } = await http.post<ApiEnvelope<{ slug: string; size: number }>>(appMarketItemPath(slug) + '/package', zip, {
    headers: { 'Content-Type': 'application/zip' },
    timeout: 120_000,
  })
  return unwrapEnvelope(data)
}

export interface MarketPublishPayload {
  slug: string
  name: string
  summary?: string
  description?: string
  category?: string
  author?: string
  version?: string
  homepage?: string
  price_cents?: number
}

export async function publishMarketApp(body: MarketPublishPayload): Promise<{ id: number; slug: string }> {
  return postEnvelope<{ id: number; slug: string }>(appMarketPath(), body)
}

export async function setMarketPublished(slug: string, published: boolean): Promise<unknown> {
  return postEnvelope<unknown>(appMarketItemPath(slug) + '/status', { published })
}

export async function deleteMyMarketRating(slug: string): Promise<unknown> {
  return deleteEnvelope<unknown>(appMarketItemPath(slug) + '/rate')
}

export async function replyMarketRating(slug: string, id: number, reply: string): Promise<unknown> {
  return postEnvelope<unknown>(appMarketItemPath(slug) + '/ratings/' + id + '/reply', { reply })
}

export async function hideMarketRating(slug: string, id: number, hidden: boolean): Promise<unknown> {
  return postEnvelope<unknown>(appMarketItemPath(slug) + '/ratings/' + id + '/hidden', { hidden })
}
