export interface SearchableService {
  id: string;
  name: string;
  default_rate?: number | null;
  category?: string | null;
  is_job_type?: boolean;
}

/**
 * Mart-POS dictionary ranking for active real services.
 * Prioritizes:
 *   0 = exact name match
 *   1 = name starts with query (e.g. "p" -> "Pan Card", "Passport")
 *   2 = any word in name starts with query (e.g. "card" -> "Pan Card")
 *   3 = name contains query anywhere
 *   4 = category contains query
 */
export function rankServicesForQuery<T extends SearchableService>(
  services: T[],
  rawQuery: string
): T[] {
  const q = rawQuery.trim().toLowerCase();
  if (!q) {
    return [...services].sort((a, b) => {
      if (Boolean(a.is_job_type) !== Boolean(b.is_job_type)) {
        return a.is_job_type ? -1 : 1;
      }
      return a.name.localeCompare(b.name);
    });
  }

  const terms = q.split(/\s+/).filter(Boolean);

  const scored: Array<{ item: T; score: number }> = [];

  for (const srv of services) {
    const nameLower = (srv.name || '').toLowerCase();
    const catLower = (srv.category || '').toLowerCase();
    const combined = `${nameLower} ${catLower}`;

    // Every typed word must match either name or category
    if (!terms.every((t) => combined.includes(t))) {
      continue;
    }

    const words = nameLower.split(/[\s\-_/()]+/).filter(Boolean);
    let score = 4;

    if (nameLower === q) {
      score = 0;
    } else if (nameLower.startsWith(q)) {
      score = 1;
    } else if (words.some((w) => w.startsWith(q)) || (terms.length > 1 && terms.every((t) => words.some((w) => w.startsWith(t))))) {
      score = 2;
    } else if (nameLower.includes(q)) {
      score = 3;
    }

    scored.push({ item: srv, score });
  }

  scored.sort((a, b) => {
    if (a.score !== b.score) return a.score - b.score;
    if (Boolean(a.item.is_job_type) !== Boolean(b.item.is_job_type)) {
      return a.item.is_job_type ? -1 : 1;
    }
    return a.item.name.localeCompare(b.item.name);
  });

  return scored.map((s) => s.item);
}
