import React, { useEffect, useMemo, useRef, useState } from 'react';
import { Plus, User } from 'lucide-react';
import { rankCustomersForQuery } from '../../lib/customerSearch';
import { formatINR } from '../../lib/money';
import { Database } from '../../types/supabase';

type Customer = Database['public']['Tables']['customers']['Row'];

export interface CustomerSearchInputProps {
  inputRef?: React.RefObject<HTMLInputElement>;
  value: string;
  customers: Customer[];
  customerBalances: Record<string, number>;
  placeholder: string;
  highlightRequired?: boolean;
  onTextChange: (val: string) => void;
  onSelectCustomer: (customer: Customer) => void;
  onCreateNewCustomer: (name: string) => void;
  onAdvanceFocus: () => void;
}

export const CustomerSearchInput: React.FC<CustomerSearchInputProps> = ({
  inputRef,
  value,
  customers,
  customerBalances,
  placeholder,
  highlightRequired = false,
  onTextChange,
  onSelectCustomer,
  onCreateNewCustomer,
  onAdvanceFocus,
}) => {
  const containerRef = useRef<HTMLDivElement>(null);
  const listRef = useRef<HTMLDivElement>(null);
  const [open, setOpen] = useState(false);
  const [highlightedIndex, setHighlightedIndex] = useState(0);
  const [hasNavigated, setHasNavigated] = useState(false);

  const trimmed = value.trim();

  const matches = useMemo(
    () => (trimmed.length > 0 ? rankCustomersForQuery(customers, trimmed) : []),
    [customers, trimmed]
  );

  const isDropdownVisible = open && trimmed.length > 0;

  useEffect(() => {
    setHighlightedIndex(0);
    setHasNavigated(false);
  }, [value, customers.length]);

  useEffect(() => {
    if (!isDropdownVisible || !listRef.current) return;
    const activeEl = listRef.current.querySelector(
      `[data-cust-idx="${highlightedIndex}"]`
    ) as HTMLElement | null;
    if (activeEl && typeof activeEl.scrollIntoView === 'function') {
      activeEl.scrollIntoView({ block: 'nearest' });
    }
  }, [highlightedIndex, isDropdownVisible]);

  useEffect(() => {
    const handleDocMouseDown = (e: MouseEvent) => {
      if (containerRef.current && !containerRef.current.contains(e.target as Node)) {
        setOpen(false);
      }
    };
    document.addEventListener('mousedown', handleDocMouseDown);
    return () => document.removeEventListener('mousedown', handleDocMouseDown);
  }, []);

  const pickCustomer = (cust: Customer) => {
    setOpen(false);
    setHasNavigated(false);
    onSelectCustomer(cust);
  };

  const handleKeyDown = (e: React.KeyboardEvent<HTMLInputElement>) => {
    if (e.key === 'ArrowDown') {
      if (trimmed.length === 0) return;
      e.preventDefault();
      if (!open) {
        setOpen(true);
        setHighlightedIndex(0);
      } else if (matches.length > 0) {
        setHighlightedIndex((prev) => (prev + 1) % matches.length);
      }
      setHasNavigated(true);
      return;
    }

    if (e.key === 'ArrowUp') {
      if (trimmed.length === 0) return;
      e.preventDefault();
      if (!open) {
        setOpen(true);
        setHighlightedIndex(Math.max(0, matches.length - 1));
      } else if (matches.length > 0) {
        setHighlightedIndex((prev) => (prev - 1 + matches.length) % matches.length);
      }
      setHasNavigated(true);
      return;
    }

    if (e.key === 'Escape') {
      if (open) {
        e.preventDefault();
        setOpen(false);
        setHasNavigated(false);
      }
      return;
    }

    if (e.key === 'Enter') {
      e.preventDefault();
      if (isDropdownVisible && hasNavigated && matches[highlightedIndex]) {
        pickCustomer(matches[highlightedIndex]);
        return;
      }
      setOpen(false);
      setHasNavigated(false);
      onAdvanceFocus();
    }
  };

  return (
    <div ref={containerRef} className="relative">
      <User className="w-4 h-4 text-[#94A3B8] absolute left-3.5 top-1/2 -translate-y-1/2 pointer-events-none" />
      <input
        ref={inputRef}
        type="text"
        autoComplete="off"
        placeholder={placeholder}
        value={value}
        onFocus={() => {
          if (trimmed.length > 0) setOpen(true);
        }}
        onChange={(e) => {
          const val = e.target.value;
          onTextChange(val);
          if (val.trim().length > 0) {
            setOpen(true);
          } else {
            setOpen(false);
          }
        }}
        onKeyDown={handleKeyDown}
        className={`w-full h-11 pl-10 pr-3.5 rounded-xl border bg-white text-[14px] font-medium text-[#0F172A] placeholder:text-[#94A3B8] focus:outline-none transition-all shadow-2xs ${
          highlightRequired
            ? 'border-[#0F766E]/40 focus:border-[#0F766E] focus:ring-2 focus:ring-[#0F766E]/15'
            : 'border-[#E2E8F0] focus:border-[#0F766E] focus:ring-1 focus:ring-[#0F766E]/20'
        }`}
      />

      {isDropdownVisible && (
        <div
          ref={listRef}
          role="listbox"
          className="absolute z-40 left-0 right-0 mt-1.5 rounded-xl bg-white border border-slate-200/80 shadow-[0_12px_32px_rgba(15,23,42,0.12)] overflow-hidden"
        >
          {matches.length > 0 ? (
            <div className="max-h-60 overflow-y-auto divide-y divide-slate-100">
              {matches.map((c, idx) => {
                const isReg = c.type === 'REGULAR';
                const bal = customerBalances[c.id] || 0;
                const initials = (c.name || 'C')
                  .split(' ')
                  .map((n) => n[0])
                  .join('')
                  .toUpperCase()
                  .slice(0, 2);
                const isActive = hasNavigated && idx === highlightedIndex;

                return (
                  <button
                    key={c.id}
                    type="button"
                    role="option"
                    aria-selected={isActive}
                    data-cust-idx={idx}
                    onMouseDown={(e) => {
                      // Prevent input blur before selection
                      e.preventDefault();
                      pickCustomer(c);
                    }}
                    onMouseEnter={() => {
                      setHighlightedIndex(idx);
                      setHasNavigated(true);
                    }}
                    className={`w-full text-left px-3 py-2.5 transition-colors cursor-pointer flex items-center justify-between gap-2.5 ${
                      isActive ? 'bg-[#EAF2F1]/80' : 'hover:bg-slate-50'
                    }`}
                  >
                    <div className="flex items-center gap-2.5 min-w-0">
                      <div
                        className={`w-7 h-7 rounded-full flex items-center justify-center font-bold text-[11px] shrink-0 ${
                          isReg
                            ? 'bg-[#E6F4EA] text-[#0F766E]'
                            : 'bg-[#FEF3C7] text-amber-800'
                        }`}
                      >
                        {initials}
                      </div>
                      <div className="min-w-0">
                        <div className="flex items-center gap-1.5">
                          <span className="font-semibold text-[13px] text-[#0F172A] truncate">
                            {c.name}
                          </span>
                          <span
                            className={`text-[10px] font-semibold px-1.5 py-0.5 rounded-full shrink-0 ${
                              isReg
                                ? 'bg-emerald-50 text-[#0F766E]'
                                : 'bg-amber-50 text-amber-800'
                            }`}
                          >
                            {isReg ? 'Regular' : 'Walk-in'}
                          </span>
                        </div>
                        <div className="text-[11px] text-slate-500 truncate">
                          {c.mobile || 'No mobile'}
                        </div>
                      </div>
                    </div>

                    <span
                      className={`text-[11px] font-semibold tabular-nums shrink-0 ${
                        bal > 0 ? 'text-amber-700' : 'text-slate-400'
                      }`}
                    >
                      {bal > 0 ? `${formatINR(bal)} due` : 'No dues'}
                    </span>
                  </button>
                );
              })}
            </div>
          ) : null}

          <div className="bg-[#F8FAFC] px-3 py-2 border-t border-slate-100 flex items-center justify-between gap-2">
            <span className="text-[11px] text-slate-500 truncate">
              {matches.length > 0
                ? 'Or keep typing to bill as new customer'
                : `No existing customer matches "${trimmed}"`}
            </span>
            <button
              type="button"
              onMouseDown={(e) => {
                e.preventDefault();
                setOpen(false);
                onCreateNewCustomer(trimmed);
              }}
              className="inline-flex items-center gap-1 px-2.5 py-1 rounded-lg bg-[#0F766E] hover:bg-[#0D655E] text-white text-[11px] font-semibold shrink-0 cursor-pointer transition-colors"
            >
              <Plus className="w-3 h-3" />
              <span>Add New</span>
            </button>
          </div>
        </div>
      )}
    </div>
  );
};
