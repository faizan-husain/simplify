import Decimal from 'decimal.js';
import { DateFilterState, matchesDateFilter } from './dateFilter';

function dec(value: unknown): Decimal {
  if (value === null || value === undefined || value === '') return new Decimal(0);
  try {
    return new Decimal(String(value));
  } catch {
    return new Decimal(0);
  }
}

export interface DuesInvoiceItem {
  id: string;
  number: string;
  invoice_date: string;
  due_date: string;
  total: number;
  paid_amount: number;
  balance: number;
  is_overdue: boolean;
  days_overdue: number;
}

export interface CustomerDueItem {
  customer_id: string;
  customer_name: string;
  customer_mobile: string | null;
  customer_type: string;
  total_due: number;
  overdue_balance: number;
  bill_count: number;
  oldest_bill_date: string;
  oldest_due_date: string;
  max_days_overdue: number;
  invoices: DuesInvoiceItem[];
}

export interface DuesSummary {
  total_outstanding: number;
  total_overdue: number;
  total_bills_due: number;
  customer_count: number;
}

export function filterDuesByDate<
  TCust extends {
    total_due: number;
    overdue_balance: number;
    bill_count: number;
    oldest_bill_date: string;
    oldest_due_date?: string;
    max_days_overdue: number;
    invoices: DuesInvoiceItem[];
  },
>(
  customers: TCust[],
  fallbackSummary: DuesSummary,
  filter: DateFilterState,
  now: Date = new Date()
): { customers: TCust[]; summary: DuesSummary } {
  if (filter.preset === 'ALL') {
    return { customers, summary: fallbackSummary };
  }

  const filteredCustomers: TCust[] = [];
  let totalOutstanding = new Decimal(0);
  let totalOverdue = new Decimal(0);
  let totalBillsDue = 0;

  for (const c of customers) {
    const matchingInvoices = (c.invoices || []).filter((inv) =>
      matchesDateFilter(inv.invoice_date, filter, now)
    );
    if (matchingInvoices.length === 0) continue;

    let custDue = new Decimal(0);
    let custOverdue = new Decimal(0);
    let oldestBillDate = matchingInvoices[0].invoice_date;
    let oldestDueDate = matchingInvoices[0].due_date || matchingInvoices[0].invoice_date;
    let maxDaysOverdue = 0;

    for (const inv of matchingInvoices) {
      const bal = dec(inv.balance);
      custDue = custDue.plus(bal);
      if (inv.is_overdue) {
        custOverdue = custOverdue.plus(bal);
        if (inv.days_overdue > maxDaysOverdue) maxDaysOverdue = inv.days_overdue;
      }
      if (inv.invoice_date && (!oldestBillDate || inv.invoice_date < oldestBillDate)) {
        oldestBillDate = inv.invoice_date;
      }
      const dDate = inv.due_date || inv.invoice_date;
      if (dDate && (!oldestDueDate || dDate < oldestDueDate)) {
        oldestDueDate = dDate;
      }
    }

    totalOutstanding = totalOutstanding.plus(custDue);
    totalOverdue = totalOverdue.plus(custOverdue);
    totalBillsDue += matchingInvoices.length;

    filteredCustomers.push({
      ...c,
      total_due: custDue.toDecimalPlaces(2).toNumber(),
      overdue_balance: custOverdue.toDecimalPlaces(2).toNumber(),
      bill_count: matchingInvoices.length,
      oldest_bill_date: oldestBillDate,
      oldest_due_date: oldestDueDate,
      max_days_overdue: maxDaysOverdue,
      invoices: matchingInvoices,
    });
  }

  return {
    customers: filteredCustomers,
    summary: {
      total_outstanding: totalOutstanding.toDecimalPlaces(2).toNumber(),
      total_overdue: totalOverdue.toDecimalPlaces(2).toNumber(),
      total_bills_due: totalBillsDue,
      customer_count: filteredCustomers.length,
    },
  };
}

export interface ReceiptStatRow {
  id: string;
  number?: string;
  receipt_date: string;
  amount: number | string;
  mode: string;
  customer_name?: string | null;
  customer_mobile?: string | null;
  customer?: { name?: string | null; mobile?: string | null } | null;
  reference?: string | null;
  income_category?: string | null;
  notes?: string | null;
}

export interface MoneyModeStats {
  total: number;
  bankUpi: number;
  cash: number;
  count: number;
}

