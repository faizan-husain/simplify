import React, { useState, useEffect } from 'react';
import { useSearchParams } from 'react-router-dom';
import { supabase } from '../lib/supabase';
import { getPageCache, invalidatePageCache, pageCacheKey, setPageCache } from '../lib/pageCache';
import { formatINR } from '../lib/money';
import { formatDate } from '../lib/dates';
import { getWhatsAppUrl } from '../lib/auth';
import { getErrorMessage, t } from '../i18n';
import { Button } from '../components/ui/Button';
import { Card } from '../components/ui/Card';
import { Tabs, TabsList, TabsTrigger } from '../components/ui/Tabs';
import { SegmentedControl } from '../components/ui/SegmentedControl';
import { EmptyState } from '../components/ui/EmptyState';
import { Skeleton } from '../components/ui/Skeleton';
import { useToast } from '../components/ui/Toast';
import { useAuth } from '../context/AuthContext';
import { useOnSync } from '../hooks/useRealtimeSync';
import { ReceivePaymentSheet } from '../components/receipts/ReceivePaymentSheet';
import { ReceiptDetailModal } from '../components/receipts/ReceiptDetailModal';
import { OtherIncomeModal } from '../components/receipts/OtherIncomeModal';
import { EditReceiptModal } from '../components/receipts/EditReceiptModal';
import { CustomerLedgerModal } from '../components/customers/CustomerLedgerModal';
import { RemindAllDrawer } from '../components/dues/RemindAllDrawer';
import { NewPaymentModal } from '../components/payments/NewPaymentModal';
import { NewVendorBillSheet, VendorBillRecord } from '../components/payments/NewVendorBillSheet';
import { PayVendorSheet, EditableVendorPayment } from '../components/payments/PayVendorSheet';
import { VendorDetailModal } from '../components/payments/VendorDetailModal';
import { VendorPaymentDetailModal } from '../components/payments/VendorPaymentDetailModal';
import { AuditEntityType, EditedIndicatorButton, EditHistoryModal } from '../components/ui/EditLogsBadge';
import { Dialog } from '../components/ui/Dialog';
import { NewExpenseModal } from '../components/expenses/NewExpenseModal';
import { NewLoanModal } from '../components/loans/NewLoanModal';
import { RecordRepaymentModal } from '../components/loans/RecordRepaymentModal';
import { BankLedgerTab } from '../components/banks/BankLedgerTab';
import { ConfirmDialog } from '../components/ui/ConfirmDialog';
import { TabBar, FilterChips, SearchField, DuesCard, BillRow, MoneyRow, Stat, StatGrid } from '../components/mobile';
import { DateFilterBar } from '../components/ui/DateFilterBar';
import {
  DEFAULT_DATE_FILTER,
  DateFilterState,
  applyDateFilterToParams,
  matchesDateFilter,
  parseDateFilterFromParams,
} from '../lib/dateFilter';
import {
  computeExpensesSummaryAndList,
  computeLoansSummaryAndList,
  computePaymentsSummaryAndLists,
  computeReceiptsSummaryAndList,
  filterDuesByDate,
} from '../lib/moneyFilters';
import {
  Plus,
  Search,
  Share2,
  Trash2,
  ChevronDown,
  ChevronRight,
  ArrowUpRight,
  Building,
  Banknote,
  Printer,
  FileText,
  Pencil,
  Calendar,
} from 'lucide-react';
import { Database } from '../types/supabase';

type Receipt = Database['public']['Tables']['receipts']['Row'] & {
  customer?: { name: string; mobile: string | null } | null;
  bank_name?: string | null;
  allocations?: Array<{
    amount: number;
    invoice_number?: string;
    bill_no?: string;
    invoice?: { number: string; party_name: string; party_mobile: string | null };
  }>;
};
type Payment = Database['public']['Tables']['payments']['Row'] & {
  vendors?: { id: string; name: string; mobile: string | null; city?: string | null };
  bank_accounts?: { bank_name: string; account_name: string | null; account_number?: string | null } | null;
};
type Expense = Database['public']['Tables']['expenses']['Row'] & {
  expense_categories?: { id: string; name: string };
};

type MoneyTab = 'dues' | 'receipts' | 'payments' | 'expenses' | 'loans' | 'bank';

interface DuesSummary {
  total_outstanding: number;
  total_overdue: number;
  total_bills_due: number;
  customer_count: number;
}

interface CustomerDueItem {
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
  invoices: Array<{
    id: string;
    number: string;
    invoice_date: string;
    due_date: string;
    total: number;
    paid_amount: number;
    balance: number;
    is_overdue: boolean;
    days_overdue: number;
  }>;
}

interface LoanSummaryData {
  summary: {
    total_taken: number;
    total_principal_repaid: number;
    total_outstanding: number;
    total_interest_paid: number;
  };
  loans: Array<{
    loan_id: string;
    lender_name: string;
    taken_amount: number;
    loan_date: string;
    interest_rate: number | null;
    notes: string | null;
    principal_repaid: number;
    interest_paid: number;
    outstanding: number;
    repayments?: Array<{
      id: string;
      repayment_date: string;
      principal: number;
      interest: number;
      mode: string;
      notes: string | null;
    }>;
  }>;
}

