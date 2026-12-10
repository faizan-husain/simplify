import React, { useEffect, useMemo, useRef, useState } from 'react';
import { clsx } from 'clsx';
import {
  ArrowUpRight,
  BookOpen,
  Edit2,
  MapPin,
  Phone,
  Plus,
  Search,
  Trash2,
} from 'lucide-react';
import { supabase } from '../lib/supabase';
import { getPageCache, pageCacheKey, setPageCache } from '../lib/pageCache';
import { formatINR } from '../lib/money';
import { formatMobileDisplay } from '../lib/phone';
import { useAuth } from '../context/AuthContext';
import { useOnSync } from '../hooks/useRealtimeSync';
import { getErrorMessage, t } from '../i18n';
import { Input } from '../components/ui/Input';
import { SegmentedControl } from '../components/ui/SegmentedControl';
import { EmptyState } from '../components/ui/EmptyState';
import { Skeleton } from '../components/ui/Skeleton';
import { ConfirmDialog } from '../components/ui/ConfirmDialog';
import { useToast } from '../components/ui/Toast';
import { VendorFormSheet, VendorRecord } from '../components/vendors/VendorFormSheet';
import { VendorDetailModal } from '../components/payments/VendorDetailModal';
import { PayVendorSheet } from '../components/payments/PayVendorSheet';

interface VendorRow extends VendorRecord {
  total_bills: number;
  unpaid_bills_count: number;
  total_billed: number;
  total_paid: number;
  outstanding_balance: number;
  overdue_amount: number;
  advance_balance: number;
  last_payment_date: string | null;
}

