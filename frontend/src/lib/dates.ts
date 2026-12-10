import { format, parseISO, isValid } from 'date-fns';

/**
 * Format date for display: 27 Oct 2026
 */
export function formatDate(date: string | Date | null | undefined): string {
  if (!date) return '';
  const d = typeof date === 'string' ? parseISO(date) : date;
  if (!isValid(d)) return '';
  return format(d, 'dd MMM yyyy');
}

/**
 * Format ISO date string for input: YYYY-MM-DD
 */
export function formatInputDate(date: Date = new Date()): string {
  return format(date, 'yyyy-MM-dd');
}

/**
 * Calculate Indian Financial Year label (e.g. 2026-27)
 * India FY: 1 Apr to 31 Mar
 */
export function getFYLabel(dateInput: string | Date = new Date()): string {
  const d = typeof dateInput === 'string' ? parseISO(dateInput) : dateInput;
  const year = d.getFullYear();
  const month = d.getMonth() + 1; // 1-12

  if (month >= 4) {
    const nextYearShort = String((year + 1) % 100).padStart(2, '0');
    return `${year}-${nextYearShort}`;
  } else {
    const currYearShort = String(year % 100).padStart(2, '0');
    return `${year - 1}-${currYearShort}`;
  }
}

export type LedgerPeriodType = 'TODAY' | 'MONTH' | 'YEAR' | 'ALL' | 'CUSTOM';

/**
 * Compute timezone-safe local YYYY-MM-DD bounds and human label for ledger periods.
 * Avoids `.toISOString().split('T')[0]` UTC shifts in IST (+05:30).
 */
export function getLedgerPeriodBounds(
  period: LedgerPeriodType,
  customFrom?: string | null,
  customTo?: string | null,
  refDate: Date = new Date()
): { fromDate: string | null; toDate: string | null; closingDate: string; label: string } {
  const todayStr = formatInputDate(refDate);

  if (period === 'TODAY') {
    return {
      fromDate: todayStr,
      toDate: todayStr,
      closingDate: todayStr,
      label: `Today (${formatDate(todayStr)})`,
    };
  }

  if (period === 'MONTH') {
    const first = new Date(refDate.getFullYear(), refDate.getMonth(), 1);
    const last = new Date(refDate.getFullYear(), refDate.getMonth() + 1, 0);
    const fromDate = formatInputDate(first);
    const toDate = formatInputDate(last);
    return {
      fromDate,
      toDate,
      closingDate: todayStr,
      label: `This Month (${format(refDate, 'MMM yyyy')})`,
    };
  }

  if (period === 'YEAR') {
    const year = refDate.getFullYear();
    const startYear = refDate.getMonth() >= 3 ? year : year - 1;
    return {
      fromDate: `${startYear}-04-01`,
      toDate: `${startYear + 1}-03-31`,
      closingDate: todayStr,
      label: `FY ${getFYLabel(refDate)}`,
    };
  }

  if (period === 'CUSTOM') {
    const fromDate = customFrom || null;
    const toDate = customTo || null;
    const closingDate = toDate || todayStr;
    const label =
      fromDate && toDate
        ? `${formatDate(fromDate)} – ${formatDate(toDate)}`
        : fromDate
          ? `${formatDate(fromDate)} – ${formatDate(todayStr)}`
          : toDate
            ? `Up to ${formatDate(toDate)}`
            : 'Custom Range';
    return { fromDate, toDate, closingDate, label };
  }

  return { fromDate: null, toDate: null, closingDate: todayStr, label: 'All Time' };
}
