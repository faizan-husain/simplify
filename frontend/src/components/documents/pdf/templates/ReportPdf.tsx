import React from 'react';
import { Document, View, Text } from '@react-pdf/renderer';
import { DocPage, DocHeader, DataTable, DocFooter, TableColumn } from '../primitives';
import { PDF_COLORS, PDF_RADII, PDF_TYPE, formatPdfDate, formatPdfINR } from '../tokens';
import { LoadedImageAsset } from '../assets';

export interface ReportPdfProps {
  reportType: string;
  reportTitle: string;
  periodLabel: string;
  reportData: any;
  ledgerSubTab?: 'customer' | 'vendor';
  simplifyLogo?: LoadedImageAsset | null;
}

interface ReportSpec {
  kpis: Array<{ label: string; value: string; color?: string; subText?: string }>;
  columns: TableColumn<any>[];
  rows: any[];
  footerRow?: Record<string, string>;
  secondaryTables?: Array<{ title: string; columns: TableColumn<any>[]; rows: any[] }>;
}

export function buildReportSpec(
  reportType: string,
  data: any,
  ledgerSubTab?: 'customer' | 'vendor'
): ReportSpec {
  const t = (reportDataType(reportType, data, ledgerSubTab) || '').toLowerCase();
  const rows: any[] = data?.rows || [];

  if (t === 'pnl') {
    return {
      kpis: [
        { label: 'Total Income', value: formatPdfINR(data?.income || 0), color: PDF_COLORS.emeraldText, subText: 'All receipts (cash basis)' },
        { label: 'Total Outgoing', value: formatPdfINR(data?.outgoing || 0), subText: `Pay ${formatPdfINR(data?.payments || 0)} + Exp ${formatPdfINR(data?.expenses || 0)}` },
        {
          label: 'Net Profit',
          value: formatPdfINR(data?.net_profit || 0),
          color: Number(data?.net_profit || 0) >= 0 ? PDF_COLORS.tealAccent : PDF_COLORS.dangerText,
        },
        {
          label: 'Total Outstanding',
          value: formatPdfINR(data?.total_outstanding || 0),
          color: Number(data?.total_outstanding || 0) > 0 ? PDF_COLORS.dangerText : PDF_COLORS.inkHeading,
        },
      ],
      columns: [
        { key: 'month', header: 'Period / Month', flex: 1, bold: true },
        { key: 'income', header: 'Income', width: '22%', align: 'right', color: () => PDF_COLORS.emeraldText, format: (r) => formatPdfINR(r.income) },
        { key: 'outgoing', header: 'Outgoing', width: '22%', align: 'right', format: (r) => formatPdfINR(r.outgoing) },
        {
          key: 'profit',
          header: 'Net Profit',
          width: '22%',
          align: 'right',
          bold: true,
          color: (r) => (Number(r.profit || 0) >= 0 ? PDF_COLORS.tealAccent : PDF_COLORS.dangerText),
          format: (r) => formatPdfINR(r.profit),
        },
      ],
      rows: data?.monthly_trend || [],
      footerRow: {
        month: 'TOTAL',
        income: formatPdfINR(data?.income || 0),
        outgoing: formatPdfINR(data?.outgoing || 0),
        profit: formatPdfINR(data?.net_profit || 0),
      },
      secondaryTables:
        data?.expense_categories?.length > 0
          ? [
              {
                title: 'Expenses Breakdown by Category',
                columns: [
                  { key: 'category_name', header: 'Category', flex: 1, bold: true },
                  { key: 'total', header: 'Amount', width: '28%', align: 'right', bold: true, format: (r) => formatPdfINR(r.total) },
                ],
                rows: data.expense_categories,
              },
            ]
          : undefined,
    };
  }

  if (t === 'cash_bank') {
    return {
      kpis: [
        { label: 'Total Opening Balance', value: formatPdfINR(data?.total_opening_balance || 0), subText: 'Excluded from P&L' },
        { label: 'Period Money In', value: `+${formatPdfINR(data?.total_in || 0)}`, color: PDF_COLORS.emeraldText },
        { label: 'Period Money Out', value: `-${formatPdfINR(data?.total_out || 0)}` },
        { label: 'Closing Liquid Funds', value: formatPdfINR(data?.total_closing_balance || 0), color: PDF_COLORS.tealAccent },
      ],
      columns: [
        { key: 'account_name', header: 'Account', flex: 1, bold: true, subText: (r) => r.sub_label },
        { key: 'entry_source', header: 'Source', width: '14%', format: (r) => (r.entry_source === 'AUTO_FY_ROLLOVER' ? 'FY Rollover' : 'Manual') },
        { key: 'effective_date', header: 'Effective Date', width: '14%', format: (r) => formatPdfDate(r.effective_date) },
        { key: 'opening_balance', header: 'Opening', width: '14%', align: 'right', format: (r) => formatPdfINR(r.opening_balance) },
        { key: 'total_in', header: 'Money In', width: '13%', align: 'right', color: () => PDF_COLORS.emeraldText, format: (r) => `+${formatPdfINR(r.total_in)}` },
        { key: 'total_out', header: 'Money Out', width: '13%', align: 'right', format: (r) => `-${formatPdfINR(r.total_out)}` },
        { key: 'closing_balance', header: 'Closing', width: '15%', align: 'right', bold: true, format: (r) => formatPdfINR(r.closing_balance) },
      ],
      rows,
      footerRow: {
        account_name: `TOTAL (${rows.length} accounts)`,
        entry_source: '',
        effective_date: '',
        opening_balance: formatPdfINR(data?.total_opening_balance || 0),
        total_in: `+${formatPdfINR(data?.total_in || 0)}`,
        total_out: `-${formatPdfINR(data?.total_out || 0)}`,
        closing_balance: formatPdfINR(data?.total_closing_balance || 0),
      },
    };
  }

  if (t === 'customer_ledger') {
    return {
      kpis: [
        { label: 'Total Billed', value: formatPdfINR(data?.total_billed || 0) },
        { label: 'Total Received', value: formatPdfINR(data?.total_paid || 0), color: PDF_COLORS.emeraldText },
        { label: 'Total Closing Due', value: formatPdfINR(data?.total_due || 0), color: PDF_COLORS.dangerText },
        { label: 'Customer Advance', value: formatPdfINR(data?.total_advance || 0), color: PDF_COLORS.tealAccent },
      ],
      columns: [
        { key: 'customer_name', header: 'Customer', flex: 1, bold: true, subText: (r) => r.customer_mobile || null },
        { key: 'opening_balance', header: 'Opening', width: '14%', align: 'right', format: (r) => formatPdfINR(r.opening_balance) },
        { key: 'period_billed', header: 'Billed', width: '14%', align: 'right', format: (r) => formatPdfINR(r.period_billed) },
        { key: 'period_paid', header: 'Received', width: '14%', align: 'right', color: () => PDF_COLORS.emeraldText, format: (r) => formatPdfINR(r.period_paid) },
        {
          key: 'closing_due',
          header: 'Closing Due',
          width: '15%',
          align: 'right',
          bold: true,
          color: (r) => (Number(r.closing_due || 0) > 0 ? PDF_COLORS.dangerText : PDF_COLORS.inkHeading),
          format: (r) => formatPdfINR(r.closing_due),
        },
        { key: 'advance', header: 'Advance', width: '13%', align: 'right', color: () => PDF_COLORS.tealAccent, format: (r) => formatPdfINR(r.advance) },
      ],
      rows,
    };
  }

  if (t === 'vendor_ledger') {
    return {
      kpis: [
        { label: 'Total Billed', value: formatPdfINR(data?.total_billed || 0) },
        { label: 'Total Paid Out', value: formatPdfINR(data?.total_paid || 0) },
        {
          label: 'Payable Due',
          value: formatPdfINR(data?.total_outstanding || 0),
          color: Number(data?.total_outstanding || 0) > 0 ? PDF_COLORS.dangerText : PDF_COLORS.emeraldText,
        },
        { label: 'Unused Advance', value: formatPdfINR(data?.total_advance || 0), color: PDF_COLORS.tealAccent },
      ],
      columns: [
        { key: 'vendor_name', header: 'Vendor Name', flex: 1, bold: true, subText: (r) => r.vendor_mobile || null },
        { key: 'total_billed', header: 'Billed', width: '15%', align: 'right', format: (r) => formatPdfINR(r.total_billed || 0) },
        { key: 'total_paid', header: 'Paid Out', width: '15%', align: 'right', format: (r) => formatPdfINR(r.total_paid || 0) },
        {
          key: 'outstanding_balance',
          header: 'Payable Due',
          width: '16%',
          align: 'right',
          bold: true,
          color: (r) => (Number(r.outstanding_balance || 0) > 0 ? PDF_COLORS.dangerText : PDF_COLORS.inkHeading),
          format: (r) => formatPdfINR(r.outstanding_balance || 0),
        },
        {
          key: 'advance_balance',
          header: 'Advance',
          width: '14%',
          align: 'right',
          color: (r) => (Number(r.advance_balance || 0) > 0 ? PDF_COLORS.emeraldText : PDF_COLORS.inkMuted),
          format: (r) => formatPdfINR(r.advance_balance || 0),
        },
        { key: 'last_payment_date', header: 'Last Paid', width: '13%', format: (r) => formatPdfDate(r.last_payment_date) },
      ],
      rows,
    };
  }

  if (t === 'invoices') {
    return {
      kpis: [
        { label: 'Total Billed', value: formatPdfINR(data?.total_billed || 0) },
        { label: 'Total Paid', value: formatPdfINR(data?.total_paid || 0), color: PDF_COLORS.emeraldText },
        { label: 'Balance Due', value: formatPdfINR(data?.total_balance || 0), color: PDF_COLORS.dangerText },
        { label: 'Bills Count', value: String(data?.count ?? rows.length) },
      ],
      columns: [
        { key: 'number', header: 'Bill #', width: '14%', bold: true, format: (r) => `#${r.number}` },
        { key: 'invoice_date', header: 'Date', width: '14%', format: (r) => formatPdfDate(r.invoice_date) },
        { key: 'party_name', header: 'Customer', flex: 1, bold: true, format: (r) => r.party_name || 'Walk-in', subText: (r) => r.party_mobile || null },
        { key: 'total', header: 'Total', width: '14%', align: 'right', bold: true, format: (r) => formatPdfINR(r.total) },
        { key: 'paid_amount', header: 'Paid', width: '13%', align: 'right', color: () => PDF_COLORS.emeraldText, format: (r) => formatPdfINR(r.paid_amount) },
        {
          key: 'balance',
          header: 'Balance',
          width: '14%',
          align: 'right',
          bold: true,
          color: (r) => (Number(r.balance || 0) > 0 ? PDF_COLORS.dangerText : PDF_COLORS.inkHeading),
          format: (r) => formatPdfINR(r.balance),
        },
        {
          key: 'status',
          header: 'Status',
          width: '11%',
          align: 'center',
          bold: true,
          format: (r) => (r.status === 'CANCELLED' ? 'Cancelled' : Number(r.balance || 0) === 0 ? 'Paid' : r.is_overdue ? 'Overdue' : 'Unpaid'),
        },
      ],
      rows,
      footerRow: {
        number: `TOTAL (${rows.length})`,
        invoice_date: '',
        party_name: '',
        total: formatPdfINR(data?.total_billed || 0),
        paid_amount: formatPdfINR(data?.total_paid || 0),
        balance: formatPdfINR(data?.total_balance || 0),
        status: '',
      },
    };
  }

  if (t === 'receipts') {
    return {
      kpis: [
        { label: 'Total Receipts', value: formatPdfINR(data?.total_amount || 0), color: PDF_COLORS.emeraldText },
        { label: 'Receipts Count', value: String(data?.count ?? rows.length) },
      ],
      columns: [
        { key: 'number', header: 'Receipt #', width: '18%', bold: true, format: (r) => `#${r.number}` },
        { key: 'receipt_date', header: 'Date', width: '14%', format: (r) => formatPdfDate(r.receipt_date) },
        { key: 'customer_name', header: 'Customer / Party', flex: 1, bold: true, format: (r) => r.customer_name || 'Walk-in' },
        { key: 'kind', header: 'Type', width: '18%', format: (r) => (r.kind === 'OTHER_INCOME' ? r.income_category || 'Other Income' : 'Bill Payment') },
        { key: 'mode', header: 'Mode', width: '11%', align: 'center' },
        { key: 'amount', header: 'Amount', width: '15%', align: 'right', bold: true, color: () => PDF_COLORS.emeraldText, format: (r) => formatPdfINR(r.amount) },
      ],
      rows,
      footerRow: {
        number: `TOTAL (${rows.length})`,
        receipt_date: '',
        customer_name: '',
        kind: '',
        mode: '',
        amount: formatPdfINR(data?.total_amount || 0),
      },
    };
  }

  if (t === 'payments') {
    return {
      kpis: [
        { label: 'Total Vendor Payments', value: formatPdfINR(data?.total_amount || 0), color: PDF_COLORS.dangerText },
        { label: 'Payments Count', value: String(data?.count ?? rows.length) },
      ],
      columns: [
        { key: 'payment_date', header: 'Date', width: '14%', format: (r) => formatPdfDate(r.payment_date) },
        { key: 'vendor_name', header: 'Vendor', width: '24%', bold: true },
        { key: 'description', header: 'Description', flex: 1 },
        {
          key: 'allocated_bills',
          header: 'Bills / Ref',
          width: '16%',
          align: 'center',
          format: (r) => r.allocated_bills || (r.invoice_number ? `#${r.invoice_number}` : '—'),
        },
        { key: 'mode', header: 'Mode', width: '10%', align: 'center' },
        { key: 'amount', header: 'Amount', width: '15%', align: 'right', bold: true, format: (r) => formatPdfINR(r.amount) },
      ],
      rows,
      footerRow: {
        payment_date: `TOTAL (${rows.length})`,
        vendor_name: '',
        description: '',
        invoice_number: '',
        mode: '',
        amount: formatPdfINR(data?.total_amount || 0),
      },
    };
  }

  if (t === 'expenses') {
    return {
      kpis: [
        { label: 'Total Expenses', value: formatPdfINR(data?.total_amount || 0), color: PDF_COLORS.dangerText },
        { label: 'Expense Entries', value: String(data?.count ?? rows.length) },
      ],
      columns: [
        { key: 'expense_date', header: 'Date', width: '14%', format: (r) => formatPdfDate(r.expense_date) },
        { key: 'category_name', header: 'Category', width: '20%', bold: true },
        { key: 'description', header: 'Description', flex: 1, subText: (r) => r.payee || null },
        { key: 'mode', header: 'Mode', width: '10%', align: 'center' },
        { key: 'amount', header: 'Amount', width: '16%', align: 'right', bold: true, format: (r) => formatPdfINR(r.amount) },
      ],
      rows,
      footerRow: {
        expense_date: `TOTAL (${rows.length})`,
        category_name: '',
        description: '',
        mode: '',
        amount: formatPdfINR(data?.total_amount || 0),
      },
    };
  }

  if (t === 'outstanding') {
    return {
      kpis: [
        { label: 'Total Outstanding Balance', value: formatPdfINR(data?.total_outstanding || data?.total_balance || 0), color: PDF_COLORS.dangerText },
        { label: 'Overdue Dues', value: formatPdfINR(data?.total_overdue || 0), color: PDF_COLORS.dangerText },
        { label: 'Debtors Count', value: String(data?.customer_count ?? rows.length) },
      ],
      columns: [
        {
          key: 'customer_name',
          header: 'Customer',
          flex: 1,
          bold: true,
          subText: (r) =>
            Number(r.prior_remaining_balance || 0) > 0
              ? `Includes ${formatPdfINR(r.prior_remaining_balance)} prior FY due`
              : r.customer_mobile || null,
        },
        { key: 'customer_mobile', header: 'Mobile', width: '15%', format: (r) => r.customer_mobile || '—' },
        { key: 'total_billed', header: 'Total Billed', width: '15%', align: 'right', format: (r) => formatPdfINR(r.total_billed) },
        { key: 'total_paid', header: 'Paid', width: '14%', align: 'right', color: () => PDF_COLORS.emeraldText, format: (r) => formatPdfINR(r.total_paid) },
        { key: 'balance', header: 'Balance Due', width: '15%', align: 'right', bold: true, color: () => PDF_COLORS.dangerText, format: (r) => formatPdfINR(r.balance) },
        { key: 'overdue_balance', header: 'Overdue', width: '14%', align: 'right', color: () => PDF_COLORS.dangerText, format: (r) => (Number(r.overdue_balance || 0) > 0 ? formatPdfINR(r.overdue_balance) : '—') },
      ],
      rows,
      footerRow: {
        customer_name: `TOTAL (${rows.length} debtors)`,
        customer_mobile: '',
        total_billed: '',
        total_paid: '',
        balance: formatPdfINR(data?.total_outstanding || data?.total_balance || 0),
        overdue_balance: formatPdfINR(data?.total_overdue || 0),
      },
    };
  }

  if (t === 'loans') {
    return {
      kpis: [
        { label: 'Total Loans Taken', value: formatPdfINR(data?.total_taken || 0) },
        { label: 'Principal Repaid', value: formatPdfINR(data?.total_principal_repaid || 0) },
        { label: 'Current Loan Outstanding', value: formatPdfINR(data?.total_outstanding || 0), color: PDF_COLORS.dangerText },
      ],
      columns: [
        { key: 'lender_name', header: 'Lender', flex: 1, bold: true },
        { key: 'loan_date', header: 'Date', width: '15%', format: (r) => formatPdfDate(r.loan_date) },
        { key: 'taken_amount', header: 'Taken', width: '15%', align: 'right', format: (r) => formatPdfINR(r.taken_amount) },
        { key: 'principal_repaid', header: 'Principal Repaid', width: '16%', align: 'right', format: (r) => formatPdfINR(r.principal_repaid) },
        { key: 'interest_paid', header: 'Interest', width: '13%', align: 'right', format: (r) => formatPdfINR(r.interest_paid) },
        { key: 'current_outstanding', header: 'Outstanding', width: '16%', align: 'right', bold: true, color: () => PDF_COLORS.dangerText, format: (r) => formatPdfINR(r.current_outstanding) },
      ],
      rows,
    };
  }

  if (t === 'jobs') {
    return {
      kpis: [{ label: 'Total Workflow Jobs', value: String(data?.count ?? rows.length) }],
      columns: [
        { key: 'job_type_name', header: 'Job Type', width: '24%', bold: true, subText: (r) => r.applicant_name || null },
        { key: 'party_name', header: 'Customer', flex: 1, format: (r) => r.party_name || 'Walk-in' },
        { key: 'assigned_staff_name', header: 'Staff', width: '15%', format: (r) => r.assigned_staff_name || 'Unassigned' },
        { key: 'invoice_number', header: 'Bill #', width: '12%', align: 'center', format: (r) => (r.invoice_number ? `#${r.invoice_number}` : '—') },
        { key: 'amount', header: 'Amount', width: '13%', align: 'right', bold: true, format: (r) => formatPdfINR(r.amount) },
        { key: 'deadline_date', header: 'Deadline', width: '13%', format: (r) => formatPdfDate(r.deadline_date) },
        { key: 'status', header: 'Status', width: '12%', align: 'center', bold: true },
      ],
      rows,
    };
  }

  // commission
  return {
    kpis: [
      { label: 'Total Staff Commission', value: formatPdfINR(data?.total_amount || 0), color: PDF_COLORS.tealAccent },
      { label: 'Entries Count', value: String(data?.count ?? rows.length) },
    ],
    columns: [
      { key: 'staff_name', header: 'Staff Member', width: '22%', bold: true },
      { key: 'job_type_name', header: 'Job Type', flex: 1 },
      { key: 'base_amount', header: 'Job Base', width: '14%', align: 'right', format: (r) => formatPdfINR(r.base_amount) },
      { key: 'percent', header: '%', width: '9%', align: 'right', format: (r) => `${r.percent}%` },
      { key: 'amount', header: 'Commission', width: '15%', align: 'right', bold: true, color: () => PDF_COLORS.tealAccent, format: (r) => formatPdfINR(r.amount) },
      { key: 'earned_at', header: 'Earned Date', width: '14%', format: (r) => (r.earned_at ? formatPdfDate(r.earned_at) : 'In Progress') },
      { key: 'status', header: 'Status', width: '12%', align: 'center', bold: true },
    ],
    rows,
  };
}

