import React, { useEffect, useMemo, useRef, useState } from 'react';
import { Briefcase, Search } from 'lucide-react';
import { rankServicesForQuery } from '../../lib/serviceSearch';
import { formatINR } from '../../lib/money';
import { Database } from '../../types/supabase';

type Service = Database['public']['Tables']['services']['Row'];

export interface ServiceSearchInputProps {
  inputId: string;
  value: string;
  services: Service[];
  isJob: boolean;
  hasError?: boolean;
  placeholder?: string;
  compact?: boolean;
  onTextChange: (val: string) => void;
  onSelectService: (service: Service) => void;
  onAdvanceFocus: () => void;
}

export const ServiceSearchInput: React.FC<ServiceSearchInputProps> = ({
  inputId,
  value,
  services,
  isJob,
  hasError = false,
  placeholder,
  compact = false,
  onTextChange,
  onSelectService,
  onAdvanceFocus,
}) => {
  const containerRef = useRef<HTMLDivElement>(null);
  const listRef = useRef<HTMLDivElement>(null);
  const [open, setOpen] = useState(false);
  const [highlightedIndex, setHighlightedIndex] = useState(0);
  const [hasNavigated, setHasNavigated] = useState(false);

  const matches = useMemo(
    () => (value.trim().length > 0 ? rankServicesForQuery(services, value) : []),
    [services, value]
  );

  const isDropdownVisible = open && value.trim().length > 0;

  useEffect(() => {
    setHighlightedIndex(0);
  }, [value, services.length]);

  useEffect(() => {
    if (!open || !listRef.current) return;
    const activeEl = listRef.current.querySelector(`[data-svc-idx="${highlightedIndex}"]`) as HTMLElement | null;
    if (activeEl && typeof activeEl.scrollIntoView === 'function') {
      activeEl.scrollIntoView({ block: 'nearest' });
    }
  }, [highlightedIndex, open]);

  useEffect(() => {
    const handleDocMouseDown = (e: MouseEvent) => {
      if (containerRef.current && !containerRef.current.contains(e.target as Node)) {
        setOpen(false);
      }
    };
    document.addEventListener('mousedown', handleDocMouseDown);
    return () => document.removeEventListener('mousedown', handleDocMouseDown);
  }, []);

  const pickService = (srv: Service, advanceFocus = false) => {
    setOpen(false);
    setHasNavigated(false);
    onSelectService(srv);
    if (advanceFocus) {
      setTimeout(() => onAdvanceFocus(), 0);
    }
  };

  const handleKeyDown = (e: React.KeyboardEvent<HTMLInputElement>) => {
    if (e.key === 'ArrowDown') {
      if (value.trim().length === 0) return;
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
      if (value.trim().length === 0) return;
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
      }
      return;
    }

    if (e.key === 'Tab') {
      if (e.shiftKey) {
        setOpen(false);
        return;
      }
      const hasTypedQuery = value.trim().length > 0;
      if (open && matches.length > 0 && (hasTypedQuery || hasNavigated)) {
        e.preventDefault();
        const target = matches[highlightedIndex] || matches[0];
        pickService(target, true);
      } else {
        setOpen(false);
      }
      return;
    }

    if (e.key === 'Enter') {
      e.preventDefault();
      const hasTypedQuery = value.trim().length > 0;
      if (open && matches.length > 0 && (hasTypedQuery || hasNavigated)) {
        const target = matches[highlightedIndex] || matches[0];
        pickService(target, true);
      } else {
        setOpen(false);
        onAdvanceFocus();
      }
    }
  };

  const heightCls = compact ? 'h-10 text-[13.5px]' : 'h-11 text-[14px]';
  const leftPadCls = isJob ? (compact ? 'pl-9' : 'pl-10') : (compact ? 'pl-3' : 'pl-3.5');

  return (
    <div ref={containerRef} className="relative w-full">
      <div className="relative flex items-center">
        {isJob && (
          <Briefcase
            className={`w-4 h-4 text-[#0F766E] absolute ${compact ? 'left-3' : 'left-3.5'} pointer-events-none shrink-0`}
          />
        )}
        <input
          id={inputId}
          name={`svc_lookup_${inputId}`}
          type="text"
          role="combobox"
          aria-expanded={isDropdownVisible}
          aria-autocomplete="list"
          autoComplete="off"
          autoCorrect="off"
          autoCapitalize="off"
          spellCheck={false}
          data-lpignore="true"
          data-form-type="other"
          placeholder={placeholder}
          value={value}
          onFocus={() => {
            setHighlightedIndex(0);
            setHasNavigated(false);
          }}
          onBlur={() => {
            setOpen(false);
            setHasNavigated(false);
          }}
          onKeyDown={handleKeyDown}
          onChange={(e) => {
            const nextVal = e.target.value;
            onTextChange(nextVal);
            setOpen(nextVal.trim().length > 0);
            setHighlightedIndex(0);
          }}
          className={`w-full ${heightCls} ${leftPadCls} pr-3 rounded-xl border bg-white font-medium text-[#0F172A] placeholder:text-[#94A3B8] focus:outline-none transition-colors shadow-2xs ${
            hasError
              ? 'border-[#0F766E]/40 focus:border-[#0F766E] focus:ring-2 focus:ring-[#0F766E]/15'
              : 'border-[#E2E8F0] focus:border-[#0F766E] focus:ring-1 focus:ring-[#0F766E]/20'
          }`}
        />
      </div>

      {isDropdownVisible && (
        <div
          ref={listRef}
          className="absolute left-0 right-0 top-full mt-1.5 z-50 bg-white rounded-2xl border border-slate-200/80 shadow-[0_12px_32px_rgba(15,23,42,0.14)] max-h-64 overflow-y-auto p-1.5 space-y-0.5"
        >
          {matches.length === 0 ? (
            <div className="px-3 py-2.5 text-xs text-slate-500 flex items-center gap-2">
              <Search className="w-3.5 h-3.5 text-slate-400 shrink-0" />
              <span>
                No saved service matching <strong className="text-slate-800">"{value.trim()}"</strong> — using as custom item
              </span>
            </div>
          ) : (
            matches.map((srv, idx) => {
              const isActive = idx === highlightedIndex;
              return (
                <button
                  key={srv.id}
                  type="button"
                  data-svc-idx={idx}
                  onMouseDown={(e) => {
                    e.preventDefault();
                    pickService(srv, true);
                  }}
                  onMouseEnter={() => setHighlightedIndex(idx)}
                  className={`w-full text-left px-3 py-2 rounded-xl flex items-center justify-between gap-2 transition-colors cursor-pointer ${
                    isActive ? 'bg-[#EAF2F1] text-slate-900' : 'hover:bg-slate-50 text-slate-800'
                  }`}
                >
                  <div className="min-w-0 flex-1 flex items-center gap-2">
                    {srv.is_job_type && (
                      <Briefcase className="w-3.5 h-3.5 text-[#0F766E] shrink-0" />
                    )}
                    <div className="min-w-0 flex-1">
                      <div className="text-[13px] font-semibold truncate">{srv.name}</div>
                      {srv.category && (
                        <div className="text-[10.5px] text-slate-400 truncate">{srv.category}</div>
                      )}
                    </div>
                  </div>

                  <div className="flex items-center gap-1.5 shrink-0">
                    {srv.is_job_type && (
                      <span className="px-1.5 py-0.5 rounded-md bg-emerald-50 text-[#0F766E] text-[10px] font-bold">
                        Job
                      </span>
                    )}
                    <span className="text-xs font-bold text-slate-900 tabular-nums">
                      {srv.default_rate ? formatINR(srv.default_rate) : '₹0'}
                    </span>
                    {isActive && (
                      <span className="hidden sm:inline-block px-1.5 py-0.5 rounded bg-white text-[10px] font-semibold text-slate-500 border border-slate-200/80">
                        Tab
                      </span>
                    )}
                  </div>
                </button>
              );
            })
          )}
        </div>
      )}
    </div>
  );
};
