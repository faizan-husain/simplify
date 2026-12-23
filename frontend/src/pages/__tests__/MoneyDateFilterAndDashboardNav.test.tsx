import { beforeEach, describe, expect, it, vi } from 'vitest';
import { fireEvent, render, screen, waitFor } from '@testing-library/react';
import { MemoryRouter, Route, Routes, useLocation } from 'react-router-dom';
import { ToastProvider } from '../../components/ui/Toast';
import { DashboardPage } from '../DashboardPage';
import { MoneyPage } from '../MoneyPage';
import { clearPageCache } from '../../lib/pageCache';
import { getLocalTodayIso, getLocalYesterdayIso } from '../../lib/dateFilter';

const TODAY = getLocalTodayIso();
const YESTERDAY = getLocalYesterdayIso();
// Ensure a date in an earlier month for "earlier" buckets so Today / This Month / All differ cleanly
const OLDER_DATE = '2025-05-10';

const { rpcMock, fromMock, authState } = vi.hoisted(() => ({
  rpcMock: vi.fn(),
  fromMock: vi.fn(),
  authState: {
    business: {
      id: 'biz-test-1',
      name: 'Simplify Test Store',
      owner_name: 'Owner',
      mobile: '9876543210',
      upi_id: 'test@upi',
      invoice_prefix: 'INV-',
      numbering_mode: 'CONTINUOUS',
      default_terms_days: 0,
      job_management_enabled: false,
      yellow_days: 5,
      red_days: 3,
    },
    member: { id: 'mem-1', role: 'OWNER', name: 'Owner' },
    role: 'OWNER' as const,
    refreshProfile: vi.fn().mockResolvedValue(undefined),
  },
}));

vi.mock('../../lib/supabase', () => ({
  supabase: {
    rpc: rpcMock,
    from: fromMock,
    channel: vi.fn(() => ({
      on: vi.fn().mockReturnThis(),
      subscribe: vi.fn().mockReturnThis(),
    })),
    removeChannel: vi.fn(),
  },
}));

vi.mock('../../context/AuthContext', () => ({
  useAuth: () => authState,
  useOptionalAuth: () => authState,
}));

vi.mock('../../hooks/useRealtimeSync', () => ({
  useOnSync: vi.fn(),
}));

vi.mock('../../context/PrivacyModeContext', () => ({
  usePrivacyMode: () => ({
    isPrivacyLocked: false,
    privacyEnabled: false,
    unlockPrivacy: vi.fn(),
    lockPrivacy: vi.fn(),
  }),
  useOptionalPrivacyMode: () => ({
    isPrivacyLocked: false,
    privacyEnabled: false,
    unlockPrivacy: vi.fn(),
    lockPrivacy: vi.fn(),
  }),
}));

vi.mock('../../components/ui/QuietChart', () => ({
  QuietChart: () => <div data-testid="quiet-chart" />,
}));

function LocationDisplay() {
  const loc = useLocation();
  return <div data-testid="location-display">{`${loc.pathname}${loc.search}`}</div>;
}

function makeChain(rows: any[]) {
  const result = Promise.resolve({ data: rows, error: null });
  const chain: any = {
    select: () => chain,
    is: () => chain,
    eq: () => chain,
    gte: () => chain,
    lte: () => chain,
    ilike: () => chain,
    order: () => chain,
    limit: () => chain,
    maybeSingle: () => Promise.resolve({ data: rows[0] ?? null, error: null }),
    single: () => Promise.resolve({ data: rows[0] ?? null, error: null }),
    then: result.then.bind(result),
    catch: result.catch.bind(result),
    finally: result.finally.bind(result),
  };
  return chain;
}