function reportDataType(reportType: string, data: any, _ledgerSubTab?: string): string {
  if (data?.type) return String(data.type);
  return reportType;
}

export const ReportPdf: React.FC<ReportPdfProps> = ({
  reportType,
  reportTitle,
  periodLabel,
  reportData,
  ledgerSubTab,
  simplifyLogo,
}) => {
  const biz = reportData?.business || {};
  const spec = buildReportSpec(reportType, reportData, ledgerSubTab);

  return (
    <Document title={reportTitle}>
      <DocPage format="A4">
        <DocFooter
          logoAsset={simplifyLogo}
          fixed
          showPageNumbers
          rightText="Verified Business Records · Confidential"
        />

        <DocHeader
          businessName={biz.name || 'SIMPLIFY'}
          address={biz.address}
          mobile={biz.mobile}
          email={biz.email}
          pillLabel="OFFICIAL REPORT"
          pillBg={PDF_COLORS.tealBg}
          pillColor={PDF_COLORS.tealText}
          docNumber={reportTitle}
          dateText={periodLabel}
        />

        {/* KPI Strip */}
        {spec.kpis.length > 0 && (
          <View style={{ flexDirection: 'row', gap: 8, marginBottom: 10 }} wrap={false}>
            {spec.kpis.map((k, idx) => (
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
                    fontSize: 11,
                    fontWeight: 700,
                    color: k.color || PDF_COLORS.inkHeading,
                    marginTop: 3,
                    lineHeight: 1.2,
                  }}
                >
                  {k.value}
                </Text>
                {k.subText ? (
                  <Text style={{ fontSize: 6.25, color: PDF_COLORS.inkLight, marginTop: 2, lineHeight: 1.2 }}>
                    {k.subText}
                  </Text>
                ) : null}
              </View>
            ))}
          </View>
        )}

        <DataTable
          columns={spec.columns}
          rows={spec.rows}
          footerRow={spec.footerRow}
          compact
        />

        {spec.secondaryTables?.map((sec, i) => (
          <View key={i} style={{ marginTop: 6 }}>
            <Text
              style={{
                fontSize: PDF_TYPE.label,
                fontWeight: 700,
                color: PDF_COLORS.inkBody,
                textTransform: 'uppercase',
                marginBottom: 4,
              }}
            >
              {sec.title}
            </Text>
            <DataTable columns={sec.columns} rows={sec.rows} compact />
          </View>
        ))}
      </DocPage>
    </Document>
  );
};