export const MoneyPage: React.FC = () => {
  const { business } = useAuth();
  const { showToast } = useToast();

  const [searchParams, setSearchParams] = useSearchParams();

  const [activeTab, setActiveTab] = useState<MoneyTab>(() => {
    const tabParam = searchParams.get('tab');
    if (tabParam === 'receipts' || tabParam === 'payments' || tabParam === 'expenses' || tabParam === 'loans' || tabParam === 'bank' || tabParam === 'dues') {
      return tabParam as MoneyTab;
    }
    return 'dues';
  });

  const [dateFilter, setDateFilter] = useState<DateFilterState>(() =>
    parseDateFilterFromParams(searchParams)
  );

  useEffect(() => {
    const tabParam = searchParams.get('tab');
    if (tabParam && (tabParam === 'receipts' || tabParam === 'payments' || tabParam === 'expenses' || tabParam === 'loans' || tabParam === 'bank' || tabParam === 'dues')) {
      setActiveTab(tabParam as MoneyTab);
    }
    setDateFilter(parseDateFilterFromParams(searchParams));
    const actionParam = searchParams.get('action');
    if (actionParam === 'new') {
      if (tabParam === 'receipts') setIsReceivePaymentOpen(true);
      else if (tabParam === 'payments') setIsNewPaymentOpen(true);
      else if (tabParam === 'expenses') setIsNewExpenseOpen(true);
    }
  }, [searchParams]);

  const handleTabChange = (newTab: MoneyTab) => {
    setActiveTab(newTab);
    const newParams = new URLSearchParams(searchParams);
    newParams.set('tab', newTab);
    setSearchParams(newParams, { replace: true });
  };

  const handleDateFilterChange = (next: DateFilterState) => {
    setDateFilter(next);
    const newParams = applyDateFilterToParams(new URLSearchParams(searchParams), next);
    setSearchParams(newParams, { replace: true });
  };

  // Modals & Sheets
  const [isReceivePaymentOpen, setIsReceivePaymentOpen] = useState(false);
  const [selectedReceiptDetailId, setSelectedReceiptDetailId] = useState<string | null>(null);
  const [isOtherIncomeOpen, setIsOtherIncomeOpen] = useState(false);
  const [isRemindAllOpen, setIsRemindAllOpen] = useState(false);
  const [ledgerCustomerId, setLedgerCustomerId] = useState<string | null>(null);

  const [isNewPaymentOpen, setIsNewPaymentOpen] = useState(false);
  const [selectedVendorDetailId, setSelectedVendorDetailId] = useState<string | null>(null);
  const [isNewVendorBillOpen, setIsNewVendorBillOpen] = useState(false);
  const [editingVendorBill, setEditingVendorBill] = useState<VendorBillRecord | null>(null);
  const [prefillBillVendorId, setPrefillBillVendorId] = useState<string | null>(null);
  const [isPayVendorOpen, setIsPayVendorOpen] = useState(false);
  const [editingApPayment, setEditingApPayment] = useState<EditableVendorPayment | null>(null);
  const [selectedVendorPaymentId, setSelectedVendorPaymentId] = useState<string | null>(null);
  const [auditLogsTarget, setAuditLogsTarget] = useState<{
    entityType: AuditEntityType;
    id: string;
    label: string;
  } | null>(null);
  const [payVendorPrefill, setPayVendorPrefill] = useState<{ id: string; name: string; mobile?: string | null } | null>(null);
  const [payBillIdPrefill, setPayBillIdPrefill] = useState<string | null>(null);
  const [payInitialMode, setPayInitialMode] = useState<'BILL_PAYMENT' | 'ADVANCE' | 'APPLY_ADVANCE'>('BILL_PAYMENT');
  const [paymentsSubView, setPaymentsSubView] = useState<'BILLS' | 'HISTORY' | 'OUTSTANDING'>('BILLS');
  const [billStatusFilter, setBillStatusFilter] = useState<'ALL' | 'UNPAID' | 'PARTIAL' | 'PAID' | 'OVERDUE' | 'CANCELLED'>('ALL');
  const initialPaymentsCache = getPageCache<{
    payments: Payment[];
    vendorBills: any[];
    vendorOutstandingList: any[];
  }>(pageCacheKey(business?.id, 'money_payments'));
  const [vendorBills, setVendorBills] = useState<any[]>(initialPaymentsCache?.vendorBills ?? []);
  const [vendorOutstandingList, setVendorOutstandingList] = useState<any[]>(
    initialPaymentsCache?.vendorOutstandingList ?? []
  );
  const [cancelBillTarget, setCancelBillTarget] = useState<any | null>(null);
  const [cancelBillReason, setCancelBillReason] = useState('');
  const [cancellingBill, setCancellingBill] = useState(false);

  const [isNewExpenseOpen, setIsNewExpenseOpen] = useState(false);

  const [isNewLoanOpen, setIsNewLoanOpen] = useState(false);
  const [repaymentLoan, setRepaymentLoan] = useState<{
    loan_id: string;
    lender_name: string;
    taken_amount: number;
    outstanding: number;
  } | null>(null);

  // Selected customer for pre-filling receive payment
  const [receivePrefillCustomer, setReceivePrefillCustomer] = useState<{
    id: string;
    name: string;
    mobile?: string | null;
  } | undefined>(undefined);

  // Dues state
  const [duesFilter, setDuesFilter] = useState<'ALL' | 'OVERDUE' | 'REGULAR' | 'WALK_IN'>('ALL');
  const initialDuesCache = getPageCache<{ summary: DuesSummary; customers: CustomerDueItem[] }>(
    pageCacheKey(business?.id, 'money_dues', duesFilter)
  );
  const [duesSummary, setDuesSummary] = useState<DuesSummary>(
    initialDuesCache?.summary ?? {
      total_outstanding: 0,
      total_overdue: 0,
      total_bills_due: 0,
      customer_count: 0,
    }
  );
  const [customerDues, setCustomerDues] = useState<CustomerDueItem[]>(initialDuesCache?.customers ?? []);
  const [duesSearch, setDuesSearch] = useState('');
  const [loadingDues, setLoadingDues] = useState(!initialDuesCache);
  const [expandedCustomers, setExpandedCustomers] = useState<{ [id: string]: boolean }>({});

  // Receipts state
  const initialReceiptsCache = getPageCache<Receipt[]>(pageCacheKey(business?.id, 'money_receipts'));
  const [receipts, setReceipts] = useState<Receipt[]>(initialReceiptsCache ?? []);
  const [receiptsSearch, setReceiptsSearch] = useState('');
  const [loadingReceipts, setLoadingReceipts] = useState(!initialReceiptsCache);
  const [deletingReceiptId, setDeletingReceiptId] = useState<string | null>(null);
  const [isDeleteConfirmOpen, setIsDeleteConfirmOpen] = useState(false);
  const [deleting, setDeleting] = useState(false);
  const [receiptToEdit, setReceiptToEdit] = useState<Receipt | null>(null);

  // Edit & Delete modal states for Payments, Expenses, and Loans
  const [paymentToEdit, setPaymentToEdit] = useState<any | null>(null);
  const [paymentToDelete, setPaymentToDelete] = useState<any | null>(null);
  const [deletingPayment, setDeletingPayment] = useState(false);

  const [expenseToEdit, setExpenseToEdit] = useState<any | null>(null);
  const [expenseToDelete, setExpenseToDelete] = useState<any | null>(null);
  const [deletingExpense, setDeletingExpense] = useState(false);

  const [loanToEdit, setLoanToEdit] = useState<any | null>(null);
  const [loanToDelete, setLoanToDelete] = useState<any | null>(null);
  const [deletingLoan, setDeletingLoan] = useState(false);

  const [repaymentToDelete, setRepaymentToDelete] = useState<any | null>(null);
  const [deletingRepayment, setDeletingRepayment] = useState(false);

  // Payments state
  const [payments, setPayments] = useState<Payment[]>(initialPaymentsCache?.payments ?? []);
  const [paymentsSearch, setPaymentsSearch] = useState('');
  const [loadingPayments, setLoadingPayments] = useState(!initialPaymentsCache);

  // Expenses state
  const initialExpensesCache = getPageCache<Expense[]>(pageCacheKey(business?.id, 'money_expenses'));
  const [expenses, setExpenses] = useState<Expense[]>(initialExpensesCache ?? []);
  const [expensesSearch, setExpensesSearch] = useState('');
  const [loadingExpenses, setLoadingExpenses] = useState(!initialExpensesCache);

  // Loans state
  const initialLoansCache = getPageCache<LoanSummaryData>(pageCacheKey(business?.id, 'money_loans'));
  const [loansData, setLoansData] = useState<LoanSummaryData | null>(initialLoansCache ?? null);
  const [loadingLoans, setLoadingLoans] = useState(!initialLoansCache);
  const [expandedLoans, setExpandedLoans] = useState<{ [id: string]: boolean }>({});

  // Mode filter for Receipts, Payments, Expenses (All vs Bank/UPI vs Cash)
  const [modeFilter, setModeFilter] = useState<'ALL' | 'BANK_UPI' | 'CASH'>('ALL');

  // Computed Dues, Bank vs Cash statistics, Expenses & Loans (scoped accurately by DateFilterBar)
  const filteredDuesResult = React.useMemo(
    () => filterDuesByDate(customerDues, duesSummary, dateFilter),
    [customerDues, duesSummary, dateFilter]
  );
  const effectiveDuesSummary = filteredDuesResult.summary;
  const filteredCustomerDues = filteredDuesResult.customers;

  const dateFilteredReceipts = React.useMemo(
    () => receipts.filter((r) => matchesDateFilter(r.receipt_date, dateFilter)),
    [receipts, dateFilter]
  );

  const receiptStats = React.useMemo(
    () => computeReceiptsSummaryAndList(receipts, dateFilter, 'ALL', '').stats,
    [receipts, dateFilter]
  );

  const expensesComputed = React.useMemo(
    () => computeExpensesSummaryAndList(expenses, dateFilter, modeFilter, expensesSearch),
    [expenses, dateFilter, modeFilter, expensesSearch]
  );
  const expenseStats = expensesComputed.stats;
  const filteredExpenses = expensesComputed.filtered;

  const loansComputed = React.useMemo(
    () => (loansData ? computeLoansSummaryAndList(loansData, dateFilter) : null),
    [loansData, dateFilter]
  );

  // Fetch dues
  const fetchDues = async (silent = false) => {
    const cacheKey = pageCacheKey(business?.id, 'money_dues', duesFilter);
    const cached = !duesSearch.trim()
      ? getPageCache<{ summary: DuesSummary; customers: CustomerDueItem[] }>(cacheKey)
      : undefined;
    if (cached) {
      setDuesSummary(cached.summary);
      setCustomerDues(cached.customers);
    }
    if (!silent && !cached) setLoadingDues(true);
    try {
      const { data, error } = await supabase.rpc('dues_list', {
        p_filter: duesFilter,
        p_search: duesSearch.trim() || null,
        p_limit: 1000,
        p_offset: 0,
      });

      if (error) throw error;
      const res = data as any;
      const nextSummary = res.summary || {
        total_outstanding: 0,
        total_overdue: 0,
        total_bills_due: 0,
        customer_count: 0,
      };
      const nextCustomers = res.customers || [];
      if (!duesSearch.trim()) {
        setPageCache(cacheKey, { summary: nextSummary, customers: nextCustomers });
      }
      setDuesSummary(nextSummary);
      setCustomerDues(nextCustomers);
    } catch (err: any) {
      showToast(getErrorMessage(err.message), 'error');
    } finally {
      setLoadingDues(false);
    }
  };

  // Fetch receipts with customer resolution & allocations
  const fetchReceipts = async (silent = false) => {
    const cacheKey = pageCacheKey(business?.id, 'money_receipts');
    const cached = !receiptsSearch.trim() ? getPageCache<Receipt[]>(cacheKey) : undefined;
    if (cached) {
      setReceipts(cached);
    }
    if (!silent && !cached) setLoadingReceipts(true);
    try {
      // 1. Try receipts_list RPC with full customer resolution & allocations
      const { data, error } = await supabase.rpc('receipts_list', {
        p_search: receiptsSearch.trim() || null,
        p_mode: 'ALL',
        p_limit: 5000,
        p_offset: 0,
      });

      if (!error && Array.isArray(data)) {
        const next = data as Receipt[];
        if (!receiptsSearch.trim()) {
          setPageCache(cacheKey, next);
        }
        setReceipts(next);
      } else {
        // Fallback to table query
        let query = supabase
          .from('receipts')
          .select('*, customer:customers(name, mobile)')
          .is('deleted_at', null)
          .order('receipt_date', { ascending: false })
          .order('created_at', { ascending: false })
          .limit(5000);

        if (receiptsSearch.trim()) {
          query = query.or(
            `number.ilike.%${receiptsSearch.trim()}%,reference.ilike.%${receiptsSearch.trim()}%`
          );
        }

        const { data: fbData, error: fbErr } = await query;
        if (fbErr) throw fbErr;
        const nextFb = (fbData as Receipt[]) || [];
        if (!receiptsSearch.trim()) {
          setPageCache(cacheKey, nextFb);
        }
        setReceipts(nextFb);
      }
    } catch (err: any) {
      showToast(getErrorMessage(err.message), 'error');
    } finally {
      setLoadingReceipts(false);
    }
  };

  const getReceiptDisplayInfo = (r: Receipt) => {
    let name = 'Walk-in Customer';
    let mobile: string | null = null;
    const isOther = r.kind === 'OTHER_INCOME';

    if (isOther) {
      name = r.income_category || 'Other Income';
    } else if (r.customer?.name) {
      name = r.customer.name;
      mobile = r.customer.mobile || null;
    } else if (r.allocations && r.allocations.length > 0) {
      const firstAlloc = r.allocations[0];
      const invPartyName = firstAlloc.invoice?.party_name || (firstAlloc as any).party_name;
      const invPartyMobile = firstAlloc.invoice?.party_mobile || (firstAlloc as any).party_mobile;
      if (invPartyName) {
        name = invPartyName;
        mobile = invPartyMobile || null;
      }
    }

    const billNumbers: string[] = [];
    if (r.allocations && r.allocations.length > 0) {
      for (const a of r.allocations) {
        const invNum = a.invoice?.number || a.invoice_number || a.bill_no;
        if (invNum) {
          billNumbers.push(invNum);
        }
      }
    }

    let billsText: string | null = null;
    if (billNumbers.length === 1) {
      billsText = `Bill #${billNumbers[0]}`;
    } else if (billNumbers.length > 1) {
      billsText = `${billNumbers.length} Bills (#${billNumbers.join(', #')})`;
    }

    return { name, mobile, isOther, billsText, billNumbers };
  };

  const filteredReceipts = React.useMemo(() => {
    return dateFilteredReceipts.filter((r) => {
      // Mode filter
      if (modeFilter === 'CASH' && r.mode !== 'CASH') return false;
      if (modeFilter === 'BANK_UPI' && !['BANK', 'UPI', 'CARD', 'CHEQUE'].includes(r.mode)) return false;

      // Real-time search filter across Customer Name, Phone, Receipt #, Reference, Bills, Category, Notes
      if (receiptsSearch.trim()) {
        const term = receiptsSearch.toLowerCase().trim();
        const info = getReceiptDisplayInfo(r);
        const nameMatch = info.name.toLowerCase().includes(term);
        const mobileMatch = (info.mobile || '').toLowerCase().includes(term);
        const numMatch = (r.number || '').toLowerCase().includes(term);
        const refMatch = (r.reference || '').toLowerCase().includes(term);
        const notesMatch = (r.notes || '').toLowerCase().includes(term);
        const billsMatch = (info.billsText || '').toLowerCase().includes(term);
        const bankMatch = (r.bank_name || '').toLowerCase().includes(term);

        if (!nameMatch && !mobileMatch && !numMatch && !refMatch && !notesMatch && !billsMatch && !bankMatch) {
          return false;
        }
      }
      return true;
    });
  }, [dateFilteredReceipts, modeFilter, receiptsSearch]);

  // Fetch payments, vendor bills & vendor outstanding summary
  const fetchPayments = async (silent = false) => {
    const cacheKey = pageCacheKey(business?.id, 'money_payments');
    const cached = getPageCache<{
      payments: Payment[];
      vendorBills: any[];
      vendorOutstandingList: any[];
    }>(cacheKey);
    if (cached) {
      setPayments(cached.payments);
      setVendorBills(cached.vendorBills);
      setVendorOutstandingList(cached.vendorOutstandingList);
    }
    if (!silent && !cached) setLoadingPayments(true);
    try {
      const payQuery = supabase
        .from('payments')
        .select('*, vendors(id, name, mobile, city), bank_accounts(bank_name, account_name, account_number)')
        .is('deleted_at', null)
        .order('payment_date', { ascending: false })
        .order('created_at', { ascending: false })
        .limit(5000);

      const [
        { data: payData, error: payErr },
        { data: billData, error: billErr },
        { data: outData, error: outErr },
      ] = await Promise.all([
        payQuery,
        supabase
          .from('vendor_bills')
          .select('*, vendors(id, name, mobile, city), vendor_bill_items(id, description, quantity, rate, amount)')
          .is('deleted_at', null)
          .order('bill_date', { ascending: false })
          .order('created_at', { ascending: false })
          .limit(5000),
        supabase.rpc('vendor_outstanding_summary'),
      ]);

      if (payErr) throw payErr;
      if (billErr) throw billErr;
      if (outErr) throw outErr;

      const nextPayments = (payData as any) || [];
      const nextVendorBills = (billData as any) || [];
      const nextOutstanding = Array.isArray(outData) ? (outData as any[]) : [];
      setPageCache(cacheKey, {
        payments: nextPayments,
        vendorBills: nextVendorBills,
        vendorOutstandingList: nextOutstanding,
      });
      setPayments(nextPayments);
      setVendorBills(nextVendorBills);
      setVendorOutstandingList(nextOutstanding);
    } catch (err: any) {
      showToast(getErrorMessage(err.message), 'error');
    } finally {
      setLoadingPayments(false);
    }
  };

  const handleConfirmCancelVendorBill = async () => {
    if (!cancelBillTarget) return;
    if (!cancelBillReason.trim()) {
      showToast('Cancellation reason is required.', 'error');
      return;
    }
    setCancellingBill(true);
    try {
      const { data, error } = await supabase.rpc('cancel_vendor_bill', {
        id: cancelBillTarget.id,
        reason: cancelBillReason.trim(),
      });
      if (error) throw error;
      const released = Number((data as any)?.released_advance_amount || 0);
      showToast(
        released > 0
          ? `Bill cancelled. ${formatINR(released)} moved to Vendor Advance.`
          : 'Vendor bill cancelled.',
        'success'
      );
      if (business?.id) invalidatePageCache(`${business.id}:`);
      setCancelBillTarget(null);
      setCancelBillReason('');
      fetchPayments();
    } catch (err: any) {
      showToast(getErrorMessage(err.message || err.code), 'error');
    } finally {
      setCancellingBill(false);
    }
  };

  // Fetch expenses
  const fetchExpenses = async (silent = false) => {
    const cacheKey = pageCacheKey(business?.id, 'money_expenses');
    const cached = !expensesSearch.trim() ? getPageCache<Expense[]>(cacheKey) : undefined;
    if (cached) {
      setExpenses(cached);
    }
    if (!silent && !cached) setLoadingExpenses(true);
    try {
      let query = supabase
        .from('expenses')
        .select('*, expense_categories(id, name)')
        .is('deleted_at', null)
        .order('expense_date', { ascending: false })
        .order('created_at', { ascending: false })
        .limit(5000);

      if (expensesSearch.trim()) {
        query = query.ilike('description', `%${expensesSearch.trim()}%`);
      }

      const { data, error } = await query;
      if (error) throw error;
      const next = (data as any) || [];
      if (!expensesSearch.trim()) {
        setPageCache(cacheKey, next);
      }
      setExpenses(next);
    } catch (err: any) {
      showToast(getErrorMessage(err.message), 'error');
    } finally {
      setLoadingExpenses(false);
    }
  };

  // Fetch loans
  const fetchLoans = async (silent = false) => {
    const cacheKey = pageCacheKey(business?.id, 'money_loans');
    const cached = getPageCache<LoanSummaryData>(cacheKey);
    if (cached) {
      setLoansData(cached);
    }
    if (!silent && !cached) setLoadingLoans(true);
    try {
      const { data, error } = await supabase.rpc('loans_summary');
      if (error) throw error;
      const next = data as any;
      setPageCache(cacheKey, next);
      setLoansData(next);
    } catch (err: any) {
      showToast(getErrorMessage(err.message), 'error');
    } finally {
      setLoadingLoans(false);
    }
  };

  useEffect(() => {
    if (activeTab === 'dues') fetchDues(Boolean(getPageCache(pageCacheKey(business?.id, 'money_dues', duesFilter))));
    else if (activeTab === 'receipts') fetchReceipts(Boolean(getPageCache(pageCacheKey(business?.id, 'money_receipts'))));
    else if (activeTab === 'payments') fetchPayments(Boolean(getPageCache(pageCacheKey(business?.id, 'money_payments'))));
    else if (activeTab === 'expenses') fetchExpenses(Boolean(getPageCache(pageCacheKey(business?.id, 'money_expenses'))));
    else if (activeTab === 'loans') fetchLoans(Boolean(getPageCache(pageCacheKey(business?.id, 'money_loans'))));
  }, [activeTab, duesFilter, business?.id]);

  // Enterprise Multi-Device Realtime sync: silently refresh active financial tab without skeleton flash or stale closures
  useOnSync(() => {
    if (activeTab === 'dues') fetchDues(true);
    else if (activeTab === 'receipts') fetchReceipts(true);
    else if (activeTab === 'payments') fetchPayments(true);
    else if (activeTab === 'expenses') fetchExpenses(true);
    else if (activeTab === 'loans') fetchLoans(true);
  });

  const toggleCustomerExpand = (customerId: string) => {
    setExpandedCustomers((prev) => ({
      ...prev,
      [customerId]: !prev[customerId],
    }));
  };

  const toggleLoanExpand = (loanId: string) => {
    setExpandedLoans((prev) => ({
      ...prev,
      [loanId]: !prev[loanId],
    }));
  };

  const handleRemindCustomer = (c: CustomerDueItem) => {
    if (!c.customer_mobile) {
      showToast('No mobile number available for this customer', 'error');
      return;
    }
    const upiNote = business?.upi_id ? ` Payment UPI: ${business.upi_id}.` : '';
    const message = `Namaste ${c.customer_name}, your outstanding with ${business?.name || 'SIMPLIFY'} is ${formatINR(c.total_due)} across ${c.bill_count} bills (oldest ${formatDate(c.oldest_bill_date)}).${upiNote} Thank you!`;
    const url = getWhatsAppUrl(c.customer_mobile, message);
    window.open(url, '_blank');
  };

  const handleOpenReceive = (customer?: { id: string; name: string; mobile?: string | null }) => {
    setReceivePrefillCustomer(customer);
    setIsReceivePaymentOpen(true);
  };

  const handleDeleteReceiptClick = (receiptId: string) => {
    setDeletingReceiptId(receiptId);
    setIsDeleteConfirmOpen(true);
  };

  const handleConfirmDeleteReceipt = async () => {
    if (!deletingReceiptId) return;
    setDeleting(true);
    try {
      const { error } = await supabase.rpc('delete_receipt', {
        id: deletingReceiptId,
      });

      if (error) throw error;

      showToast('Receipt deleted and linked bill balances reopened', 'info');
      if (business?.id) invalidatePageCache(`${business.id}:`);
      setIsDeleteConfirmOpen(false);
      setDeletingReceiptId(null);
      fetchReceipts();
      fetchDues();
    } catch (err: any) {
      showToast(getErrorMessage(err.message), 'error');
    } finally {
      setDeleting(false);
    }
  };

  const handleConfirmDeletePayment = async () => {
    if (!paymentToDelete) return;
    setDeletingPayment(true);
    try {
      const { error } = await supabase.rpc('soft_delete', {
        p_table: 'payments',
        p_id: paymentToDelete.id,
      });
      if (error) throw error;
      showToast('Payment deleted successfully', 'success');
      if (business?.id) invalidatePageCache(`${business.id}:`);
      setPaymentToDelete(null);
      fetchPayments();
    } catch (err: any) {
      showToast(getErrorMessage(err.message), 'error');
    } finally {
      setDeletingPayment(false);
    }
  };

  const handleConfirmDeleteExpense = async () => {
    if (!expenseToDelete) return;
    setDeletingExpense(true);
    try {
      const { error } = await supabase.rpc('soft_delete', {
        p_table: 'expenses',
        p_id: expenseToDelete.id,
      });
      if (error) throw error;
      showToast('Expense deleted successfully', 'success');
      if (business?.id) invalidatePageCache(`${business.id}:`);
      setExpenseToDelete(null);
      fetchExpenses();
    } catch (err: any) {
      showToast(getErrorMessage(err.message), 'error');
    } finally {
      setDeletingExpense(false);
    }
  };

  const handleConfirmDeleteLoan = async () => {
    if (!loanToDelete) return;
    setDeletingLoan(true);
    try {
      const { error } = await supabase.rpc('soft_delete', {
        p_table: 'loans',
        p_id: loanToDelete.loan_id || loanToDelete.id,
      });
      if (error) throw error;
      showToast('Loan deleted successfully', 'success');
      if (business?.id) invalidatePageCache(`${business.id}:`);
      setLoanToDelete(null);
      fetchLoans();
    } catch (err: any) {
      showToast(getErrorMessage(err.message), 'error');
    } finally {
      setDeletingLoan(false);
    }
  };

  const handleConfirmDeleteRepayment = async () => {
    if (!repaymentToDelete) return;
    setDeletingRepayment(true);
    try {
      const { error } = await supabase.rpc('delete_loan_repayment', {
        repayment_id: repaymentToDelete.id,
      });
      if (error) throw error;
      showToast('Repayment deleted and loan balance restored', 'success');
      if (business?.id) invalidatePageCache(`${business.id}:`);
      setRepaymentToDelete(null);
      fetchLoans();
    } catch (err: any) {
      showToast(getErrorMessage(err.message), 'error');
    } finally {
      setDeletingRepayment(false);
    }
  };

  return (
    <div className="max-w-6xl mx-auto space-y-4 pb-12">
      {/* Top Header */}
      <div className="flex flex-col sm:flex-row sm:items-center justify-between gap-3">
        <div>
          <h1 className="text-xl font-bold tracking-tight text-text">{t('nav.money')}</h1>
          <p className="text-xs text-text-muted mt-0.5">
            Track receivables, cash inflow, vendor payments, expenses & capital ledger
          </p>
        </div>

        {/* Tab specific top actions */}
        <div className="flex items-center gap-2">
          {activeTab === 'dues' || activeTab === 'receipts' ? (
            <>
              <button
                type="button"
                onClick={() => setIsOtherIncomeOpen(true)}
                className="h-9 px-3.5 rounded-xl border-0 bg-white hover:bg-slate-50 text-slate-700 hover:text-slate-900 text-xs font-semibold shadow-[0_2px_8px_rgba(0,0,0,0.04),0_1px_2px_rgba(0,0,0,0.02)] flex items-center gap-1.5 transition-all cursor-pointer"
              >
                <Plus className="w-3.5 h-3.5 text-slate-500" />
                <span>Other Income</span>
              </button>
              <button
                type="button"
                onClick={() => handleOpenReceive()}
                className="h-9 px-4 rounded-xl border-0 bg-slate-900 hover:bg-slate-800 text-white text-xs font-semibold shadow-xs flex items-center gap-1.5 transition-all cursor-pointer"
              >
                <Plus className="w-3.5 h-3.5" />
                <span>Receive Payment</span>
              </button>
            </>
          ) : activeTab === 'payments' ? (
            <>
              <button
                type="button"
                onClick={() => {
                  setEditingVendorBill(null);
                  setPrefillBillVendorId(null);
                  setIsNewVendorBillOpen(true);
                }}
                className="h-9 px-3.5 rounded-xl border-0 bg-white hover:bg-slate-50 text-slate-800 text-xs font-semibold shadow-[0_2px_8px_rgba(0,0,0,0.04)] flex items-center gap-1.5 transition-all cursor-pointer"
              >
                <Plus className="w-3.5 h-3.5 text-[#0F766E]" />
                <span>New Vendor Bill</span>
              </button>
              <button
                type="button"
                onClick={() => {
                  setPayVendorPrefill(null);
                  setPayBillIdPrefill(null);
                  setPayInitialMode('BILL_PAYMENT');
                  setIsPayVendorOpen(true);
                }}
                className="h-9 px-4 rounded-xl border-0 bg-slate-900 hover:bg-slate-800 text-white text-xs font-semibold shadow-xs flex items-center gap-1.5 transition-all cursor-pointer"
              >
                <ArrowUpRight className="w-3.5 h-3.5" />
                <span>Pay Vendor</span>
              </button>
            </>
          ) : activeTab === 'expenses' ? (
            <button
              type="button"
              onClick={() => setIsNewExpenseOpen(true)}
              className="h-9 px-4 rounded-xl border-0 bg-slate-900 hover:bg-slate-800 text-white text-xs font-semibold shadow-xs flex items-center gap-1.5 transition-all cursor-pointer"
            >
              <Plus className="w-3.5 h-3.5" />
              <span>New Expense</span>
            </button>
          ) : activeTab === 'loans' ? (
            <button
              type="button"
              onClick={() => setIsNewLoanOpen(true)}
              className="h-9 px-4 rounded-xl border-0 bg-slate-900 hover:bg-slate-800 text-white text-xs font-semibold shadow-xs flex items-center gap-1.5 transition-all cursor-pointer"
            >
              <Plus className="w-3.5 h-3.5" />
              <span>Record Loan Received</span>
            </button>
          ) : null}
        </div>
      </div>

      {/* Mobile TabBar (scrollable, sticky under header, 44px) */}
      <div className="md:hidden -mx-4 -mt-4 mb-4">
        <TabBar
          tabs={[
            { value: 'dues', label: 'Dues', count: effectiveDuesSummary.total_bills_due },
            { value: 'receipts', label: 'Receipts (IN)' },
            { value: 'payments', label: 'Payments (OUT)' },
            { value: 'bank', label: 'Cash & Bank' },
            { value: 'expenses', label: 'Expenses' },
            { value: 'loans', label: 'Loans' },
          ]}
          value={activeTab}
          onChange={(v) => handleTabChange(v as MoneyTab)}
          sticky
        />
      </div>

      {/* Desktop TabsList (unchanged desktop UI) */}
      <div className="hidden md:block">
        <Tabs value={activeTab} onValueChange={(v) => handleTabChange(v as MoneyTab)}>
          <TabsList className="w-full">
            <TabsTrigger value="dues" count={effectiveDuesSummary.total_bills_due}>
              Dues
            </TabsTrigger>
            <TabsTrigger value="receipts">
              Receipts (IN)
            </TabsTrigger>
            <TabsTrigger value="payments">
              Payments (OUT)
            </TabsTrigger>
            <TabsTrigger value="bank">
              Cash & Bank
            </TabsTrigger>
            <TabsTrigger value="expenses">
              Expenses
            </TabsTrigger>
            <TabsTrigger value="loans">
              Loans
            </TabsTrigger>
          </TabsList>
        </Tabs>
      </div>

      {/* Unified Date Filter Bar across all Money tabs */}
      <DateFilterBar value={dateFilter} onChange={handleDateFilterChange} />

      {/* TAB 1: DUES */}
      {activeTab === 'dues' && (
        <div className="space-y-4">
          {/* 4 Prominent Stat Cards: 2x2 grid on mobile, 4-across on desktop */}
          <StatGrid>
            <Stat
              label="Total Outstanding"
              value={formatINR(effectiveDuesSummary.total_outstanding)}
              variant={effectiveDuesSummary.total_outstanding > 0 ? 'danger' : 'default'}
            />
            <Stat
              label="Overdue Amount"
              value={formatINR(effectiveDuesSummary.total_overdue)}
              variant={effectiveDuesSummary.total_overdue > 0 ? 'danger' : 'default'}
            />
            <Stat
              label="Unpaid Bills"
              value={effectiveDuesSummary.total_bills_due}
            />
            <Stat
              label="Customers with Dues"
              value={effectiveDuesSummary.customer_count}
            />
          </StatGrid>

          {/* Mobile FilterChips & Single SearchField */}
          <div className="md:hidden space-y-2.5">
            <FilterChips
              value={duesFilter}
              onChange={(v) => setDuesFilter(v as any)}
              options={[
                { value: 'ALL', label: 'All Dues' },
                { value: 'OVERDUE', label: 'Overdue Only' },
                { value: 'REGULAR', label: 'Regular' },
                { value: 'WALK_IN', label: 'Walk-in' },
              ]}
            />
            <SearchField
              value={duesSearch}
              onChange={(val) => {
                setDuesSearch(val);
              }}
              placeholder="Search customer or bill..."
              rightAction={
                filteredCustomerDues.length > 0 ? (
                  <button
                    type="button"
                    onClick={() => setIsRemindAllOpen(true)}
                    className="h-[34px] px-3 rounded-lg bg-surface-2 text-text font-medium text-xs flex items-center gap-1.5 active:scale-[0.98] transition-all cursor-pointer whitespace-nowrap"
                  >
                    <Share2 className="w-3.5 h-3.5 text-emerald-600" />
                    <span>Remind All</span>
                  </button>
                ) : undefined
              }
            />
          </div>

          {/* Desktop Filter Segmented Control & Search & Remind All (unchanged) */}
          <div className="hidden md:flex flex-row items-center justify-between gap-3">
            <div className="overflow-x-auto pb-0.5">
              <SegmentedControl
                value={duesFilter}
                onChange={(v) => setDuesFilter(v as any)}
                options={[
                  { value: 'ALL', label: 'All Dues' },
                  { value: 'OVERDUE', label: 'Overdue Only' },
                  { value: 'REGULAR', label: 'Regular' },
                  { value: 'WALK_IN', label: 'Walk-in' },
                ]}
              />
            </div>

            <div className="flex items-center gap-2">
              <div className="relative w-72">
                <Search className="w-4 h-4 text-slate-400 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
                <input
                  type="text"
                  placeholder="Search customer / bill #..."
                  value={duesSearch}
                  onChange={(e) => setDuesSearch(e.target.value)}
                  onKeyDown={(e) => e.key === 'Enter' && fetchDues()}
                  className="w-full h-11 pl-9 pr-3 text-xs bg-white border-0 rounded-xl shadow-[0_2px_8px_rgba(0,0,0,0.04),0_1px_2px_rgba(0,0,0,0.02)] focus:ring-2 focus:ring-[#0F766E]/20 text-slate-800 placeholder:text-slate-400 font-medium focus:outline-none transition-all"
                />
              </div>

              {filteredCustomerDues.length > 0 && (
                <button
                  type="button"
                  onClick={() => setIsRemindAllOpen(true)}
                  className="h-11 px-4 rounded-xl border-0 bg-white hover:bg-slate-50 text-slate-700 hover:text-slate-900 font-medium text-xs flex items-center gap-1.5 shadow-[0_2px_8px_rgba(0,0,0,0.04),0_1px_2px_rgba(0,0,0,0.02)] transition-all shrink-0 cursor-pointer"
                >
                  <Share2 className="w-3.5 h-3.5 text-slate-500" />
                  <span>Remind All</span>
                </button>
              )}
            </div>
          </div>

          {/* Customer Dues List */}
          {loadingDues ? (
            <div className="space-y-3">
              {[1, 2, 3].map((i) => (
                <Skeleton key={i} className="h-20 w-full rounded-2xl" />
              ))}
            </div>
          ) : filteredCustomerDues.length === 0 ? (
            <div className="bg-white border-0 rounded-2xl p-8 text-center shadow-[0_2px_8px_rgba(0,0,0,0.04),0_1px_2px_rgba(0,0,0,0.02)]">
              <EmptyState message="No outstanding dues. All bills have been collected, or no customers match the current filter." />
            </div>
          ) : (
            <>
              {/* Mobile Card Anatomy (§5.2 DuesCard Reference Fix) */}
              <div className="md:hidden space-y-3">
                {filteredCustomerDues.map((c) => (
                  <DuesCard
                    key={c.customer_id}
                    customerName={c.customer_name}
                    totalDue={c.total_due}
                    mobile={c.customer_mobile}
                    customerType={c.customer_type}
                    billCount={c.bill_count}
                    oldestDate={c.oldest_bill_date}
                    maxDaysOverdue={c.max_days_overdue}
                    onRemindWhatsApp={c.customer_mobile ? () => handleRemindCustomer(c) : undefined}
                    onReceivePayment={() =>
                      handleOpenReceive({
                        id: c.customer_id,
                        name: c.customer_name,
                        mobile: c.customer_mobile,
                      })
                    }
                    onOpenLedger={() => setLedgerCustomerId(c.customer_id)}
                  />
                ))}
              </div>

              {/* Desktop Expandable Table Cards (unchanged desktop UI) */}
              <div className="hidden md:block space-y-3">
                {filteredCustomerDues.map((c) => {
                  const isExpanded = Boolean(expandedCustomers[c.customer_id]);
                  return (
                    <div
                      key={c.customer_id}
                      className="bg-white border-0 rounded-2xl overflow-hidden transition-all duration-200 shadow-[0_2px_8px_rgba(0,0,0,0.04),0_1px_2px_rgba(0,0,0,0.02)] hover:shadow-[0_4px_12px_rgba(0,0,0,0.06)]"
                    >
                      {/* Customer Row Header */}
                      <div className="p-3.5 sm:p-4 flex flex-col sm:flex-row sm:items-center justify-between gap-3">
                        <div className="flex items-center gap-2.5 flex-1 min-w-0">
                          <button
                            type="button"
                            onClick={() => toggleCustomerExpand(c.customer_id)}
                            className="w-7 h-7 flex items-center justify-center hover:bg-slate-100 rounded-lg text-slate-400 hover:text-slate-700 cursor-pointer shrink-0 transition-colors"
                          >
                            {isExpanded ? (
                              <ChevronDown className="w-4 h-4" />
                            ) : (
                              <ChevronRight className="w-4 h-4" />
                            )}
                          </button>

                          <div className="min-w-0 flex-1">
                            <div className="flex flex-wrap items-center gap-2">
                              <button
                                type="button"
                                onClick={() => setLedgerCustomerId(c.customer_id)}
                                className="font-bold text-slate-900 hover:text-[#0F766E] text-sm sm:text-base text-left flex items-center gap-1 group cursor-pointer truncate transition-colors"
                              >
                                <span className="truncate">{c.customer_name}</span>
                                <ArrowUpRight className="w-3.5 h-3.5 opacity-0 group-hover:opacity-100 transition-opacity text-[#0F766E] shrink-0" />
                              </button>
                              <span className="text-[11px] px-2.5 py-0.5 rounded-full bg-slate-100 border-0 text-slate-600 font-semibold tracking-wide uppercase shrink-0">
                                {c.customer_type}
                              </span>
                            </div>
                            <div className="text-xs text-slate-500 mt-0.5 truncate">
                              {c.customer_mobile || 'No mobile'} · {c.bill_count} unpaid bill
                              {c.bill_count > 1 ? 's' : ''} · Oldest: {formatDate(c.oldest_bill_date)}
                              {c.max_days_overdue > 0 && (
                                <span className="text-danger font-semibold ml-1.5">
                                  ({c.max_days_overdue}d overdue)
                                </span>
                              )}
                            </div>
                          </div>
                        </div>

                        {/* Right: Balance & Actions */}
                        <div className="flex items-center justify-between sm:justify-end gap-3 pl-8 sm:pl-0 shrink-0">
                          <div className="w-[125px] text-right shrink-0">
                            <div className="text-base sm:text-lg font-bold text-danger tabular-nums truncate">
                              {formatINR(c.total_due)}
                            </div>
                            {c.overdue_balance > 0 && (
                              <div className="text-[11.5px] text-danger font-medium tabular-nums truncate">
                                Overdue: {formatINR(c.overdue_balance)}
                              </div>
                            )}
                          </div>

                          <div className="w-[120px] shrink-0 flex items-center justify-end gap-1.5">
                            {c.customer_mobile && (
                              <button
                                type="button"
                                onClick={() => handleRemindCustomer(c)}
                                title="Send WhatsApp Reminder"
                                className="w-8 h-8 rounded-xl bg-emerald-50 hover:bg-emerald-100 text-emerald-600 hover:text-emerald-700 flex items-center justify-center transition-all cursor-pointer shadow-2xs hover:scale-105"
                              >
                                <Share2 className="w-4 h-4" />
                              </button>
                            )}

                            <Button
                              variant="primary"
                              size="sm"
                              onClick={() =>
                                handleOpenReceive({
                                  id: c.customer_id,
                                  name: c.customer_name,
                                  mobile: c.customer_mobile,
                                })
                              }
                              className="px-3.5 h-8 rounded-xl bg-slate-900 hover:bg-slate-800 text-white font-semibold text-xs shadow-xs transition-all cursor-pointer"
                            >
                              Receive
                            </Button>
                          </div>
                        </div>
                      </div>

                      {/* Expandable Unpaid Bills Table */}
                      {isExpanded && (
                        <div className="border-t border-slate-100 bg-slate-50/70 p-3.5">
                          <div className="border-0 rounded-xl overflow-hidden bg-white text-xs shadow-2xs">
                            <div className="bg-slate-50 grid grid-cols-12 p-2.5 font-semibold text-slate-500 border-b border-slate-100">
                              <div className="col-span-3">Bill #</div>
                              <div className="col-span-3">Date / Due</div>
                              <div className="col-span-2 text-right">Total</div>
                              <div className="col-span-2 text-right">Paid</div>
                              <div className="col-span-2 text-right">Balance</div>
                            </div>

                            <div className="divide-y divide-slate-100">
                              {c.invoices.map((inv) => (
                                <div key={inv.id} className="grid grid-cols-12 p-2.5 items-center hover:bg-slate-50/50 transition-colors">
                                  <div className="col-span-3 font-semibold text-slate-900">
                                    #{inv.number}
                                  </div>
                                  <div className="col-span-3 text-slate-500 text-[11px]">
                                    {formatDate(inv.invoice_date)}
                                    {inv.is_overdue && (
                                      <span className="text-danger font-bold ml-1">
                                        ({inv.days_overdue}d late)
                                      </span>
                                    )}
                                  </div>
                                  <div className="col-span-2 text-right text-slate-500 tabular-nums">
                                    {formatINR(inv.total)}
                                  </div>
                                  <div className="col-span-2 text-right text-emerald-600 font-medium tabular-nums">
                                    {formatINR(inv.paid_amount)}
                                  </div>
                                  <div className="col-span-2 text-right font-bold text-danger tabular-nums">
                                    {formatINR(inv.balance)}
                                  </div>
                                </div>
                              ))}
                            </div>
                          </div>
                        </div>
                      )}
                    </div>
                  );
                })}
              </div>
            </>
          )}
        </div>
      )}

      {/* TAB 2: RECEIPTS */}
      {activeTab === 'receipts' && (
        <div className="space-y-4">
          {/* Mobile StatGrid (md:hidden) */}
          <div className="md:hidden">
            <StatGrid>
              <Stat label="Total Income (IN)" value={`+${formatINR(receiptStats.total)}`} />
              <Stat label="Bank & UPI" value={`+${formatINR(receiptStats.bankUpi)}`} />
              <Stat label="Cash in Hand" value={`+${formatINR(receiptStats.cash)}`} />
              <Stat label="Total Receipts" value={String(receipts.length)} />
            </StatGrid>
          </div>

          {/* Desktop Summary Banner (hidden md:grid) */}
          <div className="hidden md:grid grid-cols-1 sm:grid-cols-3 gap-4">
            <div className="bg-white border-0 rounded-2xl p-5 flex flex-col justify-between min-h-[105px] shadow-[0_2px_8px_rgba(0,0,0,0.04),0_1px_2px_rgba(0,0,0,0.02)] hover:shadow-[0_4px_12px_rgba(0,0,0,0.06)] transition-all">
              <span className="text-[13px] font-medium text-[#64748B]">
                Total Income (IN)
              </span>
              <div className="text-[26px] font-bold text-emerald-600 tabular-nums mt-2 tracking-tight leading-tight">
                +{formatINR(receiptStats.total)}
              </div>
            </div>

            <div className="bg-white border-0 rounded-2xl p-5 flex flex-col justify-between min-h-[105px] shadow-[0_2px_8px_rgba(0,0,0,0.04),0_1px_2px_rgba(0,0,0,0.02)] hover:shadow-[0_4px_12px_rgba(0,0,0,0.06)] transition-all">
              <div className="flex items-center gap-1.5 text-[13px] font-medium text-[#64748B]">
                <Building className="w-3.5 h-3.5 text-blue-600" />
                <span>Bank & UPI (Online)</span>
              </div>
              <div className="text-[26px] font-bold text-[#0F172A] tabular-nums mt-2 tracking-tight leading-tight">
                +{formatINR(receiptStats.bankUpi)}
              </div>
            </div>

            <div className="bg-white border-0 rounded-2xl p-5 flex flex-col justify-between min-h-[105px] shadow-[0_2px_8px_rgba(0,0,0,0.04),0_1px_2px_rgba(0,0,0,0.02)] hover:shadow-[0_4px_12px_rgba(0,0,0,0.06)] transition-all">
              <div className="flex items-center gap-1.5 text-[13px] font-medium text-[#64748B]">
                <Banknote className="w-3.5 h-3.5 text-slate-500" />
                <span>Cash in Hand</span>
              </div>
              <div className="text-[26px] font-bold text-[#0F172A] tabular-nums mt-2 tracking-tight leading-tight">
                +{formatINR(receiptStats.cash)}
              </div>
            </div>
          </div>

          {/* Filter & Search Bar */}
          <div className="space-y-3 md:space-y-0 md:flex md:items-center md:justify-between md:gap-3">
            {/* Mobile Filter Chips */}
            <div className="md:hidden">
              <FilterChips
                options={[
                  { value: 'ALL', label: `All (${dateFilteredReceipts.length})` },
                  { value: 'BANK_UPI', label: 'Bank & UPI' },
                  { value: 'CASH', label: 'Cash Only' },
                ]}
                value={modeFilter}
                onChange={(v) => setModeFilter(v as any)}
              />
            </div>

            {/* Desktop Mode Filter Segmented Control */}
            <div className="hidden md:block overflow-x-auto pb-0.5">
              <SegmentedControl
                value={modeFilter}
                onChange={(v) => setModeFilter(v as any)}
                options={[
                  { value: 'ALL', label: `All Receipts (${dateFilteredReceipts.length})` },
                  { value: 'BANK_UPI', label: 'Bank & UPI' },
                  { value: 'CASH', label: 'Cash Only' },
                ]}
              />
            </div>

            {/* Mobile SearchField */}
            <div className="md:hidden">
              <SearchField
                placeholder="Search customer, mobile, receipt #..."
                value={receiptsSearch}
                onChange={(val) => setReceiptsSearch(val)}
              />
            </div>

            {/* Desktop Search */}
            <div className="hidden md:block relative flex-1 sm:w-80">
              <Search className="w-4 h-4 text-slate-400 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
              <input
                type="text"
                placeholder="Search customer, mobile, receipt #, bill #..."
                value={receiptsSearch}
                onChange={(e) => setReceiptsSearch(e.target.value)}
                onKeyDown={(e) => e.key === 'Enter' && fetchReceipts()}
                className="w-full h-11 pl-9 pr-3 text-xs bg-white border-0 rounded-xl shadow-[0_2px_8px_rgba(0,0,0,0.04),0_1px_2px_rgba(0,0,0,0.02)] focus:ring-2 focus:ring-[#0F766E]/20 text-slate-800 placeholder:text-slate-400 font-medium focus:outline-none transition-all"
              />
            </div>
          </div>

          {loadingReceipts ? (
            <div className="space-y-3">
              {[1, 2, 3].map((i) => (
                <Skeleton key={i} className="h-20 w-full rounded-2xl" />
              ))}
            </div>
          ) : filteredReceipts.length === 0 ? (
            <div className="bg-white border-0 rounded-2xl p-8 text-center shadow-[0_2px_8px_rgba(0,0,0,0.04),0_1px_2px_rgba(0,0,0,0.02)]">
              <EmptyState
                message={
                  receiptsSearch.trim()
                    ? `No receipts matching "${receiptsSearch}".`
                    : 'No receipts recorded. Customer payments and other income receipts will appear here.'
                }
              />
            </div>
          ) : (
            <>
              {/* Mobile Native MoneyRow Cards (md:hidden) */}
              <div className="md:hidden space-y-3">
                {filteredReceipts.map((r) => {
                  const info = getReceiptDisplayInfo(r);
                  const modeLabel = r.mode === 'BANK' ? 'Bank' : r.mode === 'UPI' ? 'UPI' : r.mode === 'CASH' ? 'Cash' : r.mode;
                  const refLabel = r.reference ? `Ref: ${r.reference}` : info.billsText ? info.billsText : `#${r.number}`;
                  return (
                    <MoneyRow
                      key={r.id}
                      title={info.name}
                      amount={r.amount}
                      isMoneyIn={true}
                      mode={modeLabel}
                      reference={refLabel}
                      date={r.receipt_date}
                      edited={Boolean((r as any).edit_count && (r as any).edit_count > 0)}
                      onEditedClick={() =>
                        setAuditLogsTarget({
                          entityType: 'RECEIPT',
                          id: r.id,
                          label: `Receipt #${r.number}`,
                        })
                      }
                      onClick={() => setSelectedReceiptDetailId(r.id)}
                    />
                  );
                })}
              </div>

              {/* Desktop Receipts List (hidden md:block) */}
              <div className="hidden md:block space-y-3">
                {filteredReceipts.map((r) => {
                  const info = getReceiptDisplayInfo(r);
                  return (
                    <div
                      key={r.id}
                      className="bg-white border-0 rounded-2xl p-3.5 sm:p-4 flex flex-col sm:flex-row sm:items-center justify-between gap-3 shadow-[0_2px_8px_rgba(0,0,0,0.04),0_1px_2px_rgba(0,0,0,0.02)] hover:shadow-[0_4px_12px_rgba(0,0,0,0.06)] transition-all"
                    >
                      {/* Left: Customer Avatar + Details */}
                      <div className="flex items-start gap-3 flex-1 min-w-0">
                        {/* Avatar */}
                        <div className="w-10 h-10 rounded-xl flex items-center justify-center font-bold text-xs shrink-0 select-none bg-teal-50 text-[#0F766E] border-0">
                          {info.isOther ? '₹' : (info.name.charAt(0).toUpperCase() || 'C')}
                        </div>

                        <div className="space-y-1 min-w-0 flex-1">
                          {/* Primary: Customer Name & Key Badges */}
                          <div className="flex flex-wrap items-center gap-2">
                            <span className="font-bold text-slate-900 text-sm sm:text-base tracking-tight truncate">
                              {info.name}
                            </span>

                            {info.mobile && (
                              <span className="text-[11px] font-semibold text-slate-600 bg-slate-100 px-2.5 py-0.5 rounded-full border-0">
                                {info.mobile}
                              </span>
                            )}

                            {/* Mode Badge */}
                            <span className="text-[11px] px-2.5 py-0.5 rounded-full font-semibold bg-slate-100 text-slate-700 border-0">
                              {r.mode === 'BANK'
                                ? 'Bank'
                                : r.mode === 'UPI'
                                  ? 'UPI'
                                  : r.mode === 'CASH'
                                    ? 'Cash'
                                    : r.mode}
                            </span>

                            {/* Bank Name */}
                            {r.bank_name && (
                              <span className="text-[11px] px-2.5 py-0.5 rounded-full font-semibold bg-slate-100 text-slate-600 border-0">
                                {r.bank_name}
                              </span>
                            )}

                            {/* Other Income Category */}
                            {r.kind === 'OTHER_INCOME' && (
                              <span className="text-[11px] px-2.5 py-0.5 rounded-full font-semibold bg-slate-100 text-slate-600 border-0">
                                {r.income_category || 'Other Income'}
                              </span>
                            )}
                          </div>

                          {/* Secondary: Receipt Number, Date, Linked Bills, Advance, Ref, Notes */}
                          <div className="text-xs text-slate-500 flex flex-wrap items-center gap-x-2.5 gap-y-1">
                            <span className="font-mono font-semibold text-slate-800 bg-slate-100 px-1.5 py-0.5 rounded text-[11px] border-0">
                              #{r.number}
                            </span>

                            <span>{formatDate(r.receipt_date)}</span>

                            <EditedIndicatorButton
                              editCount={(r as any).edit_count}
                              entityType="RECEIPT"
                              entityId={r.id}
                              recordLabel={`Receipt #${r.number}`}
                              onOpenLogs={() =>
                                setAuditLogsTarget({
                                  entityType: 'RECEIPT',
                                  id: r.id,
                                  label: `Receipt #${r.number}`,
                                })
                              }
                            />

                            {/* Linked Bills */}
                            {info.billsText && (
                              <span className="text-[#0F766E] font-medium bg-[#EAF2F1] px-2 py-0.5 rounded text-[11px] inline-flex items-center gap-1 border-0">
                                <FileText className="w-3 h-3" />
                                <span>{info.billsText}</span>
                              </span>
                            )}

                            {/* Advance Balance */}
                            {parseFloat(String(r.unallocated_amount || '0')) > 0 && (
                              <span className="text-[#0F766E] font-medium bg-[#EAF2F1] px-2 py-0.5 rounded text-[11px] border-0">
                                Advance: {formatINR(r.unallocated_amount)}
                              </span>
                            )}

                            {/* Reference */}
                            {r.reference && (
                              <span className="font-mono text-slate-500 font-medium">
                                Ref: {r.reference}
                              </span>
                            )}

                            {/* Notes */}
                            {r.notes && (
                              <span className="italic text-slate-500">
                                · "{r.notes}"
                              </span>
                            )}
                          </div>
                        </div>
                      </div>

                      {/* Right: Amount & Actions (Fixed column widths for clean vertical alignment) */}
                      <div className="flex items-center justify-between sm:justify-end gap-3 pt-2 sm:pt-0 border-t sm:border-t-0 border-slate-100 shrink-0">
                        <div className="w-[125px] text-right shrink-0">
                          <div className="text-[11px] font-medium text-slate-400">
                            Received
                          </div>
                          <div className="font-bold text-slate-900 text-base sm:text-lg leading-tight tabular-nums truncate">
                            +{formatINR(r.amount)}
                          </div>
                        </div>

                        <div className="w-[150px] shrink-0 flex items-center justify-end gap-1.5">
                          <button
                            type="button"
                            onClick={() => setReceiptToEdit(r)}
                            title="Edit Receipt Details"
                            className="w-8 h-8 rounded-xl bg-slate-100/90 hover:bg-[#EAF2F1] text-slate-700 hover:text-[#0F766E] flex items-center justify-center transition-all cursor-pointer shadow-2xs hover:scale-105"
                          >
                            <Pencil className="w-3.5 h-3.5" />
                          </button>

                          <button
                            type="button"
                            onClick={() => setSelectedReceiptDetailId(r.id)}
                            title="Print Receipt"
                            className="w-8 h-8 rounded-xl bg-slate-100/90 hover:bg-slate-200/90 text-slate-700 hover:text-slate-900 flex items-center justify-center transition-all cursor-pointer shadow-2xs hover:scale-105"
                          >
                            <Printer className="w-3.5 h-3.5" />
                          </button>

                          {info.mobile && (
                            <button
                              type="button"
                              onClick={() => {
                                const message = `Hello ${info.name}, payment receipt #${r.number} of ${formatINR(r.amount)} received on ${formatDate(r.receipt_date)} via ${r.mode}. Thank you! - ${business?.name || 'SIMPLIFY'}`;
                                const url = getWhatsAppUrl(info.mobile!, message);
                                window.open(url, '_blank');
                              }}
                              title="WhatsApp Receipt to Customer"
                              className="w-8 h-8 rounded-xl bg-emerald-50 hover:bg-emerald-100 text-emerald-600 hover:text-emerald-700 flex items-center justify-center transition-all cursor-pointer shadow-2xs hover:scale-105"
                            >
                              <Share2 className="w-3.5 h-3.5" />
                            </button>
                          )}

                          <button
                            type="button"
                            onClick={() => handleDeleteReceiptClick(r.id)}
                            title="Delete Receipt (Reverses Allocations)"
                            className="w-8 h-8 rounded-xl bg-rose-50 hover:bg-rose-100 text-rose-600 hover:text-rose-700 flex items-center justify-center transition-all cursor-pointer shadow-2xs hover:scale-105"
                          >
                            <Trash2 className="w-3.5 h-3.5" />
                          </button>
                        </div>
                      </div>
                    </div>
                  );
                })}
              </div>
            </>
          )}
        </div>
      )}

      {/* TAB 3: VENDOR BILLS, OUTSTANDING & PAYMENTS (OUT) */}
      {activeTab === 'payments' && (() => {
        const todayIso = new Date().toISOString().split('T')[0];
        const paymentsComputed = computePaymentsSummaryAndLists(
          vendorBills,
          payments,
          vendorOutstandingList,
          dateFilter
        );
        const { totalPayable, totalPaidOut, totalAdvance } = paymentsComputed.stats;
        const dateFilteredBills = paymentsComputed.dateFilteredBills;
        const dateFilteredPayments = paymentsComputed.dateFilteredPayments;
        const getDerivedBillStatus = (b: any) => {
          if (b.status === 'CANCELLED') return 'CANCELLED';
          if (Number(b.paid_amount) >= Number(b.amount)) return 'PAID';
          if (b.due_date && b.due_date < todayIso) return 'OVERDUE';
          if (Number(b.paid_amount) > 0) return 'PARTIAL';
          return 'UNPAID';
        };
        const filteredBills = dateFilteredBills.filter((b) => {
          const st = getDerivedBillStatus(b);
          if (billStatusFilter === 'UNPAID' && st !== 'UNPAID') return false;
          if (billStatusFilter === 'PARTIAL' && st !== 'PARTIAL') return false;
          if (billStatusFilter === 'OVERDUE' && st !== 'OVERDUE') return false;
          if (billStatusFilter === 'PAID' && st !== 'PAID') return false;
          if (billStatusFilter === 'CANCELLED' && st !== 'CANCELLED') return false;
          if (paymentsSearch.trim()) {
            const q = paymentsSearch.toLowerCase();
            const match =
              b.number?.toLowerCase().includes(q) ||
              b.vendor_invoice_no?.toLowerCase().includes(q) ||
              b.description?.toLowerCase().includes(q) ||
              b.vendors?.name?.toLowerCase().includes(q);
            if (!match) return false;
          }
          return true;
        });
        const vendorsWithPayableOrAdvance = paymentsComputed.vendorOutstanding.filter(
          (v) => Number(v.outstanding_balance || 0) > 0 || Number(v.advance_balance || 0) > 0
        );
        const filteredVendorsOut = vendorsWithPayableOrAdvance.filter((v) => {
          if (!paymentsSearch.trim()) return true;
          const q = paymentsSearch.toLowerCase();
          return (
            v.name?.toLowerCase().includes(q) ||
            v.mobile?.includes(q) ||
            v.city?.toLowerCase().includes(q)
          );
        });
        const filteredPaymentHistory = dateFilteredPayments.filter((p) => {
          if (modeFilter === 'CASH' && p.mode !== 'CASH') return false;
          if (modeFilter === 'BANK_UPI' && !['BANK', 'UPI', 'CARD', 'CHEQUE'].includes(p.mode)) return false;
          if (paymentsSearch.trim()) {
            const q = paymentsSearch.toLowerCase();
            return (
              p.description?.toLowerCase().includes(q) ||
              p.vendors?.name?.toLowerCase().includes(q) ||
              p.number?.toLowerCase().includes(q) ||
              p.reference?.toLowerCase().includes(q) ||
              (p.bank_accounts?.bank_name || p.bank_name || '').toLowerCase().includes(q) ||
              p.notes?.toLowerCase().includes(q)
            );
          }
          return true;
        });

        return (
        <div className="space-y-4">
          {/* Mobile StatGrid (md:hidden) */}
          <div className="md:hidden">
            <StatGrid>
              <Stat label="Payable Due" value={formatINR(totalPayable)} variant={totalPayable > 0 ? 'danger' : 'default'} />
              <Stat label="Paid Out" value={`-${formatINR(totalPaidOut)}`} />
              <Stat label="Unused Advance" value={formatINR(totalAdvance)} />
            </StatGrid>
          </div>

          {/* Desktop 3-Card Summary Banner matching existing tabs */}
          <div className="hidden md:grid grid-cols-1 sm:grid-cols-3 gap-4">
            <div className="bg-white border-0 rounded-2xl p-5 flex flex-col justify-between min-h-[105px] shadow-[0_2px_8px_rgba(0,0,0,0.04),0_1px_2px_rgba(0,0,0,0.02)]">
              <span className="text-[13px] font-medium text-[#64748B]">Payable Due</span>
              <div className={`text-[26px] font-bold tabular-nums mt-2 tracking-tight leading-tight ${totalPayable > 0 ? 'text-rose-600' : 'text-[#0F172A]'}`}>
                {formatINR(totalPayable)}
              </div>
            </div>

            <div className="bg-white border-0 rounded-2xl p-5 flex flex-col justify-between min-h-[105px] shadow-[0_2px_8px_rgba(0,0,0,0.04),0_1px_2px_rgba(0,0,0,0.02)]">
              <span className="text-[13px] font-medium text-[#64748B]">Paid Out (Cash &amp; Bank)</span>
              <div className="text-[26px] font-bold text-[#0F172A] tabular-nums mt-2 tracking-tight leading-tight">
                -{formatINR(totalPaidOut)}
              </div>
            </div>

            <div className="bg-white border-0 rounded-2xl p-5 flex flex-col justify-between min-h-[105px] shadow-[0_2px_8px_rgba(0,0,0,0.04),0_1px_2px_rgba(0,0,0,0.02)]">
              <span className="text-[13px] font-medium text-[#64748B]">Unused Advance</span>
              <div className="text-[26px] font-bold text-[#0F766E] tabular-nums mt-2 tracking-tight leading-tight">
                {formatINR(totalAdvance)}
              </div>
            </div>
          </div>

          {/* Sub-view Switcher & Search (no counts inside toggles) */}
          <div className="space-y-3">
            <div className="flex flex-col md:flex-row md:items-center justify-between gap-3">
              <SegmentedControl
                value={paymentsSubView}
                onChange={(v) => setPaymentsSubView(v as any)}
                options={[
                  { value: 'BILLS', label: 'Vendor Bills' },
                  { value: 'OUTSTANDING', label: 'Vendor Dues' },
                  { value: 'HISTORY', label: 'Payments' },
                ]}
              />

              <div className="flex-1 md:max-w-xs">
                <div className="md:hidden">
                  <SearchField
                    placeholder="Search vendor, bill #..."
                    value={paymentsSearch}
                    onChange={(val) => setPaymentsSearch(val)}
                  />
                </div>
                <div className="hidden md:block relative">
                  <Search className="w-4 h-4 text-slate-400 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
                  <input
                    type="text"
                    placeholder="Search vendor or bill..."
                    value={paymentsSearch}
                    onChange={(e) => setPaymentsSearch(e.target.value)}
                    className="w-full h-11 pl-9 pr-3 text-xs bg-white border-0 rounded-xl shadow-[0_2px_8px_rgba(0,0,0,0.04),0_1px_2px_rgba(0,0,0,0.02)] focus:ring-2 focus:ring-[#0F766E]/20 text-slate-800 placeholder:text-slate-400 font-medium focus:outline-none"
                  />
                </div>
              </div>
            </div>

            {paymentsSubView === 'BILLS' && (
              <div className="flex flex-col sm:flex-row sm:items-center justify-between gap-2">
                <div className="md:hidden">
                  <FilterChips
                    value={billStatusFilter}
                    onChange={(v) => setBillStatusFilter(v as any)}
                    options={[
                      { value: 'ALL', label: 'All' },
                      { value: 'UNPAID', label: 'Unpaid' },
                      { value: 'PARTIAL', label: 'Partial' },
                      { value: 'PAID', label: 'Paid' },
                      { value: 'OVERDUE', label: 'Overdue' },
                      { value: 'CANCELLED', label: 'Cancelled' },
                    ]}
                  />
                </div>
                <div className="hidden md:block overflow-x-auto pb-0.5">
                  <SegmentedControl
                    value={billStatusFilter}
                    onChange={(v) => setBillStatusFilter(v as any)}
                    options={[
                      { value: 'ALL', label: 'All' },
                      { value: 'UNPAID', label: 'Unpaid' },
                      { value: 'PARTIAL', label: 'Partial' },
                      { value: 'PAID', label: 'Paid' },
                      { value: 'OVERDUE', label: 'Overdue' },
                      { value: 'CANCELLED', label: 'Cancelled' },
                    ]}
                  />
                </div>
                <p className="text-xs text-text-muted">
                  {filteredBills.length !== dateFilteredBills.length
                    ? `Showing ${filteredBills.length} of ${dateFilteredBills.length} bills`
                    : `${dateFilteredBills.length} total ${dateFilteredBills.length === 1 ? 'bill' : 'bills'}`}
                </p>
              </div>
            )}

            {paymentsSubView === 'OUTSTANDING' && (
              <p className="text-xs text-text-muted">
                {filteredVendorsOut.length} {filteredVendorsOut.length === 1 ? 'vendor' : 'vendors'} with pending due or advance
              </p>
            )}

            {paymentsSubView === 'HISTORY' && (
              <div className="flex flex-col sm:flex-row sm:items-center justify-between gap-2">
                <div className="md:hidden">
                  <FilterChips
                    value={modeFilter}
                    onChange={(v) => setModeFilter(v as any)}
                    options={[
                      { value: 'ALL', label: 'All' },
                      { value: 'BANK_UPI', label: 'Bank & UPI' },
                      { value: 'CASH', label: 'Cash Only' },
                    ]}
                  />
                </div>
                <div className="hidden md:block overflow-x-auto pb-0.5">
                  <SegmentedControl
                    value={modeFilter}
                    onChange={(v) => setModeFilter(v as any)}
                    options={[
                      { value: 'ALL', label: 'All' },
                      { value: 'BANK_UPI', label: 'Bank & UPI' },
                      { value: 'CASH', label: 'Cash Only' },
                    ]}
                  />
                </div>
                <p className="text-xs text-text-muted">
                  {dateFilteredPayments.length} total {dateFilteredPayments.length === 1 ? 'payment' : 'payments'}
                </p>
              </div>
            )}
          </div>

          {loadingPayments ? (
            <div className="space-y-2">
              {[1, 2, 3].map((i) => (
                <Skeleton key={i} className="h-14 w-full rounded-2xl" />
              ))}
            </div>
          ) : paymentsSubView === 'BILLS' ? (
            filteredBills.length === 0 ? (
              <div className="bg-white border-0 rounded-2xl p-8 text-center shadow-[0_2px_8px_rgba(0,0,0,0.04),0_1px_2px_rgba(0,0,0,0.02)]">
                <EmptyState message="No vendor bills found." />
              </div>
            ) : (
              <>
                {/* Mobile Native BillRow Cards matching BillsPage */}
                <div className="md:hidden space-y-3">
                  {filteredBills.map((b) => {
                    const st = getDerivedBillStatus(b);
                    const billStatus: 'paid' | 'partial' | 'unpaid' | 'cancelled' =
                      st === 'CANCELLED'
                        ? 'cancelled'
                        : st === 'PAID'
                          ? 'paid'
                          : st === 'PARTIAL'
                            ? 'partial'
                            : 'unpaid';
                    return (
                      <BillRow
                        key={b.id}
                        partyName={b.vendors?.name || 'Vendor'}
                        amount={b.amount}
                        invoiceNumber={b.number}
                        invoiceDate={b.bill_date}
                        status={billStatus}
                        isOverdue={st === 'OVERDUE'}
                        edited={Boolean(b.edit_count && b.edit_count > 0)}
                        onEditedClick={() =>
                          setAuditLogsTarget({
                            entityType: 'VENDOR_BILL',
                            id: b.id,
                            label: `Vendor Bill ${b.number}`,
                          })
                        }
                        onClick={() => b.vendor_id && setSelectedVendorDetailId(b.vendor_id)}
                      />
                    );
                  })}
                </div>

                {/* Desktop High-Density Single-Row Format matching BillsPage */}
                <div className="hidden md:block space-y-2">
                  {filteredBills.map((b) => {
                    const st = getDerivedBillStatus(b);
                    const balance = Math.max(0, Number(b.amount) - Number(b.paid_amount));
                    const statusBadge =
                      st === 'CANCELLED' ? (
                        <span className="w-[74px] py-0.5 text-xs font-semibold rounded-md bg-rose-100/70 text-rose-700 inline-flex items-center justify-center shrink-0">
                          Cancelled
                        </span>
                      ) : st === 'OVERDUE' ? (
                        <span className="w-[74px] py-0.5 text-xs font-bold rounded-md bg-rose-100 text-rose-800 inline-flex items-center justify-center shrink-0">
                          Overdue
                        </span>
                      ) : st === 'PAID' ? (
                        <span className="w-[74px] py-0.5 text-xs font-semibold rounded-md bg-emerald-50 text-emerald-700 inline-flex items-center justify-center shrink-0">
                          Paid
                        </span>
                      ) : st === 'PARTIAL' ? (
                        <span className="w-[74px] py-0.5 text-xs font-semibold rounded-md bg-amber-50 text-amber-700 inline-flex items-center justify-center shrink-0">
                          Partial
                        </span>
                      ) : (
                        <span className="w-[74px] py-0.5 text-xs font-semibold rounded-md bg-rose-50 text-rose-700 inline-flex items-center justify-center shrink-0">
                          Unpaid
                        </span>
                      );

                    return (
                      <div
                        key={b.id}
                        onClick={() => b.vendor_id && setSelectedVendorDetailId(b.vendor_id)}
                        className="border-0 rounded-xl px-3.5 py-2 sm:py-2.5 flex items-center gap-2 sm:gap-2.5 bg-white hover:bg-[#FAFBFD] shadow-[0_2px_8px_rgba(0,0,0,0.04),0_1px_2px_rgba(0,0,0,0.02)] hover:shadow-[0_4px_16px_rgba(0,0,0,0.06)] transition-all duration-150 cursor-pointer select-none"
                      >
                        <div className="w-6 h-6 rounded-md bg-blue-50/80 text-blue-600 flex items-center justify-center shrink-0">
                          <FileText className="w-3.5 h-3.5" />
                        </div>

                        <div className="w-[110px] shrink-0">
                          <span className="text-xs sm:text-sm font-bold font-mono text-slate-900 block truncate">
                            {b.number}
                          </span>
                        </div>

                        <div className="w-[74px] shrink-0 flex items-center justify-center">
                          {statusBadge}
                        </div>

                        <div className="h-3.5 w-px bg-[#F1F5F9] shrink-0" />

                        <div className="text-xs sm:text-sm font-normal text-slate-500 flex items-center gap-2 flex-1 min-w-0" title={b.description}>
                          <span className="truncate">{b.description}</span>
                          <EditedIndicatorButton
                            editCount={b.edit_count}
                            entityType="VENDOR_BILL"
                            entityId={b.id}
                            recordLabel={`Vendor Bill ${b.number}`}
                            onOpenLogs={() =>
                              setAuditLogsTarget({
                                entityType: 'VENDOR_BILL',
                                id: b.id,
                                label: `Vendor Bill ${b.number}`,
                              })
                            }
                          />
                        </div>

                        <div className="h-3.5 w-px bg-[#F1F5F9] shrink-0 hidden sm:block" />

                        <div className="w-[92px] shrink-0 hidden sm:flex items-center gap-1.5 text-xs font-medium text-slate-500 whitespace-nowrap">
                          <Calendar className="w-3 h-3 text-slate-400 shrink-0" />
                          <span>{formatDate(b.bill_date)}</span>
                        </div>

                        <div className="h-3.5 w-px bg-[#F1F5F9] shrink-0 hidden md:block" />

                        <div className="w-[130px] shrink-0 hidden md:flex items-center min-w-0">
                          <span className="text-xs font-medium text-slate-700 truncate">
                            {b.vendors?.name || 'Vendor'}
                          </span>
                        </div>

                        <div className="h-3.5 w-px bg-[#F1F5F9] shrink-0" />

                        <div className="w-[145px] shrink-0 flex items-center justify-end gap-2 tabular-nums">
                          <span className="text-xs sm:text-sm font-bold text-slate-900 text-right min-w-[55px] truncate">
                            {formatINR(b.amount)}
                          </span>
                          <div className="w-[78px] text-right shrink-0">
                            {st === 'CANCELLED' ? (
                              <span className="text-xs font-semibold text-slate-400 whitespace-nowrap block">Cancelled</span>
                            ) : balance > 0 ? (
                              <span className="text-xs font-bold text-rose-600 whitespace-nowrap block">Due: {formatINR(balance)}</span>
                            ) : (
                              <span className="text-xs font-semibold text-emerald-600 whitespace-nowrap block">Paid</span>
                            )}
                          </div>
                        </div>

                        <div className="h-3.5 w-px bg-[#F1F5F9] shrink-0" />

                        <div
                          className="w-[88px] shrink-0 flex items-center justify-end gap-1.5"
                          onClick={(e) => e.stopPropagation()}
                        >
                          {b.status === 'ACTIVE' && (
                            <button
                              type="button"
                              title="Edit Bill"
                              onClick={() => {
                                setEditingVendorBill(b);
                                setIsNewVendorBillOpen(true);
                              }}
                              className="w-7 h-7 rounded-lg bg-slate-100/90 hover:bg-[#EAF2F1] text-slate-700 hover:text-[#0F766E] flex items-center justify-center cursor-pointer shadow-2xs"
                            >
                              <Pencil className="w-3.5 h-3.5" />
                            </button>
                          )}
                          {b.status === 'ACTIVE' && balance > 0 && (
                            <button
                              type="button"
                              title="Pay Bill"
                              onClick={() => {
                                setPayVendorPrefill(
                                  b.vendors ? { id: b.vendors.id, name: b.vendors.name, mobile: b.vendors.mobile } : { id: b.vendor_id, name: 'Vendor' }
                                );
                                setPayBillIdPrefill(b.id);
                                setPayInitialMode('BILL_PAYMENT');
                                setIsPayVendorOpen(true);
                              }}
                              className="w-7 h-7 rounded-lg bg-emerald-50 hover:bg-emerald-100 text-emerald-600 flex items-center justify-center cursor-pointer shadow-2xs"
                            >
                              <ArrowUpRight className="w-3.5 h-3.5" />
                            </button>
                          )}
                          {b.status === 'ACTIVE' && (
                            <button
                              type="button"
                              title="Cancel Bill"
                              onClick={() => {
                                setCancelBillTarget(b);
                                setCancelBillReason('');
                              }}
                              className="w-7 h-7 rounded-lg bg-rose-50 hover:bg-rose-100 text-rose-600 flex items-center justify-center cursor-pointer shadow-2xs"
                            >
                              <Trash2 className="w-3.5 h-3.5" />
                            </button>
                          )}
                        </div>
                      </div>
                    );
                  })}
                </div>
              </>
            )
          ) : paymentsSubView === 'OUTSTANDING' ? (
            filteredVendorsOut.length === 0 ? (
              <div className="bg-white border-0 rounded-2xl p-8 text-center shadow-[0_2px_8px_rgba(0,0,0,0.04),0_1px_2px_rgba(0,0,0,0.02)]">
                <EmptyState message="No pending vendor payables or advances." />
              </div>
            ) : (
              <div className="space-y-3">
                {filteredVendorsOut.map((v) => {
                  const payable = Number(v.outstanding_balance || 0);
                  const adv = Number(v.advance_balance || 0);
                  return (
                    <div
                      key={v.id}
                      onClick={() => setSelectedVendorDetailId(v.id)}
                      className="bg-white border-0 rounded-2xl p-3.5 sm:p-4 flex flex-col sm:flex-row sm:items-center justify-between gap-3 shadow-[0_2px_8px_rgba(0,0,0,0.04),0_1px_2px_rgba(0,0,0,0.02)] hover:shadow-[0_4px_12px_rgba(0,0,0,0.06)] transition-all cursor-pointer"
                    >
                      <div className="min-w-0">
                        <div className="font-bold text-slate-900 text-sm sm:text-base">{v.name}</div>
                        <div className="text-xs text-slate-500 mt-0.5">
                          {[v.mobile, v.city, `${v.unpaid_bills_count || 0} unpaid bills`].filter(Boolean).join(' · ')}
                        </div>
                      </div>

                      <div className="flex items-center justify-between sm:justify-end gap-3 shrink-0">
                        <div className="text-right tabular-nums">
                          {payable > 0 && <div className="font-bold text-rose-600 text-base">Due: {formatINR(payable)}</div>}
                          {adv > 0 && <div className="text-xs font-semibold text-[#0F766E]">Adv: {formatINR(adv)}</div>}
                        </div>
                        <div className="flex items-center gap-1.5" onClick={(e) => e.stopPropagation()}>
                          {payable > 0 && (
                            <button
                              type="button"
                              onClick={() => {
                                setPayVendorPrefill({ id: v.id, name: v.name, mobile: v.mobile });
                                setPayBillIdPrefill(null);
                                setPayInitialMode('BILL_PAYMENT');
                                setIsPayVendorOpen(true);
                              }}
                              className="h-8 px-3 rounded-xl bg-slate-900 hover:bg-slate-800 text-white text-xs font-semibold cursor-pointer"
                            >
                              Pay
                            </button>
                          )}
                          {adv > 0 && payable > 0 && (
                            <button
                              type="button"
                              onClick={() => {
                                setPayVendorPrefill({ id: v.id, name: v.name, mobile: v.mobile });
                                setPayBillIdPrefill(null);
                                setPayInitialMode('APPLY_ADVANCE');
                                setIsPayVendorOpen(true);
                              }}
                              className="h-8 px-2.5 rounded-xl bg-[#EAF2F1] text-[#0F766E] text-xs font-semibold cursor-pointer"
                            >
                              Apply Adv
                            </button>
                          )}
                        </div>
                      </div>
                    </div>
                  );
                })}
              </div>
            )
          ) : filteredPaymentHistory.length === 0 ? (
            <div className="bg-white border-0 rounded-2xl p-8 text-center shadow-[0_2px_8px_rgba(0,0,0,0.04),0_1px_2px_rgba(0,0,0,0.02)]">
              <EmptyState
                message={
                  payments.length === 0
                    ? 'No vendor payments recorded yet.'
                    : 'No vendor payments match the selected date or filters.'
                }
              />
            </div>
          ) : (
            <>
              <div className="md:hidden space-y-3">
                {filteredPaymentHistory
                  .map((p) => {
                    const bankSuffix =
                      p.mode !== 'CASH' && (p.bank_accounts?.bank_name || p.bank_name)
                        ? ` · ${p.bank_accounts?.bank_name || p.bank_name}`
                        : '';
                    return (
                      <MoneyRow
                        key={p.id}
                        title={p.vendors?.name || 'Vendor'}
                        amount={p.amount}
                        isMoneyIn={false}
                        mode={`${p.mode === 'BANK' ? 'Bank' : p.mode === 'UPI' ? 'UPI' : p.mode === 'CASH' ? 'Cash' : p.mode}${bankSuffix}`}
                        reference={p.description}
                        date={p.payment_date}
                        edited={Boolean(p.edit_count && p.edit_count > 0)}
                        onEditedClick={() =>
                          setAuditLogsTarget({
                            entityType: 'VENDOR_PAYMENT',
                            id: p.id,
                            label: `Payment ${p.number || ''}`,
                          })
                        }
                        onClick={() => setSelectedVendorPaymentId(p.id)}
                      />
                    );
                  })}
              </div>

              <div className="hidden md:block space-y-3">
                {filteredPaymentHistory
                  .map((p) => {
                    const resolvedBankName = p.bank_accounts?.bank_name || p.bank_name;
                    return (
                    <div
                      key={p.id}
                      onClick={() => setSelectedVendorPaymentId(p.id)}
                      className="bg-white border-0 rounded-2xl p-3.5 sm:p-4 flex flex-col sm:flex-row sm:items-center justify-between gap-3 shadow-[0_2px_8px_rgba(0,0,0,0.04),0_1px_2px_rgba(0,0,0,0.02)] hover:shadow-[0_4px_12px_rgba(0,0,0,0.06)] transition-all cursor-pointer"
                    >
                      <div className="space-y-1 flex-1 min-w-0">
                        <div className="flex flex-wrap items-center gap-2">
                          <span className="font-bold text-slate-900 text-sm sm:text-base truncate">
                            {p.vendors?.name || 'Vendor'}
                          </span>
                          <span className="text-[11px] px-2.5 py-0.5 rounded-full font-semibold bg-slate-100 text-slate-700">
                            {p.mode === 'BANK' ? 'Bank' : p.mode === 'UPI' ? 'UPI' : p.mode === 'CASH' ? 'Cash' : p.mode}
                            {p.mode !== 'CASH' && resolvedBankName ? ` · ${resolvedBankName}` : ''}
                          </span>
                          {Number(p.unallocated_amount || 0) > 0 && (
                            <span className="text-[11px] px-2 py-0.5 rounded-full font-semibold bg-[#EAF2F1] text-[#0F766E]">
                              Adv: {formatINR(p.unallocated_amount)}
                            </span>
                          )}
                          <EditedIndicatorButton
                            editCount={p.edit_count}
                            entityType="VENDOR_PAYMENT"
                            entityId={p.id}
                            recordLabel={`Payment ${p.number || ''}`}
                            onOpenLogs={() =>
                              setAuditLogsTarget({
                                entityType: 'VENDOR_PAYMENT',
                                id: p.id,
                                label: `Payment ${p.number || ''}`,
                              })
                            }
                          />
                        </div>
                        <div className="text-xs text-slate-500 truncate">
                          {formatDate(p.payment_date)} · {p.description}
                        </div>
                      </div>

                      <div className="flex items-center justify-between sm:justify-end gap-3 shrink-0">
                        <div className="w-[125px] text-right font-bold text-danger text-base sm:text-lg tabular-nums">
                          -{formatINR(p.amount)}
                        </div>
                        <div className="flex items-center gap-1.5" onClick={(e) => e.stopPropagation()}>
                          <button
                            type="button"
                            onClick={() => {
                              if (!p.payment_kind || p.payment_kind === 'DIRECT_PAYMENT') {
                                setPaymentToEdit(p);
                                setIsNewPaymentOpen(true);
                              } else {
                                setEditingApPayment(p);
                                setPayVendorPrefill(
                                  p.vendors
                                    ? { id: p.vendors.id, name: p.vendors.name, mobile: p.vendors.mobile }
                                    : { id: p.vendor_id, name: 'Vendor' }
                                );
                                setPayBillIdPrefill(null);
                                setIsPayVendorOpen(true);
                              }
                            }}
                            className="w-8 h-8 rounded-xl bg-slate-100/90 hover:bg-[#EAF2F1] text-slate-700 hover:text-[#0F766E] flex items-center justify-center cursor-pointer"
                            title="Edit Payment"
                          >
                            <Pencil className="w-3.5 h-3.5" />
                          </button>
                          <button
                            type="button"
                            onClick={() => setPaymentToDelete(p)}
                            title="Delete payment"
                            className="w-8 h-8 rounded-xl bg-rose-50 hover:bg-rose-100 text-rose-600 flex items-center justify-center cursor-pointer"
                          >
                            <Trash2 className="w-3.5 h-3.5" />
                          </button>
                        </div>
                      </div>
                    </div>
                  );})}
              </div>
            </>
          )}
        </div>
        );
      })()}

      {/* TAB: BANK IN/OUT LEDGER */}
      {activeTab === 'bank' && (
        <BankLedgerTab
          dateFilter={dateFilter}
          onResetDateFilter={() => handleDateFilterChange(DEFAULT_DATE_FILTER)}
          onRecordIncome={() => {
            setReceivePrefillCustomer(undefined);
            setIsReceivePaymentOpen(true);
          }}
          onRecordPayment={() => {
            setPayVendorPrefill(null);
            setPayBillIdPrefill(null);
            setPayInitialMode('BILL_PAYMENT');
            setIsPayVendorOpen(true);
          }}
        />
      )}

      {/* TAB 4: EXPENSES */}
      {activeTab === 'expenses' && (
        <div className="space-y-4">
          {/* Mobile StatGrid (md:hidden) */}
          <div className="md:hidden">
            <StatGrid>
              <Stat label="Total Expenses (OUT)" value={`-${formatINR(expenseStats.total)}`} />
              <Stat label="Bank & UPI Paid" value={`-${formatINR(expenseStats.bankUpi)}`} />
              <Stat label="Cash Paid" value={`-${formatINR(expenseStats.cash)}`} />
              <Stat label="Total Expenses" value={String(expenses.length)} />
            </StatGrid>
          </div>

          {/* Desktop Summary Banner (hidden md:grid) */}
          <div className="hidden md:grid grid-cols-1 sm:grid-cols-3 gap-4">
            <Card className="p-5 flex flex-col justify-between min-h-[105px] border-0 rounded-2xl bg-white shadow-[0_2px_8px_rgba(0,0,0,0.04),0_1px_2px_rgba(0,0,0,0.02)]">
              <span className="text-[13px] font-medium text-[#64748B]">
                Total Expenses (OUT)
              </span>
              <div className="text-[26px] font-bold text-rose-600 tabular-nums mt-2 tracking-tight leading-tight">
                -{formatINR(expenseStats.total)}
              </div>
            </Card>

            <Card className="p-5 flex flex-col justify-between min-h-[105px] border-0 rounded-2xl bg-white shadow-[0_2px_8px_rgba(0,0,0,0.04),0_1px_2px_rgba(0,0,0,0.02)]">
              <div className="flex items-center gap-1.5 text-[13px] font-medium text-[#64748B]">
                <Building className="w-3.5 h-3.5 text-blue-600" />
                <span>Bank & UPI Paid</span>
              </div>
              <div className="text-[26px] font-bold text-[#0F172A] tabular-nums mt-2 tracking-tight leading-tight">
                -{formatINR(expenseStats.bankUpi)}
              </div>
            </Card>

            <Card className="p-5 flex flex-col justify-between min-h-[105px] border-0 rounded-2xl bg-white shadow-[0_2px_8px_rgba(0,0,0,0.04),0_1px_2px_rgba(0,0,0,0.02)]">
              <div className="flex items-center gap-1.5 text-[13px] font-medium text-[#64748B]">
                <Banknote className="w-3.5 h-3.5 text-slate-500" />
                <span>Cash Paid</span>
              </div>
              <div className="text-[26px] font-bold text-[#0F172A] tabular-nums mt-2 tracking-tight leading-tight">
                -{formatINR(expenseStats.cash)}
              </div>
            </Card>
          </div>

          {/* Filter & Search Bar */}
          <div className="space-y-3 md:space-y-0 md:flex md:items-center md:justify-between md:gap-3">
            {/* Mobile Filter Chips */}
            <div className="md:hidden">
              <FilterChips
                options={[
                  { value: 'ALL', label: `All (${expenses.length})` },
                  { value: 'BANK_UPI', label: 'Bank & UPI' },
                  { value: 'CASH', label: 'Cash Only' },
                ]}
                value={modeFilter}
                onChange={(v) => setModeFilter(v as any)}
              />
            </div>

            {/* Desktop Mode Filter Segmented Control */}
            <div className="hidden md:block overflow-x-auto pb-0.5">
              <SegmentedControl
                value={modeFilter}
                onChange={(v) => setModeFilter(v as any)}
                options={[
                  { value: 'ALL', label: `All Expenses (${expenses.length})` },
                  { value: 'BANK_UPI', label: 'Bank & UPI' },
                  { value: 'CASH', label: 'Cash Only' },
                ]}
              />
            </div>

            {/* Mobile SearchField */}
            <div className="md:hidden">
              <SearchField
                placeholder="Search expenses by description..."
                value={expensesSearch}
                onChange={(val) => setExpensesSearch(val)}
              />
            </div>

            {/* Desktop Search */}
            <div className="hidden md:block relative flex-1 sm:w-72">
              <Search className="w-4 h-4 text-slate-400 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
              <input
                type="text"
                placeholder="Search expenses by description..."
                value={expensesSearch}
                onChange={(e) => setExpensesSearch(e.target.value)}
                onKeyDown={(e) => e.key === 'Enter' && fetchExpenses()}
                className="w-full h-11 pl-9 pr-3 text-xs bg-white border-0 rounded-xl shadow-[0_2px_8px_rgba(0,0,0,0.04),0_1px_2px_rgba(0,0,0,0.02)] focus:ring-2 focus:ring-[#0F766E]/20 text-slate-800 placeholder:text-slate-400 font-medium focus:outline-none transition-all"
              />
            </div>
          </div>

          {loadingExpenses ? (
            <div className="space-y-3">
              {[1, 2, 3].map((i) => (
                <Skeleton key={i} className="h-16 w-full rounded-2xl" />
              ))}
            </div>
          ) : filteredExpenses.length === 0 ? (
            <div className="bg-white border-0 rounded-2xl p-8 text-center shadow-[0_2px_8px_rgba(0,0,0,0.04),0_1px_2px_rgba(0,0,0,0.02)]">
              <EmptyState
                message={
                  expenses.length === 0
                    ? 'No business overhead expenses recorded yet.'
                    : 'No expenses match the selected date or filters.'
                }
              />
            </div>
          ) : (
            <>
              {/* Mobile Native MoneyRow Cards (md:hidden) */}
              <div className="md:hidden space-y-3">
                {filteredExpenses
                  .map((e) => {
                    const isSystemGen = Boolean(e.loan_repayment_id || e.staff_id);
                    const modeLabel = e.mode === 'BANK' ? 'Bank' : e.mode === 'UPI' ? 'UPI' : e.mode === 'CASH' ? 'Cash' : e.mode;
                    const catName = e.expense_categories?.name || 'Overhead';
                    return (
                      <MoneyRow
                        key={e.id}
                        title={e.description}
                        amount={e.amount}
                        isMoneyIn={false}
                        mode={`${catName} · ${modeLabel}`}
                        reference={e.payee ? `Payee: ${e.payee}` : undefined}
                        date={e.expense_date}
                        onClick={!isSystemGen ? () => {
                          setExpenseToEdit(e);
                          setIsNewExpenseOpen(true);
                        } : undefined}
                      />
                    );
                  })}
              </div>

              {/* Desktop Expenses List (hidden md:block) */}
              <div className="hidden md:block space-y-3">
                {filteredExpenses
                  .map((e) => {
                    const isSystemGen = Boolean(e.loan_repayment_id || e.staff_id);
                    return (
                      <div
                        key={e.id}
                        className="bg-white border-0 rounded-2xl p-3.5 sm:p-4 flex flex-col sm:flex-row sm:items-center justify-between gap-3 shadow-[0_2px_8px_rgba(0,0,0,0.04),0_1px_2px_rgba(0,0,0,0.02)] hover:shadow-[0_4px_12px_rgba(0,0,0,0.06)] transition-all"
                      >
                        <div className="space-y-1 flex-1 min-w-0">
                          <div className="flex flex-wrap items-center gap-2">
                            <span className="font-semibold text-slate-900 text-sm truncate">{e.description}</span>
                            <span className="text-[11px] px-2.5 py-0.5 rounded-full font-semibold bg-slate-100 text-slate-600 border-0 shrink-0">
                              {e.expense_categories?.name || 'Overhead'}
                            </span>
                            <span className="text-[11px] px-2.5 py-0.5 rounded-full font-semibold bg-slate-100 text-slate-700 border-0 shrink-0">
                              {e.mode === 'BANK' ? 'Bank' : e.mode === 'UPI' ? 'UPI' : e.mode === 'CASH' ? 'Cash' : e.mode}
                            </span>
                            {e.loan_repayment_id && (
                              <span className="text-[11px] px-2.5 py-0.5 rounded-full font-semibold bg-slate-100 text-slate-600 border-0 shrink-0">
                                Loan Interest
                              </span>
                            )}
                            {e.staff_id && (
                              <span className="text-[11px] px-2.5 py-0.5 rounded-full font-semibold bg-[#EAF2F1] text-[#0F766E] border-0 shrink-0">
                                Commission Payout
                              </span>
                            )}
                          </div>

                          <div className="text-xs text-slate-500 truncate">
                            {formatDate(e.expense_date)} · Mode: {e.mode}{' '}
                            {e.payee && `· Payee: ${e.payee}`} {e.notes && `· ${e.notes}`}
                          </div>
                        </div>

                        <div className="flex items-center justify-between sm:justify-end gap-3 pt-2 sm:pt-0 border-t sm:border-t-0 border-slate-100 shrink-0">
                          <div className="w-[125px] text-right font-bold text-danger text-base sm:text-lg tabular-nums shrink-0 truncate">
                            -{formatINR(e.amount)}
                          </div>

                          <div className="w-[76px] shrink-0 flex items-center justify-end gap-1.5">
                            {!isSystemGen ? (
                              <>
                                <button
                                  type="button"
                                  onClick={() => {
                                    setExpenseToEdit(e);
                                    setIsNewExpenseOpen(true);
                                  }}
                                  className="w-8 h-8 rounded-xl bg-slate-100/90 hover:bg-[#EAF2F1] text-slate-700 hover:text-[#0F766E] flex items-center justify-center transition-all cursor-pointer shadow-2xs hover:scale-105"
                                  title="Edit Expense"
                                >
                                  <Pencil className="w-3.5 h-3.5" />
                                </button>

                                <button
                                  type="button"
                                  onClick={() => setExpenseToDelete(e)}
                                  title="Delete expense"
                                  className="w-8 h-8 rounded-xl bg-rose-50 hover:bg-rose-100 text-rose-600 hover:text-rose-700 flex items-center justify-center transition-all cursor-pointer shadow-2xs hover:scale-105"
                                >
                                  <Trash2 className="w-3.5 h-3.5" />
                                </button>
                              </>
                            ) : (
                              <span className="text-[11px] text-slate-400 italic px-2">Auto</span>
                            )}
                          </div>
                        </div>
                      </div>
                    );
                  })}
              </div>
            </>
          )}
        </div>
      )}

      {/* TAB 5: CAPITAL LEDGER (LOANS) */}
      {activeTab === 'loans' && (
        <div className="space-y-4">
          {/* Mobile StatGrid (lg:hidden) */}
          {loansComputed && (
            <div className="lg:hidden">
              <StatGrid>
                <Stat label="Total Taken" value={formatINR(loansComputed.summary.total_taken)} />
                <Stat label="Principal Repaid" value={formatINR(loansComputed.summary.total_principal_repaid)} />
                <Stat label="Loan Outstanding" value={formatINR(loansComputed.summary.total_outstanding)} />
                <Stat label="Interest Paid" value={formatINR(loansComputed.summary.total_interest_paid)} />
              </StatGrid>
            </div>
          )}

          {/* Desktop 4 Prominent Loan Stat Cards (hidden lg:grid) */}
          {loansComputed && (
            <div className="hidden lg:grid grid-cols-2 lg:grid-cols-4 gap-4">
              <Card className="p-5 flex flex-col justify-between min-h-[105px] border-0 rounded-2xl bg-white shadow-[0_2px_8px_rgba(0,0,0,0.04),0_1px_2px_rgba(0,0,0,0.02)]">
                <span className="text-[13px] font-medium text-[#64748B]">Total Taken</span>
                <div className="text-[26px] font-bold text-[#0F172A] tabular-nums mt-2 tracking-tight leading-tight">
                  {formatINR(loansComputed.summary.total_taken)}
                </div>
              </Card>

              <Card className="p-5 flex flex-col justify-between min-h-[105px] border-0 rounded-2xl bg-white shadow-[0_2px_8px_rgba(0,0,0,0.04),0_1px_2px_rgba(0,0,0,0.02)]">
                <span className="text-[13px] font-medium text-[#64748B]">Principal Repaid</span>
                <div className="text-[26px] font-bold text-[#0F172A] tabular-nums mt-2 tracking-tight leading-tight">
                  {formatINR(loansComputed.summary.total_principal_repaid)}
                </div>
              </Card>

              <Card className="p-5 flex flex-col justify-between min-h-[105px] border-0 rounded-2xl bg-white shadow-[0_2px_8px_rgba(0,0,0,0.04),0_1px_2px_rgba(0,0,0,0.02)]">
                <span className="text-[13px] font-medium text-[#64748B]">Loan Outstanding</span>
                <div className={`text-[26px] font-bold tabular-nums mt-2 tracking-tight leading-tight ${loansComputed.summary.total_outstanding > 0 ? 'text-[#DC2626]' : 'text-[#0F172A]'}`}>
                  {formatINR(loansComputed.summary.total_outstanding)}
                </div>
              </Card>

              <Card className="p-5 flex flex-col justify-between min-h-[105px] border-0 rounded-2xl bg-white shadow-[0_2px_8px_rgba(0,0,0,0.04),0_1px_2px_rgba(0,0,0,0.02)]">
                <span className="text-[13px] font-medium text-[#64748B]">Interest Paid</span>
                <div className="text-[26px] font-bold text-[#0F172A] tabular-nums mt-2 tracking-tight leading-tight">
                  {formatINR(loansComputed.summary.total_interest_paid)}
                </div>
              </Card>
            </div>
          )}

          {loadingLoans ? (
            <div className="space-y-3">
              {[1, 2].map((i) => (
                <Skeleton key={i} className="h-24 w-full rounded-2xl" />
              ))}
            </div>
          ) : !loansComputed || loansComputed.loans.length === 0 ? (
            <div className="bg-white border-0 rounded-2xl p-8 text-center shadow-[0_2px_8px_rgba(0,0,0,0.04),0_1px_2px_rgba(0,0,0,0.02)]">
              <EmptyState
                message={
                  !loansData || loansData.loans.length === 0
                    ? 'No outside loans or udhar recorded in the Capital Ledger.'
                    : 'No loans or repayments match the selected date filter.'
                }
              />
            </div>
          ) : (
            <div className="space-y-3">
              {loansComputed.loans.map((l) => {
                const isExpanded = Boolean(expandedLoans[l.loan_id]);
                return (
                  <div
                    key={l.loan_id}
                    className="bg-white border-0 rounded-2xl overflow-hidden shadow-[0_2px_8px_rgba(0,0,0,0.04),0_1px_2px_rgba(0,0,0,0.02)] hover:shadow-[0_4px_12px_rgba(0,0,0,0.06)] transition-all"
                  >
                    {/* Mobile Native Loan Card (lg:hidden) */}
                    <div className="lg:hidden p-4 space-y-2.5">
                      {/* Row 1: Lender Name · Due Outstanding */}
                      <div className="flex items-baseline justify-between gap-2">
                        <div className="font-bold text-slate-900 text-[16px] truncate flex-1 min-w-0">
                          {l.lender_name}
                        </div>
                        <div className="text-right shrink-0">
                          <div className={`text-[18px] font-bold tabular-nums whitespace-nowrap ${l.outstanding > 0 ? 'text-danger' : 'text-slate-900'}`}>
                            {formatINR(l.outstanding)}
                          </div>
                          <span className="text-[11px] text-slate-400 font-medium">Due</span>
                        </div>
                      </div>

                      {/* Row 2: Taken · Repaid · Date */}
                      <div className="text-[13px] text-slate-500 truncate">
                        Taken: <strong className="text-slate-700">{formatINR(l.taken_amount)}</strong> · Repaid: {formatINR(l.principal_repaid)}
                        {l.interest_rate ? ` · ${l.interest_rate}% p.a.` : ''}
                      </div>

                      <div className="text-[12px] text-slate-400">
                        Date: {formatDate(l.loan_date)} {l.notes ? `· ${l.notes}` : ''}
                      </div>

                      {/* Row 3: Action Buttons */}
                      <div className="pt-2 border-t border-slate-100 flex flex-wrap items-center gap-2">
                        {l.outstanding > 0 && (
                          <button
                            type="button"
                            onClick={() =>
                              setRepaymentLoan({
                                loan_id: l.loan_id,
                                lender_name: l.lender_name,
                                taken_amount: l.taken_amount,
                                outstanding: l.outstanding,
                              })
                            }
                            className="flex-1 min-w-[90px] h-[44px] rounded-xl bg-slate-900 hover:bg-black text-white font-medium text-[14px] flex items-center justify-center gap-1.5 shadow-xs cursor-pointer active:scale-[0.98] transition-all"
                          >
                            Repay
                          </button>
                        )}

                        <button
                          type="button"
                          onClick={() => {
                            setLoanToEdit({
                              id: l.loan_id,
                              lender_name: l.lender_name,
                              amount: l.taken_amount,
                              loan_date: l.loan_date,
                              interest_rate: l.interest_rate,
                              notes: l.notes,
                            });
                            setIsNewLoanOpen(true);
                          }}
                          className="h-[44px] w-[44px] shrink-0 rounded-xl bg-slate-100 hover:bg-[#EAF2F1] text-slate-700 hover:text-[#0F766E] flex items-center justify-center transition-all cursor-pointer shadow-2xs"
                          title="Edit Loan"
                        >
                          <Pencil className="w-4 h-4" />
                        </button>

                        {l.principal_repaid === 0 && (
                          <button
                            type="button"
                            onClick={() => setLoanToDelete(l)}
                            className="h-[44px] w-[44px] shrink-0 rounded-xl bg-rose-50 hover:bg-rose-100 text-rose-600 hover:text-rose-700 flex items-center justify-center transition-all cursor-pointer shadow-2xs"
                            title="Delete Loan"
                          >
                            <Trash2 className="w-4 h-4" />
                          </button>
                        )}

                        <button
                          type="button"
                          onClick={() => toggleLoanExpand(l.loan_id)}
                          className="h-[44px] px-3 shrink-0 rounded-xl bg-slate-50 hover:bg-slate-100 text-slate-600 flex items-center gap-1 text-xs font-semibold cursor-pointer ml-auto"
                        >
                          <span>{l.repayments?.length || 0} Repayments</span>
                          {isExpanded ? <ChevronDown className="w-4 h-4" /> : <ChevronRight className="w-4 h-4" />}
                        </button>
                      </div>
                    </div>

                    {/* Desktop Loan Card Header (hidden lg:flex) */}
                    <div className="hidden lg:flex p-3.5 sm:p-4 sm:items-center justify-between gap-3">
                      <div className="flex items-center gap-2.5 flex-1 min-w-0">
                        <button
                          type="button"
                          onClick={() => toggleLoanExpand(l.loan_id)}
                          className="w-7 h-7 flex items-center justify-center hover:bg-slate-100 rounded-lg text-slate-400 hover:text-slate-700 cursor-pointer shrink-0 transition-colors"
                        >
                          {isExpanded ? (
                            <ChevronDown className="w-4 h-4" />
                          ) : (
                            <ChevronRight className="w-4 h-4" />
                          )}
                        </button>

                        <div className="min-w-0 flex-1">
                          <div className="font-bold text-slate-900 text-sm sm:text-base truncate">{l.lender_name}</div>
                          <div className="text-xs text-slate-500 mt-0.5 truncate">
                            Date: {formatDate(l.loan_date)}{' '}
                            {l.interest_rate ? `· Interest: ${l.interest_rate}% p.a.` : ''}{' '}
                            {l.notes && `· ${l.notes}`}
                          </div>
                        </div>
                      </div>

                      <div className="flex items-center justify-end gap-3 pl-4 shrink-0">
                        <div className="text-right">
                          <div className="text-xs text-slate-500 truncate">
                            Taken: {formatINR(l.taken_amount)} · Repaid: {formatINR(l.principal_repaid)}
                          </div>
                          <div className="text-base sm:text-lg font-bold text-danger truncate tabular-nums">
                            Due: {formatINR(l.outstanding)}
                          </div>
                        </div>

                        <div className="flex items-center justify-end gap-1.5 shrink-0">
                          {l.outstanding > 0 && (
                            <Button
                              variant="primary"
                              size="sm"
                              onClick={() =>
                                setRepaymentLoan({
                                  loan_id: l.loan_id,
                                  lender_name: l.lender_name,
                                  taken_amount: l.taken_amount,
                                  outstanding: l.outstanding,
                                })
                              }
                              className="px-3.5 h-8 rounded-xl bg-slate-900 hover:bg-slate-800 text-white font-semibold text-xs shadow-xs transition-all cursor-pointer whitespace-nowrap"
                            >
                              Repay
                            </Button>
                          )}
                          <button
                            type="button"
                            className="w-8 h-8 rounded-xl bg-slate-100/90 hover:bg-[#EAF2F1] text-slate-700 hover:text-[#0F766E] flex items-center justify-center transition-all cursor-pointer shadow-2xs hover:scale-105 shrink-0"
                            title="Edit Loan"
                            onClick={() => {
                              setLoanToEdit({
                                id: l.loan_id,
                                lender_name: l.lender_name,
                                amount: l.taken_amount,
                                loan_date: l.loan_date,
                                interest_rate: l.interest_rate,
                                notes: l.notes,
                              });
                              setIsNewLoanOpen(true);
                            }}
                          >
                            <Pencil className="w-3.5 h-3.5" />
                          </button>
                          {l.principal_repaid === 0 && (
                            <button
                              type="button"
                              className="w-8 h-8 rounded-xl bg-rose-50 hover:bg-rose-100 text-rose-600 hover:text-rose-700 flex items-center justify-center transition-all cursor-pointer shadow-2xs hover:scale-105 shrink-0"
                              title="Delete Loan"
                              onClick={() => setLoanToDelete(l)}
                            >
                              <Trash2 className="w-3.5 h-3.5" />
                            </button>
                          )}
                        </div>
                      </div>
                    </div>

                    {/* Expandable Repayments Timeline */}
                    {isExpanded && (
                      <div className="border-t border-slate-100 bg-slate-50/70 p-3 sm:p-3.5">
                        {!l.repayments || l.repayments.length === 0 ? (
                          <div className="text-xs text-slate-500 text-center py-2">
                            No repayments recorded yet for this loan.
                          </div>
                        ) : (
                          <>
                            {/* Mobile Repayments List (lg:hidden) */}
                            <div className="lg:hidden space-y-2">
                              {l.repayments.map((rep) => (
                                <div key={rep.id} className="p-3 bg-white rounded-xl shadow-2xs border-0 space-y-1">
                                  <div className="flex items-center justify-between text-xs">
                                    <span className="font-semibold text-slate-800">{formatDate(rep.repayment_date)}</span>
                                    <span className="px-2 py-0.5 rounded-full bg-slate-100 text-slate-600 text-[11px] font-medium">{rep.mode}</span>
                                  </div>
                                  <div className="flex items-center justify-between text-xs pt-1 border-t border-slate-50">
                                    <span className="text-slate-500">Principal: <strong className="text-emerald-600 font-semibold">{formatINR(rep.principal)}</strong></span>
                                    <span className="text-slate-500">Interest: <strong className="text-amber-700 font-semibold">{formatINR(rep.interest)}</strong></span>
                                    <button
                                      type="button"
                                      onClick={() => setRepaymentToDelete(rep)}
                                      className="p-1 text-slate-400 hover:text-rose-600 rounded cursor-pointer"
                                      title="Delete repayment"
                                    >
                                      <Trash2 className="w-3.5 h-3.5" />
                                    </button>
                                  </div>
                                </div>
                              ))}
                            </div>

                            {/* Desktop Repayments Table (hidden lg:block) */}
                            <div className="hidden lg:block border-0 rounded-xl overflow-hidden bg-white text-xs divide-y divide-slate-100 shadow-2xs">
                              <div className="bg-slate-50 grid grid-cols-12 p-2.5 font-semibold text-slate-500 border-b border-slate-100">
                                <div className="col-span-3">Date</div>
                                <div className="col-span-3 text-right">Principal Repaid</div>
                                <div className="col-span-3 text-right">Interest (Expense)</div>
                                <div className="col-span-2 text-right">Mode</div>
                                <div className="col-span-1 text-right">Action</div>
                              </div>
                              {l.repayments.map((rep) => (
                                <div key={rep.id} className="grid grid-cols-12 p-2.5 items-center hover:bg-slate-50/50 transition-colors">
                                  <div className="col-span-3 text-slate-500">
                                    {formatDate(rep.repayment_date)}
                                  </div>
                                  <div className="col-span-3 text-right font-medium text-emerald-600">
                                    {formatINR(rep.principal)}
                                  </div>
                                  <div className="col-span-3 text-right font-medium text-amber-700">
                                    {formatINR(rep.interest)}
                                  </div>
                                  <div className="col-span-2 text-right text-slate-500">
                                    {rep.mode}
                                  </div>
                                  <div className="col-span-1 text-right">
                                    <button
                                      type="button"
                                      onClick={() => setRepaymentToDelete(rep)}
                                      className="p-1 text-slate-400 hover:text-rose-600 rounded hover:bg-rose-50 transition-colors"
                                      title="Delete repayment"
                                    >
                                      <Trash2 className="w-3.5 h-3.5" />
                                    </button>
                                  </div>
                                </div>
                              ))}
                            </div>
                          </>
                        )}
                      </div>
                    )}
                  </div>
                );
              })}
            </div>
          )}
        </div>
      )}

      {/* Receive Payment Sheet */}
      <ReceivePaymentSheet
        open={isReceivePaymentOpen}
        onOpenChange={setIsReceivePaymentOpen}
        prefillCustomer={receivePrefillCustomer}
        onSuccess={() => {
          fetchDues();
          fetchReceipts();
        }}
        onViewReceipt={(receiptId) => setSelectedReceiptDetailId(receiptId)}
      />

      {/* Receipt Detail & PDF Modal */}
      <ReceiptDetailModal
        open={Boolean(selectedReceiptDetailId)}
        onOpenChange={(v) => !v && setSelectedReceiptDetailId(null)}
        receiptId={selectedReceiptDetailId}
      />

      {/* Other Income Modal */}
      <OtherIncomeModal
        open={isOtherIncomeOpen}
        onOpenChange={setIsOtherIncomeOpen}
        onSuccess={() => {
          fetchReceipts();
        }}
      />

      {/* Remind All Drawer */}
      <RemindAllDrawer
        open={isRemindAllOpen}
        onOpenChange={setIsRemindAllOpen}
        customers={filteredCustomerDues}
      />

      {/* Customer Ledger Modal */}
      <CustomerLedgerModal
        open={Boolean(ledgerCustomerId)}
        onOpenChange={(v) => !v && setLedgerCustomerId(null)}
        customerId={ledgerCustomerId}
        onReceivePayment={(c) => {
          setLedgerCustomerId(null);
          handleOpenReceive(c);
        }}
      />

      {/* Edit Receipt Modal */}
      <EditReceiptModal
        open={Boolean(receiptToEdit)}
        onOpenChange={(v) => !v && setReceiptToEdit(null)}
        receipt={receiptToEdit}
        onSuccess={() => {
          if (business?.id) invalidatePageCache(`${business.id}:`);
          fetchReceipts();
          fetchDues();
        }}
      />

      {/* New Payment Modal */}
      <NewPaymentModal
        open={isNewPaymentOpen}
        paymentToEdit={paymentToEdit}
        onOpenChange={(open) => {
          setIsNewPaymentOpen(open);
          if (!open) setPaymentToEdit(null);
        }}
        onSuccess={() => {
          if (business?.id) invalidatePageCache(`${business.id}:`);
          fetchPayments();
        }}
      />

      {/* Vendor Detail Modal */}
      <VendorDetailModal
        open={Boolean(selectedVendorDetailId)}
        onOpenChange={(v) => !v && setSelectedVendorDetailId(null)}
        vendorId={selectedVendorDetailId}
        onRecordPayment={(vId) => {
          setSelectedVendorDetailId(null);
          const v = vendorOutstandingList.find((x) => x.id === vId);
          setPayVendorPrefill(v ? { id: v.id, name: v.name, mobile: v.mobile } : { id: vId, name: 'Vendor' });
          setPayBillIdPrefill(null);
          setEditingApPayment(null);
          setPayInitialMode('BILL_PAYMENT');
          setIsPayVendorOpen(true);
        }}
        onVendorUpdated={() => {
          if (business?.id) invalidatePageCache(`${business.id}:`);
          fetchPayments();
        }}
      />

      {/* New / Edit Vendor Bill Sheet */}
      <NewVendorBillSheet
        open={isNewVendorBillOpen}
        onOpenChange={(o) => {
          setIsNewVendorBillOpen(o);
          if (!o) {
            setEditingVendorBill(null);
            setPrefillBillVendorId(null);
          }
        }}
        prefillVendorId={prefillBillVendorId}
        editingBill={editingVendorBill}
        onSuccess={() => {
          if (business?.id) invalidatePageCache(`${business.id}:`);
          fetchPayments();
        }}
      />

      {/* Pay Vendor / Edit Vendor Payment Sheet */}
      <PayVendorSheet
        open={isPayVendorOpen}
        onOpenChange={(o) => {
          setIsPayVendorOpen(o);
          if (!o) {
            setEditingApPayment(null);
            setPayBillIdPrefill(null);
          }
        }}
        prefillVendor={payVendorPrefill}
        prefillBillId={payBillIdPrefill}
        initialMode={payInitialMode}
        editingPayment={editingApPayment}
        onSuccess={() => {
          if (business?.id) invalidatePageCache(`${business.id}:`);
          fetchPayments();
        }}
      />

      {/* Vendor Payment Full Detail Modal (on Card Click) */}
      <VendorPaymentDetailModal
        open={Boolean(selectedVendorPaymentId)}
        onOpenChange={(v) => !v && setSelectedVendorPaymentId(null)}
        paymentId={selectedVendorPaymentId}
        onOpenVendorLedger={(vId) => setSelectedVendorDetailId(vId)}
        onEdit={(pay) => {
          if (!pay.payment_kind || pay.payment_kind === 'DIRECT_PAYMENT') {
            setPaymentToEdit(pay);
            setIsNewPaymentOpen(true);
          } else {
            setEditingApPayment(pay);
            setPayVendorPrefill(null);
            setPayBillIdPrefill(null);
            setIsPayVendorOpen(true);
          }
        }}
        onDelete={(pay) => setPaymentToDelete(pay)}
      />

      {/* Compact Audit Edit History Modal */}
      {auditLogsTarget && (
        <EditHistoryModal
          open={Boolean(auditLogsTarget)}
          onOpenChange={(v) => !v && setAuditLogsTarget(null)}
          entityType={auditLogsTarget.entityType}
          entityId={auditLogsTarget.id}
          recordLabel={auditLogsTarget.label}
        />
      )}

      {/* Cancel Vendor Bill Dialog */}
      <Dialog
        open={Boolean(cancelBillTarget)}
        onOpenChange={(v) => !v && setCancelBillTarget(null)}
        title={`Cancel Vendor Bill ${cancelBillTarget?.number || ''}`}
        description={
          Number(cancelBillTarget?.paid_amount || 0) > 0
            ? `Paid amount (${formatINR(cancelBillTarget.paid_amount)}) will move to unused Vendor Advance.`
            : 'Cancelled bills stay in audit history and are excluded from Payable and Profit & Loss.'
        }
        className="sm:max-w-[440px]"
      >
        <div className="space-y-4">
          <div>
            <label className="text-xs font-semibold text-slate-600 block mb-1.5">
              Cancellation Reason *
            </label>
            <input
              type="text"
              value={cancelBillReason}
              onChange={(e) => setCancelBillReason(e.target.value)}
              placeholder="e.g. Duplicate entry or cancelled order..."
              className="w-full h-10 px-3 rounded-xl border border-slate-200 text-sm focus:outline-none focus:ring-2 focus:ring-rose-500/20"
            />
          </div>
          <div className="flex justify-end gap-2">
            <Button variant="ghost" onClick={() => setCancelBillTarget(null)}>
              Keep Bill
            </Button>
            <Button
              variant="primary"
              loading={cancellingBill}
              onClick={handleConfirmCancelVendorBill}
              className="bg-rose-600 hover:bg-rose-700 text-white"
            >
              Confirm Cancel
            </Button>
          </div>
        </div>
      </Dialog>

      {/* New Expense Modal */}
      <NewExpenseModal
        open={isNewExpenseOpen}
        expenseToEdit={expenseToEdit}
        onOpenChange={(open) => {
          setIsNewExpenseOpen(open);
          if (!open) setExpenseToEdit(null);
        }}
        onSuccess={() => {
          fetchExpenses();
        }}
      />

      {/* New Loan Modal */}
      <NewLoanModal
        open={isNewLoanOpen}
        loanToEdit={loanToEdit}
        onOpenChange={(open) => {
          setIsNewLoanOpen(open);
          if (!open) setLoanToEdit(null);
        }}
        onSuccess={() => {
          fetchLoans();
        }}
      />

      {/* Record Repayment Modal */}
      <RecordRepaymentModal
        open={Boolean(repaymentLoan)}
        onOpenChange={(v) => !v && setRepaymentLoan(null)}
        loan={repaymentLoan}
        onSuccess={() => {
          fetchLoans();
        }}
      />

      {/* Delete Receipt Confirmation Dialog */}
      <ConfirmDialog
        open={isDeleteConfirmOpen}
        onOpenChange={setIsDeleteConfirmOpen}
        title="Delete Receipt"
        description="Deleting this receipt will reverse all allocations, and the balance on linked bills will be reopened. Are you sure?"
        confirmLabel="Delete & Reopen Bills"
        variant="danger"
        loading={deleting}
        onConfirm={handleConfirmDeleteReceipt}
      />

      {/* Delete Payment Confirm */}
      <ConfirmDialog
        open={Boolean(paymentToDelete)}
        onOpenChange={(open) => !open && setPaymentToDelete(null)}
        title="Delete Payment"
        description={`Are you sure you want to delete payment of ${paymentToDelete ? formatINR(paymentToDelete.amount) : ''}? This will reverse any bill allocations, reopen linked bill balances, and update Cash/Bank balances.`}
        confirmLabel="Delete Payment"
        variant="danger"
        loading={deletingPayment}
        onConfirm={handleConfirmDeletePayment}
      />

      {/* Delete Expense Confirm */}
      <ConfirmDialog
        open={Boolean(expenseToDelete)}
        onOpenChange={(open) => !open && setExpenseToDelete(null)}
        title="Delete Expense"
        description={`Are you sure you want to delete this expense of ${expenseToDelete ? formatINR(expenseToDelete.amount) : ''}? It will be removed from accounts and profit/loss calculations.`}
        confirmLabel="Delete Expense"
        variant="danger"
        loading={deletingExpense}
        onConfirm={handleConfirmDeleteExpense}
      />

      {/* Delete Loan Confirm */}
      <ConfirmDialog
        open={Boolean(loanToDelete)}
        onOpenChange={(open) => !open && setLoanToDelete(null)}
        title="Delete Loan"
        description={`Are you sure you want to delete this loan from ${loanToDelete?.lender_name}? This action cannot be undone.`}
        confirmLabel="Delete Loan"
        variant="danger"
        loading={deletingLoan}
        onConfirm={handleConfirmDeleteLoan}
      />

      {/* Delete Repayment Confirm */}
      <ConfirmDialog
        open={Boolean(repaymentToDelete)}
        onOpenChange={(open) => !open && setRepaymentToDelete(null)}
        title="Delete Loan Repayment"
        description={`Are you sure you want to delete this repayment of ${repaymentToDelete ? formatINR(repaymentToDelete.principal) : ''}? This will restore the loan's outstanding balance and automatically delete any linked interest expense.`}
        confirmLabel="Delete & Restore Balance"
        variant="danger"
        loading={deletingRepayment}
        onConfirm={handleConfirmDeleteRepayment}
      />
    </div>
  );
};
