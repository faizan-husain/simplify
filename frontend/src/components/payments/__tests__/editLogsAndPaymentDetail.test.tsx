import { beforeEach, describe, expect, it, vi } from 'vitest';
import { fireEvent, render, screen, waitFor } from '@testing-library/react';
import { ToastProvider } from '../../ui/Toast';
import { EditedIndicatorButton } from '../../ui/EditLogsBadge';
import { VendorPaymentDetailModal } from '../VendorPaymentDetailModal';

const { rpcMock } = vi.hoisted(() => ({
  rpcMock: vi.fn(),
}));

vi.mock('../../../lib/supabase', () => ({
  supabase: {
    rpc: rpcMock,
  },
}));

describe('EditLogsBadge & VendorPaymentDetailModal UI', () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  it('does not render Edited indicator when editCount is 0 or missing', () => {
    const { container } = render(
      <ToastProvider>
        <EditedIndicatorButton editCount={0} entityType="INVOICE" entityId="inv-1" />
        <EditedIndicatorButton editCount={null} entityType="VENDOR_BILL" entityId="vb-1" />
      </ToastProvider>
    );
    expect(screen.queryByText('Edited')).not.toBeInTheDocument();
    expect(container.querySelectorAll('button')).toHaveLength(0);
  });

  it('renders subtle Edited text and opens compact modal listing multiple chronological edits with editor, date/time, and summary', async () => {
    rpcMock.mockResolvedValueOnce({
      data: [
        {
          id: 'log-2',
          entity_type: 'INVOICE',
          entity_id: 'inv-1',
          editor_member_id: 'm-2',
          editor_name: 'Faizan Owner',
          edited_at: '2026-12-08T10:35:00.000Z',
          summary: 'Total: ₹500 → ₹550 · Items / spelling updated',
        },
        {
          id: 'log-1',
          entity_type: 'INVOICE',
          entity_id: 'inv-1',
          editor_member_id: 'm-1',
          editor_name: 'Ayesha Accountant',
          edited_at: '2026-12-08T08:15:00.000Z',
          summary: 'Customer: Rahu → Rahul Sharma',
        },
      ],
      error: null,
    });

    render(
      <ToastProvider>
        <EditedIndicatorButton
          editCount={2}
          entityType="INVOICE"
          entityId="inv-1"
          recordLabel="Bill #INV-1009"
        />
      </ToastProvider>
    );

    const trigger = screen.getByRole('button', { name: /Edited/i });
    fireEvent.click(trigger);

    await waitFor(() => {
      expect(rpcMock).toHaveBeenCalledWith('get_record_edit_logs', {
        p_entity_type: 'INVOICE',
        p_entity_id: 'inv-1',
      });
    });

    expect(await screen.findByText('Edit History')).toBeInTheDocument();
    expect(screen.getByText('Bill #INV-1009')).toBeInTheDocument();
    expect(screen.getByText('Faizan Owner')).toBeInTheDocument();
    expect(screen.getByText('Ayesha Accountant')).toBeInTheDocument();
    expect(screen.getByText('Total: ₹500 → ₹550 · Items / spelling updated')).toBeInTheDocument();
    expect(screen.getByText('Customer: Rahu → Rahul Sharma')).toBeInTheDocument();
    expect(screen.getByText('#2')).toBeInTheDocument();
    expect(screen.getByText('#1')).toBeInTheDocument();
  });

  it('displays full Cash/Bank details and allocated Vendor Bills when clicking a Vendor Payment card', async () => {
    const onEdit = vi.fn();
    rpcMock.mockResolvedValueOnce({
      data: {
        payment: {
          id: 'pay-1',
          vendor_id: 'ven-1',
          number: 'VP-2026-27-0001',
          payment_date: '2026-12-08',
          payment_kind: 'BILL_PAYMENT',
          description: 'Bill Payment · VB-0008, VB-0009',
          amount: 2270,
          allocated_total: 2270,
          unallocated_amount: 0,
          mode: 'BANK',
          bank_account_id: 'ba-1',
          bank_name: 'HDFC Bank',
          bank_account_name: 'Current Main',
          bank_account_number: '••••4321',
          reference: 'UTR-998877',
          notes: 'Cleared online',
          recorded_by_name: 'Faizan Owner',
          edit_count: 1,
        },
        vendor: {
          id: 'ven-1',
          name: 'Nancy',
          mobile: '9876543210',
        },
        allocations: [
          {
            id: 'alloc-1',
            vendor_bill_id: 'vb-8',
            bill_number: 'VB-0008',
            vendor_invoice_no: 'NV-88',
            bill_date: '2026-12-05',
            bill_description: 'Flex Banner Printing',
            bill_amount: 1000,
            bill_paid_amount: 1000,
            bill_balance: 0,
            bill_status: 'ACTIVE',
            allocation_type: 'PAYMENT',
            applied_date: '2026-12-08',
            amount: 1000,
          },
          {
            id: 'alloc-2',
            vendor_bill_id: 'vb-9',
            bill_number: 'VB-0009',
            vendor_invoice_no: null,
            bill_date: '2026-12-06',
            bill_description: 'Visiting Cards Glossy',
            bill_amount: 1270,
            bill_paid_amount: 1270,
            bill_balance: 0,
            bill_status: 'ACTIVE',
            allocation_type: 'PAYMENT',
            applied_date: '2026-12-08',
            amount: 1270,
          },
        ],
        edit_logs: [],
      },
      error: null,
    });

    render(
      <ToastProvider>
        <VendorPaymentDetailModal
          open={true}
          onOpenChange={vi.fn()}
          paymentId="pay-1"
          onEdit={onEdit}
        />
      </ToastProvider>
    );

    await waitFor(() => {
      expect(rpcMock).toHaveBeenCalledWith('get_vendor_payment_detail', {
        p_payment_id: 'pay-1',
      });
    });

    expect(await screen.findByText('Payment #VP-2026-27-0001')).toBeInTheDocument();
    expect(screen.getByText('Bank Transfer')).toBeInTheDocument();
    expect(screen.getByText(/HDFC Bank · Current Main \(••••4321\)/i)).toBeInTheDocument();
    expect(screen.getByText('UTR-998877')).toBeInTheDocument();
    expect(screen.getByText('Bills Settled (2)')).toBeInTheDocument();
    expect(screen.getByText('VB-0008')).toBeInTheDocument();
    expect(screen.getByText('VB-0009')).toBeInTheDocument();
    expect(screen.getByText('Flex Banner Printing')).toBeInTheDocument();
    expect(screen.getByText('Visiting Cards Glossy')).toBeInTheDocument();
    expect(screen.getByText('Edited')).toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: /Edit Payment/i }));
    expect(onEdit).toHaveBeenCalledTimes(1);
  });
});