export function computeReceiptsSummaryAndList<T extends ReceiptStatRow>(
  receipts: T[],
  filter: DateFilterState,
  modeFilter: string,
  searchQuery: string,
  now: Date = new Date()
): {
  dateFiltered: T[];
  filtered: T[];
  stats: MoneyModeStats;
} {
  const dateFiltered = receipts.filter((r) => matchesDateFilter(r.receipt_date, filter, now));

  let total = new Decimal(0);
  let bankUpi = new Decimal(0);
  let cash = new Decimal(0);

  for (const r of dateFiltered) {
    const amt = dec(r.amount);
    total = total.plus(amt);
    if ((r.mode || '').toUpperCase() === 'CASH') {
      cash = cash.plus(amt);
    } else {
      bankUpi = bankUpi.plus(amt);
    }
  }

  const normalizedMode = (modeFilter || 'ALL').toUpperCase();
  const q = searchQuery.trim().toLowerCase();

  const filtered = dateFiltered.filter((r) => {
    const modeUpper = (r.mode || '').toUpperCase();
    if (normalizedMode === 'CASH' && modeUpper !== 'CASH') {
      return false;
    }
    if (
      normalizedMode === 'BANK_UPI' &&
      !['BANK', 'UPI', 'CARD', 'CHEQUE'].includes(modeUpper)
    ) {
      return false;
    }
    if (
      normalizedMode !== 'ALL' &&
      normalizedMode !== 'BANK_UPI' &&
      normalizedMode !== 'CASH' &&
      modeUpper !== normalizedMode
    ) {
      return false;
    }
    if (!q) return true;
    const haystack = [
      r.number,
      r.customer_name || r.customer?.name,
      r.customer_mobile || r.customer?.mobile,
      r.reference,
      r.income_category,
      r.notes,
      r.mode,
    ]
      .filter(Boolean)
      .join(' ')
      .toLowerCase();
    return haystack.includes(q);
  });

  return {
    dateFiltered,
    filtered,
    stats: {
      total: total.toDecimalPlaces(2).toNumber(),
      bankUpi: bankUpi.toDecimalPlaces(2).toNumber(),
      cash: cash.toDecimalPlaces(2).toNumber(),
      count: dateFiltered.length,
    },
  };
}

export interface VendorBillFilterRow {
  id: string;
  vendor_id: string;
  vendor_name?: string;
  vendors?: { name?: string; mobile?: string | null; city?: string | null } | null;
  bill_date: string;
  due_date?: string | null;
  amount: number | string;
  paid_amount: number | string;
  status: string;
}

export interface PaymentFilterRow {
  id: string;
  vendor_id: string;
  vendor_name?: string;
  vendors?: { name?: string; mobile?: string | null; city?: string | null } | null;
  payment_date: string;
  amount: number | string;
  unallocated_amount?: number | string;
  mode: string;
}

export interface VendorOutstandingFilterRow {
  id: string;
  name: string;
  mobile: string | null;
  city?: string | null;
  outstanding_balance: number;
  total_paid: number;
  advance_balance: number;
  unpaid_bills_count: number;
}

export function computePaymentsSummaryAndLists<
  TBill extends VendorBillFilterRow,
  TPay extends PaymentFilterRow,
  TOut extends VendorOutstandingFilterRow,
