import { APP_CONFIG } from '#ui/config';

const BASE = `${APP_CONFIG.apiPrefix}/apps`;

export const appsPath = () => BASE;
export const appPath = (slug: string) => `${BASE}/${encodeURIComponent(slug)}`;
export const appPlansPath = (slug: string) => `${appPath(slug)}/plans`;
export const appSubscriptionPath = (slug: string) => `${appPath(slug)}/subscription`;
export const appSubscribePath = (slug: string) => `${appPath(slug)}/subscribe`;
export const appTrialPath = (slug: string) => `${appPath(slug)}/trial`;
export const appCancelPath = (slug: string) => `${appPath(slug)}/cancel`;
export const appReceiptsPath = (slug: string) => `${appPath(slug)}/receipts`;
export const appConfigPath = (slug: string) => `${appPath(slug)}/config`;
export const appHealthPath = (slug: string) => `${appPath(slug)}/health`;
export const appStartPath = (slug: string) => `${appPath(slug)}/start`;
export const appStopPath = (slug: string) => `${appPath(slug)}/stop`;
export const appRuntimePath = (slug: string) => `${appPath(slug)}/runtime`;
export const appLogsPath = (slug: string, bytes = 4096) => `${appPath(slug)}/logs?bytes=${bytes}`;
export const appStatusPath = (slug: string) => `${appPath(slug)}/status`;
export const appPreflightPath = (slug: string) => `${appPath(slug)}/preflight`;
export const appInstallPath = () => `${BASE}/install`;
export const appUpgradePath = (slug: string) => `${appPath(slug)}/upgrade`;
export const appMarketPath = () => `${APP_CONFIG.apiPrefix}/app-market`;
export const appMarketItemPath = (slug: string) => `${appMarketPath()}/${encodeURIComponent(slug)}`;
