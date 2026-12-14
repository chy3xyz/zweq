/** 503（容量类：池满 / 连接不可用 / 查询超时）的重试决策。 */

const IDEMPOTENT_METHODS = new Set(['get', 'head', 'options']);

export interface RetryDecision {
  retry: boolean;
  delayMs: number;
}

/**
 * 后端对容量类错误回 503 并带 `Retry-After: <秒>`。这里只对**幂等**请求
 * （GET/HEAD/OPTIONS）退避重试，且**最多一次**，避免把瞬时容量问题放大成重试风暴；
 * 写操作一律不重试（重复下单/重复扣款比报错更糟）。
 */
export function decideRetry503(
  status: number | undefined,
  method: string | undefined,
  alreadyRetried: boolean,
  retryAfterHeader: string | undefined,
): RetryDecision {
  if (status !== 503 || alreadyRetried) return { retry: false, delayMs: 0 };
  if (!IDEMPOTENT_METHODS.has((method ?? 'get').toLowerCase())) return { retry: false, delayMs: 0 };

  const seconds = Number.parseInt(String(retryAfterHeader ?? ''), 10);
  const delayMs = Number.isFinite(seconds) && seconds > 0 ? seconds * 1000 : 1000;
  return { retry: true, delayMs: Math.min(delayMs, 5000) };
}
