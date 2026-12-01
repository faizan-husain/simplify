import React, { useState } from 'react';
import { supabase } from '../../lib/supabase';
import { getErrorMessage } from '../../i18n';
import { formatInputDate } from '../../lib/dates';
import { Dialog } from '../ui/Dialog';
import { Button } from '../ui/Button';
import { Input } from '../ui/Input';
import { AmountInput } from '../ui/AmountInput';
import { useToast } from '../ui/Toast';

export interface CashOpeningBalanceModalProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  initialAmount?: number;
  initialDate?: string | null;
  initialNotes?: string | null;
  initialReference?: string | null;
  fyLabel?: string;
  onSuccess?: () => void;
}

export const CashOpeningBalanceModal: React.FC<CashOpeningBalanceModalProps> = ({
  open,
  onOpenChange,
  initialAmount = 0,
  initialDate,
  initialNotes,
  initialReference,
  fyLabel,
  onSuccess,
}) => {
  const { showToast } = useToast();

  const [amount, setAmount] = useState('0');
  const [effectiveDate, setEffectiveDate] = useState(formatInputDate(new Date()));
  const [reference, setReference] = useState('');
  const [notes, setNotes] = useState('');
  const [reason, setReason] = useState('');
  const [saving, setSaving] = useState(false);

  React.useEffect(() => {
    if (open) {
      setAmount(String(initialAmount ?? 0));
      setEffectiveDate(initialDate ? String(initialDate).slice(0, 10) : formatInputDate(new Date()));
      setReference(initialReference || '');
      setNotes(initialNotes || '');
      setReason('');
    }
  }, [open, initialAmount, initialDate, initialNotes, initialReference]);

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    const numericAmount = parseFloat(amount);
    if (Number.isNaN(numericAmount) || numericAmount < 0) {
      showToast('Opening balance must be zero or greater', 'error');
      return;
    }

    setSaving(true);
    try {
      const payload = {
        amount: numericAmount,
        effective_date: effectiveDate || formatInputDate(new Date()),
        reference: reference.trim() || null,
        notes: notes.trim() || 'Initial Cash Opening Balance',
        reason: reason.trim() || null,
      };

      const { error } = await supabase.rpc('set_cash_opening_balance', {
        payload,
      });
      if (error) throw error;

      showToast('Cash opening balance saved', 'success');
      onOpenChange(false);
      onSuccess?.();
    } catch (err: any) {
      showToast(getErrorMessage(err.message), 'error');
    } finally {
      setSaving(false);
    }
  };

  return (
    <Dialog
      open={open}
      onOpenChange={onOpenChange}
      title="Cash in Hand Opening Balance"
      description={
        fyLabel
          ? `Set starting cash drawer balance for FY ${fyLabel}. Recorded as the first passbook entry and excluded from profit.`
          : 'Set starting cash drawer balance. Recorded as the first passbook entry and excluded from profit.'
      }
    >
      <form onSubmit={handleSubmit} className="space-y-4">
        <div className="grid grid-cols-1 sm:grid-cols-2 gap-3">
          <AmountInput
            label="Opening Balance (₹)"
            value={amount}
            onChange={setAmount}
            min={0}
            required
          />

          <Input
            label="Effective Date"
            type="date"
            value={effectiveDate}
            onChange={(e) => setEffectiveDate(e.target.value)}
            required
          />
        </div>

        <div className="grid grid-cols-1 sm:grid-cols-2 gap-3">
          <Input
            label="Reference (Optional)"
            placeholder="e.g. Cash Count Sheet"
            value={reference}
            onChange={(e) => setReference(e.target.value)}
          />

          <Input
            label="Notes (Optional)"
            placeholder="e.g. Opening drawer cash"
            value={notes}
            onChange={(e) => setNotes(e.target.value)}
          />
        </div>

        {(initialAmount ?? 0) > 0 && (
          <Input
            label="Correction / Adjustment Reason (Optional)"
            placeholder="e.g. Corrected physical cash count"
            value={reason}
            onChange={(e) => setReason(e.target.value)}
          />
        )}

        <div className="rounded-xl bg-slate-50 border border-slate-200/80 p-3 text-xs text-slate-600 leading-relaxed">
          This amount appears as an explicit <strong className="font-semibold text-slate-800">Opening Balance</strong> row at the start of the Cash Passbook and carries forward automatically on Financial Year rollover.
        </div>

        <div className="flex justify-end gap-2 pt-2 border-t border-slate-100">
          <Button
            type="button"
            variant="ghost"
            size="sm"
            onClick={() => onOpenChange(false)}
            disabled={saving}
          >
            Cancel
          </Button>
          <Button type="submit" variant="primary" size="sm" disabled={saving}>
            {saving ? 'Saving...' : 'Save Opening Balance'}
          </Button>
        </div>
      </form>
    </Dialog>
  );
};
