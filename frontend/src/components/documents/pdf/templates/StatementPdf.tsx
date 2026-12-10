import React from 'react';
import { Document, View, Text } from '@react-pdf/renderer';
import {
  DocPage,
  DocHeader,
  InfoCard,
  DataTable,
  DocFooter,
  TableColumn,
} from '../primitives';
import { PDF_COLORS, PDF_RADII, PDF_TYPE, formatPdfDate, formatPdfINR } from '../tokens';
import { formatInputDate } from '../../../../lib/dates';
import { LoadedImageAsset } from '../assets';

export type StatementSubtype =
  | 'customer_ledger'
  | 'vendor_ledger'
  | 'bank_passbook'
  | 'cash_passbook'
  | 'bank_transfers'
  | 'staff_account'
  | 'staff_fy_earnings';

export interface StatementKpiCard {
  label: string;
  value: string;
  color?: string;
  subText?: string;
}

export interface StatementSection {
  title?: string;
  columns: TableColumn<any>[];
  rows: any[];
  footerRow?: Record<string, string>;
  emptyText?: string;
  compact?: boolean;
}

export interface StatementPdfProps {
  title: string;
  pillLabel: string;
  partyName: string;
  partySub?: string | null;
  periodLabel: string;
  statementDate?: string | null;
  business?: {
    name?: string | null;
    address?: string | null;
    mobile?: string | null;
    email?: string | null;
    upi_id?: string | null;
  } | null;
  kpis: StatementKpiCard[];
  calloutBanner?: string | null;
  sections: StatementSection[];
  signatures?: Array<{ title: string; subtitle?: string | null }>;
  simplifyLogo?: LoadedImageAsset | null;
  businessLogo?: LoadedImageAsset | null;
}

export const StatementPdf: React.FC<StatementPdfProps> = ({
  title,
  pillLabel,
  partyName,
  partySub,
  periodLabel,
  statementDate,
  business,
  kpis,
  calloutBanner,
  sections,
  signatures,
  simplifyLogo,
  businessLogo,
}) => {
  return (
    <Document title={title}>
      <DocPage format="A4">
        <DocFooter
          logoAsset={simplifyLogo}
          fixed
          showPageNumbers
          rightText="Verified Business Records · Confidential"
        />

        <DocHeader
          businessName={business?.name || 'SIMPLIFY'}
          address={business?.address}
          mobile={business?.mobile}
          email={business?.email}
          extraMeta={business?.upi_id ? `UPI: ${business.upi_id}` : null}
          pillLabel={pillLabel}
          pillBg={PDF_COLORS.panelFill}
          pillColor={PDF_COLORS.inkBody}
          docNumber={partyName}
          dateText={statementDate || formatPdfDate(formatInputDate(new Date()))}
          secondaryDateLabel={!partySub ? 'Period' : null}
          secondaryDateText={!partySub ? periodLabel : null}
          logoAsset={businessLogo}
        />

        {partySub ? (
          <InfoCard
            leftLabel={pillLabel}
            leftValue={partyName}
            leftSub={partySub}
            rightLabel="Statement Period"
            rightValue={periodLabel}
          />
        ) : null}

        {/* Summary KPI Cards Row */}
        {kpis.length > 0 && (
          <View
            style={{
              flexDirection: 'row',
              gap: 8,
              marginBottom: 10,
            }}
            wrap={false}
          >
            {kpis.map((k, idx) => (
              <View
                key={idx}
                style={{
                  flex: 1,
                  backgroundColor: PDF_COLORS.white,
                  borderWidth: 0.75,
                  borderColor: PDF_COLORS.ruleStrong,
                  borderRadius: PDF_RADII.md,
                  padding: 8,
                }}
              >
                <Text
                  style={{
                    fontSize: 6.5,
                    fontWeight: 700,
                    color: PDF_COLORS.inkMuted,
                    textTransform: 'uppercase',
                    letterSpacing: 0.4,
                    lineHeight: 1.2,
                  }}
                >
                  {k.label}
                </Text>
                <Text
                  style={{
                    fontSize: 11.5,
                    fontWeight: 700,
                    color: k.color || PDF_COLORS.inkHeading,
                    marginTop: 3,
                    lineHeight: 1.2,
                  }}
                >
                  {k.value}
                </Text>
                {k.subText ? (
                  <Text style={{ fontSize: 6.5, color: PDF_COLORS.inkLight, marginTop: 2, lineHeight: 1.2 }}>
                    {k.subText}
                  </Text>
                ) : null}
              </View>
            ))}
          </View>
        )}

        {calloutBanner ? (
          <View
            style={{
              backgroundColor: PDF_COLORS.amberBg,
              borderWidth: 0.5,
              borderColor: PDF_COLORS.amberBorder,
              borderRadius: PDF_RADII.sm,
              paddingVertical: 5,
              paddingHorizontal: 8,
              marginBottom: 9,
            }}
            wrap={false}
          >
            <Text style={{ fontSize: PDF_TYPE.meta, color: PDF_COLORS.amberText, lineHeight: 1.3 }}>
              {calloutBanner}
            </Text>
          </View>
        ) : null}

        {sections.map((sec, sIdx) => (
          <View key={sIdx} style={{ marginBottom: 8 }}>
            {sec.title ? (
              <View
                style={{
                  flexDirection: 'row',
                  justifyContent: 'space-between',
                  alignItems: 'center',
                  marginBottom: 4,
                }}
              >
                <Text
                  style={{
                    fontSize: PDF_TYPE.label,
                    fontWeight: 700,
                    color: PDF_COLORS.inkBody,
                    textTransform: 'uppercase',
                    letterSpacing: 0.4,
                  }}
                >
                  {sec.title}
                </Text>
                <Text style={{ fontSize: 6.75, color: PDF_COLORS.inkMuted }}>
                  All amounts in INR (₹)
                </Text>
              </View>
            ) : null}

            <DataTable
              columns={sec.columns}
              rows={sec.rows}
              footerRow={sec.footerRow}
              emptyText={sec.emptyText}
              compact={sec.compact ?? true}
            />
          </View>
        ))}

        {signatures && signatures.length > 0 && (
          <View
            style={{
              marginTop: 18,
              flexDirection: 'row',
              justifyContent: 'space-between',
              alignItems: 'flex-end',
            }}
            wrap={false}
          >
            {signatures.map((sig, idx) => (
              <View key={idx} style={{ width: 140, alignItems: 'center' }}>
                <View
                  style={{
                    width: 140,
                    borderBottomWidth: 0.75,
                    borderBottomColor: PDF_COLORS.ruleStrong,
                    marginBottom: 3,
                    height: 16,
                  }}
                />
                <Text style={{ fontSize: PDF_TYPE.meta, fontWeight: 700, color: PDF_COLORS.inkSecondary }}>
                  {sig.title}
                </Text>
                {sig.subtitle ? (
                  <Text style={{ fontSize: 6.5, color: PDF_COLORS.inkLight, marginTop: 1 }}>
                    {sig.subtitle}
                  </Text>
                ) : null}
              </View>
            ))}
          </View>
        )}
      </DocPage>
    </Document>
  );
};