export const VendorsPage: React.FC = () => {
  const { showToast } = useToast();
  const { business } = useAuth();
  const searchInputRef = useRef<HTMLInputElement>(null);

  const vendorsCacheKey = pageCacheKey(business?.id, 'vendors');
  const initialVendors = getPageCache<VendorRow[]>(vendorsCacheKey);

  const [vendors, setVendors] = useState<VendorRow[]>(initialVendors ?? []);
  const [loading, setLoading] = useState(!initialVendors);

  const [search, setSearch] = useState('');
  const [filterType, setFilterType] = useState<'ALL' | 'WITH_DUE' | 'REGULAR' | 'WALK_IN'>('ALL');
  const [sortBy, setSortBy] = useState<'DUE_DESC' | 'NAME_ASC'>('DUE_DESC');

  const [isFormOpen, setIsFormOpen] = useState(false);
  const [editingVendor, setEditingVendor] = useState<VendorRecord | null>(null);
  const [vendorToDelete, setVendorToDelete] = useState<VendorRow | null>(null);
  const [deleting, setDeleting] = useState(false);

  const [ledgerVendorId, setLedgerVendorId] = useState<string | null>(null);
  const [payVendor, setPayVendor] = useState<VendorRow | null>(null);
  const [isPaySheetOpen, setIsPaySheetOpen] = useState(false);

  const fetchVendors = async (silent = false) => {
    const cacheKey = pageCacheKey(business?.id, 'vendors');
    const cached = getPageCache<VendorRow[]>(cacheKey);
    if (cached && !silent) {
      setVendors(cached);
    }
    if (!silent && !cached) setLoading(true);
    try {
      const { data, error } = await supabase.rpc('vendor_outstanding_summary');
      if (error) throw error;
      const next = Array.isArray(data) ? (data as any[]) : [];
      setPageCache(cacheKey, next);
      setVendors(next);
    } catch (err: any) {
      showToast(getErrorMessage(err.message), 'error');
    } finally {
      setLoading(false);
    }
  };

  useEffect(() => {
    fetchVendors(Boolean(getPageCache(pageCacheKey(business?.id, 'vendors'))));
  }, [business?.id]);

  useOnSync(() => {
    fetchVendors(true);
  }, ['vendors', 'vendor_bills', 'vendor_bill_items', 'payments', 'vendor_payment_allocations']);

  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if (isFormOpen || ledgerVendorId || isPaySheetOpen) return;
      const el = document.activeElement as HTMLElement | null;
      const typing =
        el &&
        (el.tagName === 'INPUT' || el.tagName === 'TEXTAREA' || el.tagName === 'SELECT' || el.isContentEditable);
      if (e.key === '/' && !typing) {
        e.preventDefault();
        searchInputRef.current?.focus();
      }
    };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, [isFormOpen, ledgerVendorId, isPaySheetOpen]);

  const dueVendorsCount = useMemo(
    () => vendors.filter((v) => Number(v.outstanding_balance || 0) > 0).length,
    [vendors]
  );

  const filteredVendors = useMemo(() => {
    return vendors
      .filter((v) => {
        if (search.trim()) {
          const q = search.toLowerCase();
          const match =
            v.name?.toLowerCase().includes(q) ||
            (v.mobile && v.mobile.includes(q)) ||
            (v.city && v.city.toLowerCase().includes(q)) ||
            (v.address && v.address.toLowerCase().includes(q));
          if (!match) return false;
        }
        if (filterType === 'WITH_DUE') return Number(v.outstanding_balance || 0) > 0;
        if (filterType === 'REGULAR') return v.type === 'REGULAR';
        if (filterType === 'WALK_IN') return v.type === 'WALK_IN';
        return true;
      })
      .sort((a, b) => {
        if (sortBy === 'DUE_DESC') {
          const diff = Number(b.outstanding_balance || 0) - Number(a.outstanding_balance || 0);
          if (diff !== 0) return diff;
        }
        return a.name.localeCompare(b.name);
      });
  }, [vendors, search, filterType, sortBy]);

  const confirmDeleteVendor = async () => {
    if (!vendorToDelete) return;
    setDeleting(true);
    try {
      const { error } = await supabase.rpc('soft_delete', { p_table: 'vendors', p_id: vendorToDelete.id });
      if (error) throw error;
      showToast('Vendor deleted', 'success');
      setVendorToDelete(null);
      fetchVendors();
    } catch (err: any) {
      showToast(getErrorMessage(err.message), 'error');
    } finally {
      setDeleting(false);
    }
  };

  return (
    <div className="max-w-6xl mx-auto space-y-5 pb-12">
      {/* Header matching CustomersPage 1:1 */}
      <div className="flex flex-col sm:flex-row sm:items-center justify-between gap-3">
        <div>
          <h1 className="text-2xl font-bold tracking-tight text-slate-900">{t('vendors.title')}</h1>
          <p className="text-xs text-text-muted mt-0.5">
            {vendors.length} total vendors
            {dueVendorsCount > 0 && (
              <span className="ml-1.5 font-semibold text-rose-600">
                · {dueVendorsCount} with payable dues
              </span>
            )}
          </p>
        </div>
        <button
          type="button"
          onClick={() => {
            setEditingVendor(null);
            setIsFormOpen(true);
          }}
          className="h-10 px-4 rounded-xl border-0 bg-slate-900 hover:bg-slate-800 text-white text-xs sm:text-sm font-semibold shadow-xs flex items-center justify-center gap-1.5 transition-all cursor-pointer"
        >
          <Plus className="w-4 h-4" />
          <span>{t('vendors.add_vendor')}</span>
        </button>
      </div>

      {/* Filter & Search Bar matching CustomersPage 1:1 */}
      <div className="space-y-3">
        <div className="flex flex-col sm:flex-row gap-3">
          <div className="relative flex-1">
            <Input
              ref={searchInputRef}
              placeholder="Search vendor by name, mobile or city... (Press / to search)"
              value={search}
              onChange={(e) => setSearch(e.target.value)}
              leftIcon={<Search className="w-4 h-4 text-[#94A3B8]" />}
              className="border-0 bg-white shadow-[0_2px_8px_rgba(0,0,0,0.04),0_1px_2px_rgba(0,0,0,0.02)] focus:ring-2 focus:ring-[#0F766E]/20 rounded-xl h-11"
            />
          </div>
          <div className="flex items-center gap-2 flex-wrap">
            <SegmentedControl
              value={filterType}
              onChange={(val) => {
                const next = val as any;
                setFilterType(next);
                if (next === 'WITH_DUE') setSortBy('DUE_DESC');
              }}
              options={[
                { label: t('common.all'), value: 'ALL' },
                { label: 'Due', value: 'WITH_DUE' },
                { label: t('vendors.regular'), value: 'REGULAR' },
                { label: t('vendors.walk_in'), value: 'WALK_IN' },
              ]}
            />
          </div>
        </div>

        {/* Sort Track */}
        <div className="flex items-center justify-between text-xs text-slate-500 pt-0.5">
          <div className="font-medium">
            Showing <strong className="text-slate-900">{filteredVendors.length}</strong>{' '}
            {filteredVendors.length === 1 ? 'vendor' : 'vendors'}
          </div>

          <div className="flex items-center gap-2">
            <span className="text-slate-400 font-medium hidden sm:inline">Sort:</span>
            <div className="inline-flex p-1 bg-[#EEF0F3] rounded-xl text-xs font-semibold">
              <button
                type="button"
                onClick={() => setSortBy('DUE_DESC')}
                className={`px-2.5 py-1 rounded-lg transition-all cursor-pointer ${
                  sortBy === 'DUE_DESC'
                    ? 'bg-white text-slate-900 shadow-2xs font-bold'
                    : 'text-slate-500 hover:text-slate-900'
                }`}
              >
                Highest Due
              </button>
              <button
                type="button"
                onClick={() => setSortBy('NAME_ASC')}
                className={`px-2.5 py-1 rounded-lg transition-all cursor-pointer ${
                  sortBy === 'NAME_ASC'
                    ? 'bg-white text-slate-900 shadow-2xs font-bold'
                    : 'text-slate-500 hover:text-slate-900'
                }`}
              >
                Name (A–Z)
              </button>
            </div>
          </div>
        </div>
      </div>

      {/* Vendors Grid (Clean 3-col matching CustomersPage) */}
      {loading ? (
        <div className="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-3 gap-3">
          <Skeleton className="h-28 w-full rounded-2xl border-0" />
          <Skeleton className="h-28 w-full rounded-2xl border-0" />
          <Skeleton className="h-28 w-full rounded-2xl border-0" />
        </div>
      ) : filteredVendors.length === 0 ? (
        <EmptyState
          message={
            filterType === 'WITH_DUE'
              ? 'No vendors with pending payables.'
              : t('common.empty')
          }
          actionLabel={filterType === 'WITH_DUE' ? undefined : t('vendors.add_vendor')}
          onAction={
            filterType === 'WITH_DUE'
              ? undefined
              : () => {
                  setEditingVendor(null);
                  setIsFormOpen(true);
                }
          }
        />
      ) : (
        <div className="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-3 gap-3.5">
          {filteredVendors.map((vendor) => {
            const payable = Number(vendor.outstanding_balance || 0);
            const adv = Number(vendor.advance_balance || 0);
            const isOverdue = Number(vendor.overdue_amount || 0) > 0;
            const locText = [vendor.city, vendor.address].filter(Boolean).join(' · ');

            return (
              <div
                key={vendor.id}
                onClick={() => setLedgerVendorId(vendor.id)}
                className={clsx(
                  'bg-white border-0 rounded-2xl p-4 sm:p-5 flex flex-col justify-between hover:-translate-y-0.5 transition-all cursor-pointer group',
                  'shadow-[0_2px_8px_rgba(0,0,0,0.04),0_1px_2px_rgba(0,0,0,0.02)] hover:shadow-[0_4px_16px_rgba(0,0,0,0.08)]'
                )}
              >
                <div>
                  {/* Row 1: Name + Type Pill on Left, Due / Adv / No Dues on Right */}
                  <div className="flex items-center justify-between gap-2">
                    <div className="min-w-0 flex-1 flex items-center gap-2">
                      <span className="text-[15px] font-semibold text-slate-900 truncate group-hover:text-[#0F766E] transition-colors">
                        {vendor.name}
                      </span>
                      <span
                        className={`px-2 py-0.5 text-[10.5px] font-semibold rounded-md border-0 shrink-0 ${
                          vendor.type === 'WALK_IN'
                            ? 'bg-amber-50 text-amber-700'
                            : 'bg-emerald-50 text-emerald-700'
                        }`}
                      >
                        {vendor.type === 'WALK_IN' ? 'Walk-in' : 'Regular'}
                      </span>
                    </div>

                    <div className="shrink-0 flex items-center justify-end">
                      {payable > 0 ? (
                        <span
                          className={`px-2 py-0.5 text-[11px] font-bold rounded-md border-0 tabular-nums ${
                            isOverdue ? 'bg-red-50 text-red-700' : 'bg-rose-50 text-rose-700'
                          }`}
                        >
                          Due: {formatINR(payable)}
                        </span>
                      ) : adv > 0 ? (
                        <span className="px-2 py-0.5 text-[11px] font-bold rounded-md border-0 bg-[#EAF2F1] text-[#0F766E] tabular-nums">
                          Adv: {formatINR(adv)}
                        </span>
                      ) : (
                        <span className="px-2 py-0.5 text-[11px] font-medium rounded-md border-0 bg-slate-50 text-slate-400">
                          No Dues
                        </span>
                      )}
                    </div>
                  </div>

                  {/* Row 2: Mobile on Left, Clean Icon Buttons on Right */}
                  <div className="flex items-center justify-between gap-2 mt-2 pt-2 border-t border-slate-100/70">
                    <div className="text-xs text-slate-500 tabular-nums flex items-center gap-1.5 min-w-0">
                      <Phone className="w-3 h-3 text-slate-400 shrink-0" />
                      <span className="truncate">
                        {vendor.mobile ? formatMobileDisplay(vendor.mobile) : 'No mobile'}
                      </span>
                    </div>

                    <div className="flex items-center gap-1.5 shrink-0" onClick={(e) => e.stopPropagation()}>
                      {payable > 0 && (
                        <button
                          type="button"
                          onClick={(e) => {
                            e.stopPropagation();
                            setPayVendor(vendor);
                            setIsPaySheetOpen(true);
                          }}
                          className="w-7 h-7 rounded-lg border-0 bg-emerald-50 hover:bg-emerald-100 text-emerald-600 hover:text-emerald-700 flex items-center justify-center shadow-2xs transition-all cursor-pointer hover:scale-105 active:scale-95"
                          title="Pay Vendor"
                        >
                          <ArrowUpRight className="w-3.5 h-3.5" />
                        </button>
                      )}

                      <button
                        type="button"
                        title={t('vendors.ledger')}
                        onClick={(e) => {
                          e.stopPropagation();
                          setLedgerVendorId(vendor.id);
                        }}
                        className="w-7 h-7 rounded-lg border-0 bg-slate-100/90 hover:bg-slate-200 text-slate-700 hover:text-slate-900 transition-all flex items-center justify-center cursor-pointer hover:scale-105"
                      >
                        <BookOpen className="w-3.5 h-3.5" />
                      </button>

                      <button
                        type="button"
                        title={t('common.edit')}
                        onClick={(e) => {
                          e.stopPropagation();
                          setEditingVendor(vendor);
                          setIsFormOpen(true);
                        }}
                        className="w-7 h-7 rounded-lg border-0 bg-slate-100/90 hover:bg-[#EAF2F1] text-slate-700 hover:text-[#0F766E] transition-all flex items-center justify-center cursor-pointer hover:scale-105"
                      >
                        <Edit2 className="w-3.5 h-3.5" />
                      </button>

                      <button
                        type="button"
                        title={t('common.delete')}
                        onClick={(e) => {
                          e.stopPropagation();
                          setVendorToDelete(vendor);
                        }}
                        className="w-7 h-7 rounded-lg border-0 bg-rose-50 hover:bg-rose-100 text-rose-600 hover:text-rose-700 transition-all flex items-center justify-center cursor-pointer hover:scale-105"
                      >
                        <Trash2 className="w-3.5 h-3.5" />
                      </button>
                    </div>
                  </div>
                </div>

                {locText && (
                  <div className="text-xs text-slate-400 mt-2 pt-1.5 border-t border-slate-100/50 truncate flex items-center gap-1">
                    <MapPin className="w-3 h-3 text-slate-300 shrink-0" />
                    <span className="truncate">{locText}</span>
                  </div>
                )}
              </div>
            );
          })}
        </div>
      )}

      <VendorFormSheet
        open={isFormOpen}
        onOpenChange={setIsFormOpen}
        vendor={editingVendor}
        onSaved={() => {
          showToast(editingVendor ? 'Vendor updated' : 'Vendor saved', 'success');
          fetchVendors();
        }}
        onUseExisting={(match) => {
          const found = vendors.find((v) => v.id === match.id);
          if (found) {
            setEditingVendor(found);
            setIsFormOpen(true);
          } else {
            setLedgerVendorId(match.id);
          }
        }}
      />

      <VendorDetailModal
        open={Boolean(ledgerVendorId)}
        onOpenChange={(v) => !v && setLedgerVendorId(null)}
        vendorId={ledgerVendorId}
        onVendorUpdated={fetchVendors}
      />

      <PayVendorSheet
        open={isPaySheetOpen}
        onOpenChange={setIsPaySheetOpen}
        prefillVendor={payVendor ? { id: payVendor.id, name: payVendor.name, mobile: payVendor.mobile } : null}
        initialMode="BILL_PAYMENT"
        onSuccess={fetchVendors}
      />

      <ConfirmDialog
        open={Boolean(vendorToDelete)}
        onOpenChange={(v) => !v && setVendorToDelete(null)}
        title="Delete Vendor?"
        description={`Delete "${vendorToDelete?.name}"? Vendors with bills or payments cannot be deleted.`}
        confirmLabel="Delete Vendor"
        onConfirm={confirmDeleteVendor}
        loading={deleting}
        variant="danger"
      />
    </div>
  );
};
