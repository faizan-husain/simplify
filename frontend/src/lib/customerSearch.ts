export interface SearchableCustomer {
  id: string;
  type: 'REGULAR' | 'WALK_IN' | string;
  name: string;
  mobile?: string | null;
  whatsapp?: string | null;
}

/**
 * Ranked customer search across both REGULAR and WALK_IN customers.
 * Supports prefix, multi-word, and middle-of-string ("bich ka") matching on
 * customer name, as well as partial digit matching on mobile / whatsapp.
 *
 * Score tiers:
 *   0 = exact name or exact 10-digit mobile match
 *   1 = name starts with query or mobile starts with digits
 *   2 = any word in name starts with query (or multi-word token prefixes)
 *   3 = name contains query anywhere in the middle
 *   4 = mobile / whatsapp digits contain query anywhere
 */
export function rankCustomersForQuery<T extends SearchableCustomer>(
  customers: T[],
  rawQuery: string
): T[] {
  const q = rawQuery.trim().toLowerCase();
  if (!q) return [];

  const terms = q.split(/\s+/).filter(Boolean);
  const queryDigits = rawQuery.replace(/\D/g, '');

  const scored: Array<{ item: T; score: number }> = [];

  for (const cust of customers) {
    const nameLower = (cust.name || '').toLowerCase();
    const mobileDigits = (cust.mobile || '').replace(/\D/g, '');
    const waDigits = (cust.whatsapp || '').replace(/\D/g, '');
    const allDigits = `${mobileDigits} ${waDigits}`.trim();

    const nameMatchesAllTerms = terms.every((t) => nameLower.includes(t));
    const digitsMatch = queryDigits.length > 0 && allDigits.includes(queryDigits);

    if (!nameMatchesAllTerms && !digitsMatch) {
      continue;
    }

    const words = nameLower.split(/[\s\-_/().]+/).filter(Boolean);
    let score = 4;

    if (
      nameLower === q ||
      (queryDigits.length >= 10 && mobileDigits.slice(-10) === queryDigits.slice(-10))
    ) {
      score = 0;
    } else if (
      nameLower.startsWith(q) ||
      (queryDigits.length >= 3 && mobileDigits.startsWith(queryDigits))
    ) {
      score = 1;
    } else if (
      words.some((w) => w.startsWith(q)) ||
      (terms.length > 1 && terms.every((t) => words.some((w) => w.startsWith(t))))
    ) {
      score = 2;
    } else if (nameMatchesAllTerms) {
      score = 3;
    }

    scored.push({ item: cust, score });
  }

  scored.sort((a, b) => {
    if (a.score !== b.score) return a.score - b.score;
    const aReg = a.item.type === 'REGULAR' ? 0 : 1;
    const bReg = b.item.type === 'REGULAR' ? 0 : 1;
    if (aReg !== bReg) return aReg - bReg;
    return (a.item.name || '').localeCompare(b.item.name || '');
  });

  return scored.map((s) => s.item);
}
