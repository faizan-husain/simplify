import React, { useEffect, useMemo, useRef, useState } from 'react';
import Decimal from 'decimal.js';
import { Plus, Search, Sparkles } from 'lucide-react';
import { supabase } from '../../lib/supabase';
import { formatINR } from '../../lib/money';
import { formatDate } from '../../lib/dates';
import { generateIdempotencyKey } from '../../lib/idempotency';
import { getErrorMessage } from '../../i18n';
import { Sheet } from '../ui/Sheet';
import { Input } from '../ui/Input';
import { Button } from '../ui/Button';
import { SegmentedControl } from '../ui/SegmentedControl';
import { useToast } from '../ui/Toast';
import { useOptionalAuth } from '../../context/AuthContext';
import { resolveDefaultBankId } from '../../lib/bankDefaults';
import { VendorFormSheet, VendorRecord } from '../vendors/VendorFormSheet';

export interface OutstandingVendorBill {
  id: string;
  number: string;
  vendor_invoice_no?: string | null;
  bill_date: string;
  due_date?: string | null;
  description: string;
  amount: number;
  paid_amount: number;
  balance: number;
}

export interface VendorPaymentOption {
  id: string;
  name: string;
  type?: 'REGULAR' | 'WALK_IN';
  mobile: string | null;
  city?: string | null;
  outstanding_balance?: number;
  advance_balance?: number;
}

export interface EditableVendorPayment {
  id: string;
  vendor_id: string;
  number?: string | null;
  payment_date: string;
  payment_kind?: string;
  amount: number;
  unallocated_amount?: number;
  mode: string;
  bank_account_id?: string | null;
  bank_name?: string | null;
  reference?: string | null;
  notes?: string | null;
  description?: string | null;
}

export interface PayVendorSheetProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  prefillVendor?: { id: string; name: string; mobile?: string | null } | null;
  prefillBillId?: string | null;
  initialMode?: 'BILL_PAYMENT' | 'ADVANCE' | 'APPLY_ADVANCE';
  editingPayment?: EditableVendorPayment | null;
  onSuccess: () => void;
}

