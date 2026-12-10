import React, { useEffect, useState } from 'react';
import {
  Ban,
  Building2,
  Download,
  FilePlus2,
  Pencil,
  Plus,
  Printer,
  Share2,
  Trash2,
} from 'lucide-react';
import { supabase } from '../../lib/supabase';
import { useAuth } from '../../context/AuthContext';
import { formatINR } from '../../lib/money';
import { formatDate, formatInputDate, getLedgerPeriodBounds } from '../../lib/dates';
import { toWhatsAppNumber } from '../../lib/phone';
import { buildVendorLedgerEntriesWithBalances } from '../documents/pdf/templates/StatementPdf';
import { getErrorMessage } from '../../i18n';
import { Dialog } from '../ui/Dialog';
import { Button } from '../ui/Button';
import { SegmentedControl } from '../ui/SegmentedControl';
import { ConfirmDialog } from '../ui/ConfirmDialog';
import { useToast } from '../ui/Toast';
import { renderPdf } from '../documents/pdf/render';
import { buildPdfFilename, printPdf, savePdf } from '../documents/pdf/actions';
import { simplifyScriptLogo } from '../documents/pdf/assets';
import { VendorFormSheet, VendorRecord } from '../vendors/VendorFormSheet';
import { NewVendorBillSheet, VendorBillRecord } from './NewVendorBillSheet';
import { PayVendorSheet, EditableVendorPayment } from './PayVendorSheet';
import { VendorPaymentDetailModal } from './VendorPaymentDetailModal';
import { EditedIndicatorButton } from '../ui/EditLogsBadge';

export interface VendorDetailModalProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  vendorId: string | null;
  onRecordPayment?: (vendorId: string) => void;
  onVendorUpdated?: () => void;
}

type PeriodType = 'TODAY' | 'MONTH' | 'YEAR' | 'ALL' | 'CUSTOM';
type DetailTab = 'LEDGER' | 'BILLS' | 'PAYMENTS';

