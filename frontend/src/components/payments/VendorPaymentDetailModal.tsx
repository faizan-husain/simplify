import React, { useEffect, useState } from 'react';
import {
  Banknote,
  Building,
  CreditCard,
  FileText,
  Pencil,
  Receipt as ReceiptIcon,
  Smartphone,
  Trash2,
} from 'lucide-react';
import { supabase } from '../../lib/supabase';
import { formatINR } from '../../lib/money';
import { formatDate } from '../../lib/dates';
import { getErrorMessage } from '../../i18n';
import { Dialog } from '../ui/Dialog';
import { Button } from '../ui/Button';
import { useToast } from '../ui/Toast';
import { EditedIndicatorButton, EditHistoryModal } from '../ui/EditLogsBadge';

export interface VendorPaymentDetailModalProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  paymentId: string | null;
  onEdit?: (payment: any, allocations: any[]) => void;
  onDelete?: (payment: any) => void;
  onOpenVendorLedger?: (vendorId: string) => void;
}

function getModeLabel(mode?: string | null): string {
  switch (String(mode || '').toUpperCase()) {
    case 'CASH':
      return 'Cash';
    case 'BANK':
      return 'Bank Transfer';
    case 'UPI':
      return 'UPI';
    case 'CARD':
      return 'Card';
    case 'CHEQUE':
      return 'Cheque';
    default:
      return mode || 'Cash';
  }
}

function renderModeIcon(mode?: string | null) {
  switch (String(mode || '').toUpperCase()) {
    case 'CASH':
      return <Banknote className="w-4 h-4 text-[#0F766E] shrink-0" />;
    case 'UPI':
      return <Smartphone className="w-4 h-4 text-[#0F766E] shrink-0" />;
    case 'CARD':
      return <CreditCard className="w-4 h-4 text-slate-700 shrink-0" />;
    case 'CHEQUE':
      return <ReceiptIcon className="w-4 h-4 text-slate-700 shrink-0" />;
    default:
      return <Building className="w-4 h-4 text-[#0F766E] shrink-0" />;
  }
}

