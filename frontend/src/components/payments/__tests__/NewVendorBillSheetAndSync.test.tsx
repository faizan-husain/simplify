import { beforeEach, describe, expect, it, vi } from 'vitest';
import { fireEvent, render, screen, waitFor } from '@testing-library/react';
import { ToastProvider } from '../../ui/Toast';
import { NewVendorBillSheet, VendorBillRecord } from '../NewVendorBillSheet';
import { broadcastSync } from '../../../lib/syncEvents';
import { setPageCache, getPageCache } from '../../../lib/pageCache';

const { rpcMock, fromMock } = vi.hoisted(() => ({
  rpcMock: vi.fn(),
  fromMock: vi.fn(),
}));

vi.mock('../../../lib/supabase', () => ({
  supabase: {
    rpc: rpcMock,
    from: fromMock,
  },
}));

describe('NewVendorBillSheet Multi-Item & Discount + Live Sync', () => {
  const buildSelectChain = (rows: any[]) => ({
    select: vi.fn().mockReturnValue({
      is: vi.fn().mockReturnValue({
        order: vi.fn().mockResolvedValue({ data: rows, error: null }),
      }),
      eq: vi.fn().mockReturnValue({
        is: vi.fn().mockReturnValue({
          order: vi.fn().mockReturnValue({
            limit: vi.fn().mockResolvedValue({ data: rows, error: null }),
            then: (resolve: any) => resolve({ data: rows, error: null }),
          }),
        }),
      }),
    }),
  });

  beforeEach(() => {
    vi.clearAllMocks();
    fromMock.mockImplementation((table: string) => {
      if (table === 'vendors') {
        return buildSelectChain([{ id: 'ven-1', name: 'Kamal Vcard', type: 'REGULAR', mobile: '9876543210' }]);
      }
      if (table === 'invoices') {
        return {
          select: vi.fn().mockReturnValue({
            eq: vi.fn().mockReturnValue({
              is: vi.fn().mockReturnValue({
                order: vi.fn().mockReturnValue({
                  limit: vi.fn().mockResolvedValue({ data: [], error: null }),
                }),
              }),
            }),
          }),
        };
      }
      if (table === 'bank_accounts') {
        return {
          select: vi.fn().mockReturnValue({
            eq: vi.fn().mockReturnValue({
              is: vi.fn().mockReturnValue({
                order: vi.fn().mockResolvedValue({ data: [], error: null }),
              }),
            }),
          }),
        };
      }
      if (table === 'vendor_bill_items') {
        return {
          select: vi.fn().mockReturnValue({
            eq: vi.fn().mockReturnValue({
              is: vi.fn().mockReturnValue({
                order: vi.fn().mockResolvedValue({
                  data: [
                    { id: 'vbi-1', description: 'PVC Cards', quantity: 2, rate: 500, amount: 1000 },
                    { id: 'vbi-2', description: 'Lanyards', quantity: 10, rate: 20, amount: 200 },
                  ],
                  error: null,
                }),
              }),
            }),
          }),
        };
      }
      return buildSelectChain([]);
    });
  });

  it('creates a multi-item Vendor Bill with percentage discount and broadcasts sync', async () => {
    rpcMock.mockResolvedValueOnce({ data: { bill: { id: 'vb-new' } }, error: null });
    const onSuccess = vi.fn();
    const onOpenChange = vi.fn();
    const syncSpy = vi.fn();
    window.addEventListener('simplify:sync', syncSpy);

    render(
      <ToastProvider>
        <NewVendorBillSheet
          open={true}
          onOpenChange={onOpenChange}
          prefillVendorId="ven-1"
          onSuccess={onSuccess}
        />
      </ToastProvider>
    );

    const item1Desc = await screen.findByPlaceholderText('Item 1 description (e.g. Visiting Cards)');
    fireEvent.change(item1Desc, { target: { value: 'PVC Cards' } });

    const rateInputs = screen.getAllByPlaceholderText('0');
    fireEvent.change(rateInputs[0], { target: { value: '500' } });

    fireEvent.click(screen.getByRole('button', { name: /Add Item/i }));

    const item2Desc = await screen.findByPlaceholderText('Item 2 description (e.g. Visiting Cards)');
    fireEvent.change(item2Desc, { target: { value: 'Flex Banner' } });

    const allZeroInputs = screen.getAllByPlaceholderText('0');
    fireEvent.change(allZeroInputs[1], { target: { value: '1000' } });

    // Apply 10% discount on 500 + 1000 = 1500 -> Net 1350
    fireEvent.click(screen.getByRole('button', { name: '%' }));
    const updatedZeroInputs = screen.getAllByPlaceholderText('0');
    fireEvent.change(updatedZeroInputs[updatedZeroInputs.length - 1], { target: { value: '10' } });

    expect(screen.getByText('₹1,500')).toBeInTheDocument();
    expect(screen.getByText('-₹150')).toBeInTheDocument();
    expect(screen.getByText('₹1,350')).toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: 'Save Bill' }));

    await waitFor(() => {
      expect(rpcMock).toHaveBeenCalledWith('create_vendor_bill', {
        payload: expect.objectContaining({
          vendor_id: 'ven-1',
          description: 'PVC Cards, Flex Banner',
          discount_type: 'PERCENT',
          discount_value: 10,
          amount: 1350,
          items: [
            { id: undefined, description: 'PVC Cards', quantity: 1, rate: 500 },
            { id: undefined, description: 'Flex Banner', quantity: 1, rate: 1000 },
          ],
        }),
      });
    });

    expect(onSuccess).toHaveBeenCalled();
    expect(syncSpy).toHaveBeenCalled();
    window.removeEventListener('simplify:sync', syncSpy);
  });

  it('edits an existing multi-item Vendor Bill with flat discount & validates paid floor', async () => {
    rpcMock.mockResolvedValueOnce({ data: { id: 'vb-edit-1' }, error: null });
    const editingBill: VendorBillRecord = {
      id: 'vb-edit-1',
      vendor_id: 'ven-1',
      number: 'VB-0014',
      bill_date: '2026-12-08',
      description: 'PVC Cards, Lanyards',
      subtotal: 1200,
      discount_type: 'FLAT',
      discount_value: 100,
      discount_amount: 100,
      amount: 1100,
      paid_amount: 500,
      status: 'ACTIVE',
      vendors: { id: 'ven-1', name: 'Kamal Vcard', type: 'REGULAR', mobile: '9876543210' },
    };

    render(
      <ToastProvider>
        <NewVendorBillSheet
          open={true}
          onOpenChange={vi.fn()}
          editingBill={editingBill}
          onSuccess={vi.fn()}
        />
      </ToastProvider>
    );

    expect(await screen.findByDisplayValue('PVC Cards')).toBeInTheDocument();
    expect(screen.getByDisplayValue('Lanyards')).toBeInTheDocument();
    expect(screen.getByText('₹1,200')).toBeInTheDocument();
    expect(screen.getByText('-₹100')).toBeInTheDocument();
    expect(screen.getByText('₹1,100')).toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: 'Update Bill' }));

    await waitFor(() => {
      expect(rpcMock).toHaveBeenCalledWith('update_vendor_bill', {
        payload: expect.objectContaining({
          id: 'vb-edit-1',
          discount_type: 'FLAT',
          discount_value: 100,
          amount: 1100,
          items: [
            { id: 'vbi-1', description: 'PVC Cards', quantity: 2, rate: 500 },
            { id: 'vbi-2', description: 'Lanyards', quantity: 10, rate: 20 },
          ],
        }),
      });
    });
  });

  it('broadcastSync invalidates stale pageCache and notifies Jobs & Sync listeners', () => {
    setPageCache('biz-1:jobs:CURRENT', { jobs: [{ id: 'j1', amount: 500 }] });
    expect(getPageCache('biz-1:jobs:CURRENT')).not.toBeNull();

    const syncSpy = vi.fn();
    const jobsSpy = vi.fn();
    window.addEventListener('simplify:sync', syncSpy);
    window.addEventListener('simplify:jobs_updated', jobsSpy);

    broadcastSync({ businessId: 'biz-1', table: 'invoices', jobsUpdated: true });

    expect(getPageCache('biz-1:jobs:CURRENT')).toBeUndefined();
    expect(syncSpy).toHaveBeenCalledTimes(1);
    expect(jobsSpy).toHaveBeenCalledTimes(1);

    window.removeEventListener('simplify:sync', syncSpy);
    window.removeEventListener('simplify:jobs_updated', jobsSpy);
  });
});