>(
  vendorBills: TBill[],
  payments: TPay[],
  vendorOutstandingList: TOut[],
  filter: DateFilterState,
  now: Date = new Date()
): {
  dateFilteredBills: TBill[];
  dateFilteredPayments: TPay[];
  stats: {
    totalPayable: number;
    totalPaidOut: number;
    totalAdvance: number;
  };
  vendorOutstanding: TOut[];
} {
  if (filter.preset === 'ALL') {
    let totalPayable = new Decimal(0);
    let totalPaidOut = new Decimal(0);
    let totalAdvance = new Decimal(0);
    for (const v of vendorOutstandingList) {
      totalPayable = totalPayable.plus(dec(v.outstanding_balance));
      totalPaidOut = totalPaidOut.plus(dec(v.total_paid));
      totalAdvance = totalAdvance.plus(dec(v.advance_balance));
    }
    return {
      dateFilteredBills: vendorBills,
      dateFilteredPayments: payments,
      stats: {
        totalPayable: totalPayable.toDecimalPlaces(2).toNumber(),
        totalPaidOut: totalPaidOut.toDecimalPlaces(2).toNumber(),
        totalAdvance: totalAdvance.toDecimalPlaces(2).toNumber(),
      },
      vendorOutstanding: vendorOutstandingList,
    };
  }

  const dateFilteredBills = vendorBills.filter((b) =>
    matchesDateFilter(b.bill_date, filter, now)
  );
  const dateFilteredPayments = payments.filter((p) =>
    matchesDateFilter(p.payment_date, filter, now)
  );

  const vendorMeta = new Map<string, TOut>();
  for (const v of vendorOutstandingList) {
    vendorMeta.set(v.id, v);
  }

  const byVendor = new Map<
    string,
    {
      id: string;
      name: string;
      mobile: string | null;
      city: string | null;
      outstanding_balance: Decimal;
      total_paid: Decimal;
      advance_balance: Decimal;
      unpaid_bills_count: number;
    }
  >();

  let totalPayable = new Decimal(0);
  for (const b of dateFilteredBills) {
    if ((b.status || '').toUpperCase() === 'CANCELLED') continue;
    const balance = Decimal.max(0, dec(b.amount).minus(dec(b.paid_amount)));
    totalPayable = totalPayable.plus(balance);

    if (balance.gt(0)) {
      const meta = vendorMeta.get(b.vendor_id);
      const existing = byVendor.get(b.vendor_id) || {
        id: b.vendor_id,
        name: b.vendor_name || b.vendors?.name || meta?.name || 'Vendor',
        mobile: b.vendors?.mobile ?? meta?.mobile ?? null,
        city: b.vendors?.city ?? meta?.city ?? null,
        outstanding_balance: new Decimal(0),
        total_paid: new Decimal(0),
        advance_balance: new Decimal(0),
        unpaid_bills_count: 0,
      };
      existing.outstanding_balance = existing.outstanding_balance.plus(balance);
      existing.unpaid_bills_count += 1;
      byVendor.set(b.vendor_id, existing);
    }
  }

  let totalPaidOut = new Decimal(0);
  let totalAdvance = new Decimal(0);
  for (const p of dateFilteredPayments) {
    const paid = dec(p.amount);
    const adv = Decimal.max(0, dec(p.unallocated_amount));
    totalPaidOut = totalPaidOut.plus(paid);
    totalAdvance = totalAdvance.plus(adv);

    const meta = vendorMeta.get(p.vendor_id);
    if (adv.gt(0) || byVendor.has(p.vendor_id)) {
      const existing = byVendor.get(p.vendor_id) || {
        id: p.vendor_id,
        name: p.vendor_name || p.vendors?.name || meta?.name || 'Vendor',
        mobile: p.vendors?.mobile ?? meta?.mobile ?? null,
        city: bCityOrNull(p, meta),
        outstanding_balance: new Decimal(0),
        total_paid: new Decimal(0),
        advance_balance: new Decimal(0),
        unpaid_bills_count: 0,
      };
      existing.total_paid = existing.total_paid.plus(paid);
      existing.advance_balance = existing.advance_balance.plus(adv);
      byVendor.set(p.vendor_id, existing);
    }
  }

  const vendorOutstanding: TOut[] = Array.from(byVendor.values()).map((entry) => ({
    ...(vendorMeta.get(entry.id) || ({} as TOut)),
    id: entry.id,
    name: entry.name,
    mobile: entry.mobile,
    city: entry.city,
    outstanding_balance: entry.outstanding_balance.toDecimalPlaces(2).toNumber(),
    total_paid: entry.total_paid.toDecimalPlaces(2).toNumber(),
    advance_balance: entry.advance_balance.toDecimalPlaces(2).toNumber(),
    unpaid_bills_count: entry.unpaid_bills_count,
  }));

  vendorOutstanding.sort((a, b) => b.outstanding_balance - a.outstanding_balance);

  return {
    dateFilteredBills,
    dateFilteredPayments,
    stats: {
      totalPayable: totalPayable.toDecimalPlaces(2).toNumber(),
      totalPaidOut: totalPaidOut.toDecimalPlaces(2).toNumber(),
      totalAdvance: totalAdvance.toDecimalPlaces(2).toNumber(),
    },
    vendorOutstanding,
  };
}

function bCityOrNull(p: PaymentFilterRow, meta?: VendorOutstandingFilterRow): string | null {
  return p.vendors?.city ?? meta?.city ?? null;
}

export interface ExpenseFilterRow {
  id: string;
  expense_date: string;
  amount: number | string;
  mode: string;
  description?: string | null;
  payee?: string | null;
  category_name?: string | null;
  notes?: string | null;
  expense_categories?: { name?: string | null } | null;
}

