import React, { useEffect, useMemo, useRef, useState } from 'react';
import { ChevronDown, ChevronUp, Plus, RotateCcw, Search, Trash2 } from 'lucide-react';
import { supabase } from '../../lib/supabase';
import { generateIdempotencyKey } from '../../lib/idempotency';
import { broadcastSync } from '../../lib/syncEvents';
import {
  computeBillTotals,
  computeLineAmount,
  Decimal,
  formatINR,
  validateQuantityPrecision,
} from '../../lib/money';
import { getErrorMessage } from '../../i18n';
import { Sheet } from '../ui/Sheet';
import { Input } from '../ui/Input';
import { Button } from '../ui/Button';
import { SegmentedControl } from '../ui/SegmentedControl';
import { useToast } from '../ui/Toast';
import { useOptionalAuth } from '../../context/AuthContext';
import { resolveDefaultBankId } from '../../lib/bankDefaults';
import { VendorFormSheet, VendorRecord } from '../vendors/VendorFormSheet';

export interface VendorBillItemRecord {
  id?: string;
  description: string;
  quantity: number;
  rate: number;
  amount: number;
}

export interface VendorBillRecord {
  id: string;
  vendor_id: string;
  number: string;
  vendor_invoice_no?: string | null;
  bill_date: string;
  due_date?: string | null;
  invoice_id?: string | null;
  description: string;
  subtotal?: number;
  discount_type?: 'NONE' | 'FLAT' | 'PERCENT';
  discount_value?: number;
  discount_amount?: number;
  amount: number;
  paid_amount: number;
  status: 'ACTIVE' | 'CANCELLED';
  notes?: string | null;
  vendors?: VendorRecord | null;
  items?: VendorBillItemRecord[];
  vendor_bill_items?: VendorBillItemRecord[];
}

interface VendorBillLineState {
  id: string;
  dbId?: string;
  description: string;
  quantity: string;
  rate: string;
}

const createEmptyLine = (description = '', rate = '', quantity = '1'): VendorBillLineState => ({
  id: Math.random().toString(36).substring(2, 9),
  description,
  quantity,
  rate,
});

export interface NewVendorBillSheetProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  prefillVendorId?: string | null;
  editingBill?: VendorBillRecord | null;
  onSuccess: (result?: any) => void;
}

