import React, { Suspense, lazy, useEffect, useState } from 'react';
import { useLocation, useNavigate } from 'react-router-dom';
import { clsx } from 'clsx';
import {
  ArrowDownLeft,
  ArrowUpRight,
  Building2,
  ChevronLeft,
  ChevronRight,
  PlusCircle,
  RefreshCw,
  Tag,
  Trash2,
  Users,
} from 'lucide-react';
import { useAuth } from '../../context/AuthContext';
import { invalidatePageCache } from '../../lib/pageCache';
import { useToast } from '../ui/Toast';

const ReceivePaymentSheet = lazy(() =>
  import('../receipts/ReceivePaymentSheet').then((m) => ({ default: m.ReceivePaymentSheet }))
);
const ReceiptDetailModal = lazy(() =>
  import('../receipts/ReceiptDetailModal').then((m) => ({ default: m.ReceiptDetailModal }))
);
const PayVendorSheet = lazy(() =>
  import('../payments/PayVendorSheet').then((m) => ({ default: m.PayVendorSheet }))
);

const RIGHT_BAR_STORAGE_KEY = 'simplify_right_bar_collapsed';

export const RightShortcutBar: React.FC = () => {
  const navigate = useNavigate();
  const location = useLocation();
  const { business, member } = useAuth();
  const { showToast } = useToast();

  const isStaff = member?.role === 'STAFF';

  const [isCollapsed, setIsCollapsed] = useState<boolean>(() => {
    try {
      return localStorage.getItem(RIGHT_BAR_STORAGE_KEY) === 'true';
    } catch {
      return false;
    }
  });
  const [refreshing, setRefreshing] = useState(false);
  const [isReceivePaymentOpen, setIsReceivePaymentOpen] = useState(false);
  const [selectedReceiptId, setSelectedReceiptId] = useState<string | null>(null);
  const [isPayVendorOpen, setIsPayVendorOpen] = useState(false);

  useEffect(() => {
    try {
      localStorage.setItem(RIGHT_BAR_STORAGE_KEY, String(isCollapsed));
    } catch {
      // Ignore storage write issues
    }
  }, [isCollapsed]);

  const broadcastRefresh = (showFeedback = false) => {
    if (business?.id) {
      invalidatePageCache(`${business.id}:`);
    }
    window.dispatchEvent(new CustomEvent('simplify:sync', { detail: { manual: true } }));
    window.dispatchEvent(new CustomEvent('simplify:jobs_updated'));
    if (showFeedback) {
      setRefreshing(true);
      setTimeout(() => setRefreshing(false), 650);
      showToast('Data refreshed', 'success');
    }
  };

  const iconBtnBase =
    'w-9 h-9 rounded-xl flex items-center justify-center transition-all duration-150 cursor-pointer shrink-0 select-none';

  const dottedSeparator = (
    <div aria-hidden="true" className="flex items-center justify-center gap-1 my-1.5">
      <span className="w-[3px] h-[3px] rounded-full bg-slate-300" />
      <span className="w-[3px] h-[3px] rounded-full bg-slate-300" />
      <span className="w-[3px] h-[3px] rounded-full bg-slate-300" />
      <span className="w-[3px] h-[3px] rounded-full bg-slate-300" />
    </div>
  );

  return (
    <>
      {/* Desktop Right Compact Utility Bar (matches Left Sidebar color & spacing) */}
      <aside
        aria-label="Quick shortcuts bar"
        data-collapsed={isCollapsed ? 'true' : 'false'}
        className={clsx(
          'hidden md:flex flex-col items-center justify-between bg-white flex-shrink-0 z-30 transition-all duration-200 select-none print:hidden overflow-hidden',
          isCollapsed ? 'w-0 border-l-0 opacity-0 pointer-events-none' : 'w-[56px] border-l border-divider py-4'
        )}
      >
        <div className="flex flex-col items-center gap-1.5 w-full px-2">
          {/* 1. New Bill */}
          <button
            type="button"
            onClick={() => navigate('/bills/new')}
            title="New Bill"
            aria-label="New Bill"
            className={clsx(
              iconBtnBase,
              location.pathname === '/bills/new'
                ? 'bg-[#EAF2F1] text-[#0F766E] shadow-[0_1px_2px_rgba(15,118,110,0.05)]'
                : 'text-[#6B7280] hover:text-text hover:bg-[#F3F4F6]'
            )}
          >
            <PlusCircle className="w-[18px] h-[18px] stroke-[1.9]" />
          </button>

          {/* 2. Refresh (matching Dashboard Refresh icon & sync) */}
          <button
            type="button"
            onClick={() => broadcastRefresh(true)}
            disabled={refreshing}
            title="Refresh"
            aria-label="Refresh"
            className={clsx(
              iconBtnBase,
              'text-[#6B7280] hover:text-text hover:bg-[#F3F4F6] disabled:opacity-60'
            )}
          >
            <RefreshCw
              className={clsx(
                'w-[18px] h-[18px] stroke-[1.9]',
                refreshing && 'animate-spin text-[#0F766E]'
              )}
            />
          </button>

          {dottedSeparator}

          {/* 3. Receive Payment */}
          <button
            type="button"
            onClick={() => setIsReceivePaymentOpen(true)}
            title="Receive Payment"
            aria-label="Receive Payment"
            className={clsx(
              iconBtnBase,
              isReceivePaymentOpen
                ? 'bg-[#EAF2F1] text-[#0F766E] shadow-[0_1px_2px_rgba(15,118,110,0.05)]'
                : 'text-[#6B7280] hover:text-[#0F766E] hover:bg-[#EAF2F1]/70'
            )}
          >
            <ArrowDownLeft className="w-[18px] h-[18px] stroke-[1.9]" />
          </button>

          {/* 4. Pay Vendor (Owner/Accountant only) */}
          {!isStaff && (
            <button
              type="button"
              onClick={() => setIsPayVendorOpen(true)}
              title="Pay Vendor"
              aria-label="Pay Vendor"
              className={clsx(
                iconBtnBase,
                isPayVendorOpen
                  ? 'bg-[#EAF2F1] text-[#0F766E] shadow-[0_1px_2px_rgba(15,118,110,0.05)]'
                  : 'text-[#6B7280] hover:text-text hover:bg-[#F3F4F6]'
              )}
            >
              <ArrowUpRight className="w-[18px] h-[18px] stroke-[1.9]" />
            </button>
          )}

          {dottedSeparator}

          {/* 5. Customers */}
          <button
            type="button"
            onClick={() => navigate('/customers')}
            title="Customers"
            aria-label="Customers"
            className={clsx(
              iconBtnBase,
              location.pathname.startsWith('/customers')
                ? 'bg-[#EAF2F1] text-[#0F766E] shadow-[0_1px_2px_rgba(15,118,110,0.05)]'
                : 'text-[#6B7280] hover:text-text hover:bg-[#F3F4F6]'
            )}
          >
            <Users className="w-[18px] h-[18px] stroke-[1.9]" />
          </button>

          {/* 6. Vendors (Owner/Accountant only) */}
          {!isStaff && (
            <button
              type="button"
              onClick={() => navigate('/vendors')}
              title="Vendors"
              aria-label="Vendors"
              className={clsx(
                iconBtnBase,
                location.pathname.startsWith('/vendors')
                  ? 'bg-[#EAF2F1] text-[#0F766E] shadow-[0_1px_2px_rgba(15,118,110,0.05)]'
                  : 'text-[#6B7280] hover:text-text hover:bg-[#F3F4F6]'
              )}
            >
              <Building2 className="w-[18px] h-[18px] stroke-[1.9]" />
            </button>
          )}

          {/* 7. Services */}
          <button
            type="button"
            onClick={() => navigate('/services')}
            title="Services"
            aria-label="Services"
            className={clsx(
              iconBtnBase,
              location.pathname.startsWith('/services')
                ? 'bg-[#EAF2F1] text-[#0F766E] shadow-[0_1px_2px_rgba(15,118,110,0.05)]'
                : 'text-[#6B7280] hover:text-text hover:bg-[#F3F4F6]'
            )}
          >
            <Tag className="w-[18px] h-[18px] stroke-[1.9]" />
          </button>

          {/* 8. Recently Deleted (Red, Owner/Accountant only) */}
          {!isStaff && (
            <>
              {dottedSeparator}
              <button
                type="button"
                onClick={() => navigate('/recently-deleted')}
                title="Recently Deleted"
                aria-label="Recently Deleted"
                className={clsx(
                  iconBtnBase,
                  location.pathname.startsWith('/recently-deleted')
                    ? 'bg-rose-100/80 text-rose-700 shadow-[0_1px_2px_rgba(225,29,72,0.08)]'
                    : 'text-rose-600 hover:text-rose-700 hover:bg-rose-50'
                )}
              >
                <Trash2 className="w-[18px] h-[18px] stroke-[1.9]" />
              </button>
            </>
          )}
        </div>

        {/* Bottom Toggle: Hide Bar Completely Inside */}
        <button
          type="button"
          onClick={() => setIsCollapsed(true)}
          title="Hide Shortcut Bar"
          aria-label="Hide shortcut bar"
          className="w-9 h-9 rounded-full bg-[#EEF0F3] hover:bg-[#E2E6EB] text-[#4B5563] hover:text-text flex items-center justify-center transition-all cursor-pointer shrink-0"
        >
          <ChevronRight className="w-4 h-4 stroke-[2.2]" />
        </button>
      </aside>

      {/* Bottom Edge-Docked Mini Re-open Tab when Bar is Completely Hidden */}
      {isCollapsed && (
        <button
          type="button"
          onClick={() => setIsCollapsed(false)}
          title="Show Shortcut Bar"
          aria-label="Show shortcut bar"
          className="hidden md:flex fixed right-0 bottom-5 z-30 w-6 h-9 rounded-l-xl bg-[#EEF0F3] hover:bg-[#E2E6EB] text-[#4B5563] hover:text-text shadow-[0_2px_8px_rgba(0,0,0,0.08)] items-center justify-center transition-all cursor-pointer print:hidden"
        >
          <ChevronLeft className="w-3.5 h-3.5 stroke-[2.6]" />
        </button>
      )}

      {/* Quick Action Drawers accessible from any screen (lazy-loaded on demand) */}
      <Suspense fallback={null}>
        {isReceivePaymentOpen && (
          <ReceivePaymentSheet
            open={isReceivePaymentOpen}
            onOpenChange={setIsReceivePaymentOpen}
            onSuccess={() => broadcastRefresh(false)}
            onViewReceipt={(receiptId) => setSelectedReceiptId(receiptId)}
          />
        )}

        {Boolean(selectedReceiptId) && (
          <ReceiptDetailModal
            open={Boolean(selectedReceiptId)}
            onOpenChange={(open) => !open && setSelectedReceiptId(null)}
            receiptId={selectedReceiptId}
          />
        )}

        {!isStaff && isPayVendorOpen && (
          <PayVendorSheet
            open={isPayVendorOpen}
            onOpenChange={setIsPayVendorOpen}
            onSuccess={() => broadcastRefresh(false)}
          />
        )}
      </Suspense>
    </>
  );
};
