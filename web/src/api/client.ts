import axios, { type InternalAxiosRequestConfig } from 'axios';

import { ApiError, unwrapEnvelope, type ApiEnvelope } from '#ui/api/envelope';
import { APP_CONFIG } from '#ui/config';
import { decideRetry503 } from '#ui/api/retry';

let authToken: string | null = null;

export function setAuthToken(token: string | null) {
  authToken = token;
}

export function getAuthToken() {
  return authToken;
}

type UnauthorizedHandler = () => void;
let unauthorizedHandler: UnauthorizedHandler | null = null;

/**
 * Register a callback fired when an authenticated API call fails with 401
 * (expired/revoked token). The auth provider wires this up to clear the
 * session and redirect to sign-in.
 */
export function setUnauthorizedHandler(fn: UnauthorizedHandler | null) {
  unauthorizedHandler = fn;
}

/** Shared HTTP client for the zweq backend. */
export const http = axios.create({
  baseURL: APP_CONFIG.apiBaseUrl || undefined,
  timeout: 30_000,
  headers: {
    Accept: 'application/json',
    'Content-Type': 'application/json',
  },
});

http.interceptors.request.use((config: InternalAxiosRequestConfig) => {
  if (authToken) {
    config.headers.Authorization = `Bearer ${authToken}`;
  }
  return config;
});

http.interceptors.response.use(
  (response) => response,
  async (error) => {
    const status = error.response?.status as number | undefined;
    const url = String(error.config?.url ?? '');
    const config = error.config as (InternalAxiosRequestConfig & { __zweqRetried?: boolean }) | undefined;

    // 503（容量类：池满 / 连接不可用 / 查询超时）带 Retry-After：幂等请求退避重试一次。
    const decision = decideRetry503(status, config?.method, config?.__zweqRetried === true, error.response?.headers?.['retry-after']);
    if (decision.retry && config) {
      config.__zweqRetried = true;
      await new Promise((resolve) => setTimeout(resolve, decision.delayMs));
      return http.request(config);
    }
    // A 401 on login/register is a business failure (bad credentials), not a
    // session expiry — do not force logout for those.
    const isAuthRequest = url.includes('/auth/login') || url.includes('/auth/register');
    if (status === 401 && !isAuthRequest) {
      setAuthToken(null);
      unauthorizedHandler?.();
    }
    // 业务错误（400/404/422/500…）的响应体仍是 envelope 形状：解出服务端
    // 中文 msg 以 ApiError 形式抛出。否则展示层只会拿到 axios 的英文兜底
    // 文案（"Request failed with status code 400"），业务消息全部不可见。
    const data = error.response?.data as { code?: unknown; msg?: unknown } | undefined;
    if (data && typeof data.code === 'number' && typeof data.msg === 'string' && data.msg) {
      return Promise.reject(new ApiError(data.code, data.msg));
    }
    return Promise.reject(error);
  },
);

// Envelope helpers shared by every module's query.ts ({ code, msg, data };
// code === 0 means success). postEnvelope defaults the body to `{}` so
// bodyless POSTs behave like the auth module's explicit `{}` calls.
export async function getEnvelope<T>(path: string): Promise<T> {
  const { data } = await http.get<ApiEnvelope<T>>(path);
  return unwrapEnvelope(data);
}

export async function postEnvelope<T>(path: string, body: unknown = {}): Promise<T> {
  const { data } = await http.post<ApiEnvelope<T>>(path, body);
  return unwrapEnvelope(data);
}

export async function putEnvelope<T>(path: string, body: unknown): Promise<T> {
  const { data } = await http.put<ApiEnvelope<T>>(path, body);
  return unwrapEnvelope(data);
}

export async function deleteEnvelope<T>(path: string): Promise<T> {
  const { data } = await http.delete<ApiEnvelope<T>>(path);
  return unwrapEnvelope(data);
}
