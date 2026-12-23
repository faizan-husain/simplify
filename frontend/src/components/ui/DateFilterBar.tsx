import { Calendar, X } from 'lucide-react';
import { DateFilterState, DatePreset } from '../../lib/dateFilter';

interface DateFilterBarProps {
  value: DateFilterState;
  onChange: (next: DateFilterState) => void;
  className?: string;
}

const PRESETS: { id: DatePreset; label: string }[] = [
  { id: 'ALL', label: 'All' },
  { id: 'TODAY', label: 'Today' },
  { id: 'YESTERDAY', label: 'Yesterday' },
  { id: 'THIS_MONTH', label: 'This Month' },
];

export function DateFilterBar({ value, onChange, className = '' }: DateFilterBarProps) {
  const selectPreset = (preset: DatePreset) => {
    onChange({
      preset,
      customDate: preset === 'CUSTOM' ? value.customDate : '',
      startDate: preset === 'RANGE' ? value.startDate : '',
      endDate: preset === 'RANGE' ? value.endDate : '',
    });
  };

  return (
    <div
      className={`flex flex-wrap items-center gap-1.5 text-xs bg-white p-2.5 rounded-xl border-0 shadow-[0_2px_8px_rgba(0,0,0,0.04),0_1px_2px_rgba(0,0,0,0.02)] ${className}`}
    >
      <span className="text-slate-500 font-semibold mr-1 flex items-center gap-1 shrink-0">
        <Calendar className="w-3.5 h-3.5 text-slate-400" />
        <span>Date:</span>
      </span>

      {PRESETS.map((p) => (
        <button
          key={p.id}
          type="button"
          onClick={() => selectPreset(p.id)}
          className={`px-2.5 py-1 rounded-lg font-semibold transition-all cursor-pointer ${
            value.preset === p.id
              ? 'bg-slate-900 text-white shadow-2xs'
              : 'bg-[#F6F7F9] border-0 text-slate-700 hover:text-slate-900 hover:bg-[#EEF2F6]'
          }`}
        >
          {p.label}
        </button>
      ))}

      {/* Pick Specific Date */}
      <div className="flex items-center gap-1 bg-[#F6F7F9] border-0 rounded-lg px-2.5 py-1 shadow-2xs">
        <span className="text-[11px] text-slate-400 font-medium">Pick:</span>
        <input
          type="date"
          aria-label="Pick date"
          value={value.customDate}
          onChange={(e) => {
            const val = e.target.value;
            onChange({
              preset: val ? 'CUSTOM' : 'ALL',
              customDate: val,
              startDate: '',
              endDate: '',
            });
          }}
          className={`text-xs bg-transparent cursor-pointer font-medium focus:outline-none ${
            value.preset === 'CUSTOM' && value.customDate
              ? 'text-blue-700 font-bold'
              : 'text-slate-700'
          }`}
        />
        {value.preset === 'CUSTOM' && value.customDate && (
          <button
            type="button"
            onClick={() => selectPreset('ALL')}
            className="p-0.5 rounded text-slate-400 hover:text-rose-600 hover:bg-rose-50 cursor-pointer ml-0.5"
            title="Clear date"
          >
            <X className="w-3 h-3" />
          </button>
        )}
      </div>

      {/* Date Range Option */}
      <button
        type="button"
        onClick={() => {
          if (value.preset === 'RANGE') {
            selectPreset('ALL');
          } else {
            onChange({
              preset: 'RANGE',
              customDate: '',
              startDate: value.startDate,
              endDate: value.endDate,
            });
          }
        }}
        className={`px-2.5 py-1 rounded-lg font-semibold transition-all cursor-pointer ${
          value.preset === 'RANGE'
            ? 'bg-slate-900 text-white shadow-2xs'
            : 'bg-[#F6F7F9] border-0 text-slate-700 hover:text-slate-900 hover:bg-[#EEF2F6]'
        }`}
      >
        Range...
      </button>

      {value.preset === 'RANGE' && (
        <div className="flex items-center gap-1.5 bg-[#F6F7F9] border-0 rounded-lg px-2.5 py-1 shadow-2xs">
          <span className="text-[11px] text-slate-400 font-medium">From:</span>
          <input
            type="date"
            aria-label="From date"
            value={value.startDate}
            onChange={(e) =>
              onChange({
                ...value,
                preset: 'RANGE',
                startDate: e.target.value,
              })
            }
            className="text-xs text-slate-800 bg-transparent cursor-pointer focus:outline-none font-medium"
          />
          <span className="text-[11px] text-slate-400 font-medium">To:</span>
          <input
            type="date"
            aria-label="To date"
            value={value.endDate}
            onChange={(e) =>
              onChange({
                ...value,
                preset: 'RANGE',
                endDate: e.target.value,
              })
            }
            className="text-xs text-slate-800 bg-transparent cursor-pointer focus:outline-none font-medium"
          />
          {(value.startDate || value.endDate) && (
            <button
              type="button"
              onClick={() => selectPreset('ALL')}
              className="p-0.5 rounded text-slate-400 hover:text-rose-600 hover:bg-rose-50 cursor-pointer ml-1"
              title="Clear range"
            >
              <X className="w-3 h-3" />
            </button>
          )}
        </div>
      )}
    </div>
  );
}
