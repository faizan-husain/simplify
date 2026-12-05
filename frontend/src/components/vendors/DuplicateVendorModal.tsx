import React from 'react';
import { Dialog } from '../ui/Dialog';
import { formatINR } from '../../lib/money';
import { t } from '../../i18n';

export interface MatchingVendor {
  id: string;
  name: string;
  mobile: string | null;
  whatsapp?: string | null;
  type: string;
  city?: string | null;
  total_due: number;
  advance_balance?: number;
}

export interface DuplicateVendorModalProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  matches: MatchingVendor[];
  onUseExisting: (vendor: MatchingVendor) => void;
  onCreateAnyway: () => void;
}

export const DuplicateVendorModal: React.FC<DuplicateVendorModalProps> = ({
  open,
  onOpenChange,
  matches,
  onUseExisting,
  onCreateAnyway,
}) => {
  if (matches.length === 0) return null;
  const match = matches[0];

  return (
    <Dialog
      open={open}
      onOpenChange={onOpenChange}
      title={t('vendors.possible_duplicate')}
      className="sm:max-w-[440px] border-0 shadow-[0_8px_30px_rgba(0,0,0,0.1)]"
    >
      <div className="space-y-4">
        <div className="bg-[#EEF0F3] p-4 rounded-2xl border-0 shadow-2xs text-sm">
          <div className="font-semibold text-slate-900 break-words">{match.name}</div>
          <div className="text-xs text-slate-500 mt-0.5 break-words">
            {match.mobile || 'No mobile'} · {match.type === 'WALK_IN' ? 'Walk-in' : 'Regular'}
            {match.city ? ` · ${match.city}` : ''}
          </div>
          <div className="mt-2 flex flex-wrap items-center gap-3 text-xs font-medium text-slate-700">
            <span>
              Payable Due:{' '}
              <span className="font-semibold text-rose-600 tabular-nums">
                {formatINR(match.total_due || 0)}
              </span>
            </span>
            {(match.advance_balance || 0) > 0 && (
              <span>
                Advance:{' '}
                <span className="font-semibold text-emerald-700 tabular-nums">
                  {formatINR(match.advance_balance || 0)}
                </span>
              </span>
            )}
          </div>
        </div>

        <div className="flex flex-col sm:flex-row gap-2 pt-2">
          <button
            type="button"
            className="flex-1 h-10 rounded-xl border-0 bg-slate-900 hover:bg-slate-800 text-white font-semibold text-xs sm:text-sm shadow-xs transition-all cursor-pointer"
            onClick={() => {
              onUseExisting(match);
              onOpenChange(false);
            }}
          >
            {t('vendors.use_existing')}
          </button>
          <button
            type="button"
            className="flex-1 h-10 rounded-xl border-0 bg-slate-100 hover:bg-slate-200 text-slate-800 font-semibold text-xs sm:text-sm shadow-2xs transition-all cursor-pointer"
            onClick={() => {
              onCreateAnyway();
              onOpenChange(false);
            }}
          >
            {t('vendors.create_new_anyway')}
          </button>
        </div>
      </div>
    </Dialog>
  );
};
