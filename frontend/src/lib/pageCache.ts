/**
 * In-memory, per-tab SWR cache for route page data so navigating back to any
 * page renders previously fetched cards on Frame 1 (0ms) with zero skeleton
 * flash while refreshing silently in the background.
 *
 * All keys should be scoped by `businessId` via `pageCacheKey(businessId, ...)`
 * and the store is wiped on sign-out / tenant reset in `AuthContext`.
 */

const store = new Map<string, unknown>();

export function pageCacheKey(
  businessId: string | null | undefined,
  ...parts: Array<string | number | boolean | null | undefined>
): string {
  const tenant = businessId || 'anon';
  const suffix = parts.map((p) => (p === null || p === undefined ? '' : String(p))).join(':');
  return `${tenant}:${suffix}`;
}

export function getPageCache<T>(key: string): T | undefined {
  return store.get(key) as T | undefined;
}

export function setPageCache<T>(key: string, value: T): void {
  store.set(key, value);
}

export function invalidatePageCache(prefix: string): void {
  for (const key of store.keys()) {
    if (key.startsWith(prefix)) {
      store.delete(key);
    }
  }
}

export function clearPageCache(): void {
  store.clear();
}
