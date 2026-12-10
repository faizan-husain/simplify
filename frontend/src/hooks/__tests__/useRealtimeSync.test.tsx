import React, { useState } from 'react';
import { beforeEach, afterEach, describe, expect, it, vi } from 'vitest';
import { act, fireEvent, render, screen } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { useRealtimeSync, useOnSync } from '../useRealtimeSync';
import { broadcastSync, matchesSyncTables } from '../../lib/syncEvents';

type ChannelHandler = (payload: any) => void;

const {
  registeredListeners,
  channelStatusCallbackRef,
  channelMock,
  removeChannelMock,
  sseInstances,
  broadcastInstances,
} = vi.hoisted(() => {
  const listeners: Array<{ filterObj: any; cb: ChannelHandler }> = [];
  const statusRef: { current: ((status: string) => void) | null } = { current: null };
  const channel: any = {
    on: vi.fn((_type: string, filterObj: any, cb: ChannelHandler) => {
      listeners.push({ filterObj, cb });
      return channel;
    }),
    subscribe: vi.fn((cb: (status: string) => void) => {
      statusRef.current = cb;
      cb('SUBSCRIBED');
      return channel;
    }),
  };
  return {
    registeredListeners: listeners,
    channelStatusCallbackRef: statusRef,
    channelMock: channel,
    removeChannelMock: vi.fn(),
    sseInstances: [] as any[],
    broadcastInstances: [] as any[],
  };
});

vi.mock('../../lib/supabase', () => ({
  supabaseUrl: 'http://127.0.0.1:54321',
  supabase: {
    channel: vi.fn(() => channelMock),
    removeChannel: removeChannelMock,
  },
}));

class MockEventSource {
  url: string;
  onopen: (() => void) | null = null;
  onerror: (() => void) | null = null;
  listeners: Record<string, Array<(ev: MessageEvent) => void>> = {};
  closed = false;

  constructor(url: string) {
    this.url = url;
    sseInstances.push(this);
    setTimeout(() => {
      this.onopen?.();
    }, 0);
  }

  addEventListener(type: string, cb: (ev: MessageEvent) => void) {
    this.listeners[type] = this.listeners[type] || [];
    this.listeners[type].push(cb);
  }

  emit(type: string, data: any) {
    const ev = new MessageEvent(type, { data: JSON.stringify(data) });
    (this.listeners[type] || []).forEach((cb) => cb(ev));
  }

  close() {
    this.closed = true;
  }
}

class MockBroadcastChannel {
  name: string;
  onmessage: ((ev: MessageEvent) => void) | null = null;

  constructor(name: string) {
    this.name = name;
    broadcastInstances.push(this);
  }

  postMessage(data: any) {
    broadcastInstances.forEach((inst) => {
      if (inst !== this && inst.name === this.name) {
        inst.onmessage?.({ data } as MessageEvent);
      }
    });
  }

  close() {}
}