// Convenience builders for the 6 Statement call sites so call sites pass domain data cleanly

export function buildCustomerLedgerEntriesWithBalances(params: {
  entries: any[];
  summary: any;
  fromDate?: string | null;
  toDate?: string | null;
  closingDate?: string | null;
}): any[] {
  const { entries = [], summary, fromDate, toDate, closingDate: explicitClosingDate } = params;
  const rawTxns = (entries || []).filter(
    (e) => e?.type !== 'OPENING_BALANCE' && e?.type !== 'CLOSING_BALANCE'
  );
  const existingOpening = (entries || []).find((e) => e?.type === 'OPENING_BALANCE');
  const existingClosing = (entries || []).find((e) => e?.type === 'CLOSING_BALANCE');

  const orderedTxns = [...rawTxns].sort((a, b) => {
    const dateCmp = String(a?.entry_date || '').localeCompare(String(b?.entry_date || ''));
    if (dateCmp !== 0) return dateCmp;
    return String(a?.sort_ts || a?.created_at || '').localeCompare(String(b?.sort_ts || b?.created_at || ''));
  });

  const todayStr = formatInputDate(new Date());
  const openingDate = existingOpening?.entry_date || fromDate || orderedTxns[0]?.entry_date || todayStr;
  const closingDate = existingClosing?.entry_date || explicitClosingDate || toDate || todayStr;

  const openingBal = Number(summary?.opening_balance ?? existingOpening?.running_balance ?? 0);
  const periodBilled = Number(summary?.period_billed ?? 0);
  const periodPaid = Number(summary?.period_paid ?? 0);
  const closingBal = Number(summary?.balance ?? existingClosing?.running_balance ?? (openingBal + periodBilled - periodPaid));

  const openingRow = existingOpening || {
    entry_date: openingDate,
    type: 'OPENING_BALANCE',
    ref_number: 'OPENING',
    description: `Opening Balance (${formatPdfDate(openingDate)})`,
    debit: openingBal > 0 ? openingBal : 0,
    credit: openingBal < 0 ? Math.abs(openingBal) : 0,
    running_balance: openingBal,
  };

  const closingRow = existingClosing || {
    entry_date: closingDate,
    type: 'CLOSING_BALANCE',
    ref_number: 'CLOSING',
    description: `Closing Balance (${formatPdfDate(closingDate)})`,
    debit: periodBilled,
    credit: periodPaid,
    running_balance: closingBal,
  };

  return [openingRow, ...orderedTxns, closingRow];
}