export const PayVendorSheet: React.FC<PayVendorSheetProps> = ({
  open,
  onOpenChange,
  prefillVendor,
  prefillBillId,
  initialMode = 'BILL_PAYMENT',
  editingPayment = null,
  onSuccess,
}) => {
  const { business } = useOptionalAuth();
  const { showToast } = useToast();
  const idempotencyKeyRef = useRef<string>(generateIdempotencyKey('vpay'));

  const isEditing = Boolean(editingPayment?.id);
  const [flowMode, setFlowMode] = useState<'BILL_PAYMENT' | 'ADVANCE' | 'APPLY_ADVANCE'>(initialMode);
  const [vendors, setVendors] = useState<VendorPaymentOption[]>([]);
  const [vendorSearch, setVendorSearch] = useState('');
  const [selectedVendor, setSelectedVendor] = useState<VendorPaymentOption | null>(null);
  const [isNewVendorOpen, setIsNewVendorOpen] = useState(false);

  const [bills, setBills] = useState<OutstandingVendorBill[]>([]);
  const [advanceBalance, setAdvanceBalance] = useState(0);
  const [loadingBills, setLoadingBills] = useState(false);

  const [payAmount, setPayAmount] = useState('');
  const [allocations, setAllocations] = useState<{ [billId: string]: string }>({});
  const [paymentDate, setPaymentDate] = useState(() => new Date().toISOString().split('T')[0]);
  const [mode, setMode] = useState<'CASH' | 'UPI' | 'CARD' | 'BANK' | 'CHEQUE'>('CASH');
  const [bankAccounts, setBankAccounts] = useState<any[]>([]);
  const [selectedBankId, setSelectedBankId] = useState('');
  const [reference, setReference] = useState('');
  const [description, setDescription] = useState('');
  const [notes, setNotes] = useState('');

  const [saving, setSaving] = useState(false);
  const [errorMsg, setErrorMsg] = useState<string | null>(null);
  const prevOpenRef = useRef(false);
  const lastEditIdRef = useRef<string | null>(null);

  useEffect(() => {
    if (!open) {
      prevOpenRef.current = false;
      lastEditIdRef.current = null;
      return;
    }
    const editId = editingPayment?.id || null;
    if (prevOpenRef.current && lastEditIdRef.current === editId) return;
    prevOpenRef.current = true;
    lastEditIdRef.current = editId;

    idempotencyKeyRef.current = generateIdempotencyKey('vpay');
    setErrorMsg(null);

    if (editingPayment) {
      const editMode = (String(editingPayment.mode || 'CASH').toUpperCase() as any) || 'CASH';
      setFlowMode(editingPayment.payment_kind === 'ADVANCE' ? 'ADVANCE' : 'BILL_PAYMENT');
      setPaymentDate(editingPayment.payment_date || new Date().toISOString().split('T')[0]);
      setMode(['CASH', 'UPI', 'CARD', 'BANK', 'CHEQUE'].includes(editMode) ? editMode : 'CASH');
      setReference(editingPayment.reference || '');
      setDescription(editingPayment.description || '');
      setNotes(editingPayment.notes || '');
      setPayAmount(String(editingPayment.amount || ''));
      setSelectedBankId(editingPayment.bank_account_id || '');
      setAllocations({});
    } else {
      setFlowMode(initialMode);
      setPaymentDate(new Date().toISOString().split('T')[0]);
      setMode('CASH');
      setReference('');
      setDescription('');
      setNotes('');
      setPayAmount('');
      setAllocations({});
    }

    const init = async () => {
      const [{ data: bData }, { data: vSummary }] = await Promise.all([
        supabase
          .from('bank_accounts')
          .select('*')
          .eq('active', true)
          .is('deleted_at', null)
          .order('bank_name', { ascending: true }),
        supabase.rpc('vendor_outstanding_summary'),
      ]);

      const bList = bData || [];
      setBankAccounts(bList);
      if (editingPayment?.bank_account_id) {
        setSelectedBankId(editingPayment.bank_account_id);
      } else {
        setSelectedBankId(resolveDefaultBankId(bList, business?.default_bank_account_id));
      }

      const vList: VendorPaymentOption[] = Array.isArray(vSummary) ? (vSummary as any[]) : [];
      setVendors(vList);

      const targetVendorId = editingPayment?.vendor_id || prefillVendor?.id;
      if (targetVendorId) {
        const matched = vList.find((v) => v.id === targetVendorId);
        setSelectedVendor(
          matched || {
            id: targetVendorId,
            name: prefillVendor?.name || 'Vendor',
            mobile: prefillVendor?.mobile || null,
          }
        );
      } else {
        setSelectedVendor(null);
        setVendorSearch('');
      }
    };

    init();
  }, [open, prefillVendor?.id, initialMode, editingPayment?.id]);

  useEffect(() => {
    if (!open || !selectedVendor) {
      setBills([]);
      setAdvanceBalance(0);
      return;
    }

    const loadVendorAP = async () => {
      setLoadingBills(true);
      try {
        const [ledgerRes, detailRes] = await Promise.all([
          supabase.rpc('vendor_ledger', {
            p_vendor_id: selectedVendor.id,
            p_from_date: null,
            p_to_date: null,
          }),
          editingPayment?.id
            ? supabase.rpc('get_vendor_payment_detail', { p_payment_id: editingPayment.id })
            : Promise.resolve({ data: null, error: null }),
        ]);

        if (ledgerRes.error) throw ledgerRes.error;
        const ledgerData = ledgerRes.data as any;
        const allVendorBills: any[] = ledgerData?.bills || [];

        // Map existing 'PAYMENT' allocations belonging to the payment being edited
        const existingAllocMap: Record<string, number> = {};
        if (detailRes?.data && Array.isArray((detailRes.data as any).allocations)) {
          ((detailRes.data as any).allocations as any[]).forEach((a) => {
            if (a.allocation_type === 'PAYMENT' && a.vendor_bill_id) {
              existingAllocMap[a.vendor_bill_id] =
                (existingAllocMap[a.vendor_bill_id] || 0) + Number(a.amount || 0);
            }
          });
        }

        // Include bills that are currently unpaid OR were allocated by THIS payment
        const editableBills: OutstandingVendorBill[] = allVendorBills
          .filter((b: any) => b.status === 'ACTIVE' && (Number(b.balance) > 0 || (existingAllocMap[b.id] || 0) > 0))
          .map((b: any) => {
            const ownAlloc = existingAllocMap[b.id] || 0;
            return {
              ...b,
              balance: new Decimal(Number(b.balance || 0)).plus(ownAlloc).toDecimalPlaces(2).toNumber(),
            };
          })
          .sort((a: any, b: any) => a.bill_date.localeCompare(b.bill_date));

        setBills(editableBills);
        setAdvanceBalance(Number(ledgerData?.advance_balance || 0));

        if (editingPayment?.id) {
          const prefillAllocStrings: Record<string, string> = {};
          Object.entries(existingAllocMap).forEach(([bId, amt]) => {
            if (amt > 0) {
              prefillAllocStrings[bId] = amt.toFixed(2).replace(/\.00$/, '');
            }
          });
          setAllocations(prefillAllocStrings);
          if ((detailRes?.data as any)?.vendor?.name) {
            setSelectedVendor((prev) =>
              prev ? { ...prev, name: (detailRes.data as any).vendor.name } : prev
            );
          }
        } else if (prefillBillId) {
          const target = editableBills.find((b) => b.id === prefillBillId);
          if (target) {
            const bal = Number(target.balance).toFixed(2).replace(/\.00$/, '');
            setAllocations({ [target.id]: bal });
            if (initialMode !== 'APPLY_ADVANCE') setPayAmount(bal);
          }
        }
      } catch (err) {
        console.error('Failed loading vendor bills:', err);
      } finally {
        setLoadingBills(false);
      }
    };

    loadVendorAP();
  }, [open, selectedVendor?.id, prefillBillId, editingPayment?.id]);

  const fifoAllocate = (targetTotal: number) => {
    let remaining = targetTotal;
    const next: { [billId: string]: string } = {};
    bills.forEach((b) => {
      if (remaining <= 0) next[b.id] = '';
      else {
        const take = Math.min(Number(b.balance), remaining);
        next[b.id] = take.toFixed(2).replace(/\.00$/, '');
        remaining = new Decimal(remaining).minus(take).toDecimalPlaces(2).toNumber();
      }
    });
    setAllocations(next);
  };

  const totalDue = useMemo(
    () => bills.reduce((acc, b) => acc.plus(b.balance || 0), new Decimal(0)).toDecimalPlaces(2).toNumber(),
    [bills]
  );

  const totalAllocated = useMemo(
    () =>
      Object.values(allocations)
        .reduce((acc, val) => {
          const n = parseFloat(val || '0');
          return Number.isFinite(n) && n > 0 ? acc.plus(n) : acc;
        }, new Decimal(0))
        .toDecimalPlaces(2)
        .toNumber(),
    [allocations]
  );

  const parsedPayAmount = useMemo(() => {
    const n = parseFloat(payAmount || '0');
    return Number.isFinite(n) && n > 0 ? new Decimal(n).toDecimalPlaces(2).toNumber() : 0;
  }, [payAmount]);

  const filteredVendors = useMemo(() => {
    return vendors.filter((v) => {
      if (vendorSearch.trim()) {
        const q = vendorSearch.toLowerCase();
        if (!v.name.toLowerCase().includes(q) && !(v.mobile && v.mobile.includes(q))) return false;
      }
      if (flowMode === 'APPLY_ADVANCE') return Number(v.advance_balance || 0) > 0;
      return true;
    });
  }, [vendors, vendorSearch, flowMode]);

  const toggleBillFull = (bill: OutstandingVendorBill) => {
    const cur = parseFloat(allocations[bill.id] || '0');
    const next = { ...allocations };
    if (cur > 0) delete next[bill.id];
    else next[bill.id] = Number(bill.balance).toFixed(2).replace(/\.00$/, '');
    setAllocations(next);
    const sum = Object.values(next).reduce((s, val) => s + (parseFloat(val || '0') || 0), 0);
    setPayAmount(sum > 0 ? sum.toFixed(2).replace(/\.00$/, '') : '');
  };

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    setErrorMsg(null);
    if (!selectedVendor) {
      setErrorMsg('Please select a vendor.');
      return;
    }

    if (flowMode === 'APPLY_ADVANCE') {
      const allocList = Object.entries(allocations)
        .map(([vendor_bill_id, amtStr]) => ({ vendor_bill_id, amount: parseFloat(amtStr || '0') }))
        .filter((a) => Number.isFinite(a.amount) && a.amount > 0);
      if (allocList.length === 0) {
        setErrorMsg('Select at least one bill.');
        return;
      }
      setSaving(true);
      try {
        const { error } = await supabase.rpc('apply_vendor_advance', {
          payload: {
            vendor_id: selectedVendor.id,
            applied_date: paymentDate,
            allocations: allocList,
            idempotency_key: idempotencyKeyRef.current,
          },
        });
        if (error) throw error;
        showToast('Advance applied', 'success');
        onOpenChange(false);
        onSuccess();
      } catch (err: any) {
        setErrorMsg(getErrorMessage(err.message || err.code));
      } finally {
        setSaving(false);
      }
      return;
    }

    if (parsedPayAmount <= 0) {
      setErrorMsg('Enter a valid amount.');
      return;
    }

    if (mode !== 'CASH' && bankAccounts.length > 0 && !selectedBankId) {
      setErrorMsg('Select a bank account.');
      return;
    }

    const bankObj = mode !== 'CASH' ? bankAccounts.find((b) => b.id === selectedBankId) : null;
    const isDirectEdit = isEditing && editingPayment?.payment_kind === 'DIRECT_PAYMENT';
    const trimmedDesc = description.trim();
    const origDesc = String(editingPayment?.description || '').trim();
    const isOrigAutoDesc = origDesc.startsWith('Bill Payment ·') || origDesc.startsWith('Vendor Advance ·');
    // Let backend auto-regenerate bill/advance description unless user entered a custom description
    const resolvedApDesc = !trimmedDesc || (isOrigAutoDesc && trimmedDesc === origDesc) ? null : trimmedDesc;

    if (isDirectEdit && editingPayment) {
      setSaving(true);
      try {
        const { error } = await supabase.rpc('update_vendor_payment', {
          payload: {
            id: editingPayment.id,
            payment_date: paymentDate,
            amount: parsedPayAmount,
            mode,
            bank_account_id: bankObj ? bankObj.id : null,
            bank_name: bankObj ? bankObj.bank_name : null,
            reference: reference.trim() || null,
            description: description.trim() || editingPayment.description || 'Vendor Payment',
            notes: notes.trim() || null,
          },
        });
        if (error) throw error;
        showToast('Vendor payment updated', 'success');
        onOpenChange(false);
        onSuccess();
      } catch (err: any) {
        setErrorMsg(getErrorMessage(err.message || err.code));
      } finally {
        setSaving(false);
      }
      return;
    }

    if (flowMode === 'ADVANCE') {
      setSaving(true);
      try {
        if (isEditing && editingPayment) {
          const { error } = await supabase.rpc('update_vendor_payment', {
            payload: {
              id: editingPayment.id,
              payment_date: paymentDate,
              amount: parsedPayAmount,
              mode,
              bank_account_id: bankObj ? bankObj.id : null,
              bank_name: bankObj ? bankObj.bank_name : null,
              reference: reference.trim() || null,
              description: resolvedApDesc,
              notes: notes.trim() || null,
              allocations: [],
            },
          });
          if (error) throw error;
          showToast('Vendor payment updated', 'success');
        } else {
          const { error } = await supabase.rpc('record_vendor_payment', {
            payload: {
              vendor_id: selectedVendor.id,
              payment_date: paymentDate,
              amount: parsedPayAmount,
              mode,
              bank_account_id: bankObj ? bankObj.id : null,
              bank_name: bankObj ? bankObj.bank_name : null,
              reference: reference.trim() || null,
              notes: notes.trim() || null,
              is_advance: true,
              idempotency_key: idempotencyKeyRef.current,
            },
          });
          if (error) throw error;
          showToast('Vendor advance recorded', 'success');
        }
        onOpenChange(false);
        onSuccess();
      } catch (err: any) {
        setErrorMsg(getErrorMessage(err.message || err.code));
      } finally {
        setSaving(false);
      }
      return;
    }

    const allocList = Object.entries(allocations)
      .map(([vendor_bill_id, amtStr]) => ({
        vendor_bill_id,
        amount: new Decimal(amtStr || '0').toDecimalPlaces(2).toNumber(),
      }))
      .filter((a) => Number.isFinite(a.amount) && a.amount > 0);

    if (allocList.length === 0) {
      setErrorMsg(bills.length === 0 ? 'No unpaid bills. Use Advance mode.' : 'Allocate payment to at least one bill.');
      return;
    }

    setSaving(true);
    try {
      if (isEditing && editingPayment) {
        const { error } = await supabase.rpc('update_vendor_payment', {
          payload: {
            id: editingPayment.id,
            payment_date: paymentDate,
            amount: parsedPayAmount,
            mode,
            bank_account_id: bankObj ? bankObj.id : null,
            bank_name: bankObj ? bankObj.bank_name : null,
            reference: reference.trim() || null,
            description: resolvedApDesc,
            notes: notes.trim() || null,
            allocations: allocList,
          },
        });
        if (error) throw error;
        showToast('Vendor payment updated', 'success');
      } else {
        const { error } = await supabase.rpc('record_vendor_payment', {
          payload: {
            vendor_id: selectedVendor.id,
            payment_date: paymentDate,
            amount: parsedPayAmount,
            mode,
            bank_account_id: bankObj ? bankObj.id : null,
            bank_name: bankObj ? bankObj.bank_name : null,
            reference: reference.trim() || null,
            notes: notes.trim() || null,
            is_advance: false,
            allocations: allocList,
            idempotency_key: idempotencyKeyRef.current,
          },
        });
        if (error) throw error;
        showToast('Vendor payment recorded', 'success');
      }
      onOpenChange(false);
      onSuccess();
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
        title={isEditing ? `Edit Payment ${editingPayment?.number ? `#${editingPayment.number}` : ''}`.trim() : 'Pay Vendor'}
        className="border-0 shadow-[0_8px_30px_rgba(0,0,0,0.1)]"
      >
        <form onSubmit={handleSubmit} className="space-y-4 pb-4">
          {!(isEditing && editingPayment?.payment_kind === 'DIRECT_PAYMENT') && (
            <SegmentedControl
              value={flowMode}
              onChange={(v) => {
                setFlowMode(v as any);
                setErrorMsg(null);
              }}
              options={
                isEditing
                  ? [
                      { value: 'BILL_PAYMENT', label: 'Pay Bills' },
                      { value: 'ADVANCE', label: 'Vendor Advance' },
                    ]
                  : [
                      { value: 'BILL_PAYMENT', label: 'Pay Bills' },
                      { value: 'ADVANCE', label: 'Pay Advance' },
                      { value: 'APPLY_ADVANCE', label: advanceBalance > 0 ? `Apply Adv (${formatINR(advanceBalance)})` : 'Apply Advance' },
                    ]
              }
              className="w-full"
            />
          )}

          {!selectedVendor ? (
            <div className="space-y-2.5">
              <div className="flex items-center justify-between">
                <label className="text-xs font-semibold text-slate-600">Select Vendor</label>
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
                onChange={(e) => setVendorSearch(e.target.value)}
                placeholder="Search vendor name or mobile..."
                leftIcon={<Search className="w-4 h-4 text-slate-400" />}
              />

              <div className="max-h-60 overflow-y-auto space-y-1.5">
                {filteredVendors.length === 0 ? (
                  <div className="p-4 text-center text-xs text-slate-500 bg-slate-50 rounded-xl">
                    No matching vendors.
                  </div>
                ) : (
                  filteredVendors.map((v) => (
                    <button
                      key={v.id}
                      type="button"
                      onClick={() => setSelectedVendor(v)}
                      className="w-full p-3 rounded-xl bg-[#F8FAFC] hover:bg-[#EEF0F3] text-left flex items-center justify-between gap-2 transition-colors cursor-pointer"
                    >
                      <div className="min-w-0">
                        <div className="text-sm font-semibold text-slate-900 truncate">{v.name}</div>
                        {v.mobile && <div className="text-xs text-slate-500">{v.mobile}</div>}
                      </div>
                      <div className="text-right shrink-0 text-xs font-bold tabular-nums">
                        {Number(v.outstanding_balance || 0) > 0 && (
                          <span className="text-rose-600">Due: {formatINR(v.outstanding_balance || 0)}</span>
                        )}
                        {Number(v.advance_balance || 0) > 0 && Number(v.outstanding_balance || 0) === 0 && (
                          <span className="text-[#0F766E]">Adv: {formatINR(v.advance_balance || 0)}</span>
                        )}
                      </div>
                    </button>
                  ))
                )}
              </div>
            </div>
          ) : (
            <div className="space-y-4">
              <div className="p-3 rounded-xl bg-[#EEF0F3] flex items-center justify-between gap-2">
                <div className="min-w-0">
                  <div className="text-sm font-bold text-slate-900 truncate">{selectedVendor.name}</div>
                  <div className="text-xs text-slate-500 flex gap-3 mt-0.5 tabular-nums">
                    <span>Payable: <strong className="text-rose-600">{formatINR(totalDue)}</strong></span>
                    {advanceBalance > 0 && (
                      <span>Advance: <strong className="text-[#0F766E]">{formatINR(advanceBalance)}</strong></span>
                    )}
                  </div>
                </div>
                {!prefillVendor && !isEditing && (
                  <button
                    type="button"
                    onClick={() => {
                      setSelectedVendor(null);
                      setAllocations({});
                      setPayAmount('');
                    }}
                    className="text-xs font-semibold text-slate-700 px-2.5 py-1 rounded-lg bg-white cursor-pointer"
                  >
                    Change
                  </button>
                )}
              </div>

              {flowMode !== 'APPLY_ADVANCE' && (
                <div className="grid grid-cols-1 sm:grid-cols-2 gap-3 items-end">
                  <Input
                    label={flowMode === 'ADVANCE' ? 'Advance Amount (₹)' : 'Amount Paying (₹)'}
                    type="number"
                    step="0.01"
                    min="0.01"
                    value={payAmount}
                    onChange={(e) => setPayAmount(e.target.value)}
                    placeholder="0"
                    required
                  />
                  {flowMode === 'BILL_PAYMENT' && !(isEditing && editingPayment?.payment_kind === 'DIRECT_PAYMENT') && bills.length > 0 && (
                    <Button
                      type="button"
                      variant="outline"
                      size="sm"
                      onClick={() => {
                        const amt = parsedPayAmount > 0 ? parsedPayAmount : totalDue;
                        if (parsedPayAmount <= 0) setPayAmount(String(totalDue));
                        fifoAllocate(amt);
                      }}
                      className="w-full h-10 rounded-xl text-xs font-semibold flex items-center justify-center gap-1"
                    >
                      <Sparkles className="w-3.5 h-3.5 text-[#0F766E]" />
                      <span>{parsedPayAmount > 0 ? 'Auto Fill (FIFO)' : `Pay Full (${formatINR(totalDue)})`}</span>
                    </Button>
                  )}
                </div>
              )}

              {flowMode !== 'ADVANCE' && !(isEditing && editingPayment?.payment_kind === 'DIRECT_PAYMENT') && (
                <div className="space-y-2">
                  <div className="flex items-center justify-between text-xs">
                    <span className="font-semibold text-slate-600">Select Bills ({bills.length})</span>
                    {flowMode === 'APPLY_ADVANCE' && bills.length > 0 && advanceBalance > 0 && (
                      <button
                        type="button"
                        onClick={() => fifoAllocate(Math.min(advanceBalance, totalDue))}
                        className="font-semibold text-[#0F766E] hover:underline cursor-pointer"
                      >
                        Auto Fill
                      </button>
                    )}
                  </div>

                  {loadingBills ? (
                    <div className="p-4 text-center text-xs text-slate-500">Loading bills...</div>
                  ) : bills.length === 0 ? (
                    <div className="p-4 text-center text-xs text-slate-500 bg-slate-50 rounded-xl">
                      No unpaid bills for this vendor.
                    </div>
                  ) : (
                    <div className="max-h-52 overflow-y-auto space-y-1.5">
                      {bills.map((bill) => {
                        const allocVal = allocations[bill.id] || '';
                        const isChecked = (parseFloat(allocVal || '0') || 0) > 0;
                        return (
                          <div
                            key={bill.id}
                            className={`p-3 rounded-xl flex items-center justify-between gap-2 transition-colors ${
                              isChecked ? 'bg-[#EAF2F1]/70' : 'bg-[#F8FAFC]'
                            }`}
                          >
                            <div onClick={() => toggleBillFull(bill)} className="min-w-0 flex-1 cursor-pointer">
                              <div className="flex items-center gap-2 text-xs">
                                <input type="checkbox" checked={isChecked} onChange={() => {}} />
                                <span className="font-bold text-slate-900">{bill.number}</span>
                                <span className="text-slate-500">{formatDate(bill.bill_date)}</span>
                              </div>
                              <div className="text-xs text-slate-600 truncate pl-5">{bill.description}</div>
                              <div className="text-[11px] font-semibold text-rose-600 pl-5 tabular-nums">
                                Due: {formatINR(bill.balance)}
                              </div>
                            </div>
                            <input
                              type="number"
                              step="0.01"
                              min="0"
                              max={bill.balance}
                              value={allocVal}
                              onChange={(e) => setAllocations((p) => ({ ...p, [bill.id]: e.target.value }))}
                              placeholder="0"
                              className="w-24 h-9 px-2.5 rounded-xl bg-white border border-slate-200 text-right text-xs font-semibold tabular-nums"
                            />
                          </div>
                        );
                      })}
                    </div>
                  )}
                </div>
              )}

              <div className="grid grid-cols-2 gap-3">
                <Input
                  label="Date"
                  type="date"
                  value={paymentDate}
                  onChange={(e) => setPaymentDate(e.target.value)}
                  required
                />
                {flowMode !== 'APPLY_ADVANCE' && (
                  <Input
                    label="Ref / UTR #"
                    value={reference}
                    onChange={(e) => setReference(e.target.value)}
                    placeholder="Optional"
                  />
                )}
              </div>

              {flowMode !== 'APPLY_ADVANCE' && (
                <>
                  <div className="grid grid-cols-5 gap-1.5">
                    {(['CASH', 'UPI', 'BANK', 'CARD', 'CHEQUE'] as const).map((m) => (
                      <button
                        key={m}
                        type="button"
                        onClick={() => setMode(m)}
                        className={`py-1.5 rounded-xl text-[11px] font-semibold transition-all cursor-pointer ${
                          mode === m ? 'bg-slate-900 text-white' : 'bg-[#F1F5F9] text-slate-600'
                        }`}
                      >
                        {m}
                      </button>
                    ))}
                  </div>

                  {mode !== 'CASH' && bankAccounts.length > 0 && (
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

                  {isEditing && (
                    <Input
                      label="Description / Note Title"
                      value={description}
                      onChange={(e) => setDescription(e.target.value)}
                      placeholder="Auto-generated from allocated bills if left blank"
                    />
                  )}

                  <Input
                    label="Notes"
                    value={notes}
                    onChange={(e) => setNotes(e.target.value)}
                    placeholder="Optional"
                  />
                </>
              )}
            </div>
          )}

          {errorMsg && <div className="text-xs text-rose-600 font-medium">{errorMsg}</div>}

          {selectedVendor && (
            <Button
              type="submit"
              variant="primary"
              size="md"
              loading={saving}
              className="w-full h-11 rounded-xl border-0 bg-slate-900 hover:bg-slate-800 text-white text-sm font-semibold shadow-xs"
            >
              {flowMode === 'APPLY_ADVANCE'
                ? `Apply Advance (${formatINR(totalAllocated)})`
                : isEditing
                  ? `Save Changes (${formatINR(parsedPayAmount)})`
                  : `Confirm Payment (${formatINR(parsedPayAmount)})`}
            </Button>
          )}
        </form>
      </Sheet>

      <VendorFormSheet
        open={isNewVendorOpen}
        onOpenChange={setIsNewVendorOpen}
        onSaved={(v: VendorRecord) => {
          const opt: VendorPaymentOption = {
            id: v.id,
            name: v.name,
            type: v.type,
            mobile: v.mobile,
            city: v.city,
            outstanding_balance: 0,
            advance_balance: 0,
          };
          setVendors((prev) => [opt, ...prev]);
          setSelectedVendor(opt);
        }}
        onUseExisting={(match) => {
          const existing = vendors.find((v) => v.id === match.id) || {
            id: match.id,
            name: match.name,
            mobile: match.mobile,
            city: match.city,
          };
          setSelectedVendor(existing);
        }}
      />
    </>
  );
};
