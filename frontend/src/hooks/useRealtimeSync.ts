import { useEffect, useRef, useState, useCallback } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import { supabase, supabaseUrl } from '../lib/supabase';
import { invalidatePageCache } from '../lib/pageCache';
import { matchesSyncTables } from '../lib/syncEvents';

interface RealtimeSyncOptions {
  businessId?: string | null;
  enabled?: boolean;
}

const TABLE_TO_QUERY_KEYS: Record<string, string[][]> = {
  invoices: [['invoices'], ['jobs'], ['dashboard'], ['dues'], ['reports'], ['staff']],
  invoice_items: [['invoices'], ['jobs'], ['dashboard'], ['reports']],
  receipts: [['receipts'], ['dues'], ['cash_bank'], ['dashboard'], ['reports']],
  receipt_allocations: [['receipts'], ['invoices'], ['dues'], ['customers'], ['reports']],
  customers: [['customers'], ['dues'], ['dashboard'], ['invoices'], ['jobs'], ['reports']],
  jobs: [['jobs'], ['invoices'], ['dashboard'], ['staff'], ['reports']],
  job_steps: [['jobs'], ['dashboard'], ['staff'], ['reports']],
  services: [['services'], ['jobs']],
  job_type_steps: [['services'], ['jobs']],
  vendors: [['vendors'], ['payments'], ['reports']],
  vendor_bills: [['payments'], ['vendors'], ['dashboard'], ['reports']],
  vendor_bill_items: [['payments'], ['vendors'], ['reports']],
  payments: [['payments'], ['vendors'], ['cash_bank'], ['dashboard'], ['reports']],
  vendor_payment_allocations: [['payments'], ['vendors'], ['dashboard'], ['reports']],
  expenses: [['expenses'], ['cash_bank'], ['dashboard'], ['reports']],
  expense_categories: [['expenses']],
  loans: [['loans'], ['dashboard'], ['reports']],
  loan_repayments: [['loans'], ['expenses'], ['cash_bank'], ['dashboard'], ['reports']],
  money_transfers: [['cash_bank'], ['dashboard']],
  bank_accounts: [['cash_bank'], ['dashboard']],
  staff_payouts: [['staff'], ['cash_bank'], ['expenses'], ['dashboard'], ['reports']],
  commission_entries: [['staff'], ['jobs'], ['dashboard'], ['reports']],
  businesses: [['business'], ['dashboard']],
  members: [['members'], ['staff'], ['jobs']],
  record_edit_logs: [['invoices'], ['receipts'], ['payments'], ['expenses']],
};

const ALL_REALTIME_TABLES = Object.keys(TABLE_TO_QUERY_KEYS);
const JOB_RELATED_TABLES = new Set([
  'jobs',
  'job_steps',
  'invoices',
  'invoice_items',
  'services',
  'job_type_steps',
  'members',
  'commission_entries',
]);

function isLocalBridgeEndpoint(urlStr: string): boolean {
  try {
    const parsed = new URL(urlStr);
    return (
      parsed.hostname === '127.0.0.1' ||
      parsed.hostname === 'localhost' ||
      parsed.port === '54321'
    );
  } catch {
    return false;
  }
}

/**
 * Enterprise-Grade Multi-Device Live Realtime Synchronization Hook
 *
 * Keeps desktop, tablet, and mobile browsers synchronized live without
 * page reloads or layout shifts via:
 * - Supabase Postgres Realtime (`postgres_changes` across all tables)
 * - Local Dev Bridge SSE (`/realtime/v1/events`) for local/LAN testing
 * - Cross-tab BroadcastChannel (`simplify_events`)
 * - Visibility / focus / online recovery + disconnected-only fallback heartbeat
 */