export const VendorDetailModal: React.FC<VendorDetailModalProps> = ({
  open,
  onOpenChange,
  vendorId,
  onVendorUpdated,
}) => {
  const { business } = useAuth();
  const { showToast } = useToast();

  const [loading, setLoading] = useState(false);
  const [period, setPeriod] = useState<PeriodType>('YEAR');
  const [activeTab, setActiveTab] = useState<DetailTab>('LEDGER');
  const [customFrom, setCustomFrom] = useState(() => {
    const d = new Date();
    d.setDate(d.getDate() - 30);
    return formatInputDate(d);
  });
  const [customTo, setCustomTo] = useState('');

  const [vendor, setVendor] = useState<VendorRecord | null>(null);
  const [summary, setSummary] = useState<any | null>(null);
  const [bills, setBills] = useState<any[]>([]);
  const [payments, setPayments] = useState<any[]>([]);
  const [entries, setEntries] = useState<any[]>([]);

  const [isEditVendorOpen, setIsEditVendorOpen] = useState(false);
  const [isDeleteVendorOpen, setIsDeleteVendorOpen] = useState(false);
  const [deletingVendor, setDeletingVendor] = useState(false);

  const [isNewBillOpen, setIsNewBillOpen] = useState(false);
  const [editingBill, setEditingBill] = useState<VendorBillRecord | null>(null);

  const [isPayOpen, setIsPayOpen] = useState(false);
  const [payInitialMode, setPayInitialMode] = useState<'BILL_PAYMENT' | 'ADVANCE' | 'APPLY_ADVANCE'>('BILL_PAYMENT');
  const [payBillId, setPayBillId] = useState<string | null>(null);
  const [editingPayment, setEditingPayment] = useState<EditableVendorPayment | null>(null);
  const [detailPaymentId, setDetailPaymentId] = useState<string | null>(null);

  const [cancelBillTarget, setCancelBillTarget] = useState<any | null>(null);
  const [cancelReason, setCancelReason] = useState('');
  const [cancellingBill, setCancellingBill] = useState(false);

  const [deletePaymentTarget, setDeletePaymentTarget] = useState<any | null>(null);
  const [deletingPayment, setDeletingPayment] = useState(false);

  const getDateRange = (): { from: string | null; to: string | null; closingDate: string } => {
    const { fromDate, toDate, closingDate } = getLedgerPeriodBounds(period, customFrom, customTo);
    return { from: fromDate, to: toDate, closingDate };
  };

  const getPeriodLabel = () => {
    return getLedgerPeriodBounds(period, customFrom, customTo).label;
  };

  const fetchVendor = async () => {
    if (!vendorId) return;
    setLoading(true);
    try {
      const { from, to, closingDate } = getDateRange();
      const { data, error } = await supabase.rpc('vendor_ledger', {
        p_vendor_id: vendorId,
        p_from_date: from,
        p_to_date: to,
      });
      if (error) throw error;
      if (data) {
        const d = data as any;
        setVendor(d.vendor || null);
        const nextSummary = {
          opening_balance: Number(d.opening_balance || 0),
          closing_balance: Number(d.closing_balance || 0),
          total_billed: Number(d.total_billed || 0),
          total_paid: Number(d.total_paid || 0),
          total_allocated_paid: Number(d.total_allocated_paid ?? d.total_paid ?? 0),
          cash_paid: Number(d.cash_paid || 0),
          bank_paid: Number(d.bank_paid || 0),
          total_payable: Number(d.total_payable || 0),
          overdue_amount: Number(d.overdue_amount || 0),
          advance_balance: Number(d.advance_balance || 0),
          payment_count: (d.payments || []).length,
        };
        setSummary(nextSummary);
        setBills(d.bills || []);
        setPayments(d.payments || []);
        setEntries(
          buildVendorLedgerEntriesWithBalances({
            entries: d.entries || [],
            summary: nextSummary,
            fromDate: from,
            toDate: to,
            closingDate,
          })
        );
      }
    } catch (err: any) {
      showToast(getErrorMessage(err.message), 'error');
    } finally {
      setLoading(false);
    }
  };

  useEffect(() => {
    if (open && vendorId) fetchVendor();
    else if (!open) {
      setVendor(null);
      setSummary(null);
      setBills([]);
      setPayments([]);
      setEntries([]);
    }
  }, [open, vendorId, period]);

  const handleDeleteVendor = async () => {
    if (!vendorId) return;
    setDeletingVendor(true);
    try {
      const { error } = await supabase.rpc('soft_delete', { p_table: 'vendors', p_id: vendorId });
      if (error) throw error;
      showToast('Vendor deleted', 'success');
      setIsDeleteVendorOpen(false);
      onOpenChange(false);
      onVendorUpdated?.();
    } catch (err: any) {
      showToast(getErrorMessage(err.message), 'error');
    } finally {
      setDeletingVendor(false);
    }
  };

  const handleConfirmCancelBill = async () => {
    if (!cancelBillTarget || !cancelReason.trim()) {
      showToast('Cancellation reason is required.', 'error');
      return;
    }
    setCancellingBill(true);
    try {
      const { data, error } = await supabase.rpc('cancel_vendor_bill', {
        id: cancelBillTarget.id,
        reason: cancelReason.trim(),
      });
      if (error) throw error;
      const released = Number((data as any)?.released_advance_amount || 0);
      showToast(released > 0 ? `Cancelled. ${formatINR(released)} moved to Advance.` : 'Bill cancelled.', 'success');
      setCancelBillTarget(null);
      setCancelReason('');
      fetchVendor();
      onVendorUpdated?.();
    } catch (err: any) {
      showToast(getErrorMessage(err.message || err.code), 'error');
    } finally {
      setCancellingBill(false);
    }
  };

  const handleDeletePayment = async () => {
    if (!deletePaymentTarget) return;
    setDeletingPayment(true);
    try {
      const { error } = await supabase.rpc('delete_vendor_payment', { id: deletePaymentTarget.id });
      if (error) throw error;
      showToast('Payment deleted & bill balances reopened', 'success');
      setDeletePaymentTarget(null);
      fetchVendor();
      onVendorUpdated?.();
    } catch (err: any) {
      showToast(getErrorMessage(err.message || err.code), 'error');
    } finally {
      setDeletingPayment(false);
    }
  };

  const handleShareWhatsApp = () => {
    const waDigits = toWhatsAppNumber(vendor?.whatsapp || vendor?.mobile);
    if (!waDigits) {
      showToast('No mobile or WhatsApp number saved.', 'error');
      return;
    }
    const bizName = business?.name || 'Simplify Business';
    const message =
      `*Vendor Statement — ${bizName}*\n` +
      `Vendor: *${vendor?.name}*\n` +
      `Period: ${getPeriodLabel()}\n\n` +
      `Billed: ${formatINR(summary?.total_billed || 0)}\n` +
      `Paid: ${formatINR(summary?.total_paid || 0)}\n` +
      `Payable Due: *${formatINR(summary?.total_payable || 0)}*\n` +
      (Number(summary?.advance_balance || 0) > 0 ? `Advance: ${formatINR(summary?.advance_balance || 0)}\n` : '');
    window.open(`https://wa.me/${waDigits}?text=${encodeURIComponent(message)}`, '_blank', 'noopener,noreferrer');
  };

  const generateStatementBlob = async () => {
    const [{ StatementPdf, buildVendorLedgerStatementProps }, sLogo] = await Promise.all([
      import('../documents/pdf/templates/StatementPdf'),
      simplifyScriptLogo(),
    ]);
    const { fromDate, toDate, closingDate, label } = getLedgerPeriodBounds(period, customFrom, customTo);
    const props = buildVendorLedgerStatementProps({
      business,
      vendor,
      periodLabel: label,
      summary,
      payments,
      bills,
      entries,
      fromDate,
      toDate,
      closingDate,
    });
    return renderPdf(<StatementPdf {...props} simplifyLogo={sLogo} businessLogo={null} />);
  };

  const handleExportPDF = async () => {
    try {
      const blob = await generateStatementBlob();
      savePdf(blob, buildPdfFilename(`Vendor-Statement-${vendor?.name || 'Vendor'}`, period));
      showToast('PDF saved', 'success');
    } catch {
      showToast('Failed to generate PDF.', 'error');
    }
  };

  const handlePrint = async () => {
    try {
      const blob = await generateStatementBlob();
      printPdf(blob);
    } catch {
      showToast('Failed to print.', 'error');
    }
  };

  return (
    <>
      <Dialog
        open={open}
        onOpenChange={onOpenChange}
        title={vendor?.name || 'Vendor Statement'}
        description={[vendor?.mobile, vendor?.city].filter(Boolean).join(' · ') || undefined}
        className="sm:max-w-[820px]"
      >
        <div className="space-y-4">
          {/* Top Bar: Period Filter (left) + Statement Actions (right) — never wraps or clips */}
          <div className="no-print flex flex-col gap-2.5 p-2.5 bg-[#EEF0F3] rounded-xl">
            <div className="flex flex-col sm:flex-row sm:items-center justify-between gap-2.5">
              <div className="overflow-x-auto max-w-full">
                <SegmentedControl
                  value={period}
                  onChange={(val) => setPeriod(val as PeriodType)}
                  options={[
                    { label: 'Today', value: 'TODAY' },
                    { label: 'Month', value: 'MONTH' },
                    { label: 'This FY', value: 'YEAR' },
                    { label: 'All Time', value: 'ALL' },
                    { label: 'Custom', value: 'CUSTOM' },
                  ]}
                />
              </div>

              <div className="flex items-center gap-1.5 shrink-0 sm:ml-auto">
                <button
                  type="button"
                  onClick={handleShareWhatsApp}
                  disabled={!toWhatsAppNumber(vendor?.whatsapp || vendor?.mobile)}
                  title="Send statement via WhatsApp"
                  className="h-8 px-2.5 rounded-xl bg-white hover:bg-emerald-50 text-emerald-700 text-xs font-semibold shadow-2xs flex items-center gap-1 cursor-pointer disabled:opacity-45 whitespace-nowrap"
                >
                  <Share2 className="w-3.5 h-3.5" />
                  <span>WhatsApp</span>
                </button>

                <button
                  type="button"
                  onClick={handleExportPDF}
                  disabled={loading}
                  title="Save Statement PDF"
                  className="h-8 px-2.5 rounded-xl bg-white hover:bg-slate-50 text-slate-700 text-xs font-semibold shadow-2xs flex items-center gap-1 cursor-pointer whitespace-nowrap"
                >
                  <Download className="w-3.5 h-3.5" />
                  <span>PDF</span>
                </button>

                <button
                  type="button"
                  onClick={handlePrint}
                  disabled={loading}
                  title="Print Statement"
                  className="h-8 w-8 rounded-xl bg-white hover:bg-slate-50 text-slate-700 text-xs font-semibold shadow-2xs flex items-center justify-center cursor-pointer shrink-0"
                >
                  <Printer className="w-3.5 h-3.5" />
                </button>
              </div>
            </div>

            {period === 'CUSTOM' && (
              <div className="flex flex-wrap items-center gap-2 pt-2 border-t border-slate-200/60 text-xs">
                <input
                  type="date"
                  value={customFrom}
                  onChange={(e) => setCustomFrom(e.target.value)}
                  className="px-2.5 py-1 rounded-xl bg-white text-xs text-slate-800 shadow-2xs"
                />
                <span className="text-slate-400">to</span>
                <input
                  type="date"
                  value={customTo}
                  onChange={(e) => setCustomTo(e.target.value)}
                  className="px-2.5 py-1 rounded-xl bg-white text-xs text-slate-800 shadow-2xs"
                />
                <Button size="sm" variant="primary" onClick={fetchVendor} className="h-7 text-xs px-3 border-0">
                  Apply
                </Button>
              </div>
            )}
          </div>

          {/* Vendor Header Card with Quick Actions (New Bill, Pay, Edit, Delete) */}
          <div className="p-3.5 bg-[#EEF0F3] rounded-xl flex flex-col sm:flex-row sm:items-center justify-between gap-3 text-xs">
            <div className="flex items-center gap-2.5 min-w-0">
              <div className="w-9 h-9 rounded-xl bg-white text-accent flex items-center justify-center shrink-0 shadow-2xs">
                <Building2 className="w-5 h-5" />
              </div>
              <div className="min-w-0">
                <h3 className="font-semibold text-text text-sm truncate">{vendor?.name || 'Vendor'}</h3>
                <p className="text-[11px] text-text-muted mt-0.5 truncate">
                  {[vendor?.mobile, vendor?.city, getPeriodLabel()].filter(Boolean).join(' · ')}
                </p>
              </div>
            </div>

            <div className="flex items-center gap-1.5 shrink-0">
              <Button
                variant="outline"
                size="sm"
                onClick={() => {
                  setEditingBill(null);
                  setIsNewBillOpen(true);
                }}
                className="h-8 border-0 bg-white text-slate-800 shadow-2xs whitespace-nowrap"
              >
                <FilePlus2 className="w-3.5 h-3.5 mr-1 text-[#0F766E]" />
                New Bill
              </Button>

              <Button
                variant="primary"
                size="sm"
                onClick={() => {
                  setPayBillId(null);
                  setPayInitialMode('BILL_PAYMENT');
                  setIsPayOpen(true);
                }}
                className="h-8 whitespace-nowrap"
              >
                <Plus className="w-3.5 h-3.5 mr-1" />
                Pay
              </Button>

              <button
                type="button"
                onClick={() => setIsEditVendorOpen(true)}
                title="Edit Vendor"
                className="h-8 w-8 rounded-xl bg-white hover:bg-[#EAF2F1] text-slate-700 hover:text-[#0F766E] shadow-2xs flex items-center justify-center cursor-pointer shrink-0"
              >
                <Pencil className="w-3.5 h-3.5" />
              </button>

              <button
                type="button"
                onClick={() => setIsDeleteVendorOpen(true)}
                title="Delete Vendor"
                className="h-8 w-8 rounded-xl bg-rose-50 hover:bg-rose-100 text-rose-600 shadow-2xs flex items-center justify-center cursor-pointer shrink-0"
              >
                <Trash2 className="w-3.5 h-3.5" />
              </button>
            </div>
          </div>

          {/* 4 Quiet Summary Cards */}
          <div className="grid grid-cols-2 sm:grid-cols-4 gap-2.5 text-xs">
            <div className="bg-[#F8FAFC] p-3.5 rounded-2xl border-0 shadow-2xs">
              <div className="text-slate-500 font-medium">Billed</div>
              <div className="text-lg font-bold text-slate-900 tabular-nums mt-0.5">
                {formatINR(summary?.total_billed || 0)}
              </div>
            </div>
            <div className="bg-[#F8FAFC] p-3.5 rounded-2xl border-0 shadow-2xs">
              <div className="text-slate-500 font-medium">Paid</div>
              <div className="text-lg font-bold text-slate-900 tabular-nums mt-0.5">
                {formatINR(summary?.total_paid || 0)}
              </div>
            </div>
            <div className="bg-[#F8FAFC] p-3.5 rounded-2xl border-0 shadow-2xs">
              <div className="text-slate-500 font-medium">Payable Due</div>
              <div
                className={`text-lg font-bold tabular-nums mt-0.5 ${
                  Number(summary?.total_payable || 0) > 0 ? 'text-rose-600' : 'text-emerald-600'
                }`}
              >
                {formatINR(summary?.total_payable || 0)}
              </div>
            </div>
            <div className="bg-[#F8FAFC] p-3.5 rounded-2xl border-0 shadow-2xs">
              <div className="text-slate-500 font-medium">Advance</div>
              <div className="text-lg font-bold text-[#0F766E] tabular-nums mt-0.5">
                {formatINR(summary?.advance_balance || 0)}
              </div>
            </div>
          </div>

          <div className="flex items-center justify-between gap-2">
            <SegmentedControl
              value={activeTab}
              onChange={(v) => setActiveTab(v as DetailTab)}
              options={[
                { value: 'LEDGER', label: 'Ledger' },
                { value: 'BILLS', label: 'Bills' },
                { value: 'PAYMENTS', label: 'Payments' },
              ]}
            />
            <span className="text-xs text-text-muted">
              {activeTab === 'LEDGER'
                ? `${entries.length} entries`
                : activeTab === 'BILLS'
                  ? `${bills.length} bills`
                  : `${payments.length} payments`}
            </span>
          </div>

          {loading ? (
            <div className="p-8 text-center text-xs text-text-muted">Loading...</div>
          ) : activeTab === 'LEDGER' ? (
            entries.length === 0 ? (
              <div className="p-8 text-center text-xs text-slate-500 bg-slate-50 rounded-2xl">
                No transactions in this period.
              </div>
            ) : (
              <div className="rounded-2xl overflow-x-auto text-xs bg-white shadow-[0_2px_8px_rgba(0,0,0,0.04)]">
                <table className="w-full text-left min-w-[540px]">
                  <thead className="bg-slate-50 text-slate-500 uppercase border-b border-slate-100 text-[10px] tracking-wider font-semibold">
                    <tr>
                      <th className="py-2.5 px-3">Date</th>
                      <th className="py-2.5 px-3">Particulars</th>
                      <th className="py-2.5 px-3 text-right">Billed (+)</th>
                      <th className="py-2.5 px-3 text-right">Paid (-)</th>
                      <th className="py-2.5 px-3 text-right">Balance</th>
                    </tr>
                  </thead>
                  <tbody className="divide-y divide-slate-100">
                    {entries.map((row) => {
                      const isOpening = row.entry_type === 'OPENING_BALANCE';
                      const isClosing = row.entry_type === 'CLOSING_BALANCE';
                      const bill = row.entry_type === 'BILL' ? bills.find((b) => String(b.id) === String(row.id)) : null;
                      const billItems: any[] = Array.isArray(bill?.items) ? bill.items : [];
                      const discAmt = Number(bill?.discount_amount || 0);
                      return (
                      <tr
                        key={`${row.entry_type}-${row.id}`}
                        className={`align-top ${
                          isOpening || isClosing
                            ? 'bg-slate-50/90 font-medium'
                            : 'hover:bg-slate-50/70'
                        }`}
                      >
                        <td className="py-2.5 px-3 text-slate-500 whitespace-nowrap">{formatDate(row.txn_date)}</td>
                        <td className="py-2.5 px-3">
                          {isOpening || isClosing ? (
                            <>
                              <div className="font-semibold text-slate-900">{row.description}</div>
                              <div className="text-[11px] text-slate-400 mt-0.5">{row.ref_no}</div>
                            </>
                          ) : (
                            <>
                              {billItems.length > 1 ? (
                                <div className="space-y-1 text-slate-900 max-w-[280px]">
                                  {billItems.map((it: any, idx: number) => (
                                    <div key={it.id || idx} className="flex items-start justify-between gap-6">
                                      <span className="font-medium leading-snug">
                                        {idx + 1}. {it.description}
                                      </span>
                                      <span className="font-medium tabular-nums shrink-0 leading-snug">
                                        {formatINR(it.amount)}
                                      </span>
                                    </div>
                                  ))}
                                </div>
                              ) : (
                                <div className="font-medium text-slate-900">{row.description}</div>
                              )}
                              <div className="text-[11px] text-slate-400 mt-0.5">
                                {row.ref_no}
                                {row.mode ? ` · ${row.mode}` : ''}
                              </div>
                            </>
                          )}
                        </td>
                        <td className="py-2.5 px-3 text-right font-semibold tabular-nums text-slate-800">
                          <div>{Number(row.debit_payable) > 0 ? formatINR(row.debit_payable) : '—'}</div>
                          {discAmt > 0 && (
                            <div className="text-[10px] font-medium text-[#0F766E]">
                              Disc -{formatINR(discAmt)}
                            </div>
                          )}
                        </td>
                        <td className="py-2.5 px-3 text-right font-semibold tabular-nums text-emerald-700">
                          <div>
                            {Number(row.cash_paid) > 0
                              ? formatINR(row.cash_paid)
                              : Number(row.credit_payable) > 0
                                ? formatINR(row.credit_payable)
                                : '—'}
                          </div>
                          {row.entry_type === 'BILL_PAYMENT' && Number(row.advance_impact || 0) > 0 && (
                            <div className="text-[10px] font-medium text-[#0F766E]">
                              +{formatINR(row.advance_impact)} Adv
                            </div>
                          )}
                          {row.entry_type === 'ADVANCE' && (
                            <div className="text-[10px] font-medium text-[#0F766E]">To Advance</div>
                          )}
                        </td>
                        <td className="py-2.5 px-3 text-right font-bold tabular-nums text-slate-900">
                          {formatINR(row.running_balance || 0)}
                        </td>
                      </tr>
                      );
                    })}
                  </tbody>
                </table>
              </div>
            )
          ) : activeTab === 'BILLS' ? (
            bills.length === 0 ? (
              <div className="p-8 text-center text-xs text-slate-500 bg-slate-50 rounded-2xl">
                No vendor bills in this period.
              </div>
            ) : (
              <div className="space-y-2">
                {bills.map((b) => (
                  <div
                    key={b.id}
                    className="p-3.5 rounded-2xl bg-white shadow-[0_2px_8px_rgba(0,0,0,0.04)] flex items-center justify-between gap-3 text-xs"
                  >
                    <div className="min-w-0 flex-1">
                      <div className="flex flex-wrap items-center gap-2">
                        <span className="font-semibold text-slate-900">{b.description}</span>
                        <span className="text-[11px] text-slate-400">{b.number}</span>
                        <EditedIndicatorButton
                          editCount={b.edit_count}
                          entityType="VENDOR_BILL"
                          entityId={b.id}
                          recordLabel={`Vendor Bill ${b.number}`}
                        />
                      </div>
                      <div className="text-[11px] text-slate-500 mt-0.5">
                        {formatDate(b.bill_date)}
                        {Array.isArray(b.items) && b.items.length > 1 ? ` · ${b.items.length} items` : ''}
                        {Number(b.discount_amount || 0) > 0 ? ` · Disc ${formatINR(b.discount_amount)}` : ''}
                        {b.status === 'CANCELLED'
                          ? ` · Cancelled (${b.cancel_reason || ''})`
                          : Number(b.balance) > 0
                            ? ` · Due ${formatINR(b.balance)}`
                            : ' · Paid'}
                      </div>
                    </div>

                    <div className="flex items-center gap-2 shrink-0">
                      <span className="font-bold text-slate-900 tabular-nums">{formatINR(b.amount)}</span>
                      {b.status === 'ACTIVE' && (
                        <>
                          {Number(b.balance) > 0 && (
                            <button
                              type="button"
                              onClick={() => {
                                setPayBillId(b.id);
                                setPayInitialMode('BILL_PAYMENT');
                                setIsPayOpen(true);
                              }}
                              className="h-7 px-2.5 rounded-lg bg-[#0F766E] text-white font-semibold text-[11px] cursor-pointer"
                            >
                              Pay
                            </button>
                          )}
                          <button
                            type="button"
                            title="Edit Bill"
                            onClick={() => {
                              setEditingBill({ ...b, vendor_id: vendorId! });
                              setIsNewBillOpen(true);
                            }}
                            className="h-7 w-7 rounded-lg bg-slate-100 hover:bg-[#EAF2F1] text-slate-700 hover:text-[#0F766E] flex items-center justify-center cursor-pointer"
                          >
                            <Pencil className="w-3.5 h-3.5" />
                          </button>
                          <button
                            type="button"
                            onClick={() => {
                              setCancelBillTarget(b);
                              setCancelReason('');
                            }}
                            className="h-7 w-7 rounded-lg bg-rose-50 text-rose-600 flex items-center justify-center cursor-pointer"
                          >
                            <Ban className="w-3.5 h-3.5" />
                          </button>
                        </>
                      )}
                    </div>
                  </div>
                ))}
              </div>
            )
          ) : payments.length === 0 ? (
            <div className="p-8 text-center text-xs text-slate-500 bg-slate-50 rounded-2xl">
              No payments in this period.
            </div>
          ) : (
            <div className="space-y-2">
              {payments.map((p) => (
                <div
                  key={p.id}
                  onClick={() => setDetailPaymentId(p.id)}
                  className="p-3.5 rounded-2xl bg-white shadow-[0_2px_8px_rgba(0,0,0,0.04)] hover:shadow-[0_4px_12px_rgba(0,0,0,0.06)] transition-all flex items-center justify-between gap-3 text-xs cursor-pointer"
                >
                  <div className="min-w-0 flex-1">
                    <div className="flex flex-wrap items-center gap-2">
                      <span className="font-semibold text-slate-900">{p.description}</span>
                      <EditedIndicatorButton
                        editCount={p.edit_count}
                        entityType="VENDOR_PAYMENT"
                        entityId={p.id}
                        recordLabel={`Payment ${p.number || ''}`}
                      />
                    </div>
                    <div className="text-[11px] text-slate-500 mt-0.5">
                      {formatDate(p.payment_date)} · {p.mode}
                      {p.bank_name ? ` (${p.bank_name})` : ''}
                      {Number(p.unallocated_amount) > 0 ? ` · Adv ${formatINR(p.unallocated_amount)}` : ''}
                    </div>
                  </div>
                  <div className="flex items-center gap-1.5 shrink-0" onClick={(e) => e.stopPropagation()}>
                    <span className="font-bold text-rose-600 tabular-nums mr-1">-{formatINR(p.amount)}</span>
                    <button
                      type="button"
                      title="Edit Payment"
                      onClick={() => {
                        setEditingPayment({ ...p, vendor_id: p.vendor_id || vendorId! });
                        setPayBillId(null);
                        setIsPayOpen(true);
                      }}
                      className="h-7 w-7 rounded-lg bg-slate-100 hover:bg-[#EAF2F1] text-slate-700 hover:text-[#0F766E] flex items-center justify-center cursor-pointer"
                    >
                      <Pencil className="w-3.5 h-3.5" />
                    </button>
                    <button
                      type="button"
                      title="Delete Payment"
                      onClick={() => setDeletePaymentTarget(p)}
                      className="h-7 w-7 rounded-lg bg-rose-50 hover:bg-rose-100 text-rose-600 flex items-center justify-center cursor-pointer"
                    >
                      <Trash2 className="w-3.5 h-3.5" />
                    </button>
                  </div>
                </div>
              ))}
            </div>
          )}
        </div>
      </Dialog>

      <VendorFormSheet
        open={isEditVendorOpen}
        onOpenChange={setIsEditVendorOpen}
        vendor={vendor}
        onSaved={(updated) => {
          setVendor(updated);
          showToast('Vendor updated', 'success');
          fetchVendor();
          onVendorUpdated?.();
        }}
      />

      <NewVendorBillSheet
        open={isNewBillOpen}
        onOpenChange={(o) => {
          setIsNewBillOpen(o);
          if (!o) setEditingBill(null);
        }}
        prefillVendorId={vendorId}
        editingBill={editingBill}
        onSuccess={() => {
          fetchVendor();
          onVendorUpdated?.();
        }}
      />

      <PayVendorSheet
        open={isPayOpen}
        onOpenChange={(o) => {
          setIsPayOpen(o);
          if (!o) {
            setPayBillId(null);
            setEditingPayment(null);
          }
        }}
        prefillVendor={vendor ? { id: vendor.id, name: vendor.name, mobile: vendor.mobile } : null}
        prefillBillId={payBillId}
        initialMode={payInitialMode}
        editingPayment={editingPayment}
        onSuccess={() => {
          fetchVendor();
          onVendorUpdated?.();
        }}
      />

      <VendorPaymentDetailModal
        open={Boolean(detailPaymentId)}
        onOpenChange={(v) => !v && setDetailPaymentId(null)}
        paymentId={detailPaymentId}
        onEdit={(pay) => {
          setEditingPayment({ ...pay, vendor_id: pay.vendor_id || vendorId! });
          setPayBillId(null);
          setIsPayOpen(true);
        }}
        onDelete={(pay) => setDeletePaymentTarget(pay)}
      />

      <Dialog
        open={Boolean(cancelBillTarget)}
        onOpenChange={(v) => !v && setCancelBillTarget(null)}
        title={`Cancel Bill ${cancelBillTarget?.number || ''}`}
        description={
          Number(cancelBillTarget?.paid_amount || 0) > 0
            ? `Paid amount (${formatINR(cancelBillTarget.paid_amount)}) moves to Vendor Advance.`
            : undefined
        }
        className="sm:max-w-[420px]"
      >
        <div className="space-y-3">
          <input
            type="text"
            value={cancelReason}
            onChange={(e) => setCancelReason(e.target.value)}
            placeholder="Reason for cancellation..."
            className="w-full h-10 px-3 rounded-xl border border-slate-200 text-sm"
          />
          <div className="flex justify-end gap-2">
            <Button variant="ghost" onClick={() => setCancelBillTarget(null)}>
              Keep
            </Button>
            <Button
              variant="primary"
              loading={cancellingBill}
              onClick={handleConfirmCancelBill}
              className="bg-rose-600 hover:bg-rose-700 text-white"
            >
              Confirm Cancel
            </Button>
          </div>
        </div>
      </Dialog>

      <ConfirmDialog
        open={Boolean(deletePaymentTarget)}
        onOpenChange={(v) => !v && setDeletePaymentTarget(null)}
        title="Delete Payment?"
        description="This reverses allocations and reopens linked bill balances."
        confirmLabel="Delete Payment"
        onConfirm={handleDeletePayment}
        loading={deletingPayment}
        variant="danger"
      />

      <ConfirmDialog
        open={isDeleteVendorOpen}
        onOpenChange={setIsDeleteVendorOpen}
        title="Delete Vendor?"
        description="Vendors with bills or payments cannot be deleted."
        confirmLabel="Delete Vendor"
        onConfirm={handleDeleteVendor}
        loading={deletingVendor}
        variant="danger"
      />
    </>
  );
};