export function buildCustomerLedgerStatementProps(params: {
  business: any;
  customer: any;
  periodLabel: string;
  showOpening: boolean;
  summary: any;
  entries: any[];
  fromDate?: string | null;
  toDate?: string | null;
  closingDate?: string | null;
}): Omit<StatementPdfProps, 'simplifyLogo' | 'businessLogo'> {
  const { business, customer, periodLabel, showOpening, summary, entries, fromDate, toDate, closingDate } = params;
  const orderedEntries = buildCustomerLedgerEntriesWithBalances({
    entries,
    summary,
    fromDate,
    toDate,
    closingDate,
  });
  const kpis: StatementKpiCard[] = [];
  if (showOpening) {
    kpis.push({ label: 'Opening Balance', value: formatPdfINR(summary?.opening_balance || 0) });
  }
  kpis.push(
    { label: showOpening ? 'Period Billed' : 'Total Billed', value: formatPdfINR(summary?.period_billed || 0) },
    { label: showOpening ? 'Period Paid' : 'Total Received', value: formatPdfINR(summary?.period_paid || 0) },
    {
      label: 'Balance Due',
      value: formatPdfINR(summary?.balance || 0),
      color: Number(summary?.balance || 0) > 0 ? PDF_COLORS.dangerText : PDF_COLORS.inkHeading,
    }
  );
  if (!showOpening && Number(summary?.advance || 0) > 0) {
    kpis.push({
      label: 'Advance Balance',
      value: formatPdfINR(summary.advance),
      color: PDF_COLORS.tealAccent,
    });
  }

  return {
    title: `Customer Statement - ${customer?.name || 'Customer'}`,
    pillLabel: 'CUSTOMER STATEMENT',
    partyName: customer?.name || 'Walk-in Customer',
    partySub: customer?.mobile ? `Mobile: ${customer.mobile}` : 'No phone recorded',
    periodLabel,
    business,
    kpis,
    sections: [
      {
        title: `Ledger Transactions (${orderedEntries.length})`,
        columns: [
          { key: 'entry_date', header: 'Date', width: '15%', format: (e) => formatPdfDate(e.entry_date) },
          {
            key: 'type',
            header: 'Type',
            width: '13%',
            align: 'center',
            bold: true,
            format: (e) =>
              e.type === 'OPENING_BALANCE'
                ? 'Opening'
                : e.type === 'CLOSING_BALANCE'
                  ? 'Closing'
                  : e.type === 'INVOICE'
                    ? 'Bill'
                    : 'Receipt',
          },
          {
            key: 'details',
            header: 'Ref # / Details',
            flex: 1,
            bold: true,
            format: (e) =>
              e.type === 'OPENING_BALANCE' || e.type === 'CLOSING_BALANCE'
                ? e.description || e.details || (e.type === 'OPENING_BALANCE' ? 'Opening Balance' : 'Closing Balance')
                : `${e.ref_number ? `#${e.ref_number}` : e.ref || ''}${
                    e.description || e.details ? ` (${e.description || e.details})` : ''
                  }`,
          },
          {
            key: 'debit',
            header: 'Debit (+)',
            width: '14%',
            align: 'right',
            format: (e) => (Number(e.debit || 0) > 0 ? formatPdfINR(e.debit) : '—'),
          },
          {
            key: 'credit',
            header: 'Credit (-)',
            width: '14%',
            align: 'right',
            color: (e) => (Number(e.credit || 0) > 0 ? PDF_COLORS.emeraldText : undefined),
            format: (e) => (Number(e.credit || 0) > 0 ? formatPdfINR(e.credit) : '—'),
          },
          {
            key: 'running_balance',
            header: 'Balance Due',
            width: '16%',
            align: 'right',
            bold: true,
            color: (e) => (Number(e.running_balance || 0) > 0 ? PDF_COLORS.dangerText : PDF_COLORS.inkHeading),
            format: (e) => formatPdfINR(e.running_balance),
          },
        ],
        rows: orderedEntries,
        emptyText: 'No transactions recorded for this customer in the selected period.',
      },
    ],
  };
}

export function buildVendorLedgerEntriesWithBalances(params: {
  entries: any[];
  summary: any;
  fromDate?: string | null;
  toDate?: string | null;
  closingDate?: string | null;
}): any[] {
  const { entries = [], summary, fromDate, toDate, closingDate: explicitClosingDate } = params;
  const rawTxns = (entries || []).filter(
    (e) => e?.entry_type !== 'OPENING_BALANCE' && e?.entry_type !== 'CLOSING_BALANCE'
  );
  const existingOpening = (entries || []).find((e) => e?.entry_type === 'OPENING_BALANCE');
  const existingClosing = (entries || []).find((e) => e?.entry_type === 'CLOSING_BALANCE');

  const orderedTxns = [...rawTxns].sort((a, b) => {
    const dateCmp = String(a?.txn_date || '').localeCompare(String(b?.txn_date || ''));
    if (dateCmp !== 0) return dateCmp;
    const ordCmp = Number(a?.sort_ord ?? 0) - Number(b?.sort_ord ?? 0);
    if (ordCmp !== 0) return ordCmp;
    const tsCmp = String(a?.sort_ts || '').localeCompare(String(b?.sort_ts || ''));
    if (tsCmp !== 0) return tsCmp;
    return String(a?.id || '').localeCompare(String(b?.id || ''));
  });

  const todayStr = formatInputDate(new Date());
  const openingDate = existingOpening?.txn_date || fromDate || orderedTxns[0]?.txn_date || todayStr;
  const closingDate = existingClosing?.txn_date || explicitClosingDate || toDate || todayStr;

  const openingBal = Number(summary?.opening_balance ?? existingOpening?.running_balance ?? 0);
  const periodBilled = Number(summary?.total_billed ?? 0);
  const periodPaid = Number(summary?.total_paid ?? 0);
  const closingBal = Number(summary?.closing_balance ?? existingClosing?.running_balance ?? summary?.total_payable ?? 0);

  const openingRow = existingOpening || {
    id: 'opening-balance',
    txn_date: openingDate,
    entry_type: 'OPENING_BALANCE',
    ref_no: 'OPENING',
    external_ref: 'Brought Forward',
    description: 'Opening Balance',
    debit_payable: 0,
    credit_payable: 0,
    cash_paid: 0,
    running_balance: openingBal,
  };

  const closingRow = existingClosing || {
    id: 'closing-balance',
    txn_date: closingDate,
    entry_type: 'CLOSING_BALANCE',
    ref_no: 'CLOSING',
    external_ref: 'Period End',
    description: 'Closing Balance',
    debit_payable: periodBilled,
    credit_payable: Number(summary?.total_allocated_paid ?? periodPaid),
    cash_paid: periodPaid,
    running_balance: closingBal,
  };

  return [openingRow, ...orderedTxns, closingRow];
}

export function buildVendorLedgerStatementProps(params: {
  business: any;
  vendor: any;
  periodLabel: string;
  summary: any;
  payments: any[];
  bills?: any[];
  entries?: any[];
  fromDate?: string | null;
  toDate?: string | null;
  closingDate?: string | null;
}): Omit<StatementPdfProps, 'simplifyLogo' | 'businessLogo'> {
  const { business, vendor, periodLabel, summary, payments, bills = [], entries = [], fromDate, toDate, closingDate } = params;
  const billById = new Map<string, any>();
  for (const b of bills || []) {
    if (b?.id) billById.set(String(b.id), b);
  }
  const getBillItems = (e: any): any[] => {
    if (e?.entry_type !== 'BILL') return [];
    const bill = billById.get(String(e.id));
    return Array.isArray(bill?.items)
      ? bill.items
      : Array.isArray(e?.items)
        ? e.items
        : [];
  };
  const getBillTitleText = (e: any) => {
    if (e?.entry_type !== 'BILL') return e?.description || '—';
    const items = getBillItems(e);
    if (items.length > 1) {
      return items
        .map((it, idx) => `${idx + 1}. ${it?.description || 'Item'}  ${formatPdfINR(it?.amount ?? 0)}`)
        .join('\n');
    }
    return e?.description || items[0]?.description || '—';
  };
  const getBillSubText = (e: any) => {
    const items = getBillItems(e);
    if (items.length <= 1 && e?.notes) return String(e.notes);
    return e?.notes ? String(e.notes) : null;
  };
  const renderBillParticularsCell = (e: any, { fontSize }: { fontSize: number }) => {
    const items = getBillItems(e);
    if (items.length <= 1) return null;
    const hasNotes = Boolean(e?.notes);
    return (
      <View>
        {items.map((it, idx) => (
          <View
            key={it?.id || idx}
            style={{
              flexDirection: 'row',
              justifyContent: 'space-between',
              alignItems: 'flex-start',
              marginBottom: idx < items.length - 1 ? 2.5 : 0,
            }}
          >
            <Text
              style={{
                fontSize,
                fontWeight: 400,
                color: PDF_COLORS.inkBody,
                lineHeight: 1.3,
                flex: 1,
                paddingRight: 14,
              }}
            >
              {`${idx + 1}. ${it?.description || 'Item'}`}
            </Text>
            <Text
              style={{
                fontSize,
                fontWeight: 500,
                color: PDF_COLORS.inkBody,
                lineHeight: 1.3,
              }}
            >
              {formatPdfINR(it?.amount ?? 0)}
            </Text>
          </View>
        ))}
        {hasNotes ? (
          <Text style={{ fontSize: 6.75, color: PDF_COLORS.inkMuted, marginTop: 2.5, lineHeight: 1.25 }}>
            {String(e.notes)}
          </Text>
        ) : null}
      </View>
    );
  };
  const getBillDiscountSubText = (e: any) => {
    if (e?.entry_type !== 'BILL') return null;
    const bill = billById.get(String(e.id));
    const discAmt = Number(bill?.discount_amount ?? e?.discount_amount ?? 0);
    return discAmt > 0 ? `Disc -${formatPdfINR(discAmt)}` : null;
  };
  const orderedEntries = buildVendorLedgerEntriesWithBalances({
    entries,
    summary,
    fromDate,
    toDate,
    closingDate,
  });
  const orderedPayments = [...(payments || [])].sort((a, b) => {
    const dateCmp = String(a?.payment_date || '').localeCompare(String(b?.payment_date || ''));
    if (dateCmp !== 0) return dateCmp;
    return String(a?.created_at || '').localeCompare(String(b?.created_at || ''));
  });
  const hasAPEntries =
    (entries && entries.length > 0) ||
    Boolean(fromDate) ||
    Boolean(toDate) ||
    Number(summary?.opening_balance || 0) !== 0 ||
    Number(summary?.closing_balance || 0) !== 0;
  const hasBills = Number(summary?.total_billed || 0) > 0 || Number(summary?.total_payable || 0) > 0;

  const partyParts = [
    vendor?.mobile ? `Mobile: ${vendor.mobile}` : null,
    vendor?.whatsapp && vendor.whatsapp !== vendor.mobile ? `WhatsApp: ${vendor.whatsapp}` : null,
    vendor?.city ? vendor.city : null,
    vendor?.address ? vendor.address : null,
  ].filter(Boolean);

  return {
    title: `Vendor Statement - ${vendor?.name || 'Vendor'}`,
    pillLabel: 'VENDOR STATEMENT',
    partyName: vendor?.name || 'Vendor',
    partySub: partyParts.length > 0 ? partyParts.join(' · ') : 'No phone recorded',
    periodLabel,
    business,
    kpis: hasBills || hasAPEntries
      ? [
          { label: 'Total Billed', value: formatPdfINR(summary?.total_billed || 0) },
          { label: 'Total Paid', value: formatPdfINR(summary?.total_paid || 0) },
          {
            label: 'Payable Due',
            value: formatPdfINR(summary?.total_payable ?? summary?.outstanding_balance ?? 0),
            color:
              Number(summary?.total_payable ?? summary?.outstanding_balance ?? 0) > 0
                ? PDF_COLORS.dangerText
                : PDF_COLORS.emeraldText,
          },
          {
            label: 'Unused Advance',
            value: formatPdfINR(summary?.advance_balance || 0),
            color: PDF_COLORS.tealAccent,
          },
        ]
      : [
          { label: 'Total Paid', value: formatPdfINR(summary?.total_paid || 0) },
          { label: 'Cash Paid', value: formatPdfINR(summary?.cash_paid || 0) },
          { label: 'Bank / Online Paid', value: formatPdfINR(summary?.bank_paid || 0) },
          { label: 'Payments Count', value: String(summary?.payment_count || payments.length) },
        ],
    sections: hasAPEntries
      ? [
          {
            title: `Vendor Ledger (${orderedEntries.length} entries)`,
            columns: [
              { key: 'txn_date', header: 'Date', width: '13%', format: (e) => formatPdfDate(e.txn_date) },
              {
                key: 'ref_no',
                header: 'Ref / Type',
                width: '18%',
                bold: true,
                format: (e) => e.ref_no || e.entry_type,
                subText: (e) => e.external_ref || e.mode || null,
              },
              {
                key: 'description',
                header: 'Particulars',
                flex: 1,
                format: (e) => getBillTitleText(e),
                subText: (e) => getBillSubText(e),
                renderCell: (e, meta) => renderBillParticularsCell(e, meta),
              },
              {
                key: 'debit_payable',
                header: 'Billed (+)',
                width: '13%',
                align: 'right',
                format: (e) => (Number(e.debit_payable) > 0 ? formatPdfINR(e.debit_payable) : '—'),
                subText: (e) => getBillDiscountSubText(e),
                subTextColor: () => PDF_COLORS.tealAccent,
              },
              {
                key: 'cash_paid',
                header: 'Paid (-)',
                width: '13%',
                align: 'right',
                color: (e) => (Number(e.cash_paid) > 0 || Number(e.credit_payable) > 0 ? PDF_COLORS.emeraldText : PDF_COLORS.inkMuted),
                format: (e) =>
                  Number(e.cash_paid) > 0
                    ? formatPdfINR(e.cash_paid)
                    : Number(e.credit_payable) > 0
                      ? formatPdfINR(e.credit_payable)
                      : '—',
              },
              {
                key: 'running_balance',
                header: 'Payable Bal',
                width: '15%',
                align: 'right',
                bold: true,
                format: (e) => formatPdfINR(e.running_balance || 0),
              },
            ],
            rows: orderedEntries,
            emptyText: 'No ledger transactions found in the selected period.',
          },
        ]
      : [
          {
            title: `Vendor Payment History (${orderedPayments.length})`,
            columns: [
              { key: 'payment_date', header: 'Date', width: '15%', format: (p) => formatPdfDate(p.payment_date) },
              {
                key: 'description',
                header: 'Description',
                flex: 1,
                bold: true,
                format: (p) => p.description || '—',
                subText: (p) => p.notes || null,
              },
              {
                key: 'mode',
                header: 'Mode & Account',
                width: '22%',
                format: (p) => `${p.mode}${p.bank_name ? ` (${p.bank_name})` : ''}`,
              },
              {
                key: 'invoice_number',
                header: 'Linked Bill',
                width: '14%',
                align: 'center',
                format: (p) => (p.invoice_number ? `#${p.invoice_number}` : '—'),
              },
              {
                key: 'amount',
                header: 'Amount Paid',
                width: '17%',
                align: 'right',
                bold: true,
                color: () => PDF_COLORS.dangerText,
                format: (p) => formatPdfINR(p.amount),
              },
            ],
            rows: orderedPayments,
            emptyText: 'No payments made to this vendor in the selected period.',
          },
        ],
  };
}

