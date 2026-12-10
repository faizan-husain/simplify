import { describe, expect, it } from 'vitest';
import { normalizeIndianMobile, formatMobileDisplay, toWhatsAppNumber } from '../phone';
import { getLedgerPeriodBounds } from '../dates';
import { getErrorMessage } from '../../i18n';
import { buildCustomerLedgerStatementProps, buildVendorLedgerStatementProps, StatementPdf } from '../../components/documents/pdf/templates/StatementPdf';
import { formatDate } from '../dates';
import { buildReportSpec } from '../../components/documents/pdf/templates/ReportPdf';

describe('Vendor Phone Normalization & WhatsApp Formatting', () => {
  it('normalizes valid 10-digit, +91, and 0-prefixed Indian numbers', () => {
    expect(normalizeIndianMobile('9876543210')).toBe('9876543210');
    expect(normalizeIndianMobile('+91 98765 43210')).toBe('9876543210');
    expect(normalizeIndianMobile('09876543210')).toBe('9876543210');
    expect(normalizeIndianMobile('')).toBe('');
  });

  it('rejects invalid numbers with null', () => {
    expect(normalizeIndianMobile('12345')).toBeNull();
    expect(normalizeIndianMobile('5123456789')).toBeNull();
  });

  it('formats WhatsApp link digits using whatsapp first, fallback to mobile', () => {
    expect(toWhatsAppNumber('+91 98765-43210')).toBe('919876543210');
    expect(toWhatsAppNumber('')).toBeNull();
    expect(formatMobileDisplay('9876543210')).toBe('+91 98765 43210');
  });
});

describe('Vendor & Accounts Payable Error Mapping', () => {
  it('translates AP error codes into friendly English messages', () => {
    expect(getErrorMessage('VENDOR_BILL_LOCKED')).toContain('Cancel it instead');
    expect(getErrorMessage('DUPLICATE_BILL_ALLOCATION')).toContain('selected twice');
    expect(getErrorMessage('VENDOR_HAS_BILLS')).toContain('cannot be deleted');
    expect(getErrorMessage('INSUFFICIENT_ADVANCE')).toContain('advance balance');
    expect(getErrorMessage('CANNOT_RESTORE_AP_PAYMENT')).toContain('cannot be restored');
    expect(getErrorMessage('ALLOCATION_EXCEEDS_AMOUNT')).toContain('cannot exceed the payment amount');
  });
});

