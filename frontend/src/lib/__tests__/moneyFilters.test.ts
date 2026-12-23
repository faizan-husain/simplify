import { describe, it, expect } from 'vitest';
import {
  DEFAULT_DATE_FILTER,
  DateFilterState,
  applyDateFilterToParams,
  getCurrentFYRange,
  getLocalTodayIso,
  getLocalYesterdayIso,
  getThisMonthRange,
  matchesDateFilter,
  parseDateFilterFromParams,
  resolveDateFilterBounds,
} from '../dateFilter';
import {
  CustomerDueItem,
  DuesSummary,
  ExpenseFilterRow,
  LoanItemRow,
  PaymentFilterRow,
  ReceiptStatRow,
  VendorBillFilterRow,
  VendorOutstandingFilterRow,
  computeExpensesSummaryAndList,
  computeLoansSummaryAndList,
  computePaymentsSummaryAndLists,
  computeReceiptsSummaryAndList,
  filterDuesByDate,
} from '../moneyFilters';

const NOW = new Date(2026, 11, 15, 10, 30, 0); // 15 Dec 2026 (local)

describe('dateFilter helpers', () => {
  it('resolves local today, yesterday, month, and Indian FY bounds without UTC drift', () => {
    expect(getLocalTodayIso(NOW)).toBe('2026-12-15');
    expect(getLocalYesterdayIso(NOW)).toBe('2026-12-14');
    expect(getThisMonthRange(NOW)).toEqual({
      from: '2026-12-01',
      to: '2026-12-31',
      prefix: '2026-12',
    });
    expect(getCurrentFYRange(NOW)).toEqual({
      from: '2026-04-01',
      to: '2027-03-31',
      fyLabel: '2026-27',
    });
    expect(getCurrentFYRange(new Date(2027, 0, 10))).toEqual({
      from: '2026-04-01',
      to: '2027-03-31',
      fyLabel: '2026-27',
    });
  });

  it('resolves bounds and matches ISO date strings and timestamps', () => {
    const todayFilter: DateFilterState = { ...DEFAULT_DATE_FILTER, preset: 'TODAY' };
    expect(resolveDateFilterBounds(todayFilter, NOW)).toEqual({
      from: '2026-12-15',
      to: '2026-12-15',
    });
    expect(matchesDateFilter('2026-12-15', todayFilter, NOW)).toBe(true);
    expect(matchesDateFilter('2026-12-15T14:20:00Z', todayFilter, NOW)).toBe(true);
    expect(matchesDateFilter('2026-12-14', todayFilter, NOW)).toBe(false);

    const rangeFilter: DateFilterState = {
      preset: 'RANGE',
      customDate: '',
      startDate: '2026-12-01',
      endDate: '2026-12-10',
    };
    expect(resolveDateFilterBounds(rangeFilter, NOW)).toEqual({
      from: '2026-12-01',
      to: '2026-12-10',
    });
    expect(matchesDateFilter('2026-12-01', rangeFilter, NOW)).toBe(true);
    expect(matchesDateFilter('2026-12-10', rangeFilter, NOW)).toBe(true);
    expect(matchesDateFilter('2026-12-11', rangeFilter, NOW)).toBe(false);
  });

  it('serializes and parses URLSearchParams cleanly', () => {
    const params = applyDateFilterToParams(new URLSearchParams('tab=receipts'), {
      preset: 'THIS_MONTH',
      customDate: '',
      startDate: '',
      endDate: '',
    });
    expect(params.toString()).toBe('tab=receipts&date=THIS_MONTH');
    expect(parseDateFilterFromParams(params)).toEqual({
      preset: 'THIS_MONTH',
      customDate: '',
      startDate: '',
      endDate: '',
    });

    const rangeParams = applyDateFilterToParams(new URLSearchParams('tab=expenses'), {
      preset: 'RANGE',
      customDate: '',
      startDate: '2026-04-01',
      endDate: '2027-03-31',
    });
    expect(parseDateFilterFromParams(rangeParams)).toEqual({
      preset: 'RANGE',
      customDate: '',
      startDate: '2026-04-01',
      endDate: '2027-03-31',
    });
  });
});

