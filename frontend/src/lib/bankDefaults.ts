export interface BankAccountLike {
  id: string;
  bank_name: string;
  account_name?: string | null;
  account_number?: string | null;
  upi_id?: string | null;
  active?: boolean | null;
  deleted_at?: string | null;
}

/**
 * Resolves which Bank Account should be pre-selected for Online transactions
 * (UPI, Bank, Card, Cheque, or Cash <-> Bank transfers):
 *
 * 1. When only 1 active bank exists, it is ALWAYS the default.
 * 2. When multiple active banks exist, use the Owner's saved `default_bank_account_id`
 *    if that bank is active and not deleted.
 * 3. Otherwise return '' (Wait for explicit choice or Owner setting).
 */
export function resolveDefaultBankId(
  banks: BankAccountLike[],
  defaultBankAccountId?: string | null
): string {
  const activeBanks = (banks || []).filter((b) => b.active !== false && !b.deleted_at);
  if (activeBanks.length === 0) return '';
  if (activeBanks.length === 1) return activeBanks[0].id;
  if (defaultBankAccountId) {
    const match = activeBanks.find((b) => b.id === defaultBankAccountId);
    if (match) return match.id;
  }
  return '';
}

/**
 * Formats a clean Bank dropdown label (`Bank Name - Account Label`).
 */
export function formatBankAccountLabel(bank: BankAccountLike): string {
  return bank.account_name ? `${bank.bank_name} - ${bank.account_name}` : bank.bank_name;
}