describe('Vendor Statement & Report PDF Builders', () => {
  it('builds upgraded Vendor Statement PDF props with AP ledger entries', () => {
    const props = buildVendorLedgerStatementProps({
      business: { name: 'Simplify Shop' },
      vendor: { name: 'Kamal Vcard', mobile: '9876543210', whatsapp: '9876543210', city: 'Surat' },
      periodLabel: 'FY 2026-27',
      summary: { total_billed: 3000, total_paid: 1500, total_payable: 1500, advance_balance: 0 },
      payments: [],
      entries: [
        {
          id: 'e1',
          txn_date: '2026-10-01',
          entry_type: 'BILL',
          ref_no: 'VB-2026-27-0001',
          description: 'Visiting Cards',
          debit_payable: 600,
          credit_payable: 0,
          cash_paid: 0,
          running_balance: 600,
        },
      ],
    });

    expect(props.pillLabel).toBe('VENDOR STATEMENT');
    expect(props.partySub).toContain('Surat');
    expect(props.kpis).toHaveLength(4);
    expect(props.kpis[2].label).toBe('Payable Due');
    expect(props.sections[0].rows.map((r: any) => r.entry_type)).toEqual(['OPENING_BALANCE', 'BILL', 'CLOSING_BALANCE']);
  });

  it('builds Vendor Ledger report PDF with payable & advance columns', () => {
    const report = buildReportSpec('vendor_ledger', {
      total_billed: 3000,
      total_paid: 1500,
      total_outstanding: 1500,
      total_advance: 200,
      rows: [
        {
          vendor_name: 'Kamal Vcard',
          vendor_mobile: '9876543210',
          total_billed: 3000,
          total_paid: 1500,
          outstanding_balance: 1500,
          advance_balance: 200,
          last_payment_date: '2026-10-25',
        },
      ],
    });

    expect(report.kpis).toHaveLength(4);
    expect(report.columns.some((c: any) => c.key === 'outstanding_balance')).toBe(true);
    expect(report.columns.some((c: any) => c.key === 'advance_balance')).toBe(true);
  });

  it('orders Vendor and Customer Ledger PDF rows chronologically oldest-first', () => {
    const vendorProps = buildVendorLedgerStatementProps({
      business: { name: 'Simplify Shop' },
      vendor: { name: 'Kamal Vcard', mobile: '9876543210' },
      periodLabel: 'FY 2026-27',
      summary: { total_billed: 2000, total_paid: 600, total_payable: 1400, advance_balance: 0 },
      payments: [],
      entries: [
        // Passed newest-first (as returned by vendor_ledger RPC)
        {
          id: 'e3',
          txn_date: '2026-10-10',
          sort_ord: 2,
          sort_ts: '2026-10-10T12:00:00Z',
          entry_type: 'BILL_PAYMENT',
          ref_no: 'VP-0001',
          description: 'Bill Payment',
          debit_payable: 0,
          credit_payable: 600,
          cash_paid: 600,
          running_balance: 1400,
        },
        {
          id: 'e2',
          txn_date: '2026-10-05',
          sort_ord: 1,
          sort_ts: '2026-10-05T10:00:00Z',
          entry_type: 'BILL',
          ref_no: 'VB-0002',
          description: 'Second Bill',
          debit_payable: 1400,
          credit_payable: 0,
          cash_paid: 0,
          running_balance: 2000,
        },
        {
          id: 'e1',
          txn_date: '2026-10-01',
          sort_ord: 1,
          sort_ts: '2026-10-01T09:00:00Z',
          entry_type: 'BILL',
          ref_no: 'VB-0001',
          description: 'First Bill',
          debit_payable: 600,
          credit_payable: 0,
          cash_paid: 0,
          running_balance: 600,
        },
      ],
    });

    expect(vendorProps.sections[0].rows.map((r: any) => r.ref_no)).toEqual([
      'OPENING',
      'VB-0001',
      'VB-0002',
      'VP-0001',
      'CLOSING',
    ]);

    const custProps = buildCustomerLedgerStatementProps({
      business: { name: 'Simplify Shop' },
      customer: { name: 'Ravi', mobile: '9876500000' },
      periodLabel: 'FY 2026-27',
      showOpening: true,
      summary: { opening_balance: 100, period_billed: 500, period_paid: 200, balance: 400 },
      entries: [
        { entry_date: '2026-10-08', type: 'RECEIPT', ref_number: 'RC-1', debit: 0, credit: 200, running_balance: 400 },
        { entry_date: '2026-10-01', type: 'OPENING_BALANCE', ref_number: '', debit: 100, credit: 0, running_balance: 100 },
        { entry_date: '2026-10-04', type: 'INVOICE', ref_number: 'INV-1', debit: 500, credit: 0, running_balance: 600 },
      ],
    });

    expect(custProps.sections[0].rows.map((r: any) => r.type)).toEqual([
      'OPENING_BALANCE',
      'INVOICE',
      'RECEIPT',
      'CLOSING_BALANCE',
    ]);
  });

  it('includes multi-item breakdown and small discount info on Vendor Ledger PDF bill rows', () => {
    const props = buildVendorLedgerStatementProps({
      business: { name: 'Simplify Shop' },
      vendor: { name: 'Kamal Vcard', mobile: '9876543210' },
      periodLabel: 'Dec 2026',
      fromDate: '2026-12-01',
      toDate: '2026-12-31',
      summary: { opening_balance: 500, closing_balance: 1400, total_billed: 900, total_paid: 0, total_payable: 1400, advance_balance: 0 },
      payments: [],
      bills: [
        {
          id: 'vb-multi-1',
          number: 'VB-0009',
          description: 'PVC Cards, Lanyards',
          subtotal: 1000,
          discount_type: 'PERCENT',
          discount_value: 10,
          discount_amount: 100,
          amount: 900,
          items: [
            { id: 'i1', description: 'PVC Cards', quantity: 2, rate: 400, amount: 800 },
            { id: 'i2', description: 'Lanyards', quantity: 10, rate: 20, amount: 200 },
          ],
        },
      ],
      entries: [
        {
          id: 'vb-multi-1',
          txn_date: '2026-12-09',
          entry_type: 'BILL',
          ref_no: 'VB-0009',
          description: 'PVC Cards, Lanyards',
          debit_payable: 900,
          credit_payable: 0,
          cash_paid: 0,
          running_balance: 1400,
        },
      ],
    });

    const rows = props.sections[0].rows;
    expect(rows[0]).toMatchObject({ entry_type: 'OPENING_BALANCE', txn_date: '2026-12-01', running_balance: 500 });
    expect(rows[2]).toMatchObject({ entry_type: 'CLOSING_BALANCE', txn_date: '2026-12-31', running_balance: 1400 });

    const cols = props.sections[0].columns;
    const descCol = cols.find((c) => c.key === 'description')!;
    const billedCol = cols.find((c) => c.key === 'debit_payable')!;
    const row = rows[1];

    const particularsMain = descCol.format?.(row, 1) || '';
    expect(particularsMain).not.toContain('Items');
    expect(particularsMain).toContain('1. PVC Cards');
    expect(particularsMain).toContain('₹800');
    expect(particularsMain).toContain('2. Lanyards');
    expect(particularsMain).toContain('₹200');
    expect(particularsMain).not.toContain('×');
    expect(descCol.renderCell?.(row, { fontSize: 7.5 })).toBeTruthy();

    expect(billedCol.format?.(row, 1)).toBe('₹900');
    expect(billedCol.subText?.(row)).toBe('Disc -₹100');
  });

  it('computes accurate local Today, Month, This FY, All Time, and Custom date period bounds with closing date rules', () => {
    const sampleDate = new Date(2026, 11, 10, 0, 15, 0); // 10 Dec 2026 00:15 local time
    expect(getLedgerPeriodBounds('TODAY', null, null, sampleDate)).toEqual({
      fromDate: '2026-12-10',
      toDate: '2026-12-10',
      closingDate: '2026-12-10',
      label: 'Today (10 Dec 2026)',
    });
    expect(getLedgerPeriodBounds('MONTH', null, null, sampleDate)).toEqual({
      fromDate: '2026-12-01',
      toDate: '2026-12-31',
      closingDate: '2026-12-10',
      label: 'This Month (Dec 2026)',
    });
    expect(getLedgerPeriodBounds('YEAR', null, null, sampleDate)).toEqual({
      fromDate: '2026-04-01',
      toDate: '2027-03-31',
      closingDate: '2026-12-10',
      label: 'FY 2026-27',
    });
    expect(getLedgerPeriodBounds('ALL', null, null, sampleDate)).toEqual({
      fromDate: null,
      toDate: null,
      closingDate: '2026-12-10',
      label: 'All Time',
    });
    // Custom with both start & end selected -> opening=start, closing=end
    expect(getLedgerPeriodBounds('CUSTOM', '2026-10-01', '2026-10-15', sampleDate)).toEqual({
      fromDate: '2026-10-01',
      toDate: '2026-10-15',
      closingDate: '2026-10-15',
      label: '01 Oct 2026 – 15 Oct 2026',
    });
    // Custom with start only & no end -> opening=start, closing=current date
    expect(getLedgerPeriodBounds('CUSTOM', '2026-10-01', '', sampleDate)).toEqual({
      fromDate: '2026-10-01',
      toDate: null,
      closingDate: '2026-12-10',
      label: '01 Oct 2026 – 10 Dec 2026',
    });
  });

  it('displays current date in StatementPdf header Date instead of Statement Period label', () => {
    const props = buildVendorLedgerStatementProps({
      business: { name: 'Simplify Shop' },
      vendor: { name: 'Kamal Vcard', mobile: '9876543210' },
      periodLabel: 'FY 2026-27',
      summary: { total_billed: 0, total_paid: 0, total_payable: 0, advance_balance: 0 },
      payments: [],
      entries: [],
    });

    const docEl = StatementPdf({ ...props }) as any;
    const pageChildren = docEl.props.children.props.children;
    const docHeader = pageChildren.find((c: any) => c?.props?.docNumber === 'Kamal Vcard');
    const infoCard = pageChildren.find((c: any) => c?.props?.rightLabel === 'Statement Period');

    expect(docHeader.props.dateText).toBe(formatDate(new Date()));
    expect(docHeader.props.dateText).not.toBe('FY 2026-27');
    expect(infoCard.props.rightValue).toBe('FY 2026-27');
  });
});
