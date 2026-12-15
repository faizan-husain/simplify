import { describe, expect, it } from 'vitest';
import { formatBankAccountLabel, resolveDefaultBankId } from '../bankDefaults';

describe('resolveDefaultBankId', () => {
  const hdfc = { id: 'bank-hdfc', bank_name: 'HDFC Bank', account_name: 'Current A/c', active: true, deleted_at: null };
  const sbi = { id: 'bank-sbi', bank_name: 'State Bank of India', account_name: 'Savings A/c', active: true, deleted_at: null };
  const deletedIcici = {
    id: 'bank-icici',
    bank_name: 'ICICI Bank',
    account_name: 'Old A/c',
    active: true,
    deleted_at: '2026-12-01T00:00:00Z',
  };

  it('automatically defaults to the single active bank even if business default_bank_account_id is null', () => {
    expect(resolveDefaultBankId([hdfc], null)).toBe('bank-hdfc');
    expect(resolveDefaultBankId([hdfc, deletedIcici], null)).toBe('bank-hdfc');
  });

  it('uses Owner saved default_bank_account_id when multiple active banks exist', () => {
    expect(resolveDefaultBankId([hdfc, sbi], 'bank-sbi')).toBe('bank-sbi');
    expect(resolveDefaultBankId([hdfc, sbi], 'bank-hdfc')).toBe('bank-hdfc');
  });

  it('returns empty string when multiple active banks exist and Owner has not selected a default (or saved one was deleted)', () => {
    expect(resolveDefaultBankId([hdfc, sbi], null)).toBe('');
    expect(resolveDefaultBankId([hdfc, sbi], 'bank-icici')).toBe('');
  });

  it('returns empty string when no active banks exist', () => {
    expect(resolveDefaultBankId([], 'bank-hdfc')).toBe('');
    expect(resolveDefaultBankId([deletedIcici], 'bank-icici')).toBe('');
  });

  it('formats bank dropdown labels consistently', () => {
    expect(formatBankAccountLabel(hdfc)).toBe('HDFC Bank - Current A/c');
    expect(formatBankAccountLabel({ id: 'b1', bank_name: 'Axis Bank' })).toBe('Axis Bank');
  });
});