export function buildBankStatementProps(params: {
  business: any;
  activeSubView: 'LEDGER' | 'TRANSFERS';
  periodLabel: string;
  isCashSelected?: boolean;
  selectedBank: any | null;
  openingBalance?: number;
  closingBalance?: number;
  totalIn: number;
  totalOut: number;
  netFlow: number;
  entries: any[];
  transfers: any[];
  formatAccountDisplay: (bankAccountId?: string | null, fallbackLabel?: string | null) => string;
  getEntryParticulars: (e: any) => { title: string; subtitle: string };
}): Omit<StatementPdfProps, 'simplifyLogo' | 'businessLogo'> {
  const {
    business,
    activeSubView,
    periodLabel,
    isCashSelected,
    selectedBank,
    openingBalance = 0,
    closingBalance = 0,
    totalIn,
    totalOut,
    entries,
    transfers,
    formatAccountDisplay,
    getEntryParticulars,
  } = params;

  const isLedger = activeSubView === 'LEDGER';
  const accountTitle = isCashSelected
    ? 'Cash in Hand Passbook'
    : selectedBank
    ? `${selectedBank.bank_name}${selectedBank.account_number ? ` (A/C ••${String(selectedBank.account_number).slice(-4)})` : ''}`
    : 'All Bank Accounts (Consolidated)';

  if (isLedger) {
    return {
      title: accountTitle,
      pillLabel: isCashSelected ? 'CASH PASSBOOK' : 'BANK PASSBOOK',
      partyName: accountTitle,
      partySub: selectedBank?.ifsc ? `IFSC: ${selectedBank.ifsc}` : null,
      periodLabel,
      business,
      kpis: [
        { label: 'Total Money In', value: `+${formatPdfINR(totalIn)}`, color: PDF_COLORS.emeraldText, subText: isCashSelected ? 'Total cash receipts' : 'Total bank credits' },
        { label: 'Total Money Out', value: `-${formatPdfINR(totalOut)}`, subText: isCashSelected ? 'Total cash payouts' : 'Total bank debits' },
        { label: 'Opening Balance', value: formatPdfINR(openingBalance), subText: 'Excluded from Money In / Out' },
        { label: 'Closing Balance', value: formatPdfINR(closingBalance), color: PDF_COLORS.tealAccent, subText: 'Closing period balance' },
      ],
      sections: [
        {
          title: `Passbook Transaction Records (${entries.length})`,
          columns: [
            { key: 'idx', header: '#', width: '6%', format: (_r, idx) => String(idx + 1) },
            { key: 'txn_date', header: 'Date', width: '13%', format: (e) => formatPdfDate(e.txn_date) },
            {
              key: 'particulars',
              header: 'Particulars / Details',
              flex: 1,
              bold: true,
              format: (e) => getEntryParticulars(e).title,
              subText: (e) => getEntryParticulars(e).subtitle || null,
            },
            {
              key: 'account',
              header: 'Account',
              width: '18%',
              format: (e) => formatAccountDisplay(e.bank_account_id, e.bank_label),
            },
            {
              key: 'in_amount',
              header: 'Money In (+)',
              width: '14%',
              align: 'right',
              bold: true,
              color: (e) => (e.txn_type !== 'OPENING_BALANCE' && e.direction === 'IN' ? PDF_COLORS.emeraldText : PDF_COLORS.inkLight),
              format: (e) => (e.txn_type !== 'OPENING_BALANCE' && e.direction === 'IN' ? `+${formatPdfINR(e.in_amount)}` : '—'),
            },
            {
              key: 'out_amount',
              header: 'Money Out (-)',
              width: '14%',
              align: 'right',
              bold: true,
              color: (e) => (e.txn_type !== 'OPENING_BALANCE' && e.direction === 'OUT' ? PDF_COLORS.inkHeading : PDF_COLORS.inkLight),
              format: (e) => (e.txn_type !== 'OPENING_BALANCE' && e.direction === 'OUT' ? `-${formatPdfINR(e.out_amount)}` : '—'),
            },
            {
              key: 'running_balance',
              header: 'Balance',
              width: '14%',
              align: 'right',
              bold: true,
              format: (e) => formatPdfINR(e.running_balance),
            },
          ],
          rows: entries,
          footerRow: {
            idx: '',
            txn_date: '',
            particulars: `TOTAL (${entries.length} entries)`,
            account: '',
            in_amount: `+${formatPdfINR(totalIn)}`,
            out_amount: `-${formatPdfINR(totalOut)}`,
            running_balance: `Net: ${totalIn - totalOut >= 0 ? '+' : ''}${formatPdfINR(totalIn - totalOut)}`,
          },
          emptyText: 'No passbook entries recorded for this period.',
        },
      ],
      signatures: [
        { title: 'Accountant / Cashier', subtitle: 'Verified Cash & Bank' },
        { title: 'Authorized Signatory', subtitle: business?.name || 'SIMPLIFY' },
      ],
    };
  }

  const totalAmt = transfers.reduce((s, t) => s + Number(t.amount || 0), 0);
  const c2b = transfers.filter((t) => t.transfer_type === 'CASH_TO_BANK').reduce((s, t) => s + Number(t.amount || 0), 0);
  const b2c = transfers.filter((t) => t.transfer_type === 'BANK_TO_CASH').reduce((s, t) => s + Number(t.amount || 0), 0);
  const b2b = transfers.filter((t) => t.transfer_type === 'BANK_TO_BANK').reduce((s, t) => s + Number(t.amount || 0), 0);

  return {
    title: 'Contra Transfers Statement',
    pillLabel: 'CONTRA TRANSFERS',
    partyName: 'Cash & Bank Transfers',
    periodLabel,
    business,
    kpis: [
      { label: 'Total Transferred', value: formatPdfINR(totalAmt) },
      { label: 'Cash Deposits', value: formatPdfINR(c2b), color: PDF_COLORS.tealAccent },
      { label: 'Cash Withdrawals', value: formatPdfINR(b2c) },
      { label: 'Bank to Bank', value: formatPdfINR(b2b) },
    ],
    sections: [
      {
        title: `Contra Fund Transfers (${transfers.length})`,
        columns: [
          { key: 'idx', header: '#', width: '6%', format: (_t, i) => String(i + 1) },
          { key: 'transfer_date', header: 'Date', width: '13%', format: (t) => formatPdfDate(t.transfer_date) },
          {
            key: 'type',
            header: 'Transfer Type',
            width: '20%',
            bold: true,
            format: (t) =>
              t.transfer_type === 'CASH_TO_BANK'
                ? 'Deposit (Cash -> Bank)'
                : t.transfer_type === 'BANK_TO_CASH'
                ? 'Withdrawal (Bank -> Cash)'
                : 'Bank -> Bank',
          },
          { key: 'from_bank_name', header: 'From Account', width: '17%', format: (t) => t.from_bank_name || 'Cash in Hand' },
          { key: 'to_bank_name', header: 'To Account', width: '17%', format: (t) => t.to_bank_name || 'Cash in Hand' },
          { key: 'notes', header: 'Notes / Ref', flex: 1, format: (t) => t.notes || t.reference || '—' },
          { key: 'amount', header: 'Amount', width: '14%', align: 'right', bold: true, format: (t) => formatPdfINR(t.amount) },
        ],
        rows: transfers,
        footerRow: {
          idx: '',
          transfer_date: '',
          type: `TOTAL (${transfers.length} transfers)`,
          from_bank_name: '',
          to_bank_name: '',
          notes: '',
          amount: formatPdfINR(totalAmt),
        },
        emptyText: 'No contra transfers recorded in this period.',
      },
    ],
  };
}

