import { describe, it, expect, vi, beforeEach } from 'vitest';
import { render, screen, fireEvent, waitFor } from '@testing-library/react';
import { BankStatementPrintDocument } from '../BankStatementPrintDocument';
import { CashOpeningBalanceModal } from '../CashOpeningBalanceModal';
import { NewBankAccountModal } from '../NewBankAccountModal';

const { rpcMock, showToastMock } = vi.hoisted(() => ({
  rpcMock: vi.fn(),
  showToastMock: vi.fn(),
}));

vi.mock('../../../lib/supabase', () => ({
  supabase: {
    rpc: rpcMock,
  },
}));

vi.mock('../../ui/Toast', () => ({
  useToast: () => ({ showToast: showToastMock }),
}));

describe('Opening Balance UI & Print Passbook', () => {
  beforeEach(() => {
    rpcMock.mockReset();
    showToastMock.mockReset();
    rpcMock.mockResolvedValue({ data: { id: 'ok' }, error: null });
  });

  it('renders Opening Balance as first passbook entry without treating it as Money In or Money Out', () => {
    render(
      <BankStatementPrintDocument
        business={{ name: 'Global Computers', mobile: '9764971786' }}
        activeSubView="LEDGER"
        periodLabel="Financial Year 2026-27"
        isCashSelected={false}
        selectedBank={{
          id: 'bank-1',
          bank_name: 'HDFC Bank',
          account_name: 'Current',
          account_number: '1111',
          current_balance: 28000,
        }}
        bankBal={28000}
        cashBal={10000}
        liquidFunds={38000}
        openingBalance={25000}
        closingBalance={28000}
        totalIn={5000}
        totalOut={2000}
        netFlow={3000}
        entries={[
          {
            id: 'ob-1',
            txn_date: '2026-04-01',
            txn_type: 'OPENING_BALANCE',
            direction: 'OPENING',
            in_amount: 0,
            out_amount: 0,
            running_balance: 25000,
            bank_account_id: 'bank-1',
            bank_label: 'HDFC Bank',
            entry_source: 'MANUAL',
            description: 'Initial Bank Opening Balance',
          },
          {
            id: 'rc-1',
            txn_date: '2026-06-10',
            txn_type: 'RECEIPT',
            direction: 'IN',
            in_amount: 5000,
            out_amount: 0,
            running_balance: 30000,
            bank_account_id: 'bank-1',
            bank_label: 'HDFC Bank',
            party_name: 'Sharma Traders',
            mode: 'UPI',
          },
        ]}
        transfers={[]}
        formatAccountDisplay={() => 'HDFC Bank ••1111'}
        getEntryParticulars={(e) =>
          e.txn_type === 'OPENING_BALANCE'
            ? { title: 'Opening Balance', subtitle: 'Manual Opening Entry' }
            : { title: `Receipt · ${e.party_name}`, subtitle: e.mode }
        }
      />
    );

    const rows = screen.getAllByRole('row');
    // Header row (0), first body row (1 = Opening Balance), second body row (2 = Receipt)
    expect(rows[1].textContent).toContain('Opening Balance');
    expect(rows[1].textContent).toContain('₹25,000');
    expect(rows[1].textContent).not.toContain('+₹25,000');
    expect(rows[1].textContent).not.toContain('-₹25,000');
    expect(screen.getByText('Closing Balance')).toBeDefined();
  });

  it('CashOpeningBalanceModal invokes set_cash_opening_balance RPC atomically', async () => {
    const onSuccess = vi.fn();
    render(
      <CashOpeningBalanceModal
        open={true}
        onOpenChange={() => {}}
        initialAmount={0}
        initialDate="2026-04-01"
        fyLabel="2026-27"
        onSuccess={onSuccess}
      />
    );

    const amountInput = screen.getByLabelText(/Opening Balance/i, { selector: 'input' }) as HTMLInputElement;
    fireEvent.change(amountInput, { target: { value: '12500' } });

    const notesInput = screen.getByPlaceholderText(/Opening drawer cash/i);
    fireEvent.change(notesInput, { target: { value: 'Verified Cash Drawer' } });

    fireEvent.click(screen.getByRole('button', { name: /Save Opening Balance/i }));

    await waitFor(() => {
      expect(rpcMock).toHaveBeenCalledWith('set_cash_opening_balance', {
        payload: expect.objectContaining({
          amount: 12500,
          effective_date: '2026-04-01',
          notes: 'Verified Cash Drawer',
        }),
      });
    });
    expect(onSuccess).toHaveBeenCalled();
  });

  it('NewBankAccountModal invokes save_bank_account RPC with opening date and notes', async () => {
    const onSuccess = vi.fn();
    render(
      <NewBankAccountModal
        open={true}
        onOpenChange={() => {}}
        onSuccess={onSuccess}
      />
    );

    fireEvent.change(screen.getByPlaceholderText(/Shop Current Account/i), {
      target: { value: 'Main Business Current' },
    });
    fireEvent.change(screen.getByLabelText(/Opening Balance/i, { selector: 'input' }), {
      target: { value: '18000' },
    });
    fireEvent.change(screen.getByLabelText(/Opening Date/i), {
      target: { value: '2026-04-01' },
    });

    fireEvent.click(screen.getByRole('button', { name: /Save Bank Account/i }));

    await waitFor(() => {
      expect(rpcMock).toHaveBeenCalledWith('save_bank_account', {
        payload: expect.objectContaining({
          bank_name: 'State Bank of India',
          account_name: 'Main Business Current',
          opening_balance: 18000,
          opening_balance_date: '2026-04-01',
        }),
      });
    });
    expect(onSuccess).toHaveBeenCalled();
  });
});
