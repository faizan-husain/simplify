export type DatePreset = 'ALL' | 'TODAY' | 'YESTERDAY' | 'THIS_MONTH' | 'CUSTOM' | 'RANGE';

export interface DateFilterState {
  preset: DatePreset;
  customDate: string;
  startDate: string;
  endDate: string;
}

export const DEFAULT_DATE_FILTER: DateFilterState = {
  preset: 'ALL',
  customDate: '',
  startDate: '',
  endDate: '',
};

/**
 * Format a Date object into local YYYY-MM-DD (avoids UTC shift issues in IST).
 */
export function formatLocalIsoDate(d: Date): string {
  const yyyy = d.getFullYear();
  const mm = String(d.getMonth() + 1).padStart(2, '0');
  const dd = String(d.getDate()).padStart(2, '0');
  return `${yyyy}-${mm}-${dd}`;
}

export function getLocalTodayIso(now: Date = new Date()): string {
  return formatLocalIsoDate(now);
}

export function getLocalYesterdayIso(now: Date = new Date()): string {
  const d = new Date(now);
  d.setDate(d.getDate() - 1);
  return formatLocalIsoDate(d);
}

export function getThisMonthRange(now: Date = new Date()): {
  from: string;
  to: string;
  prefix: string;
} {
  const yyyy = now.getFullYear();
  const mm = String(now.getMonth() + 1).padStart(2, '0');
  const lastDay = new Date(yyyy, now.getMonth() + 1, 0).getDate();
  const prefix = `${yyyy}-${mm}`;
  return {
    from: `${prefix}-01`,
    to: `${prefix}-${String(lastDay).padStart(2, '0')}`,
    prefix,
  };
}

/**
 * Current Indian Financial Year (1 Apr -> 31 Mar).
 */
export function getCurrentFYRange(now: Date = new Date()): {
  from: string;
  to: string;
  fyLabel: string;
} {
  const m = now.getMonth() + 1;
  const startYear = m >= 4 ? now.getFullYear() : now.getFullYear() - 1;
  const endYear = startYear + 1;
  return {
    from: `${startYear}-04-01`,
    to: `${endYear}-03-31`,
    fyLabel: `${startYear}-${String(endYear).slice(-2)}`,
  };
}

export function resolveDateFilterBounds(
  filter: DateFilterState,
  now: Date = new Date()
): { from: string | null; to: string | null } {
  switch (filter.preset) {
    case 'TODAY': {
      const t = getLocalTodayIso(now);
      return { from: t, to: t };
    }
    case 'YESTERDAY': {
      const y = getLocalYesterdayIso(now);
      return { from: y, to: y };
    }
    case 'THIS_MONTH': {
      const { from, to } = getThisMonthRange(now);
      return { from, to };
    }
    case 'CUSTOM':
      return filter.customDate
        ? { from: filter.customDate, to: filter.customDate }
        : { from: null, to: null };
    case 'RANGE':
      return {
        from: filter.startDate || null,
        to: filter.endDate || null,
      };
    case 'ALL':
    default:
      return { from: null, to: null };
  }
}

export function matchesDateFilter(
  dateStr: string | null | undefined,
  filter: DateFilterState,
  now: Date = new Date()
): boolean {
  if (filter.preset === 'ALL') return true;
  const normalized = (dateStr || '').slice(0, 10);
  if (!normalized) return false;

  if (filter.preset === 'TODAY') return normalized === getLocalTodayIso(now);
  if (filter.preset === 'YESTERDAY') return normalized === getLocalYesterdayIso(now);
  if (filter.preset === 'THIS_MONTH') {
    return normalized.startsWith(getThisMonthRange(now).prefix);
  }
  if (filter.preset === 'CUSTOM') {
    return !filter.customDate || normalized === filter.customDate;
  }
  if (filter.preset === 'RANGE') {
    if (filter.startDate && normalized < filter.startDate) return false;
    if (filter.endDate && normalized > filter.endDate) return false;
    return true;
  }
  return true;
}

const VALID_PRESETS = new Set<DatePreset>([
  'ALL',
  'TODAY',
  'YESTERDAY',
  'THIS_MONTH',
  'CUSTOM',
  'RANGE',
]);

export function parseDateFilterFromParams(searchParams: URLSearchParams): DateFilterState {
  const rawPreset = (searchParams.get('date') || '').toUpperCase() as DatePreset;
  if (!VALID_PRESETS.has(rawPreset) || rawPreset === 'ALL') {
    return { ...DEFAULT_DATE_FILTER };
  }
  const from = searchParams.get('from') || '';
  const to = searchParams.get('to') || '';
  if (rawPreset === 'CUSTOM') {
    return {
      preset: from ? 'CUSTOM' : 'ALL',
      customDate: from,
      startDate: '',
      endDate: '',
    };
  }
  if (rawPreset === 'RANGE') {
    return {
      preset: 'RANGE',
      customDate: '',
      startDate: from,
      endDate: to,
    };
  }
  return {
    preset: rawPreset,
    customDate: '',
    startDate: '',
    endDate: '',
  };
}

export function applyDateFilterToParams(
  params: URLSearchParams,
  filter: DateFilterState
): URLSearchParams {
  if (filter.preset === 'ALL') {
    params.delete('date');
    params.delete('from');
    params.delete('to');
    return params;
  }
  params.set('date', filter.preset);
  if (filter.preset === 'CUSTOM') {
    if (filter.customDate) params.set('from', filter.customDate);
    else params.delete('from');
    params.delete('to');
  } else if (filter.preset === 'RANGE') {
    if (filter.startDate) params.set('from', filter.startDate);
    else params.delete('from');
    if (filter.endDate) params.set('to', filter.endDate);
    else params.delete('to');
  } else {
    params.delete('from');
    params.delete('to');
  }
  return params;
}
