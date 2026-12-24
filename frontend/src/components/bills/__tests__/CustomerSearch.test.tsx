import { describe, it, expect, vi } from 'vitest';
import { fireEvent, render, screen } from '@testing-library/react';
import { rankCustomersForQuery } from '../../../lib/customerSearch';
import { CustomerSearchInput } from '../CustomerSearchInput';

const sampleCustomers: any[] = [
  {
    id: 'c-reg-1',
    type: 'REGULAR',
    name: 'Rahul Sharma',
    mobile: '9811001001',
    whatsapp: '9811001001',
  },
  {
    id: 'c-walk-1',
    type: 'WALK_IN',
    name: 'Walk-in Ramesh',
    mobile: '9811001004',
    whatsapp: null,
  },
  {
    id: 'c-reg-2',
    type: 'REGULAR',
    name: 'Anjali Gupta',
    mobile: '9811001002',
    whatsapp: null,
  },
];

describe('rankCustomersForQuery', () => {
  it('finds both REGULAR and WALK_IN customers using middle-of-name ("bich ka") substrings', () => {
    // "arm" is in the middle of "Sharma"
    expect(rankCustomersForQuery(sampleCustomers, 'arm').map((c) => c.id)).toEqual(['c-reg-1']);

    // "ame" is in the middle of "Ramesh" (Walk-in customer)
    expect(rankCustomersForQuery(sampleCustomers, 'ame').map((c) => c.id)).toEqual(['c-walk-1']);

    // "nj" is in the middle of "Anjali"
    expect(rankCustomersForQuery(sampleCustomers, 'nj').map((c) => c.id)).toEqual(['c-reg-2']);
  });

  it('finds customers by multi-word tokens and partial middle/trailing mobile digits', () => {
    expect(rankCustomersForQuery(sampleCustomers, 'rah sha').map((c) => c.id)).toEqual(['c-reg-1']);
    expect(rankCustomersForQuery(sampleCustomers, '1004').map((c) => c.id)).toEqual(['c-walk-1']);
    // Shared prefix matches both Regular & Walk-in, prioritizing Regular on tie
    expect(rankCustomersForQuery(sampleCustomers, '98110').map((c) => c.id)).toEqual([
      'c-reg-2',
      'c-reg-1',
      'c-walk-1',
    ]);
  });
});

describe('CustomerSearchInput', () => {
  it('shows matching Regular and Walk-in customers on middle substring typing and selects on click', () => {
    const onSelect = vi.fn();
    const onCreate = vi.fn();
    const onAdvance = vi.fn();
    let current = '';

    const { rerender } = render(
      <CustomerSearchInput
        value={current}
        customers={sampleCustomers}
        customerBalances={{ 'c-reg-1': 500, 'c-walk-1': 0 }}
        placeholder="Customer Name"
        onTextChange={(v) => {
          current = v;
        }}
        onSelectCustomer={onSelect}
        onCreateNewCustomer={onCreate}
        onAdvanceFocus={onAdvance}
      />
    );

    const input = screen.getByPlaceholderText('Customer Name');

    // Type "ra" -> matches both Rahul Sharma (Regular) and Walk-in Ramesh (Walk-in)
    fireEvent.change(input, { target: { value: 'ra' } });
    rerender(
      <CustomerSearchInput
        value="ra"
        customers={sampleCustomers}
        customerBalances={{ 'c-reg-1': 500, 'c-walk-1': 0 }}
        placeholder="Customer Name"
        onTextChange={vi.fn()}
        onSelectCustomer={onSelect}
        onCreateNewCustomer={onCreate}
        onAdvanceFocus={onAdvance}
      />
    );

    expect(screen.getByText('Rahul Sharma')).toBeInTheDocument();
    expect(screen.getByText('Regular')).toBeInTheDocument();
    expect(screen.getByText('₹500 due')).toBeInTheDocument();
    expect(screen.getByText('Walk-in Ramesh')).toBeInTheDocument();
    expect(screen.getByText('Walk-in')).toBeInTheDocument();

    // Select existing customer
    fireEvent.mouseDown(screen.getByText('Walk-in Ramesh'));
    expect(onSelect).toHaveBeenCalledWith(sampleCustomers[1]);
  });

  it('lets user continue as new customer with Enter or Add New when no match or user declines suggestion', () => {
    const onSelect = vi.fn();
    const onCreate = vi.fn();
    const onAdvance = vi.fn();

    render(
      <CustomerSearchInput
        value="Zaid"
        customers={sampleCustomers}
        customerBalances={{}}
        placeholder="Customer Name"
        onTextChange={vi.fn()}
        onSelectCustomer={onSelect}
        onCreateNewCustomer={onCreate}
        onAdvanceFocus={onAdvance}
      />
    );

    const input = screen.getByPlaceholderText('Customer Name');
    fireEvent.focus(input);

    expect(screen.getByText('No existing customer matches "Zaid"')).toBeInTheDocument();

    // Pressing Enter without arrow-selecting moves cleanly to next input instead of forcing selection
    fireEvent.keyDown(input, { key: 'Enter' });
    expect(onAdvance).toHaveBeenCalledTimes(1);
    expect(onSelect).not.toHaveBeenCalled();

    // Or user types again and clicks Add New
    fireEvent.change(input, { target: { value: 'Zaid K' } });
    fireEvent.mouseDown(screen.getByRole('button', { name: /Add New/i }));
    expect(onCreate).toHaveBeenCalledWith('Zaid');
  });
});