export const VendorPaymentDetailModal: React.FC<VendorPaymentDetailModalProps> = ({
  open,
  onOpenChange,
  paymentId,
  onEdit,
  onDelete,
  onOpenVendorLedger,
}) => {
  const { showToast } = useToast();
  const [loading, setLoading] = useState(false);
  const [detail, setDetail] = useState<any | null>(null);
  const [logsOpen, setLogsOpen] = useState(false);

  useEffect(() => {
    if (!open || !paymentId) return;
    let active = true;
    const loadDetail = async () => {
      setLoading(true);
      try {
        const { data, error } = await supabase.rpc('get_vendor_payment_detail', {
          p_payment_id: paymentId,
        });
        if (!active) return;
        if (error) {
          showToast(getErrorMessage(error.message || error.code), 'error');
          setDetail(null);
        } else {
          setDetail(data);
        }
      } catch (err: any) {
        if (!active) return;
        showToast(getErrorMessage(err?.message || ''), 'error');
        setDetail(null);
      } finally {
        if (active) setLoading(false);
      }
    };
    void loadDetail();
    return () => {
      active = false;
    };
  }, [open, paymentId, showToast]);

  const payment = detail?.payment;
  const vendor = detail?.vendor;
  const allocations: any[] = Array.isArray(detail?.allocations) ? detail.allocations : [];

  const kindLabel =
    payment?.payment_kind === 'ADVANCE'
      ? 'Vendor Advance'
      : payment?.payment_kind === 'DIRECT_PAYMENT'
        ? 'Direct Payment'
        : 'Bill Payment';

  const isCash = String(payment?.mode || '').toUpperCase() === 'CASH';
  const bankTitle = payment?.bank_name
    ? `${payment.bank_name}${payment.bank_account_name ? ` · ${payment.bank_account_name}` : ''}${payment.bank_account_number ? ` (${payment.bank_account_number})` : ''
    }`
    : 'Bank account not linked';

  // Hide auto-generated "Bill Payment · VB-XXXX" description when bills are already listed right below
  const showDescriptionLine =
    Boolean(payment?.description) &&
    !(
      allocations.length > 0 &&
      String(payment.description).trim().startsWith('Bill Payment ·')
    );

  return (
    <>
      <Dialog
        open={open}
        onOpenChange={onOpenChange}
        title={payment?.number ? `Payment #${payment.number}` : 'Vendor Payment'}
        description={
          vendor?.name
            ? `${formatDate(payment?.payment_date || new Date())} · ${kindLabel}`
            : undefined
        }
        className="sm:max-w-[500px]"
      >
        {loading && !payment ? (
          <div className="py-10 text-center text-xs text-slate-500">Loading payment details...</div>
        ) : !payment ? (
          <div className="py-8 text-center text-xs text-slate-500">Payment details unavailable.</div>
        ) : (
          <div className="space-y-4">
            {/* Hero Summary Strip — crisp borderless light grey visible on white */}
            <div className="px-4 py-3.5 rounded-2xl bg-[#EEF0F3] border-0 flex items-center justify-between gap-3">
              <div className="min-w-0 space-y-0.5">
                <div className="flex flex-wrap items-center gap-2">
                  <button
                    type="button"
                    onClick={() => {
                      if (vendor?.id && onOpenVendorLedger) {
                        onOpenChange(false);
                        onOpenVendorLedger(vendor.id);
                      }
                    }}
                    className="font-bold text-slate-900 text-base hover:text-[#0F766E] truncate cursor-pointer transition-colors"
                  >
                    {vendor?.name || 'Vendor'}
                  </button>
                  <EditedIndicatorButton
                    editCount={payment.edit_count}
                    entityType="VENDOR_PAYMENT"
                    entityId={payment.id}
                    recordLabel={`Payment ${payment.number || ''}`}
                    onOpenLogs={() => setLogsOpen(true)}
                  />
                </div>
                <div className="text-xs text-slate-500 truncate">
                  {vendor?.mobile ? `${vendor.mobile} · ` : ''}
                  {payment.recorded_by_name ? `By ${payment.recorded_by_name}` : kindLabel}
                </div>
              </div>

              <div className="text-right shrink-0">
                <div className="text-lg sm:text-xl font-bold text-rose-600 tabular-nums">
                  -{formatINR(payment.amount)}
                </div>
              </div>
            </div>

            {/* Quiet Transaction Details */}
            <div className="px-4 py-3 rounded-2xl bg-[#EEF0F3] border-0 space-y-2 text-xs">
              <div className="flex items-center justify-between gap-3">
                <span className="text-slate-600 font-medium">Paid via</span>
                <div className="flex items-center gap-1.5 font-semibold text-slate-900">
                  {renderModeIcon(payment.mode)}
                  <span>{getModeLabel(payment.mode)}</span>
                  {!isCash && (
                    <span className="text-slate-600 font-medium">· {bankTitle}</span>
                  )}
                </div>
              </div>

              {payment.reference && (
                <div className="flex items-center justify-between gap-3 pt-1.5 border-t border-slate-200/80">
                  <span className="text-slate-600 font-medium">Reference / UTR</span>
                  <span className="font-mono font-semibold text-slate-900">{payment.reference}</span>
                </div>
              )}

              {showDescriptionLine && (
                <div className="flex items-center justify-between gap-3 pt-1.5 border-t border-slate-200/80">
                  <span className="text-slate-600 font-medium">Description</span>
                  <span className="font-medium text-slate-900 text-right">{payment.description}</span>
                </div>
              )}

              {payment.notes && (
                <div className="flex items-start justify-between gap-3 pt-1.5 border-t border-slate-200/80">
                  <span className="text-slate-600 font-medium shrink-0">Notes</span>
                  <span className="italic text-slate-700 text-right">{payment.notes}</span>
                </div>
              )}
            </div>

            {/* Allocated Vendor Bills */}
            <div className="space-y-2">
              <div className="flex items-center justify-between px-0.5">
                <span className="text-xs font-semibold text-slate-700">
                  {allocations.length > 0
                    ? `Bills Settled (${allocations.length})`
                    : 'Allocation'}
                </span>
                {Number(payment.unallocated_amount || 0) > 0 && (
                  <span className="text-[11px] font-semibold px-2.5 py-0.5 rounded-full bg-[#EAF2F1] text-[#0F766E] border-0 tabular-nums">
                    Advance: {formatINR(payment.unallocated_amount)}
                  </span>
                )}
              </div>

              {allocations.length === 0 ? (
                <div className="px-4 py-3 rounded-2xl bg-[#EEF0F3] border-0 text-xs text-slate-600">
                  {payment.payment_kind === 'ADVANCE'
                    ? `Held as unused Vendor Advance (${formatINR(payment.amount)}).`
                    : payment.linked_invoice_number
                      ? `Linked to Customer Bill #${payment.linked_invoice_number}.`
                      : 'Direct vendor payment (not tied to a vendor bill).'}
                </div>
              ) : (
                <div className="rounded-2xl bg-[#EEF0F3] border-0 overflow-hidden divide-y divide-slate-200/80">
                  {allocations.map((a) => (
                    <div key={a.id} className="px-4 py-3 flex items-center justify-between gap-3 text-xs">
                      <div className="min-w-0 flex-1 space-y-0.5">
                        <div className="flex flex-wrap items-center gap-1.5">
                          <FileText className="w-3.5 h-3.5 text-slate-400 shrink-0" />
                          <span className="font-mono font-bold text-slate-900">{a.bill_number}</span>
                          {a.vendor_invoice_no && (
                            <span className="text-[11px] text-slate-500">#{a.vendor_invoice_no}</span>
                          )}
                          {a.allocation_type === 'ADVANCE' && (
                            <span className="text-[10px] font-semibold px-1.5 py-0.5 rounded-md bg-[#EAF2F1] text-[#0F766E]">
                              Advance Applied
                            </span>
                          )}
                        </div>
                        <div className="text-[11.5px] text-slate-600 truncate pl-5" title={a.bill_description}>
                          {a.bill_description}
                        </div>
                        <div className="text-[11px] text-slate-400 pl-5">
                          {formatDate(a.bill_date)} · Total {formatINR(a.bill_amount)} ·{' '}
                          {a.bill_status === 'CANCELLED' ? (
                            'Cancelled'
                          ) : Number(a.bill_balance) > 0 ? (
                            <span className="text-rose-600 font-medium">Due {formatINR(a.bill_balance)}</span>
                          ) : (
                            <span className="text-emerald-600 font-medium">Paid</span>
                          )}
                        </div>
                      </div>

                      <div className="text-right shrink-0 tabular-nums">
                        <div className="text-sm font-bold text-slate-900">{formatINR(a.amount)}</div>
                      </div>
                    </div>
                  ))}
                  {allocations.length > 1 && (
                    <div className="px-4 py-2.5 flex items-center justify-between text-xs font-semibold text-slate-600 tabular-nums">
                      <span>Total Allocated</span>
                      <span className="text-slate-900">{formatINR(payment.allocated_total || 0)}</span>
                    </div>
                  )}
                </div>
              )}
            </div>

            {/* Quiet Action Bar */}
            <div className="pt-2 border-t border-slate-100 flex items-center justify-between gap-2">
              <div>
                {onDelete && (
                  <Button
                    type="button"
                    variant="ghost"
                    size="sm"
                    onClick={() => {
                      onOpenChange(false);
                      onDelete(payment);
                    }}
                    className="text-rose-600 hover:bg-rose-50 hover:text-rose-700 text-xs font-semibold h-9 px-3"
                  >
                    <Trash2 className="w-3.5 h-3.5 mr-1.5" />
                    Delete
                  </Button>
                )}
              </div>

              <div className="flex items-center gap-2">
                {onEdit && (
                  <Button
                    type="button"
                    variant="primary"
                    size="sm"
                    onClick={() => {
                      onOpenChange(false);
                      onEdit(payment, allocations);
                    }}
                    className="text-xs font-semibold h-9 px-4"
                  >
                    <Pencil className="w-3.5 h-3.5 mr-1.5" />
                    Edit Payment
                  </Button>
                )}
              </div>
            </div>
          </div>
        )}
      </Dialog>

      {logsOpen && payment && (
        <EditHistoryModal
          open={logsOpen}
          onOpenChange={setLogsOpen}
          entityType="VENDOR_PAYMENT"
          entityId={payment.id}
          recordLabel={`Payment ${payment.number || ''}`}
        />
      )}
    </>
  );
};