export const NewVendorBillSheet: React.FC<NewVendorBillSheetProps> = ({
  open,
  onOpenChange,
  prefillVendorId,
  editingBill,
  onSuccess,
}) => {
  const { business } = useOptionalAuth();
  const { showToast } = useToast();
  const idempotencyKeyRef = useRef<string>(generateIdempotencyKey('vbill'));

  const [vendors, setVendors] = useState<VendorRecord[]>([]);
  const [vendorSearch, setVendorSearch] = useState('');
  const [vendorDropdownOpen, setVendorDropdownOpen] = useState(false);
  const [selectedVendor, setSelectedVendor] = useState<VendorRecord | null>(null);
  const [isNewVendorOpen, setIsNewVendorOpen] = useState(false);

  // Essential fields: multi-item lines, discount & bill date
  const [items, setItems] = useState<VendorBillLineState[]>([createEmptyLine()]);
  const [discountType, setDiscountType] = useState<'NONE' | 'FLAT' | 'PERCENT'>('NONE');
  const [discountValue, setDiscountValue] = useState('');
  const [billDate, setBillDate] = useState(() => new Date().toISOString().split('T')[0]);

  // Optional details collapsed by default for speed
  const [showOptional, setShowOptional] = useState(false);
  const [vendorInvoiceNo, setVendorInvoiceNo] = useState('');
  const [dueDate, setDueDate] = useState('');
  const [invoiceId, setInvoiceId] = useState('');
  const [notes, setNotes] = useState('');

  const [invoices, setInvoices] = useState<{ id: string; number: string; party_name: string }[]>([]);
  const [bankAccounts, setBankAccounts] = useState<any[]>([]);

  // Pay Later vs Pay Now
  const [payOption, setPayOption] = useState<'UNPAID' | 'PAY_NOW'>('UNPAID');
  const [payAmount, setPayAmount] = useState('');
  const [payAmountManual, setPayAmountManual] = useState(false);
  const [payMode, setPayMode] = useState<'CASH' | 'UPI' | 'CARD' | 'BANK' | 'CHEQUE'>('CASH');
  const [selectedBankId, setSelectedBankId] = useState('');
  const [payReference, setPayReference] = useState('');

  const [saving, setSaving] = useState(false);
  const [loadingPrevious, setLoadingPrevious] = useState(false);
  const [errorMsg, setErrorMsg] = useState<string | null>(null);
  const prevOpenRef = useRef(false);
  const lastEditIdRef = useRef<string | null>(null);

  const totals = useMemo(() => {
    const lineInputs = items.map((it) => ({
      quantity: it.quantity || '0',
      rate: it.rate || '0',
    }));
    const validDiscount = discountValue.trim() === '' ? '0' : discountValue;
    return computeBillTotals(lineInputs, discountType, validDiscount, '0');
  }, [items, discountType, discountValue]);

  useEffect(() => {
    if (payOption === 'PAY_NOW' && !payAmountManual) {
      const nextStr = totals.total.greaterThan(0) ? totals.total.toFixed(2).replace(/\.00$/, '') : '';
      setPayAmount(nextStr);
    }
  }, [totals.total, payOption, payAmountManual]);

  useEffect(() => {
    if (!open) {
      prevOpenRef.current = false;
      lastEditIdRef.current = null;
      return;
    }

    const editId = editingBill?.id || null;
    const isFreshOpen = !prevOpenRef.current || lastEditIdRef.current !== editId;
    prevOpenRef.current = true;
    lastEditIdRef.current = editId;

    if (!isFreshOpen) return;

    idempotencyKeyRef.current = generateIdempotencyKey('vbill');
    setErrorMsg(null);
    setVendorDropdownOpen(false);
    setPayAmountManual(false);

    if (editingBill) {
      setSelectedVendor(editingBill.vendors || null);
      setVendorSearch(editingBill.vendors?.name || '');
      setVendorInvoiceNo(editingBill.vendor_invoice_no || '');
      setBillDate(editingBill.bill_date);
      setDueDate(editingBill.due_date || '');
      setInvoiceId(editingBill.invoice_id || '');
      setNotes(editingBill.notes || '');
      setPayOption('UNPAID');
      setDiscountType(editingBill.discount_type || 'NONE');
      setDiscountValue(
        editingBill.discount_value && Number(editingBill.discount_value) > 0
          ? String(editingBill.discount_value)
          : ''
      );
      setShowOptional(
        Boolean(editingBill.vendor_invoice_no || editingBill.due_date || editingBill.invoice_id || editingBill.notes)
      );
      const inlineLines = editingBill.items || editingBill.vendor_bill_items;
      if (inlineLines && inlineLines.length > 0) {
        setItems(
          inlineLines.map((it) => ({
            id: it.id || Math.random().toString(36).substring(2, 9),
            dbId: it.id,
            description: it.description || '',
            quantity: String(it.quantity ?? 1),
            rate: String(it.rate ?? 0),
          }))
        );
      } else {
        const baseSubtotal = editingBill.subtotal && Number(editingBill.subtotal) > 0
          ? editingBill.subtotal
          : editingBill.amount;
        setItems([createEmptyLine(editingBill.description || '', String(baseSubtotal || ''), '1')]);
      }
    } else {
      setSelectedVendor(null);
      setVendorSearch('');
      setVendorInvoiceNo('');
      setBillDate(new Date().toISOString().split('T')[0]);
      setDueDate('');
      setItems([createEmptyLine()]);
      setDiscountType('NONE');
      setDiscountValue('');
      setInvoiceId('');
      setNotes('');
      setPayOption('UNPAID');
      setPayAmount('');
      setPayMode('CASH');
      setPayReference('');
      setShowOptional(false);
    }

    const loadLookups = async () => {
      const [{ data: vData }, { data: invData }, { data: bData }] = await Promise.all([
        supabase
          .from('vendors')
          .select('id, name, type, mobile, whatsapp, city')
          .is('deleted_at', null)
          .order('name', { ascending: true }),
        supabase
          .from('invoices')
          .select('id, number, party_name')
          .eq('status', 'ACTIVE')
          .is('deleted_at', null)
          .order('invoice_date', { ascending: false })
          .limit(30),
        supabase
          .from('bank_accounts')
          .select('*')
          .eq('active', true)
          .is('deleted_at', null)
          .order('bank_name', { ascending: true }),
      ]);

      const vList = (vData || []) as VendorRecord[];
      setVendors(vList);
      setInvoices((invData || []) as any[]);
      const bList = bData || [];
      setBankAccounts(bList);
      setSelectedBankId(resolveDefaultBankId(bList, business?.default_bank_account_id));

      if (editingBill) {
        const matched = vList.find((v) => v.id === editingBill.vendor_id) || editingBill.vendors || null;
        if (matched) {
          setSelectedVendor(matched);
          setVendorSearch(matched.name || '');
        }
        const inlineLines = editingBill.items || editingBill.vendor_bill_items;
        if (!inlineLines || inlineLines.length === 0) {
          const { data: fetchedItems } = await supabase
            .from('vendor_bill_items')
            .select('id, description, quantity, rate, amount')
            .eq('vendor_bill_id', editingBill.id)
            .is('deleted_at', null)
            .order('created_at', { ascending: true });
          const existingLines = (fetchedItems as VendorBillItemRecord[]) || [];
          if (existingLines.length > 0) {
            setItems(
              existingLines.map((it) => ({
                id: it.id || Math.random().toString(36).substring(2, 9),
                dbId: it.id,
                description: it.description || '',
                quantity: String(it.quantity ?? 1),
                rate: String(it.rate ?? 0),
              }))
            );
          }
        }
      } else if (prefillVendorId) {
        const pre = vList.find((v) => v.id === prefillVendorId) || null;
        if (pre) {
          setSelectedVendor(pre);
          setVendorSearch(pre.name || '');
        }
      }
    };

    loadLookups();
  }, [open, editingBill, prefillVendorId]);

  const filteredVendors = vendors.filter((v) => {
    if (!vendorSearch.trim()) return true;
    const q = vendorSearch.toLowerCase();
    return (
      v.name.toLowerCase().includes(q) ||
      (v.mobile && v.mobile.includes(q)) ||
      (v.city && v.city.toLowerCase().includes(q))
    );
  });

  const handleUpdateLine = (id: string, updates: Partial<VendorBillLineState>) => {
    setItems((prev) => prev.map((it) => (it.id === id ? { ...it, ...updates } : it)));
  };

  const handleAddLine = () => {
    const newLine = createEmptyLine();
    setItems((prev) => [...prev, newLine]);
    setTimeout(() => {
      const el = document.getElementById(`vb-item-desc-${newLine.id}`);
      if (el) el.focus();
    }, 40);
  };

  const handleRemoveLine = (id: string) => {
    if (items.length <= 1) {
      setItems([createEmptyLine()]);
      return;
    }
    setItems((prev) => prev.filter((it) => it.id !== id));
  };

  const handlePreventExtraDecimals = (e: React.KeyboardEvent<HTMLInputElement>) => {
    if (e.key === 'Enter') return;
    const val = e.currentTarget.value;
    const dotIndex = val.indexOf('.');
    if (dotIndex !== -1 && /^\d$/.test(e.key)) {
      const start = e.currentTarget.selectionStart ?? val.length;
      const end = e.currentTarget.selectionEnd ?? val.length;
      if (start === end && start > dotIndex && val.slice(dotIndex + 1).length >= 2) {
        e.preventDefault();
      }
    }
  };

  const handleQtyChange = (itemId: string, rawVal: string) => {
    let clean = rawVal.replace(/[^0-9.]/g, '');
    const parts = clean.split('.');
    if (parts.length > 2) {
      clean = parts[0] + '.' + parts.slice(1).join('');
    }
    const splitClean = clean.split('.');
    if (splitClean.length > 1 && splitClean[1].length > 2) {
      clean = splitClean[0] + '.' + splitClean[1].slice(0, 2);
    }
    handleUpdateLine(itemId, { quantity: clean });
  };

  const handleSameAsPreviousBill = async () => {
    setLoadingPrevious(true);
    setErrorMsg(null);
    try {
      const { data: latestBill, error } = await supabase
        .from('vendor_bills')
        .select('*, vendors(id, name, type, mobile, whatsapp, city), vendor_bill_items(id, description, quantity, rate, amount)')
        .is('deleted_at', null)
        .order('created_at', { ascending: false })
        .limit(1)
        .maybeSingle();

      if (error) throw error;
      if (!latestBill) {
        showToast('No previous vendor bill found', 'info');
        return;
      }

      const b = latestBill as any;
      const matchedVendor = vendors.find((v) => v.id === b.vendor_id) || b.vendors || null;
      if (matchedVendor) {
        setSelectedVendor(matchedVendor);
        setVendorSearch(matchedVendor.name || '');
        setVendorDropdownOpen(false);
      }

      const prevItems: VendorBillItemRecord[] = b.vendor_bill_items || [];
      if (prevItems.length > 0) {
        setItems(
          prevItems.map((it) => createEmptyLine(it.description || '', String(it.rate ?? 0), String(it.quantity ?? 1)))
        );
      } else {
        setItems([createEmptyLine(b.description || '', String(b.subtotal || b.amount || ''), '1')]);
      }

      setDiscountType((b.discount_type as any) || 'NONE');
      setDiscountValue(b.discount_value && Number(b.discount_value) > 0 ? String(b.discount_value) : '');
      setPayAmountManual(false);
      setInvoiceId(b.invoice_id || '');
      setNotes(b.notes || '');
      if (b.invoice_id || b.notes) {
        setShowOptional(true);
      }
      showToast('Loaded details from previous vendor bill', 'success');
    } catch {
      showToast('Failed to load previous vendor bill', 'error');
    } finally {
      setLoadingPrevious(false);
    }
  };

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    setErrorMsg(null);

    if (!selectedVendor && !editingBill) {
      setErrorMsg('Please select a vendor.');
      return;
    }

    const validItems = items.filter((it) => it.description.trim() !== '');
    if (validItems.length === 0) {
      setErrorMsg('Please enter at least one item or work detail.');
      return;
    }

    for (const it of validItems) {
      const qtyCheck = validateQuantityPrecision(it.quantity);
      if (!qtyCheck.valid) {
        setErrorMsg(qtyCheck.message || 'Please enter a valid quantity.');
        return;
      }
      try {
        const rateDec = new Decimal(it.rate === '' ? '0' : it.rate);
        if (!rateDec.isFinite() || rateDec.lt(0)) {
          setErrorMsg(`Please enter a valid rate for "${it.description.trim()}".`);
          return;
        }
      } catch {
        setErrorMsg(`Please enter a valid rate for "${it.description.trim()}".`);
        return;
      }
    }

    const parsedTotal = totals.total.toNumber();
    if (!totals.total.isFinite() || parsedTotal <= 0) {
      setErrorMsg('Net bill total must be greater than ₹0.');
      return;
    }

    if (editingBill && totals.total.lt(new Decimal(String(editingBill.paid_amount || 0)))) {
      setErrorMsg(`Bill total cannot be less than already-paid amount (₹${editingBill.paid_amount}).`);
      return;
    }

    if (dueDate && billDate && dueDate < billDate) {
      setErrorMsg('Due date cannot be earlier than bill date.');
      return;
    }

    let payNowPayload: Record<string, any> | null = null;
    if (!editingBill && payOption === 'PAY_NOW') {
      let parsedPay = 0;
      try {
        const pDec = new Decimal(payAmount || String(parsedTotal));
        if (!pDec.isFinite() || pDec.lte(0)) throw new Error('Invalid');
        if (pDec.gt(totals.total)) {
          setErrorMsg('Payment cannot exceed the net bill total.');
          return;
        }
        parsedPay = pDec.toDecimalPlaces(2).toNumber();
      } catch {
        setErrorMsg('Please enter a valid payment amount.');
        return;
      }

      if (payMode !== 'CASH' && bankAccounts.length > 0 && !selectedBankId) {
        setErrorMsg('Please select a bank account.');
        return;
      }

      const bankObj = payMode !== 'CASH' ? bankAccounts.find((b) => b.id === selectedBankId) : null;
      payNowPayload = {
        amount: parsedPay,
        payment_date: billDate,
        mode: payMode,
        bank_account_id: bankObj ? bankObj.id : null,
        bank_name: bankObj ? bankObj.bank_name : null,
        reference: payReference.trim() || null,
      };
    }

    const mappedItems = validItems.map((it) => ({
      id: it.dbId || undefined,
      description: it.description.trim(),
      quantity: parseFloat(it.quantity || '1'),
      rate: parseFloat(it.rate || '0'),
    }));

    const parsedDiscountVal = discountType === 'NONE' ? 0 : parseFloat(discountValue || '0') || 0;
    const summaryDescription = mappedItems.map((m) => m.description).join(', ');

    setSaving(true);
    try {
      if (editingBill) {
        const { data, error } = await supabase.rpc('update_vendor_bill', {
          payload: {
            id: editingBill.id,
            vendor_invoice_no: vendorInvoiceNo.trim() || null,
            bill_date: billDate,
            due_date: dueDate || null,
            invoice_id: invoiceId || null,
            description: summaryDescription,
            items: mappedItems,
            discount_type: discountType,
            discount_value: parsedDiscountVal,
            amount: parsedTotal,
            notes: notes.trim() || null,
          },
        });
        if (error) throw error;
        showToast('Vendor bill updated', 'success');
        broadcastSync({ table: 'vendor_bills' });
        onOpenChange(false);
        onSuccess(data);
      } else {
        const { data, error } = await supabase.rpc('create_vendor_bill', {
          payload: {
            vendor_id: selectedVendor!.id,
            vendor_invoice_no: vendorInvoiceNo.trim() || null,
            bill_date: billDate,
            due_date: dueDate || null,
            invoice_id: invoiceId || null,
            description: summaryDescription,
            items: mappedItems,
            discount_type: discountType,
            discount_value: parsedDiscountVal,
            amount: parsedTotal,
            notes: notes.trim() || null,
            idempotency_key: idempotencyKeyRef.current,
            pay_now: payNowPayload,
          },
        });
        if (error) throw error;
        showToast(payNowPayload ? 'Bill saved & paid' : 'Bill saved', 'success');
        broadcastSync({ table: 'vendor_bills' });
        onOpenChange(false);
        onSuccess(data);
      }
    } catch (err: any) {
      setErrorMsg(getErrorMessage(err.message || err.code));
    } finally {
      setSaving(false);
    }
  };

  return (
    <>
      <Sheet
        open={open}
        onOpenChange={onOpenChange}
        title={editingBill ? 'Edit Vendor Bill' : 'New Vendor Bill'}
        className="border-0 shadow-[0_8px_30px_rgba(0,0,0,0.1)] sm:max-w-[540px]"
      >
        <form onSubmit={handleSubmit} className="space-y-4 pb-4">
          {editingBill && Number(editingBill.paid_amount || 0) > 0 && (
            <div className="p-3 rounded-xl bg-[#EAF2F1] text-[#0F766E] text-xs font-medium leading-relaxed">
              Already paid <strong>{formatINR(editingBill.paid_amount)}</strong> against this bill. You can edit items, discount, spelling, ref #, dates, or notes (minimum total {formatINR(editingBill.paid_amount)}).
            </div>
          )}

          {!editingBill && (
            <div className="flex justify-end">
              <button
                type="button"
                disabled={loadingPrevious || saving}
                onClick={handleSameAsPreviousBill}
                className="inline-flex items-center gap-1.5 px-3 py-1.5 rounded-xl border-0 bg-[#EEF0F3] hover:bg-slate-200 text-xs font-semibold text-slate-800 active:scale-[0.98] transition-all cursor-pointer disabled:opacity-50"
              >
                <RotateCcw className="w-3.5 h-3.5 text-[#0F766E]" />
                <span>{loadingPrevious ? 'Loading...' : 'Same as previous bill'}</span>
              </button>
            </div>
          )}

          {!editingBill ? (
            <div className="relative">
              <div className="flex items-center justify-between mb-1">
                <label className="text-xs font-semibold text-slate-600">Vendor</label>
                <button
                  type="button"
                  onClick={() => setIsNewVendorOpen(true)}
                  className="text-xs font-semibold text-[#0F766E] hover:underline flex items-center gap-1 cursor-pointer"
                >
                  <Plus className="w-3.5 h-3.5" /> New Vendor
                </button>
              </div>
              <Input
                value={vendorSearch}
                onFocus={() => setVendorDropdownOpen(true)}
                onChange={(e) => {
                  setVendorSearch(e.target.value);
                  setSelectedVendor(null);
                  setVendorDropdownOpen(true);
                }}
                placeholder="Search vendor name or mobile..."
                leftIcon={<Search className="w-4 h-4 text-slate-400" />}
              />

              {vendorDropdownOpen && !selectedVendor && (
                <div className="absolute z-30 mt-1 w-full bg-white rounded-2xl shadow-[0_10px_30px_rgba(0,0,0,0.12)] max-h-48 overflow-y-auto p-1.5 space-y-0.5">
                  {filteredVendors.length === 0 ? (
                    <div className="p-3 text-center text-xs text-slate-500">
                      <button
                        type="button"
                        onClick={() => {
                          setVendorDropdownOpen(false);
                          setIsNewVendorOpen(true);
                        }}
                        className="text-[#0F766E] font-semibold cursor-pointer"
                      >
                        + Add "{vendorSearch || 'New Vendor'}"
                      </button>
                    </div>
                  ) : (
                    filteredVendors.map((v) => (
                      <button
                        key={v.id}
                        type="button"
                        onClick={() => {
                          setSelectedVendor(v);
                          setVendorSearch(v.name);
                          setVendorDropdownOpen(false);
                        }}
                        className="w-full text-left px-3 py-2 rounded-xl hover:bg-slate-50 flex items-center justify-between text-xs cursor-pointer"
                      >
                        <span className="font-semibold text-slate-900">{v.name}</span>
                        <span className="text-slate-400">{v.mobile || v.city || ''}</span>
                      </button>
                    ))
                  )}
                </div>
              )}
            </div>
          ) : (
            <div className="p-3 rounded-xl bg-[#EEF0F3] text-xs flex items-center justify-between">
              <span className="font-semibold text-slate-900">{selectedVendor?.name || 'Vendor'}</span>
              <span className="text-slate-500 font-mono">{editingBill.number}</span>
            </div>
          )}

          {/* Multi-Item Lines Section */}
          <div className="space-y-2.5">
            <div className="flex items-center justify-between">
              <label className="text-xs font-semibold text-slate-600">Items *</label>
              <button
                type="button"
                onClick={handleAddLine}
                className="inline-flex items-center gap-1 text-xs font-semibold text-[#0F766E] hover:underline cursor-pointer"
              >
                <Plus className="w-3.5 h-3.5" /> Add Item
              </button>
            </div>

            <div className="space-y-2">
              {items.map((item, idx) => {
                const lineAmt = computeLineAmount(item.quantity, item.rate);
                return (
                  <div
                    key={item.id}
                    className="p-2.5 rounded-2xl bg-[#F8FAFC] space-y-2"
                  >
                    <div className="flex items-center gap-2">
                      <input
                        id={`vb-item-desc-${item.id}`}
                        type="text"
                        value={item.description}
                        onChange={(e) => handleUpdateLine(item.id, { description: e.target.value })}
                        placeholder={`Item ${idx + 1} description (e.g. Visiting Cards)`}
                        className="flex-1 h-9 px-3 rounded-xl bg-white border border-slate-200/80 text-xs sm:text-sm text-slate-900 placeholder:text-slate-400 focus:outline-none focus:border-[#0F766E]"
                      />
                      <button
                        type="button"
                        onClick={() => handleRemoveLine(item.id)}
                        title="Remove item"
                        className="w-8 h-8 rounded-xl text-slate-400 hover:text-rose-600 hover:bg-rose-50 flex items-center justify-center transition-colors cursor-pointer shrink-0"
                      >
                        <Trash2 className="w-3.5 h-3.5" />
                      </button>
                    </div>

                    <div className="grid grid-cols-12 gap-2 items-center">
                      <div className="col-span-4">
                        <label className="text-[10px] font-medium text-slate-500 block mb-0.5">Qty</label>
                        <input
                          type="text"
                          inputMode="decimal"
                          value={item.quantity}
                          onKeyDown={handlePreventExtraDecimals}
                          onChange={(e) => handleQtyChange(item.id, e.target.value)}
                          placeholder="1"
                          className="w-full h-9 px-2.5 rounded-xl bg-white border border-slate-200/80 text-xs sm:text-sm font-medium text-slate-900 focus:outline-none focus:border-[#0F766E] tabular-nums"
                        />
                      </div>
                      <div className="col-span-4">
                        <label className="text-[10px] font-medium text-slate-500 block mb-0.5">Rate (₹)</label>
                        <input
                          type="number"
                          step="0.01"
                          min="0"
                          value={item.rate}
                          onChange={(e) => handleUpdateLine(item.id, { rate: e.target.value })}
                          placeholder="0"
                          className="w-full h-9 px-2.5 rounded-xl bg-white border border-slate-200/80 text-xs sm:text-sm font-medium text-slate-900 focus:outline-none focus:border-[#0F766E] tabular-nums"
                        />
                      </div>
                      <div className="col-span-4 text-right">
                        <span className="text-[10px] font-medium text-slate-500 block mb-0.5">Amount</span>
                        <span className="text-xs sm:text-sm font-bold text-slate-900 tabular-nums leading-9 block">
                          {formatINR(lineAmt)}
                        </span>
                      </div>
                    </div>
                  </div>
                );
              })}
            </div>
          </div>

          {/* Discount & Bill Date Row */}
          <div className="p-3 rounded-2xl bg-[#EEF0F3]/75 space-y-2.5">
            <div className="flex items-center justify-between gap-2">
              <span className="text-xs font-semibold text-slate-700">Discount</span>
              <div className="flex items-center gap-2">
                <div className="inline-flex bg-white p-0.5 rounded-xl shadow-2xs">
                  <button
                    type="button"
                    onClick={() => {
                      setDiscountType('NONE');
                      setDiscountValue('');
                    }}
                    className={`px-2.5 py-1 rounded-lg text-[11px] font-medium transition-all cursor-pointer ${
                      discountType === 'NONE' ? 'bg-[#EEF0F3] text-slate-900 font-semibold' : 'text-slate-500 hover:text-slate-900'
                    }`}
                  >
                    None
                  </button>
                  <button
                    type="button"
                    onClick={() => setDiscountType('FLAT')}
                    className={`px-2.5 py-1 rounded-lg text-[11px] font-medium transition-all cursor-pointer ${
                      discountType === 'FLAT' ? 'bg-slate-900 text-white font-semibold' : 'text-slate-500 hover:text-slate-900'
                    }`}
                  >
                    ₹
                  </button>
                  <button
                    type="button"
                    onClick={() => setDiscountType('PERCENT')}
                    className={`px-2.5 py-1 rounded-lg text-[11px] font-medium transition-all cursor-pointer ${
                      discountType === 'PERCENT' ? 'bg-slate-900 text-white font-semibold' : 'text-slate-500 hover:text-slate-900'
                    }`}
                  >
                    %
                  </button>
                </div>

                {discountType !== 'NONE' && (
                  <input
                    type="number"
                    step="0.01"
                    min="0"
                    placeholder="0"
                    value={discountValue}
                    onChange={(e) => setDiscountValue(e.target.value)}
                    className="h-8 w-24 rounded-xl border border-slate-200 bg-white text-right px-2.5 text-xs font-semibold text-slate-900 focus:border-[#0F766E] focus:outline-none tabular-nums"
                  />
                )}
              </div>
            </div>

            <div className="pt-1.5 border-t border-slate-200/70 flex items-center justify-between text-xs">
              <div className="space-y-0.5 text-slate-500">
                <div>Subtotal: <span className="font-semibold text-slate-700 tabular-nums">{formatINR(totals.subtotal)}</span></div>
                {totals.discountAmount.greaterThan(0) && (
                  <div className="text-[#0F766E]">
                    Discount: <span className="font-semibold tabular-nums">-{formatINR(totals.discountAmount)}</span>
                  </div>
                )}
              </div>
              <div className="text-right">
                <div className="text-[11px] text-slate-500">Net Total</div>
                <div className="text-base font-bold text-slate-900 tabular-nums">{formatINR(totals.total)}</div>
              </div>
            </div>
          </div>

          <Input
            label="Bill Date"
            type="date"
            value={billDate}
            onChange={(e) => setBillDate(e.target.value)}
            required
          />

          {!editingBill && (
            <div className="space-y-3">
              <SegmentedControl
                value={payOption}
                onChange={(val) => {
                  const next = val as 'UNPAID' | 'PAY_NOW';
                  setPayOption(next);
                  if (next === 'PAY_NOW') {
                    setPayAmountManual(false);
                    const tStr = totals.total.greaterThan(0) ? totals.total.toFixed(2).replace(/\.00$/, '') : '';
                    setPayAmount(tStr);
                  }
                }}
                options={[
                  { value: 'UNPAID', label: 'Save Unpaid' },
                  { value: 'PAY_NOW', label: 'Pay Now' },
                ]}
                className="w-full"
              />

              {payOption === 'PAY_NOW' && (
                <div className="p-3.5 rounded-2xl bg-[#F8FAFC] space-y-3">
                  <div className="grid grid-cols-2 gap-3">
                    <Input
                      label="Paid Amount (₹)"
                      type="number"
                      step="0.01"
                      min="0.01"
                      value={payAmount}
                      onChange={(e) => {
                        setPayAmountManual(true);
                        setPayAmount(e.target.value);
                      }}
                      placeholder={totals.total.toFixed(2).replace(/\.00$/, '') || '0'}
                      required
                    />
                    <Input
                      label="Ref / UTR #"
                      value={payReference}
                      onChange={(e) => setPayReference(e.target.value)}
                      placeholder="Optional"
                    />
                  </div>

                  <div className="grid grid-cols-5 gap-1.5">
                    {(['CASH', 'UPI', 'BANK', 'CARD', 'CHEQUE'] as const).map((m) => (
                      <button
                        key={m}
                        type="button"
                        onClick={() => setPayMode(m)}
                        className={`py-1.5 rounded-xl text-[11px] font-semibold transition-all cursor-pointer ${
                          payMode === m ? 'bg-slate-900 text-white' : 'bg-white text-slate-600 shadow-2xs'
                        }`}
                      >
                        {m}
                      </button>
                    ))}
                  </div>

                  {payMode !== 'CASH' && bankAccounts.length > 0 && (
                    <select
                      value={selectedBankId}
                      onChange={(e) => setSelectedBankId(e.target.value)}
                      className="w-full h-10 px-3 rounded-xl bg-white border border-slate-200 text-sm text-slate-900"
                    >
                      {bankAccounts.map((b) => (
                        <option key={b.id} value={b.id}>
                          {b.bank_name} ({b.account_name})
                        </option>
                      ))}
                    </select>
                  )}
                </div>
              )}
            </div>
          )}

          {/* Optional fields collapsed by default */}
          <button
            type="button"
            onClick={() => setShowOptional((v) => !v)}
            className="text-xs font-medium text-slate-500 hover:text-slate-800 flex items-center gap-1 cursor-pointer"
          >
            {showOptional ? <ChevronUp className="w-3.5 h-3.5" /> : <ChevronDown className="w-3.5 h-3.5" />}
            <span>Optional details (Due date, Vendor Bill #, Notes)</span>
          </button>

          {showOptional && (
            <div className="space-y-3 pt-1">
              <div className="grid grid-cols-2 gap-3">
                <Input
                  label="Due Date"
                  type="date"
                  value={dueDate}
                  onChange={(e) => setDueDate(e.target.value)}
                />
                <Input
                  label="Vendor Bill #"
                  value={vendorInvoiceNo}
                  onChange={(e) => setVendorInvoiceNo(e.target.value)}
                  placeholder="Optional"
                />
              </div>
              <div className="grid grid-cols-2 gap-3">
                <div>
                  <label className="text-xs font-semibold text-slate-600 block mb-1">Link Customer Bill</label>
                  <select
                    value={invoiceId}
                    onChange={(e) => setInvoiceId(e.target.value)}
                    className="w-full h-10 px-3 rounded-xl bg-white border border-slate-200 text-xs text-slate-900"
                  >
                    <option value="">None</option>
                    {invoices.map((inv) => (
                      <option key={inv.id} value={inv.id}>
                        {inv.number} · {inv.party_name}
                      </option>
                    ))}
                  </select>
                </div>
                <Input
                  label="Notes"
                  value={notes}
                  onChange={(e) => setNotes(e.target.value)}
                  placeholder="Optional"
                />
              </div>
            </div>
          )}

          {errorMsg && <div className="text-xs text-rose-600 font-medium">{errorMsg}</div>}

          <Button
            type="submit"
            variant="primary"
            size="md"
            loading={saving}
            className="w-full h-11 rounded-xl border-0 bg-slate-900 hover:bg-slate-800 text-white text-sm font-semibold shadow-xs"
          >
            {editingBill ? 'Update Bill' : payOption === 'PAY_NOW' ? 'Save Bill & Pay' : 'Save Bill'}
          </Button>
        </form>
      </Sheet>

      <VendorFormSheet
        open={isNewVendorOpen}
        onOpenChange={setIsNewVendorOpen}
        onSaved={(v) => {
          setVendors((prev) => (prev.some((x) => x.id === v.id) ? prev : [v, ...prev]));
          setSelectedVendor(v);
          setVendorSearch(v.name);
          setVendorDropdownOpen(false);
        }}
        onUseExisting={(match) => {
          const existing: VendorRecord = {
            id: match.id,
            name: match.name,
            mobile: match.mobile,
            whatsapp: match.whatsapp,
            type: match.type === 'WALK_IN' ? 'WALK_IN' : 'REGULAR',
            city: match.city,
          };
          setSelectedVendor(existing);
          setVendorSearch(existing.name);
          setVendorDropdownOpen(false);
        }}
      />
    </>
  );
};