export function buildStaffAccountStatementProps(params: {
  business: any;
  staffInfo: any;
  periodLabel: string;
  totalDue: number;
  totalPaid: number;
  balancePayable: number;
  upcomingComm: number;
  isSalaried: boolean;
  monthlySalary: number;
  entries: any[];
  payouts: any[];
  salaryMonths: any[];
}): Omit<StatementPdfProps, 'simplifyLogo' | 'businessLogo'> {
  const {
    business,
    staffInfo,
    periodLabel,
    totalDue,
    totalPaid,
    balancePayable,
    upcomingComm,
    isSalaried,
    monthlySalary,
    entries,
    payouts,
    salaryMonths,
  } = params;

  const sections: StatementSection[] = [];

  if (isSalaried && salaryMonths.length > 0) {
    sections.push({
      title: `Monthly Salary Accruals (${salaryMonths.length})`,
      columns: [
        { key: 'month_label', header: 'Month', flex: 1, bold: true },
        { key: 'amount', header: 'Salary Amount', width: '22%', align: 'right', bold: true, format: (m) => formatPdfINR(m.amount) },
        { key: 'paid_in_month', header: 'Paid In Month', width: '22%', align: 'right', format: (m) => formatPdfINR(m.paid_in_month || 0) },
        {
          key: 'status',
          header: 'Status',
          width: '16%',
          align: 'right',
          bold: true,
          format: (m) => (m.paid_in_month >= m.amount ? 'PAID' : m.paid_in_month > 0 ? 'PARTIAL' : 'DUE'),
        },
      ],
      rows: salaryMonths,
    });
  }

  if (entries.length > 0) {
    const totJob = entries.reduce((s, e) => s + Number(e.job_amount || 0), 0);
    const totComm = entries.reduce((s, e) => s + Number(e.commission_amount || 0), 0);
    sections.push({
      title: `Completed Jobs & Commission Log (${entries.length})`,
      columns: [
        { key: 'idx', header: '#', width: '6%', format: (_j, i) => String(i + 1) },
        { key: 'invoice_number', header: 'Bill #', width: '14%', bold: true, format: (j) => `#${j.invoice_number}` },
        { key: 'date', header: 'Date', width: '14%', format: (j) => formatPdfDate(j.completed_at || j.invoice_date) },
        {
          key: 'job',
          header: 'Job Type / Applicant',
          flex: 1,
          bold: true,
          format: (j) => `${j.job_type_name}${j.applicant_name ? ` (${j.applicant_name})` : ''}`,
        },
        {
          key: 'party_name',
          header: 'Customer',
          width: '18%',
          format: (j) => j.party_name || 'Walk-in',
          subText: (j) => j.party_mobile || null,
        },
        { key: 'job_amount', header: 'Job Amt', width: '13%', align: 'right', format: (j) => formatPdfINR(j.job_amount) },
        {
          key: 'earned',
          header: 'Earned',
          width: '14%',
          align: 'right',
          bold: true,
          format: (j) => (!isSalaried ? formatPdfINR(j.commission_amount) : 'Salaried'),
        },
      ],
      rows: entries,
      footerRow: {
        idx: '',
        invoice_number: '',
        date: '',
        job: 'TOTAL',
        party_name: '',
        job_amount: formatPdfINR(totJob),
        earned: !isSalaried ? formatPdfINR(totComm) : '—',
      },
    });
  }

  if (payouts.length > 0) {
    const totPayout = payouts.reduce((s, p) => s + Number(p.amount || 0), 0);
    sections.push({
      title: `Payouts / Disbursements Log (${payouts.length})`,
      columns: [
        { key: 'idx', header: '#', width: '6%', format: (_p, i) => String(i + 1) },
        { key: 'payout_date', header: 'Date', width: '16%', format: (p) => formatPdfDate(p.payout_date) },
        { key: 'mode', header: 'Mode', width: '18%', bold: true },
        { key: 'notes', header: 'Notes / Reference', flex: 1, format: (p) => p.notes || '—' },
        { key: 'amount', header: 'Amount Paid', width: '18%', align: 'right', bold: true, format: (p) => formatPdfINR(p.amount) },
      ],
      rows: payouts,
      footerRow: {
        idx: '',
        payout_date: '',
        mode: 'TOTAL PAID',
        notes: '',
        amount: formatPdfINR(totPayout),
      },
    });
  }

  return {
    title: `Staff Statement - ${staffInfo?.name || 'Staff'}`,
    pillLabel: 'STAFF STATEMENT',
    partyName: staffInfo?.name || 'Staff Member',
    partySub: `${staffInfo?.mobile ? `Mobile: ${staffInfo.mobile} · ` : ''}${
      isSalaried ? `Fixed Salary (${formatPdfINR(monthlySalary)}/mo)` : 'Commission Based'
    }`,
    periodLabel,
    business,
    kpis: [
      { label: isSalaried ? 'Total Salary Accrued' : 'Total Commission Earned', value: formatPdfINR(totalDue) },
      { label: 'Total Payouts Disbursed', value: formatPdfINR(totalPaid) },
      {
        label: balancePayable < 0 ? 'Advance Given' : 'Net Balance Payable',
        value: balancePayable < 0 ? `Adv ${formatPdfINR(Math.abs(balancePayable))}` : formatPdfINR(balancePayable),
        color: balancePayable > 0 ? PDF_COLORS.dangerText : PDF_COLORS.inkHeading,
      },
    ],
    calloutBanner:
      !isSalaried && upcomingComm > 0
        ? `Upcoming Commission (Jobs in progress): ${formatPdfINR(upcomingComm)} — Accrues upon workflow completion`
        : null,
    sections,
    signatures: [
      { title: 'Staff Signature', subtitle: staffInfo?.name },
      { title: 'Authorized Signatory', subtitle: business?.name || 'SIMPLIFY' },
    ],
  };
}

