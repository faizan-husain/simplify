import React, { useEffect, useRef, useState } from 'react';
import Decimal from 'decimal.js';
import { ChevronDown, ChevronUp, Plus, RotateCcw, Search } from 'lucide-react';
import { supabase } from '../../lib/supabase';
import { generateIdempotencyKey } from '../../lib/idempotency';
import { getErrorMessage } from '../../i18n';
import { Sheet } from '../ui/Sheet';
import { Input } from '../ui/Input';
import { Button } from '../ui/Button';
import { SegmentedControl } from '../ui/SegmentedControl';
import { useToast } from '../ui/Toast';
import { VendorFormSheet, VendorRecord } from '../vendors/VendorFormSheet';

export interface VendorBillRecord {
  id: string;
  vendor_id: string;
  number: string;
  vendor_invoice_no?: string | null;
  bill_date: string;
  due_date?: string | null;
  invoice_id?: string | null;
  description: string;
  amount: number;
  paid_amount: number;
  status: 'ACTIVE' | 'CANCELLED';
  notes?: string | null;
  vendors?: VendorRecord | null;
}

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
  const { showToast } = useToast();
  const idempotencyKeyRef = useRef<string>(generateIdempotencyKey('vbill'));

  const [vendors, setVendors] = useState<VendorRecord[]>([]);
  const [vendorSearch, setVendorSearch] = useState('');
  const [vendorDropdownOpen, setVendorDropdownOpen] = useState(false);
  const [selectedVendor, setSelectedVendor] = useState<VendorRecord | null>(null);
  const [isNewVendorOpen, setIsNewVendorOpen] = useState(false);

  // Essential fields
  const [description, setDescription] = useState('');
  const [amount, setAmount] = useState('');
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
  const [payMode, setPayMode] = useState<'CASH' | 'UPI' | 'CARD' | 'BANK' | 'CHEQUE'>('CASH');
  const [selectedBankId, setSelectedBankId] = useState('');
  const [payReference, setPayReference] = useState('');

  const [saving, setSaving] = useState(false);
  const [loadingPrevious, setLoadingPrevious] = useState(false);
  const [errorMsg, setErrorMsg] = useState<string | null>(null);
  const prevOpenRef = useRef(false);
  const lastEditIdRef = useRef<string | null>(null);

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
      if (bList.length > 0 && !selectedBankId) {
        setSelectedBankId(bList[0].id);
      }

      if (editingBill) {
        const matched = vList.find((v) => v.id === editingBill.vendor_id) || editingBill.vendors || null;
        setSelectedVendor(matched);
        setVendorSearch(matched?.name || '');
        setVendorInvoiceNo(editingBill.vendor_invoice_no || '');
        setBillDate(editingBill.bill_date);
        setDueDate(editingBill.due_date || '');
        setDescription(editingBill.description || '');
        setAmount(String(editingBill.amount || ''));
        setInvoiceId(editingBill.invoice_id || '');
        setNotes(editingBill.notes || '');
        setPayOption('UNPAID');
        setShowOptional(Boolean(editingBill.vendor_invoice_no || editingBill.due_date || editingBill.invoice_id || editingBill.notes));
      } else {
        const pre = prefillVendorId ? vList.find((v) => v.id === prefillVendorId) || null : null;
        setSelectedVendor(pre);
        setVendorSearch(pre?.name || '');
        setVendorInvoiceNo('');
        const today = new Date().toISOString().split('T')[0];
        setBillDate(today);
        setDueDate('');
        setDescription('');
        setAmount('');
        setInvoiceId('');
        setNotes('');
        setPayOption('UNPAID');
        setPayAmount('');
        setPayMode('CASH');
        setPayReference('');
        setShowOptional(false);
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

  const handleSameAsPreviousBill = async () => {
    setLoadingPrevious(true);
    setErrorMsg(null);
    try {
      const { data: latestBill, error } = await supabase
        .from('vendor_bills')
        .select('*, vendors(id, name, type, mobile, whatsapp, city)')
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

      setDescription(b.description || '');
      const amtStr = b.amount ? String(b.amount) : '';
      setAmount(amtStr);
      if (payOption === 'PAY_NOW' && amtStr) {
        setPayAmount(amtStr);
      }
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

    if (!description.trim()) {
      setErrorMsg('Please enter item or work details.');
      return;
    }

    let parsedAmt = 0;
    try {
      const dec = new Decimal(amount || '0');
      if (!dec.isFinite() || dec.lte(0)) throw new Error('Invalid');
      parsedAmt = dec.toDecimalPlaces(2).toNumber();
    } catch {
      setErrorMsg('Please enter a valid amount.');
      return;
    }

    if (editingBill && parsedAmt < Number(editingBill.paid_amount || 0)) {
      setErrorMsg(`Bill amount cannot be less than already-paid amount (₹${editingBill.paid_amount}).`);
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
        const pDec = new Decimal(payAmount || String(parsedAmt));
        if (!pDec.isFinite() || pDec.lte(0)) throw new Error('Invalid');
        if (pDec.gt(parsedAmt)) {
          setErrorMsg('Payment cannot exceed the bill amount.');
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
            description: description.trim(),
            amount: parsedAmt,
            notes: notes.trim() || null,
          },
        });
        if (error) throw error;
        showToast('Vendor bill updated', 'success');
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
            description: description.trim(),
            amount: parsedAmt,
            notes: notes.trim() || null,
            idempotency_key: idempotencyKeyRef.current,
            pay_now: payNowPayload,
          },
        });
        if (error) throw error;
        showToast(payNowPayload ? 'Bill saved & paid' : 'Bill saved', 'success');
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
        className="border-0 shadow-[0_8px_30px_rgba(0,0,0,0.1)]"
      >
        <form onSubmit={handleSubmit} className="space-y-4 pb-4">
          {editingBill && Number(editingBill.paid_amount || 0) > 0 && (
            <div className="p-3 rounded-xl bg-[#EAF2F1] text-[#0F766E] text-xs font-medium leading-relaxed">
              Already paid <strong>₹{editingBill.paid_amount}</strong> against this bill. You can fix spelling, ref #, dates, notes, or update bill total (minimum ₹{editingBill.paid_amount}).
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
              <span className="text-slate-500">{editingBill.number}</span>
            </div>
          )}

          <Input
            label="Details *"
            value={description}
            onChange={(e) => setDescription(e.target.value)}
            placeholder="What was purchased / done?"
            required
          />

          <div className="grid grid-cols-2 gap-3">
            <Input
              label="Amount (₹) *"
              type="number"
              step="0.01"
              min="0.01"
              value={amount}
              onChange={(e) => {
                setAmount(e.target.value);
                if (payOption === 'PAY_NOW') setPayAmount(e.target.value);
              }}
              placeholder="0"
              required
            />
            <Input
              label="Bill Date"
              type="date"
              value={billDate}
              onChange={(e) => setBillDate(e.target.value)}
              required
            />
          </div>

          {!editingBill && (
            <div className="space-y-3">
              <SegmentedControl
                value={payOption}
                onChange={(val) => {
                  const next = val as 'UNPAID' | 'PAY_NOW';
                  setPayOption(next);
                  if (next === 'PAY_NOW' && !payAmount && amount) setPayAmount(amount);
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
                      onChange={(e) => setPayAmount(e.target.value)}
                      placeholder={amount || '0'}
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
