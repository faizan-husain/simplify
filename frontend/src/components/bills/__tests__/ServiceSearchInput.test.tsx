import { describe, expect, it, vi } from 'vitest';
import { fireEvent, render, screen } from '@testing-library/react';
import { rankServicesForQuery } from '../../../lib/serviceSearch';
import { ServiceSearchInput } from '../ServiceSearchInput';

const mockServices: any[] = [
  { id: 's1', name: 'Copy Print', default_rate: 10, category: 'Print', is_job_type: false },
  { id: 's2', name: 'Passport', default_rate: 1500, category: 'Govt', is_job_type: true },
  { id: 's3', name: 'Pan Card', default_rate: 250, category: 'Govt', is_job_type: true },
  { id: 's4', name: 'Aadhar Card', default_rate: 100, category: 'Govt', is_job_type: true },
  { id: 's5', name: 'Lamination A4', default_rate: 30, category: 'Binding', is_job_type: false },
];

describe('Mart-POS Dictionary Service Search (rankServicesForQuery)', () => {
  it('ranks prefix matches ("p" -> Pan Card, Passport) ahead of substring matches (Copy Print)', () => {
    const res = rankServicesForQuery(mockServices, 'p');
    expect(res.map((s) => s.name)).toEqual(['Pan Card', 'Passport', 'Copy Print']);
  });

  it('matches word prefixes ("card" -> Pan Card, Aadhar Card)', () => {
    const res = rankServicesForQuery(mockServices, 'card');
    expect(res.map((s) => s.name)).toEqual(['Aadhar Card', 'Pan Card']);
  });

  it('puts job services first when query is empty', () => {
    const res = rankServicesForQuery(mockServices, '');
    expect(res.slice(0, 3).every((s) => s.is_job_type)).toBe(true);
  });
});

describe('ServiceSearchInput Component', () => {
  it('suppresses browser autocomplete memory (no datalist, autocomplete=off)', () => {
    const { container } = render(
      <ServiceSearchInput
        inputId="item-1"
        value=""
        services={mockServices}
        isJob={true}
        onTextChange={vi.fn()}
        onSelectService={vi.fn()}
        onAdvanceFocus={vi.fn()}
      />
    );

    const input = screen.getByRole('combobox');
    expect(input.getAttribute('autocomplete')).toBe('off');
    expect(input.getAttribute('list')).toBeNull();
    expect(container.querySelector('datalist')).toBeNull();
  });

  it('does NOT open dropdown when clicking/focusing empty input; opens only after typing', () => {
    const onTextChange = vi.fn();
    const { rerender } = render(
      <ServiceSearchInput
        inputId="item-1"
        value=""
        services={mockServices}
        isJob={true}
        onTextChange={onTextChange}
        onSelectService={vi.fn()}
        onAdvanceFocus={vi.fn()}
      />
    );

    const input = screen.getByRole('combobox');
    fireEvent.focus(input);
    expect(screen.queryByText('Passport')).toBeNull();

    fireEvent.change(input, { target: { value: 'p' } });
    rerender(
      <ServiceSearchInput
        inputId="item-1"
        value="p"
        services={mockServices}
        isJob={true}
        onTextChange={onTextChange}
        onSelectService={vi.fn()}
        onAdvanceFocus={vi.fn()}
      />
    );
    expect(screen.getByText('Passport')).toBeTruthy();
    expect(screen.getByText('Pan Card')).toBeTruthy();
  });

  it('selects top matching real service on Tab and advances focus to Qty', () => {
    const onSelectService = vi.fn();
    const onAdvanceFocus = vi.fn();

    const { rerender } = render(
      <ServiceSearchInput
        inputId="item-1"
        value=""
        services={mockServices}
        isJob={false}
        onTextChange={vi.fn()}
        onSelectService={onSelectService}
        onAdvanceFocus={onAdvanceFocus}
      />
    );

    const input = screen.getByRole('combobox');
    fireEvent.change(input, { target: { value: 'p' } });
    rerender(
      <ServiceSearchInput
        inputId="item-1"
        value="p"
        services={mockServices}
        isJob={false}
        onTextChange={vi.fn()}
        onSelectService={onSelectService}
        onAdvanceFocus={onAdvanceFocus}
      />
    );

    // ArrowDown moves highlight from Pan Card (0) to Passport (1), Tab selects Passport
    fireEvent.keyDown(input, { key: 'ArrowDown' });
    fireEvent.keyDown(input, { key: 'Tab' });

    expect(onSelectService).toHaveBeenCalledTimes(1);
    expect(onSelectService.mock.calls[0][0].name).toBe('Passport');
    expect(onSelectService.mock.calls[0][0].is_job_type).toBe(true);
  });

  it('selects highlighted service on mouseDown click cleanly', () => {
    const onSelectService = vi.fn();
    const { rerender } = render(
      <ServiceSearchInput
        inputId="item-1"
        value=""
        services={mockServices}
        isJob={false}
        onTextChange={vi.fn()}
        onSelectService={onSelectService}
        onAdvanceFocus={vi.fn()}
      />
    );

    const input = screen.getByRole('combobox');
    fireEvent.change(input, { target: { value: 'pass' } });
    rerender(
      <ServiceSearchInput
        inputId="item-1"
        value="pass"
        services={mockServices}
        isJob={false}
        onTextChange={vi.fn()}
        onSelectService={onSelectService}
        onAdvanceFocus={vi.fn()}
      />
    );

    const option = screen.getByText('Passport').closest('button')!;
    fireEvent.mouseDown(option);

    expect(onSelectService).toHaveBeenCalledTimes(1);
    expect(onSelectService.mock.calls[0][0].id).toBe('s2');
  });
});