export function computeExpensesSummaryAndList<T extends ExpenseFilterRow>(
  expenses: T[],
  filter: DateFilterState,
  modeFilter: string,
  searchQuery: string,
  now: Date = new Date()
): {
  dateFiltered: T[];
  filtered: T[];
  stats: MoneyModeStats;
} {
  const dateFiltered = expenses.filter((e) => matchesDateFilter(e.expense_date, filter, now));

  let total = new Decimal(0);
  let bankUpi = new Decimal(0);
  let cash = new Decimal(0);

  for (const e of dateFiltered) {
    const amt = dec(e.amount);
    total = total.plus(amt);
    if ((e.mode || '').toUpperCase() === 'CASH') {
      cash = cash.plus(amt);
    } else {
      bankUpi = bankUpi.plus(amt);
    }
  }

  const normalizedMode = (modeFilter || 'ALL').toUpperCase();
  const q = searchQuery.trim().toLowerCase();

  const filtered = dateFiltered.filter((e) => {
    const modeUpper = (e.mode || '').toUpperCase();
    if (normalizedMode === 'CASH' && modeUpper !== 'CASH') {
      return false;
    }
    if (
      normalizedMode === 'BANK_UPI' &&
      !['BANK', 'UPI', 'CARD', 'CHEQUE'].includes(modeUpper)
    ) {
      return false;
    }
    if (
      normalizedMode !== 'ALL' &&
      normalizedMode !== 'BANK_UPI' &&
      normalizedMode !== 'CASH' &&
      modeUpper !== normalizedMode
    ) {
      return false;
    }
    if (!q) return true;
    const catName = e.category_name || e.expense_categories?.name || '';
    const haystack = [e.description, e.payee, catName, e.notes, e.mode]
      .filter(Boolean)
      .join(' ')
      .toLowerCase();
    return haystack.includes(q);
  });

  return {
    dateFiltered,
    filtered,
    stats: {
      total: total.toDecimalPlaces(2).toNumber(),
      bankUpi: bankUpi.toDecimalPlaces(2).toNumber(),
      cash: cash.toDecimalPlaces(2).toNumber(),
      count: dateFiltered.length,
    },
  };
}

export interface LoanRepaymentRow {
  id: string;
  repayment_date: string;
  principal: number | string;
  interest: number | string;
  mode: string;
  notes?: string | null;
}

export interface LoanItemRow {
  loan_id: string;
  lender_name: string;
  loan_date: string;
  taken_amount: number | string;
  principal_repaid: number | string;
  interest_paid: number | string;
  outstanding: number | string;
  repayments?: LoanRepaymentRow[];
}

export interface LoansSummary {
  total_taken: number;
  total_principal_repaid: number;
  total_outstanding: number;
  total_interest_paid: number;
}

export function computeLoansSummaryAndList<T extends LoanItemRow>(
  loansData: { summary: LoansSummary; loans: T[] },
  filter: DateFilterState,
  now: Date = new Date()
): { summary: LoansSummary; loans: T[] } {
  if (filter.preset === 'ALL') {
    return loansData;
  }

  let totalTaken = new Decimal(0);
  let totalRepaid = new Decimal(0);
  let totalInterest = new Decimal(0);
  let totalOutstanding = new Decimal(0);

  const filteredLoans: T[] = [];

  for (const loan of loansData.loans || []) {
    const loanInPeriod = matchesDateFilter(loan.loan_date, filter, now);
    const matchingRepayments = (loan.repayments || []).filter((rep) =>
      matchesDateFilter(rep.repayment_date, filter, now)
    );

    if (!loanInPeriod && matchingRepayments.length === 0) continue;

    if (loanInPeriod) {
      totalTaken = totalTaken.plus(dec(loan.taken_amount));
    }

    let loanPrincipalInPeriod = new Decimal(0);
    let loanInterestInPeriod = new Decimal(0);
    for (const rep of matchingRepayments) {
      loanPrincipalInPeriod = loanPrincipalInPeriod.plus(dec(rep.principal));
      loanInterestInPeriod = loanInterestInPeriod.plus(dec(rep.interest));
    }

    totalRepaid = totalRepaid.plus(loanPrincipalInPeriod);
    totalInterest = totalInterest.plus(loanInterestInPeriod);
    totalOutstanding = totalOutstanding.plus(Decimal.max(0, dec(loan.outstanding)));

    filteredLoans.push({
      ...loan,
      repayments: matchingRepayments,
    });
  }

  return {
    summary: {
      total_taken: totalTaken.toDecimalPlaces(2).toNumber(),
      total_principal_repaid: totalRepaid.toDecimalPlaces(2).toNumber(),
      total_outstanding: totalOutstanding.toDecimalPlaces(2).toNumber(),
      total_interest_paid: totalInterest.toDecimalPlaces(2).toNumber(),
    },
    loans: filteredLoans,
  };
}
