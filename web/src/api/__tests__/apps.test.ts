import { describe, expect, it } from 'vitest';

import {
  appConfigPath,
  appHealthPath,
  appLogsPath,
  appPath,
  appMarketItemPath,
  appMarketPath,
  appPlansPath,
  appPreflightPath,
  appRuntimePath,
  appStartPath,
  appSubscribePath,
  appsPath,
} from '../apps/path';

describe('apps api paths', () => {
  it('builds app-scoped paths under /api/v1/apps', () => {
    expect(appsPath().endsWith('/api/v1/apps')).toBe(true);
    expect(appPath('sanyuan-healing').endsWith('/api/v1/apps/sanyuan-healing')).toBe(true);
    expect(appPlansPath('x').endsWith('/api/v1/apps/x/plans')).toBe(true);
    expect(appSubscribePath('x').endsWith('/api/v1/apps/x/subscribe')).toBe(true);
    expect(appConfigPath('x').endsWith('/api/v1/apps/x/config')).toBe(true);
    expect(appHealthPath('x').endsWith('/api/v1/apps/x/health')).toBe(true);
    expect(appPreflightPath('x').endsWith('/api/v1/apps/x/preflight')).toBe(true);
    expect(appMarketPath().endsWith('/api/v1/app-market')).toBe(true);
    expect(appMarketItemPath('x y').endsWith('/api/v1/app-market/x%20y')).toBe(true);
    expect(appStartPath('x').endsWith('/api/v1/apps/x/start')).toBe(true);
    expect(appRuntimePath('x').endsWith('/api/v1/apps/x/runtime')).toBe(true);
  });

  it('url-encodes the slug', () => {
    expect(appPath('a b').endsWith('/api/v1/apps/a%20b')).toBe(true);
    expect(appPath('a/b').endsWith('/api/v1/apps/a%2Fb')).toBe(true);
  });

  it('logs path carries the bytes query', () => {
    expect(appLogsPath('x', 1024).endsWith('/api/v1/apps/x/logs?bytes=1024')).toBe(true);
    expect(appLogsPath('x').includes('bytes=4096')).toBe(true);
  });
});