describe('moneyFilters KPI accuracy', () => {
  it('computes Dues outstanding, overdue, bill count, and customer count per date filter', () => {
    const customers: CustomerDueItem[] = [
      {
        customer_id: 'c1',
        customer_name: 'Aarav',
        customer_mobile: '9876543210',
        customer_type: 'REGULAR',
        total_due: 1500,
        overdue_balance: 1000,
        bill_count: 2,
        oldest_bill_date: '2026-11-20',
        oldest_due_date: '2026-12-05',
        max_days_overdue: 10,
        invoices: [
          {
            id: 'i1',
            number: 'INV-1',
            invoice_date: '2026-11-20',
            due_date: '2026-12-05',
            total: 1000,
            paid_amount: 0,
            balance: 1000,
            is_overdue: true,
            days_overdue: 10,
          },
          {
            id: 'i2',
            number: 'INV-2',
            invoice_date: '2026-12-15',
            due_date: '2026-12-20',
            total: 500,
            paid_amount: 0,
            balance: 500,
            is_overdue: false,
            days_overdue: 0,
          },
        ],
      },
      {
        customer_id: 'c2',
        customer_name: 'Bhavna',
        customer_mobile: '9876500000',
        customer_type: 'REGULAR',
        total_due: 250.5,
        overdue_balance: 250.5,
        bill_count: 1,
        oldest_bill_date: '2026-12-10',
        oldest_due_date: '2026-12-13',
        max_days_overdue: 2,
        invoices: [
          {
            id: 'i3',
            number: 'INV-3',
            invoice_date: '2026-12-10',
            due_date: '2026-12-13',
            total: 250.5,
            paid_amount: 0,
            balance: 250.5,
            is_overdue: true,
            days_overdue: 2,
          },
        ],
      },
    ];
    const fallbackSummary: DuesSummary = {
      total_outstanding: 1750.5,
      total_overdue: 1250.5,
      total_bills_due: 3,
      customer_count: 2,
    };

    const thisMonth = filterDuesByDate(
      customers,
      fallbackSummary,
      { ...DEFAULT_DATE_FILTER, preset: 'THIS_MONTH' },
      NOW
    );
    expect(thisMonth.summary).toEqual({
      total_outstanding: 750.5,
      total_overdue: 250.5,
      total_bills_due: 2,
      customer_count: 2,
    });

    const today = filterDuesByDate(
      customers,
      fallbackSummary,
      { ...DEFAULT_DATE_FILTER, preset: 'TODAY' },
      NOW
    );
    expect(today.summary).toEqual({
      total_outstanding: 500,
      total_overdue: 0,
      total_bills_due: 1,
      customer_count: 1,
    });
    expect(today.customers[0].invoices).toHaveLength(1);
  });

  it('computes Receipts KPI cards accurately with Decimal precision even when mode pill is filtered', () => {
    const receipts: ReceiptStatRow[] = [
      { id: 'r1', receipt_date: '2026-12-15', amount: 100.1, mode: 'CASH', customer_name: 'Raj' },
      { id: 'r2', receipt_date: '2026-12-15', amount: 200.2, mode: 'UPI', customer_name: 'Amit' },
      { id: 'r3', receipt_date: '2026-12-14', amount: 500, mode: 'BANK', customer_name: 'Neha' },
      { id: 'r4', receipt_date: '2026-11-28', amount: 900, mode: 'CASH', customer_name: 'Old' },
    ];

    const todayCashFiltered = computeReceiptsSummaryAndList(
      receipts,
      { ...DEFAULT_DATE_FILTER, preset: 'TODAY' },
      'CASH',
      '',
      NOW
    );
    expect(todayCashFiltered.stats).toEqual({
      total: 300.3,
      bankUpi: 200.2,
      cash: 100.1,
      count: 2,
    });
    expect(todayCashFiltered.filtered.map((r) => r.id)).toEqual(['r1']);

    const monthAll = computeReceiptsSummaryAndList(
      receipts,
      { ...DEFAULT_DATE_FILTER, preset: 'THIS_MONTH' },
      'ALL',
      '',
      NOW
    );
    expect(monthAll.stats).toEqual({
      total: 800.3,
      bankUpi: 700.2,
      cash: 100.1,
      count: 3,
    });
  });

  it('computes Payments Payable Due, Paid Out, Unused Advance, and per-vendor dues by period', () => {
    const bills: VendorBillFilterRow[] = [
      { id: 'b1', vendor_id: 'v1', vendor_name: 'V1', bill_date: '2026-12-15', due_date: '2026-12-20', amount: 1000, paid_amount: 400, status: 'PARTIAL' },
      { id: 'b2', vendor_id: 'v2', vendor_name: 'V2', bill_date: '2026-12-10', due_date: '2026-12-12', amount: 500, paid_amount: 500, status: 'PAID' },
      { id: 'b3', vendor_id: 'v1', vendor_name: 'V1', bill_date: '2026-11-10', due_date: '2026-11-20', amount: 800, paid_amount: 0, status: 'UNPAID' },
      { id: 'b4', vendor_id: 'v2', vendor_name: 'V2', bill_date: '2026-12-15', due_date: '2026-12-20', amount: 300, paid_amount: 0, status: 'CANCELLED' },
    ];
    const payments: PaymentFilterRow[] = [
      { id: 'p1', vendor_id: 'v1', vendor_name: 'V1', payment_date: '2026-12-15', amount: 650, unallocated_amount: 250, mode: 'UPI' },
      { id: 'p2', vendor_id: 'v2', vendor_name: 'V2', payment_date: '2026-12-10', amount: 500, unallocated_amount: 0, mode: 'CASH' },
    ];
    const out: VendorOutstandingFilterRow[] = [
      { id: 'v1', name: 'V1', mobile: null, outstanding_balance: 1400, total_paid: 650, advance_balance: 250, unpaid_bills_count: 2 },
    ];

    const today = computePaymentsSummaryAndLists(
      bills,
      payments,
      out,
      { ...DEFAULT_DATE_FILTER, preset: 'TODAY' },
      NOW
    );
    expect(today.stats).toEqual({
      totalPayable: 600,
      totalPaidOut: 650,
      totalAdvance: 250,
    });
    expect(today.vendorOutstanding).toHaveLength(1);
    expect(today.vendorOutstanding[0].outstanding_balance).toBe(600);
    expect(today.vendorOutstanding[0].advance_balance).toBe(250);
  });

  it('computes Expenses KPI cards accurately by date, mode, and search', () => {
    const expenses: ExpenseFilterRow[] = [
      { id: 'e1', expense_date: '2026-12-15', amount: 150, mode: 'CASH', description: 'Tea' },
      { id: 'e2', expense_date: '2026-12-15', amount: 1200, mode: 'BANK', description: 'Rent' },
      { id: 'e3', expense_date: '2026-11-05', amount: 300, mode: 'UPI', description: 'Old Net' },
    ];
    const res = computeExpensesSummaryAndList(
      expenses,
      { ...DEFAULT_DATE_FILTER, preset: 'TODAY' },
      'ALL',
      'rent',
      NOW
    );
    expect(res.stats).toEqual({
      total: 1350,
      bankUpi: 1200,
      cash: 150,
      count: 2,
    });
    expect(res.filtered.map((e) => e.id)).toEqual(['e2']);
  });

  it('computes Loans taken, principal repaid, interest paid, and outstanding per period', () => {
    const loans: LoanItemRow[] = [
      {
        loan_id: 'l1',
        lender_name: 'HDFC',
        loan_date: '2026-11-01',
        taken_amount: 10000,
        principal_repaid: 3000,
        interest_paid: 200,
        outstanding: 7000,
        repayments: [
          { id: 'rep1', repayment_date: '2026-11-15', principal: 1000, interest: 100, mode: 'BANK' },
          { id: 'rep2', repayment_date: '2026-12-15', principal: 2000, interest: 100, mode: 'BANK' },
        ],
      },
      {
        loan_id: 'l2',
        lender_name: 'Friend',
        loan_date: '2026-12-15',
        taken_amount: 5000,
        principal_repaid: 0,
        interest_paid: 0,
        outstanding: 5000,
        repayments: [],
      },
    ];

    const today = computeLoansSummaryAndList(
      {
        summary: {
          total_taken: 15000,
          total_principal_repaid: 3000,
          total_outstanding: 12000,
          total_interest_paid: 200,
        },
        loans,
      },
      { ...DEFAULT_DATE_FILTER, preset: 'TODAY' },
      NOW
    );

    expect(today.summary).toEqual({
      total_taken: 5000,
      total_principal_repaid: 2000,
      total_outstanding: 12000,
      total_interest_paid: 100,
    });
    expect(today.loans[0].repayments).toHaveLength(1);
    expect(today.loans[0].repayments?.[0].id).toBe('rep2');
  });
});