export function buildStaffFyEarningsStatementProps(params: {
  business: any;
  staffName: string;
  staffMobile?: string | null;
  selectedFY: string;
  isSalaried: boolean;
  compensationModel: string;
  summary: { jobs_count: number; earned: number; paid: number; balance: number };
  monthlyRows: any[];
}): Omit<StatementPdfProps, 'simplifyLogo' | 'businessLogo'> {
  const { business, staffName, staffMobile, selectedFY, isSalaried, compensationModel, summary, monthlyRows } = params;
  return {
    title: `Staff FY ${selectedFY} Statement - ${staffName}`,
    pillLabel: 'STAFF FY STATEMENT',
    partyName: staffName,
    partySub: `${staffMobile ? `Mobile: ${staffMobile} · ` : ''}${compensationModel}`,
    periodLabel: `Financial Year ${selectedFY}`,
    business,
    kpis: [
      { label: 'Jobs Completed', value: String(summary.jobs_count || 0) },
      { label: isSalaried ? 'Total Salary' : 'Commission Earned', value: formatPdfINR(summary.earned || 0), color: PDF_COLORS.emeraldText },
      { label: 'Total Paid', value: formatPdfINR(summary.paid || 0) },
      {
        label: 'Net Balance',
        value:
          summary.balance < 0
            ? `Adv ${formatPdfINR(Math.abs(summary.balance))}`
            : formatPdfINR(summary.balance || 0),
        color: summary.balance > 0 ? PDF_COLORS.dangerText : PDF_COLORS.inkHeading,
      },
    ],
    sections: [
      {
        title: `Month-by-Month Statement (FY ${selectedFY})`,
        columns: [
          { key: 'month_label', header: 'Month', flex: 1, bold: true },
          { key: 'jobs_count', header: 'Jobs', width: '14%', align: 'center', format: (r) => String(r.jobs_count || 0) },
          { key: 'earned', header: 'Earned', width: '20%', align: 'right', bold: true, color: () => PDF_COLORS.emeraldText, format: (r) => formatPdfINR(r.earned) },
          { key: 'paid', header: 'Paid', width: '20%', align: 'right', format: (r) => formatPdfINR(r.paid) },
          {
            key: 'balance',
            header: 'Balance',
            width: '20%',
            align: 'right',
            bold: true,
            color: (r) => (Number(r.balance || 0) > 0 ? PDF_COLORS.dangerText : PDF_COLORS.inkHeading),
            format: (r) =>
              Number(r.balance || 0) < 0 ? `Adv ${formatPdfINR(Math.abs(r.balance))}` : formatPdfINR(r.balance || 0),
          },
        ],
        rows: monthlyRows,
        footerRow: {
          month_label: `TOTAL (FY ${selectedFY})`,
          jobs_count: String(summary.jobs_count || 0),
          earned: formatPdfINR(summary.earned || 0),
          paid: formatPdfINR(summary.paid || 0),
          balance:
            summary.balance < 0
              ? `Adv ${formatPdfINR(Math.abs(summary.balance))}`
              : formatPdfINR(summary.balance || 0),
        },
        emptyText: `No monthly records found for FY ${selectedFY}.`,
      },
    ],
  };
}