export function useRealtimeSync({ businessId, enabled = true }: RealtimeSyncOptions) {
  const queryClient = useQueryClient();
  const [isConnected, setIsConnected] = useState(false);

  const flushTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);
  const pendingTablesRef = useRef<Set<string>>(new Set());
  const pendingWildcardRef = useRef<boolean>(false);
  const isRealtimeConnectedRef = useRef<boolean>(false);
  const isSseConnectedRef = useRef<boolean>(false);

  const flushPendingSync = useCallback(() => {
    flushTimerRef.current = null;

    const isWildcard = pendingWildcardRef.current;
    const tables = Array.from(pendingTablesRef.current);
    pendingWildcardRef.current = false;
    pendingTablesRef.current.clear();

    if (!isWildcard && tables.length === 0) return;

    invalidatePageCache(businessId ? `${businessId}:` : '');

    if (isWildcard) {
      queryClient.invalidateQueries();
    } else {
      const seenKeys = new Set<string>();
      tables.forEach((tbl) => {
        const keys = TABLE_TO_QUERY_KEYS[tbl] || [[tbl]];
        keys.forEach((qk) => {
          const str = qk.join(':');
          if (!seenKeys.has(str)) {
            seenKeys.add(str);
            queryClient.invalidateQueries({ queryKey: qk });
          }
        });
      });
    }

    if (typeof window !== 'undefined') {
      const singleTable = !isWildcard && tables.length === 1 ? tables[0] : undefined;
      window.dispatchEvent(
        new CustomEvent('simplify:sync', {
          detail: {
            table: singleTable,
            tables: isWildcard ? undefined : tables,
          },
        })
      );

      if (isWildcard || tables.some((t) => JOB_RELATED_TABLES.has(t))) {
        window.dispatchEvent(new CustomEvent('simplify:jobs_updated'));
      }
    }
  }, [queryClient, businessId]);

  const scheduleSync = useCallback(
    (table?: string | null, delay = 100) => {
      if (!table || table === 'all' || table === '*') {
        pendingWildcardRef.current = true;
      } else {
        pendingTablesRef.current.add(table);
      }

      if (flushTimerRef.current) {
        clearTimeout(flushTimerRef.current);
      }
      flushTimerRef.current = setTimeout(flushPendingSync, delay);
    },
    [flushPendingSync]
  );

  useEffect(() => {
    if (!enabled || !businessId) {
      isRealtimeConnectedRef.current = false;
      isSseConnectedRef.current = false;
      setIsConnected(false);
      return;
    }

    const channelName = `biz_sync:${businessId}`;
    const channel = supabase.channel(channelName);

    ALL_REALTIME_TABLES.forEach((table) => {
      const filter = table === 'businesses' ? `id=eq.${businessId}` : `business_id=eq.${businessId}`;
      channel.on(
        'postgres_changes',
        {
          event: '*',
          schema: 'public',
          table,
          filter,
        },
        () => {
          scheduleSync(table, 100);
        }
      );
    });

    channel.subscribe((status) => {
      if (status === 'SUBSCRIBED') {
        isRealtimeConnectedRef.current = true;
        setIsConnected(true);
      } else if (status === 'CLOSED' || status === 'CHANNEL_ERROR' || status === 'TIMED_OUT') {
        isRealtimeConnectedRef.current = false;
        setIsConnected(isSseConnectedRef.current);
      }
    });

    // Local Dev Bridge SSE live stream (for 127.0.0.1 / localhost / LAN multi-device testing)
    let eventSource: EventSource | null = null;
    if (typeof EventSource !== 'undefined' && isLocalBridgeEndpoint(supabaseUrl)) {
      try {
        eventSource = new EventSource(`${supabaseUrl.replace(/\/$/, '')}/realtime/v1/events`);
        eventSource.onopen = () => {
          isSseConnectedRef.current = true;
          setIsConnected(true);
        };
        eventSource.addEventListener('sync', (ev: MessageEvent) => {
          try {
            const parsed = ev.data ? JSON.parse(ev.data) : {};
            scheduleSync(parsed?.table || undefined, 60);
          } catch {
            scheduleSync(undefined, 60);
          }
        });
        eventSource.onerror = () => {
          isSseConnectedRef.current = false;
          setIsConnected(isRealtimeConnectedRef.current);
        };
      } catch {
        // SSE optional fallback
      }
    }

    // Same-browser cross-tab BroadcastChannel listener (zero-latency desktop/mobile tab pairs)
    let bc: BroadcastChannel | null = null;
    try {
      if (typeof BroadcastChannel !== 'undefined') {
        bc = new BroadcastChannel('simplify_events');
        bc.onmessage = (msg) => {
          if (msg.data?.type === 'sync' || msg.data?.type === 'jobs_updated') {
            scheduleSync(msg.data?.table || undefined, 60);
          }
        };
      }
    } catch {
      // BroadcastChannel optional
    }

    // Network recovery, tab visibility, and focus handler (2s throttle)
    let lastRecoverySyncAt = 0;
    const triggerSilentSync = (force = false) => {
      if (typeof navigator !== 'undefined' && !navigator.onLine) return;
      if (typeof document !== 'undefined' && document.visibilityState === 'hidden') return;
      const now = Date.now();
      if (!force && now - lastRecoverySyncAt < 2000) return;
      lastRecoverySyncAt = now;
      scheduleSync(undefined, 50);
    };

    const handleOnline = () => triggerSilentSync(true);
    const handleFocus = () => triggerSilentSync(false);
    const handleVisibility = () => {
      if (document.visibilityState === 'visible') {
        triggerSilentSync(false);
      }
    };
    const handleStorage = (e: StorageEvent) => {
      if (e.key === 'simplify:jobs_updated' || e.key === 'simplify:sync') {
        scheduleSync(undefined, 60);
      }
    };

    window.addEventListener('online', handleOnline);
    window.addEventListener('focus', handleFocus);
    document.addEventListener('visibilitychange', handleVisibility);
    window.addEventListener('storage', handleStorage);

    // Fallback poll ONLY while neither Supabase Realtime WebSocket nor Local SSE is connected
    // (prevents silent drift if mobile network temporarily drops WebSocket)
    const fallbackTimer = setInterval(() => {
      if (isRealtimeConnectedRef.current || isSseConnectedRef.current) return;
      if (typeof navigator !== 'undefined' && !navigator.onLine) return;
      if (typeof document !== 'undefined' && document.visibilityState === 'hidden') return;
      scheduleSync(undefined, 50);
    }, 5000);

    return () => {
      clearInterval(fallbackTimer);
      window.removeEventListener('online', handleOnline);
      window.removeEventListener('focus', handleFocus);
      document.removeEventListener('visibilitychange', handleVisibility);
      window.removeEventListener('storage', handleStorage);
      bc?.close();
      eventSource?.close();
      supabase.removeChannel(channel);

      if (flushTimerRef.current) {
        clearTimeout(flushTimerRef.current);
        flushTimerRef.current = null;
      }
      pendingTablesRef.current.clear();
      pendingWildcardRef.current = false;
      isRealtimeConnectedRef.current = false;
      isSseConnectedRef.current = false;
    };
  }, [businessId, enabled, scheduleSync]);

  return { isConnected };
}

/**
 * Subscribes a React page/modal to `simplify:sync` without stale closures or layout flashes.
 */
export function useOnSync(handler: (event: Event) => void, relevantTables?: string[], enabled = true) {
  const handlerRef = useRef(handler);
  handlerRef.current = handler;

  const tablesKey = relevantTables ? relevantTables.join(',') : '*';

  useEffect(() => {
    if (!enabled) return;
    const tables = tablesKey === '*' ? undefined : tablesKey.split(',');
    const listener = (e: Event) => {
      if (matchesSyncTables(e, tables)) {
        handlerRef.current(e);
      }
    };
    window.addEventListener('simplify:sync', listener);
    return () => window.removeEventListener('simplify:sync', listener);
  }, [tablesKey, enabled]);
}