describe('useRealtimeSync & live desktop/mobile synchronization', () => {
  beforeEach(() => {
    vi.useFakeTimers();
    vi.clearAllMocks();
    registeredListeners.length = 0;
    sseInstances.length = 0;
    broadcastInstances.length = 0;
    channelStatusCallbackRef.current = null;
    vi.stubGlobal('EventSource', MockEventSource as any);
    vi.stubGlobal('BroadcastChannel', MockBroadcastChannel as any);
  });

  afterEach(() => {
    vi.useRealTimers();
    vi.unstubAllGlobals();
  });

  const renderWithSync = (businessId = 'biz-123') => {
    const queryClient = new QueryClient();
    const TestShell: React.FC = () => {
      const { isConnected } = useRealtimeSync({ businessId, enabled: true });
      return <div data-testid="sync-status">{isConnected ? 'connected' : 'offline'}</div>;
    };
    return {
      queryClient,
      ...render(
        <QueryClientProvider client={queryClient}>
          <TestShell />
        </QueryClientProvider>
      ),
    };
  };

  it('subscribes to all operational, ledger, job, and directory tables including newly added ones', () => {
    renderWithSync('biz-123');

    const subscribedTables = registeredListeners.map((l) => l.filterObj.table);
    expect(subscribedTables).toEqual(
      expect.arrayContaining([
        'invoices',
        'invoice_items',
        'receipts',
        'receipt_allocations',
        'customers',
        'jobs',
        'job_steps',
        'services',
        'job_type_steps',
        'vendors',
        'vendor_bills',
        'vendor_bill_items',
        'payments',
        'vendor_payment_allocations',
        'expenses',
        'loans',
        'loan_repayments',
        'money_transfers',
        'bank_accounts',
        'staff_payouts',
        'commission_entries',
        'businesses',
        'members',
        'record_edit_logs',
      ])
    );

    const bizFilter = registeredListeners.find((l) => l.filterObj.table === 'businesses')?.filterObj.filter;
    expect(bizFilter).toBe('id=eq.biz-123');
  });

  it('coalesces rapid multi-table updates into one simplify:sync dispatch without storming pages', () => {
    renderWithSync('biz-123');

    const syncSpy = vi.fn();
    const jobsSpy = vi.fn();
    window.addEventListener('simplify:sync', syncSpy);
    window.addEventListener('simplify:jobs_updated', jobsSpy);

    const invListener = registeredListeners.find((l) => l.filterObj.table === 'invoices')!;
    const itemListener = registeredListeners.find((l) => l.filterObj.table === 'invoice_items')!;
    const jobListener = registeredListeners.find((l) => l.filterObj.table === 'job_steps')!;

    act(() => {
      invListener.cb({});
      itemListener.cb({});
      jobListener.cb({});
      vi.advanceTimersByTime(120);
    });

    expect(syncSpy).toHaveBeenCalledTimes(1);
    expect(jobsSpy).toHaveBeenCalledTimes(1);
    const detail = (syncSpy.mock.calls[0][0] as CustomEvent).detail;
    expect(detail.tables).toEqual(expect.arrayContaining(['invoices', 'invoice_items', 'job_steps']));

    window.removeEventListener('simplify:sync', syncSpy);
    window.removeEventListener('simplify:jobs_updated', jobsSpy);
  });

  it('receives instant local SSE push events and BroadcastChannel cross-tab sync events', () => {
    renderWithSync('biz-123');

    const syncSpy = vi.fn();
    window.addEventListener('simplify:sync', syncSpy);

    // 1. Local Dev Bridge SSE push (Desktop <-> Mobile over local server)
    expect(sseInstances.length).toBe(1);
    expect(sseInstances[0].url).toBe('http://127.0.0.1:54321/realtime/v1/events');

    act(() => {
      sseInstances[0].emit('sync', { table: 'vendors', ts: Date.now() });
      vi.advanceTimersByTime(80);
    });

    expect(syncSpy).toHaveBeenCalledTimes(1);
    expect((syncSpy.mock.calls[0][0] as CustomEvent).detail.table).toBe('vendors');

    // 2. Sibling tab BroadcastChannel sync
    act(() => {
      broadcastSync({ businessId: 'biz-123', table: 'services' });
      vi.advanceTimersByTime(80);
    });

    // 1 direct local event from broadcastSync + 1 coalesced BroadcastChannel delivery to sibling
    expect(syncSpy.mock.calls.some((c) => (c[0] as CustomEvent).detail?.table === 'services')).toBe(true);

    window.removeEventListener('simplify:sync', syncSpy);
  });

  it('useOnSync avoids stale closures when component state/filter changes and matchesSyncTables filters accurately', () => {
    const calls: string[] = [];

    const FilterTester: React.FC = () => {
      const [filter, setFilter] = useState('ALL');
      useOnSync(() => {
        calls.push(filter);
      }, ['vendors', 'vendor_bills']);
      return (
        <button type="button" onClick={() => setFilter('WITH_DUE')}>
          Switch
        </button>
      );
    };

    render(<FilterTester />);
    fireEvent.click(screen.getByRole('button', { name: 'Switch' }));

    act(() => {
      window.dispatchEvent(new CustomEvent('simplify:sync', { detail: { table: 'customers' } }));
      window.dispatchEvent(new CustomEvent('simplify:sync', { detail: { table: 'vendors' } }));
      window.dispatchEvent(
        new CustomEvent('simplify:sync', { detail: { tables: ['invoices', 'vendor_bills'] } })
      );
    });

    expect(calls).toEqual(['WITH_DUE', 'WITH_DUE']);

    expect(
      matchesSyncTables(new CustomEvent('simplify:sync', { detail: { manual: true } }), ['vendors'])
    ).toBe(true);
    expect(
      matchesSyncTables(new CustomEvent('simplify:sync', { detail: { table: 'expenses' } }), ['vendors'])
    ).toBe(false);
  });
});
