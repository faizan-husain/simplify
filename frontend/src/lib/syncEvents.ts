import { invalidatePageCache } from './pageCache';

export interface BroadcastSyncOptions {
  businessId?: string | null;
  table?: string;
  jobsUpdated?: boolean;
  manual?: boolean;
}

/**
 * Broadcasts authoritative data changes immediately across mounted React pages,
 * local pageCache, storage listeners, and sibling browser tabs.
 */
export function broadcastSync(options: BroadcastSyncOptions = {}) {
  const { businessId, table, jobsUpdated = false, manual = false } = options;

  invalidatePageCache(businessId ? `${businessId}:` : '');

  if (typeof window === 'undefined') return;

  window.dispatchEvent(
    new CustomEvent('simplify:sync', {
      detail: { table, manual },
    })
  );

  if (jobsUpdated) {
    window.dispatchEvent(new CustomEvent('simplify:jobs_updated'));
    try {
      localStorage.setItem('simplify:jobs_updated', Date.now().toString());
    } catch {
      // Ignore storage quota / private mode restrictions
    }
  }

  try {
    localStorage.setItem('simplify:sync', Date.now().toString());
  } catch {
    // Ignore storage quota / private mode restrictions
  }

  try {
    const bc = new BroadcastChannel('simplify_events');
    bc.postMessage({ type: jobsUpdated ? 'jobs_updated' : 'sync', table });
    bc.close();
  } catch {
    // BroadcastChannel optional fallback
  }
}

/**
 * Checks whether a `simplify:sync` CustomEvent matches any of the specified table names.
 * Returns `true` for wildcard, manual refresh, or multi-table syncs touching any relevant table.
 */
export function matchesSyncTables(event: Event, relevantTables?: string[]): boolean {
  const detail = (event as CustomEvent)?.detail;
  if (!relevantTables || relevantTables.length === 0) return true;
  if (detail?.manual) return true;
  const changedTables: string[] | undefined = Array.isArray(detail?.tables)
    ? detail.tables
    : detail?.table
      ? [detail.table]
      : undefined;
  if (!changedTables || changedTables.length === 0) return true;
  return changedTables.some((t) => relevantTables.includes(t));
}
