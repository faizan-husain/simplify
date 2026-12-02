// Exact point-space design tokens mapped 1:1 from HTML document components
// Conversion reference: 1px = 0.75pt, 1mm = 2.83465pt

export const MM_TO_PT = 2.834645669;
export const PX_TO_PT = 0.75;

export const PDF_PAGES = {
  A5: {
    size: 'A5' as const,
    width: 419.53,
    height: 595.28,
    paddingTop: 8 * MM_TO_PT,    // 22.68pt
    paddingRight: 8 * MM_TO_PT,  // 22.68pt
    paddingBottom: 10 * MM_TO_PT,// 28.35pt
    paddingLeft: 8 * MM_TO_PT,   // 22.68pt
  },
  A4: {
    size: 'A4' as const,
    width: 595.28,
    height: 841.89,
    paddingTop: 8 * MM_TO_PT,    // 22.68pt
    paddingRight: 8 * MM_TO_PT,  // 22.68pt
    paddingBottom: 10 * MM_TO_PT,// 28.35pt
    paddingLeft: 8 * MM_TO_PT,   // 22.68pt
  },
};

export const PDF_COLORS = {
  white: '#FFFFFF',
  inkHeading: '#0F172A',     // slate-900
  inkBody: '#1E293B',        // slate-800
  inkSecondary: '#475569',   // slate-600
  inkMuted: '#64748B',       // slate-500
  inkLight: '#94A3B8',       // slate-400

  ruleStrong: '#CBD5E1',     // slate-300
  ruleSoft: '#E2E8F0',       // slate-200
  ruleHairline: '#F1F5F9',   // slate-100

  panelFill: '#EEF0F3',      // official statement/party header surface
  cardSoft: '#F8FAFC',       // table head / totals summary fill
  badgeBg: '#F1F5F9',

  tealBg: '#F0FDFA',         // teal-50
  tealText: '#115E59',       // teal-800
  tealAccent: '#0F766E',     // brand teal

  emeraldBg: '#ECFDF5',      // emerald-50
  emeraldBorder: '#A7F3D0',  // emerald-200
  emeraldText: '#047857',    // emerald-700
  emeraldDark: '#065F46',    // emerald-800

  dangerText: '#DC2626',     // red-600
  dangerSoft: '#FEF2F2',

  amberBg: '#FFFBEB',
  amberBorder: '#FDE68A',
  amberText: '#78350F',
};

export const PDF_TYPE = {
  family: 'Inter',
  // Mapped 1:1 from Tailwind px sizes (px * 0.75)
  base: 16 * PX_TO_PT,      // 12pt (h1 business name)
  smTitle: 14 * PX_TO_PT,   // 10.5pt
  xs: 12 * PX_TO_PT,        // 9pt (party name, invoice #)
  table: 10.5 * PX_TO_PT,   // 7.875pt (table body, totals)
  sub: 10 * PX_TO_PT,       // 7.5pt (address, tagline)
  meta: 9.5 * PX_TO_PT,     // 7.125pt (phone, email, date, qr title)
  label: 9 * PX_TO_PT,      // 6.75pt (table th, pill, footer)
  micro: 8.5 * PX_TO_PT,    // 6.375pt (uppercase field label, upi id)
  tiny: 7.5 * PX_TO_PT,     // 5.625pt (UPI apps caption)
  lineHeight: 1.3,
};

export const PDF_RADII = {
  sm: 3,
  md: 6,     // rounded-lg (8px * 0.75)
  lg: 9,     // rounded-xl (12px * 0.75)
  pill: 99,
};

export function formatPdfINR(amount: number | string | null | undefined): string {
  const num = Number(amount || 0);
  if (Number.isNaN(num)) return '₹0';
  const abs = Math.abs(num);
  const hasPaise = Math.round(abs * 100) % 100 !== 0;
  const formatted = new Intl.NumberFormat('en-IN', {
    minimumFractionDigits: hasPaise ? 2 : 0,
    maximumFractionDigits: hasPaise ? 2 : 0,
  }).format(abs);
  return `${num < 0 ? '-' : ''}₹${formatted}`;
}

export function formatPdfDate(dateStr: string | null | undefined): string {
  if (!dateStr) return '—';
  try {
    const clean = String(dateStr).slice(0, 10);
    const parts = clean.split('-');
    const d =
      parts.length === 3
        ? new Date(Number(parts[0]), Number(parts[1]) - 1, Number(parts[2]))
        : new Date(dateStr);
    if (Number.isNaN(d.getTime())) return String(dateStr);
    const day = String(d.getDate()).padStart(2, '0');
    const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
    return `${day} ${months[d.getMonth()]} ${d.getFullYear()}`;
  } catch {
    return String(dateStr);
  }
}

