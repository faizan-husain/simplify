import { beforeEach, describe, expect, it } from 'vitest';
import {
  clearPageCache,
  getPageCache,
  invalidatePageCache,
  pageCacheKey,
  setPageCache,
} from '../pageCache';

describe('pageCache (instant SWR route cache)', () => {
  beforeEach(() => {
    clearPageCache();
  });

  it('scopes cache keys strictly per business tenant', () => {
    const k1 = pageCacheKey('biz-1', 'bills', 'ALL', 'all');
    const k2 = pageCacheKey('biz-2', 'bills', 'ALL', 'all');
    const kAnon = pageCacheKey(undefined, 'bills', null);

    expect(k1).toBe('biz-1:bills:ALL:all');
    expect(k2).toBe('biz-2:bills:ALL:all');
    expect(kAnon).toBe('anon:bills:');
    expect(k1).not.toBe(k2);
  });

  it('stores and retrieves cached snapshots per tenant without cross-tenant leakage', () => {
    const keyBiz1 = pageCacheKey('biz-1', 'dashboard', 'owner');
    const keyBiz2 = pageCacheKey('biz-2', 'dashboard', 'owner');

    setPageCache(keyBiz1, { revenue: 12500 });
    setPageCache(keyBiz2, { revenue: 99000 });

    expect(getPageCache<{ revenue: number }>(keyBiz1)).toEqual({ revenue: 12500 });
    expect(getPageCache<{ revenue: number }>(keyBiz2)).toEqual({ revenue: 99000 });
  });

  it('invalidates only entries matching a prefix', () => {
    const billsAll = pageCacheKey('biz-1', 'bills', 'ALL');
    const billsPaid = pageCacheKey('biz-1', 'bills', 'PAID');
    const vendors = pageCacheKey('biz-1', 'vendors');
    const otherTenantBills = pageCacheKey('biz-2', 'bills', 'ALL');

    setPageCache(billsAll, ['inv-1']);
    setPageCache(billsPaid, ['inv-2']);
    setPageCache(vendors, ['ven-1']);
    setPageCache(otherTenantBills, ['inv-99']);

    invalidatePageCache('biz-1:bills');

    expect(getPageCache(billsAll)).toBeUndefined();
    expect(getPageCache(billsPaid)).toBeUndefined();
    expect(getPageCache(vendors)).toEqual(['ven-1']);
    expect(getPageCache(otherTenantBills)).toEqual(['inv-99']);
  });

  it('clears all cached entries across tenants on signOut/clearPageCache', () => {
    const k1 = pageCacheKey('biz-1', 'jobs', 'CURRENT');
    const k2 = pageCacheKey('biz-2', 'reports', 'pnl');

    setPageCache(k1, { jobs: [1] });
    setPageCache(k2, { profit: 42 });

    clearPageCache();

    expect(getPageCache(k1)).toBeUndefined();
    expect(getPageCache(k2)).toBeUndefined();
  });
});
