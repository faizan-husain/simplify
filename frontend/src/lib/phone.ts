/**
 * Normalize an Indian mobile number input (strips +91 / 0 / formatting)
 * Returns the 10-digit number if valid (`^[6-9]\d{9}$`), or empty string if blank, or null if invalid.
 */
export function normalizeIndianMobile(raw: string): string | null {
  const trimmed = (raw || '').trim();
  if (!trimmed) return '';
  let digits = trimmed.replace(/\D/g, '');
  if (digits.length > 10 && digits.startsWith('91')) {
    digits = digits.slice(2);
  } else if (digits.length === 11 && digits.startsWith('0')) {
    digits = digits.slice(1);
  }
  if (!/^[6-9]\d{9}$/.test(digits)) {
    return null;
  }
  return digits;
}

export function formatMobileDisplay(mobile?: string | null): string {
  if (!mobile) return '';
  if (mobile.length === 10) return `+91 ${mobile.slice(0, 5)} ${mobile.slice(5)}`;
  return mobile;
}

export function toWhatsAppNumber(raw?: string | null): string | null {
  if (!raw) return null;
  const norm = normalizeIndianMobile(raw);
  if (!norm) return null;
  return `91${norm}`;
}
