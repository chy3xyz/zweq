import { describe, expect, it } from 'vitest';

import { decideRetry503 } from '../retry';

describe('decideRetry503', () => {
  it('503 + 幂等方法 + 未重试过 → 重试，退避取 Retry-After', () => {
    expect(decideRetry503(503, 'get', false, '1')).toEqual({ retry: true, delayMs: 1000 });
    expect(decideRetry503(503, 'GET', false, '2')).toEqual({ retry: true, delayMs: 2000 });
    expect(decideRetry503(503, 'head', false, undefined)).toEqual({ retry: true, delayMs: 1000 });
  });

  it('写操作不重试（重复下单比报错更糟）', () => {
    expect(decideRetry503(503, 'post', false, '1')).toEqual({ retry: false, delayMs: 0 });
    expect(decideRetry503(503, 'put', false, '1')).toEqual({ retry: false, delayMs: 0 });
    expect(decideRetry503(503, 'delete', false, '1')).toEqual({ retry: false, delayMs: 0 });
  });

  it('只重试一次', () => {
    expect(decideRetry503(503, 'get', true, '1')).toEqual({ retry: false, delayMs: 0 });
  });

  it('非 503 不重试', () => {
    expect(decideRetry503(500, 'get', false, '1')).toEqual({ retry: false, delayMs: 0 });
    expect(decideRetry503(429, 'get', false, '1')).toEqual({ retry: false, delayMs: 0 });
    expect(decideRetry503(undefined, 'get', false, '1')).toEqual({ retry: false, delayMs: 0 });
  });

  it('退避有上限（5s），脏 Retry-After 回落 1s', () => {
    expect(decideRetry503(503, 'get', false, '60')).toEqual({ retry: true, delayMs: 5000 });
    expect(decideRetry503(503, 'get', false, 'abc')).toEqual({ retry: true, delayMs: 1000 });
    expect(decideRetry503(503, 'get', false, '0')).toEqual({ retry: true, delayMs: 1000 });
  });
});