describe('MoneyPage DateFilterBar & Dashboard period preservation', () => {
  const monthPrefix = TODAY.slice(0, 7);
  // Pick a second date guaranteed in the same month as TODAY (day 01 unless TODAY is day 01, else day 02)
  const sameMonthOtherDay = TODAY.endsWith('-01') ? `${monthPrefix}-02` : `${monthPrefix}-01`;

  const sampleReceipts = [
    {
      id: 'rec-1',
      number: 'RC-001',
      receipt_date: TODAY,
      amount: 500,
      mode: 'CASH',
      kind: 'INVOICE_PAYMENT',
      customer_name: 'Today Customer',
      customer: { name: 'Today Customer', mobile: '9999900001' },
      allocations: [],
    },
    {
      id: 'rec-2',
      number: 'RC-002',
      receipt_date: sameMonthOtherDay,
      amount: 1000,
      mode: 'UPI',
      kind: 'INVOICE_PAYMENT',
      customer_name: 'Month Customer',
      customer: { name: 'Month Customer', mobile: '9999900002' },
      allocations: [],
    },
    {
      id: 'rec-3',
      number: 'RC-003',
      receipt_date: OLDER_DATE,
      amount: 5000,
      mode: 'BANK',
      kind: 'INVOICE_PAYMENT',
      customer_name: 'Old Customer',
      customer: { name: 'Old Customer', mobile: '9999900003' },
      allocations: [],
    },
  ];

  const sampleExpenses = [
    {
      id: 'exp-1',
      expense_date: TODAY,
      amount: 200,
      mode: 'CASH',
      description: 'Tea Today',
      expense_categories: { id: 'cat1', name: 'Refreshments' },
    },
    {
      id: 'exp-2',
      expense_date: YESTERDAY,
      amount: 300,
      mode: 'UPI',
      description: 'Stationery Yest',
      expense_categories: { id: 'cat2', name: 'Supplies' },
    },
  ];

  const sampleVendorBills = [
    {
      id: 'vb-1',
      vendor_id: 'v1',
      number: 'VB-001',
      bill_date: TODAY,
      due_date: TODAY,
      amount: 900,
      paid_amount: 300,
      status: 'PARTIAL',
      vendors: { id: 'v1', name: 'Vendor One', mobile: '9888800001', city: 'Surat' },
    },
    {
      id: 'vb-2',
      vendor_id: 'v2',
      number: 'VB-002',
      bill_date: OLDER_DATE,
      due_date: OLDER_DATE,
      amount: 2000,
      paid_amount: 0,
      status: 'UNPAID',
      vendors: { id: 'v2', name: 'Vendor Old', mobile: '9888800002', city: 'Pune' },
    },
  ];

  const samplePayments = [
    {
      id: 'pay-1',
      vendor_id: 'v1',
      number: 'PAY-001',
      payment_date: TODAY,
      amount: 300,
      unallocated_amount: 0,
      mode: 'CASH',
      description: 'Part pay today',
      vendors: { id: 'v1', name: 'Vendor One', mobile: '9888800001', city: 'Surat' },
    },
  ];

  beforeEach(() => {
    vi.clearAllMocks();
    clearPageCache();
    Element.prototype.scrollIntoView = vi.fn();

    fromMock.mockImplementation((table: string) => {
      if (table === 'expenses') return makeChain(sampleExpenses);
      if (table === 'vendor_bills') return makeChain(sampleVendorBills);
      if (table === 'payments') return makeChain(samplePayments);
      return makeChain([]);
    });

    rpcMock.mockImplementation((fn: string) => {
      if (fn === 'dashboard' || fn === 'dashboard_summary') {
        return Promise.resolve({
          data: {
            today: { income: 500, outgoing: 200, net_profit: 300, payment_methods: { cash: 500 } },
            this_month: { income: 1500, outgoing: 500, net_profit: 1000, payment_methods: { cash: 500, upi: 1000 } },
            this_year: { income: 6500, outgoing: 2500, net_profit: 4000, payment_methods: { cash: 500, upi: 1000, bank: 5000 } },
            total_outstanding: 1200,
            overdue: 0,
            loan_outstanding: 0,
            cash_balance: 1000,
            bank_balance: 5000,
            recent_bills: [],
            upcoming_jobs: [],
            aging: { d0_7: 0, d8_15: 0, d16_30: 0, d30_plus: 0 },
            chart_data: [],
          },
          error: null,
        });
      }
      if (fn === 'receipts_list') {
        return Promise.resolve({ data: sampleReceipts, error: null });
      }
      if (fn === 'dues_list') {
        return Promise.resolve({
          data: {
            summary: { total_outstanding: 1200, total_overdue: 0, total_bills_due: 2, customer_count: 2 },
            customers: [
              {
                customer_id: 'c1',
                customer_name: 'Today Customer',
                customer_mobile: '9999900001',
                customer_type: 'REGULAR',
                total_due: 400,
                overdue_balance: 0,
                bill_count: 1,
                oldest_bill_date: TODAY,
                oldest_due_date: TODAY,
                max_days_overdue: 0,
                invoices: [
                  {
                    id: 'i1',
                    number: 'INV-10',
                    invoice_date: TODAY,
                    due_date: TODAY,
                    total: 400,
                    paid_amount: 0,
                    balance: 400,
                    is_overdue: false,
                    days_overdue: 0,
                  },
                ],
              },
              {
                customer_id: 'c2',
                customer_name: 'Old Customer',
                customer_mobile: '9999900003',
                customer_type: 'REGULAR',
                total_due: 800,
                overdue_balance: 0,
                bill_count: 1,
                oldest_bill_date: OLDER_DATE,
                oldest_due_date: OLDER_DATE,
                max_days_overdue: 0,
                invoices: [
                  {
                    id: 'i2',
                    number: 'INV-02',
                    invoice_date: OLDER_DATE,
                    due_date: OLDER_DATE,
                    total: 800,
                    paid_amount: 0,
                    balance: 800,
                    is_overdue: false,
                    days_overdue: 0,
                  },
                ],
              },
            ],
          },
          error: null,
        });
      }
      if (fn === 'vendor_outstanding_summary') {
        return Promise.resolve({
          data: [
            { id: 'v1', name: 'Vendor One', mobile: '9888800001', outstanding_balance: 600, total_paid: 300, advance_balance: 0, unpaid_bills_count: 1 },
            { id: 'v2', name: 'Vendor Old', mobile: '9888800002', outstanding_balance: 2000, total_paid: 0, advance_balance: 0, unpaid_bills_count: 1 },
          ],
          error: null,
        });
      }
      if (fn === 'loans_summary') {
        return Promise.resolve({
          data: {
            summary: { total_taken: 10000, total_principal_repaid: 0, total_outstanding: 10000, total_interest_paid: 0 },
            loans: [
              {
                loan_id: 'l1',
                lender_name: 'HDFC Loan',
                taken_amount: 10000,
                loan_date: TODAY,
                interest_rate: 12,
                notes: null,
                principal_repaid: 0,
                interest_paid: 0,
                outstanding: 10000,
                repayments: [],
              },
            ],
          },
          error: null,
        });
      }
      if (fn === 'cash_bank_summary') {
        return Promise.resolve({
          data: {
            cash_in_hand: { opening_balance: 0, total_in: 500, total_out: 200, closing_balance: 300 },
            bank_accounts: [],
          },
          error: null,
        });
      }
      if (fn === 'cash_ledger' || fn === 'bank_ledger') {
        return Promise.resolve({
          data: {
            summary: { opening_balance: 0, total_in: 500, total_out: 200, closing_balance: 300 },
            entries: [],
            transfers: [],
          },
          error: null,
        });
      }
      return Promise.resolve({ data: null, error: null });
    });
  });

  it('navigates from Dashboard This Month -> Income into Money Receipts with This Month selected and exact amount', async () => {
    render(
      <MemoryRouter initialEntries={['/']}>
        <ToastProvider>
          <LocationDisplay />
          <Routes>
            <Route path="/" element={<DashboardPage />} />
            <Route path="/money" element={<MoneyPage />} />
          </Routes>
        </ToastProvider>
      </MemoryRouter>
    );

    const incomeLabels = await screen.findAllByText('Income');
    fireEvent.click(incomeLabels[0]);

    await waitFor(() => {
      expect(screen.getByTestId('location-display').textContent).toBe('/money?tab=receipts&date=THIS_MONTH');
    });

    // This Month pill is active (bg-slate-900 text-white)
    const thisMonthBtn = await screen.findByRole('button', { name: 'This Month' });
    expect(thisMonthBtn.className).toContain('bg-slate-900');

    // KPI Total Income shows +₹1,500 (500 Today + 1000 Same Month, excluding ₹5,000 from OLDER_DATE)
    await waitFor(() => {
      expect(screen.getAllByText('+₹1,500').length).toBeGreaterThan(0);
    });
  });

  it('navigates from Dashboard Today -> Income into Money Receipts with Today selected and exact amount', async () => {
    render(
      <MemoryRouter initialEntries={['/']}>
        <ToastProvider>
          <LocationDisplay />
          <Routes>
            <Route path="/" element={<DashboardPage />} />
            <Route path="/money" element={<MoneyPage />} />
          </Routes>
        </ToastProvider>
      </MemoryRouter>
    );

    const todaySwitch = await screen.findByRole('button', { name: 'Today' });
    fireEvent.click(todaySwitch);

    const incomeLabels = await screen.findAllByText('Income');
    fireEvent.click(incomeLabels[0]);

    await waitFor(() => {
      expect(screen.getByTestId('location-display').textContent).toBe('/money?tab=receipts&date=TODAY');
    });

    const todayFilterBtn = await screen.findByRole('button', { name: 'Today' });
    expect(todayFilterBtn.className).toContain('bg-slate-900');

    await waitFor(() => {
      expect(screen.getAllByText('+₹500').length).toBeGreaterThan(0);
    });
  });

  it('navigates from Dashboard Outgoing card into Money Payments (OUT) tab with active period preserved', async () => {
    render(
      <MemoryRouter initialEntries={['/']}>
        <ToastProvider>
          <LocationDisplay />
          <Routes>
            <Route path="/" element={<DashboardPage />} />
            <Route path="/money" element={<MoneyPage />} />
          </Routes>
        </ToastProvider>
      </MemoryRouter>
    );

    const outgoingLabels = await screen.findAllByText('Outgoing');
    fireEvent.click(outgoingLabels[0]);

    await waitFor(() => {
      expect(screen.getByTestId('location-display').textContent).toBe('/money?tab=payments&date=THIS_MONTH');
    });

    const thisMonthBtn = await screen.findByRole('button', { name: 'This Month' });
    expect(thisMonthBtn.className).toContain('bg-slate-900');
  });

  it('filters all Money tabs accurately (Dues, Receipts, Payments, Bank, Expenses, Loans)', async () => {
    render(
      <MemoryRouter initialEntries={['/money?tab=dues&date=TODAY']}>
        <ToastProvider>
          <LocationDisplay />
          <MoneyPage />
        </ToastProvider>
      </MemoryRouter>
    );

    // 1) Dues tab on TODAY shows ₹400 (excludes c2 ₹800 from OLDER_DATE)
    await waitFor(() => {
      expect(screen.getAllByText('₹400').length).toBeGreaterThan(0);
    });
    expect(screen.queryByText('Old Customer')).toBeNull();

    // Switch to Expenses tab on TODAY -> shows -₹200
    fireEvent.click(screen.getAllByText('Expenses')[0]);
    await waitFor(() => {
      expect(screen.getAllByText('-₹200').length).toBeGreaterThan(0);
    });

    // Switch Date filter to Yesterday -> Expenses shows -₹300
    fireEvent.click(screen.getByRole('button', { name: 'Yesterday' }));
    await waitFor(() => {
      expect(screen.getAllByText('-₹300').length).toBeGreaterThan(0);
    });

    // Switch Date filter to Today and open Payments -> Payable Due ₹600 (excludes Vendor Old ₹2,000), Paid Out -₹300
    fireEvent.click(screen.getByRole('button', { name: 'Today' }));
    fireEvent.click(screen.getAllByText('Payments (OUT)')[0]);
    await waitFor(() => {
      expect(screen.getAllByText('₹600').length).toBeGreaterThan(0);
      expect(screen.getAllByText('-₹300').length).toBeGreaterThan(0);
    });

    // Switch to Cash & Bank tab -> cash_bank_summary RPC receives TODAY bounds
    fireEvent.click(screen.getAllByText('Cash & Bank')[0]);
    await waitFor(() => {
      expect(rpcMock).toHaveBeenCalledWith('cash_bank_summary', {
        p_from_date: TODAY,
        p_to_date: TODAY,
      });
    });

    // Switch to Loans tab -> shows ₹10,000 Taken
    fireEvent.click(screen.getAllByText('Loans')[0]);
    await waitFor(() => {
      expect(screen.getAllByText('₹10,000').length).toBeGreaterThan(0);
    });
  });
});
