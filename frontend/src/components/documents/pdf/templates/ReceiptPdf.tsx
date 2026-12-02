import React from 'react';
import { Document, View, Text } from '@react-pdf/renderer';
import {
  DocPage,
  DocHeader,
  InfoCard,
  DataTable,
  TotalsBox,
  DocFooter,
  TableColumn,
  TotalsLine,
} from '../primitives';
import { PDF_COLORS, PDF_RADII, PDF_TYPE, formatPdfDate, formatPdfINR } from '../tokens';
import { LoadedImageAsset } from '../assets';

export interface ReceiptItemRow {
  description: string;
  quantity: number;
  rate: number;
  amount: number;
  applicant_name?: string | null;
  invoice_number?: string;
}

export interface ReceiptAllocationRow {
  invoice_number: string;
  invoice_total: number;
  allocated_amount: number;
  items?: ReceiptItemRow[];
}

export interface ReceiptPdfProps {
  receipt: {
    number: string;
    receipt_date: string;
    fy_label?: string | null;
    amount: number;
    mode: string;
    reference?: string | null;
    kind: string;
    income_category?: string | null;
    unallocated_amount?: number | null;
    notes?: string | null;
    bank_name?: string | null;
  };
  customer?: {
    name: string;
    mobile?: string | null;
  } | null;
  items?: ReceiptItemRow[];
  allocations?: ReceiptAllocationRow[];
  ledger_summary?: {
    previous_due: number;
    remaining_due: number;
    customer_advance?: number;
  } | null;
  business?: {
    name: string;
    mobile?: string | null;
    email?: string | null;
    address?: string | null;
    upi_id?: string | null;
    receipt_header?: string | null;
    receipt_footer?: string | null;
  } | null;
  simplifyLogo?: LoadedImageAsset | null;
  businessLogo?: LoadedImageAsset | null;
}

export const ReceiptPdf: React.FC<ReceiptPdfProps> = ({
  receipt,
  customer,
  items,
  allocations = [],
  ledger_summary,
  business,
  simplifyLogo,
  businessLogo,
}) => {
  const allItems: ReceiptItemRow[] =
    items && items.length > 0
      ? items
      : allocations.flatMap((a) =>
          (a.items || []).map((it) => ({
            ...it,
            invoice_number: it.invoice_number || a.invoice_number,
          }))
        );

  const itemCols: TableColumn<ReceiptItemRow>[] = [
    {
      key: 'description',
      header: 'Description & Particulars',
      width: '50%',
      bold: true,
      format: (r) => r.description,
      subText: (r) => (r.applicant_name ? `Particular: ${r.applicant_name}` : null),
      badgeText: (r) => (allocations.length > 1 && r.invoice_number ? `Bill #${r.invoice_number}` : null),
    },
    {
      key: 'quantity',
      header: 'Qty',
      width: '12%',
      align: 'center',
      color: () => PDF_COLORS.inkSecondary,
      format: (r) => String(r.quantity),
    },
    {
      key: 'rate',
      header: 'Rate',
      width: '18%',
      align: 'right',
      color: () => PDF_COLORS.inkSecondary,
      format: (r) => formatPdfINR(r.rate),
    },
    {
      key: 'amount',
      header: 'Amount',
      width: '20%',
      align: 'right',
      bold: true,
      color: () => PDF_COLORS.inkHeading,
      format: (r) => formatPdfINR(r.amount),
    },
  ];

  const allocCols: TableColumn<ReceiptAllocationRow>[] = [
    {
      key: 'invoice_number',
      header: 'Bill #',
      width: '48%',
      bold: true,
      color: () => PDF_COLORS.tealText,
      format: (a) => `#${a.invoice_number}`,
    },
    {
      key: 'invoice_total',
      header: 'Total',
      width: '26%',
      align: 'right',
      color: () => PDF_COLORS.inkSecondary,
      format: (a) => formatPdfINR(a.invoice_total),
    },
    {
      key: 'allocated_amount',
      header: 'Paid',
      width: '26%',
      align: 'right',
      bold: true,
      color: () => PDF_COLORS.emeraldText,
      format: (a) => formatPdfINR(a.allocated_amount),
    },
  ];

  const summaryLines: TotalsLine[] = [];
  if (ledger_summary) {
    summaryLines.push({
      label: 'Total Due (Before)',
      value: formatPdfINR(ledger_summary.previous_due),
    });
  }
  summaryLines.push({
    label: 'Amount Paid',
    value: formatPdfINR(receipt.amount),
    bold: true,
    dividerTop: Boolean(ledger_summary),
    color: PDF_COLORS.emeraldText,
    fontSize: 9,
  });

  if (receipt.kind === 'INVOICE_PAYMENT' && allocations.length > 0) {
    const totalAlloc = allocations.reduce(
      (sum, a) => sum + parseFloat(String(a.allocated_amount || 0)),
      0
    );
    summaryLines.push({
      label: 'Allocated to Bills',
      value: formatPdfINR(totalAlloc),
      fontSize: 6.75,
    });
  }

  if (ledger_summary) {
    const rem = Number(ledger_summary.remaining_due || 0);
    summaryLines.push({
      label: 'Remaining Due',
      value: `${formatPdfINR(rem)}${rem === 0 ? ' (Cleared)' : ''}`,
      bold: true,
      dividerTop: true,
      fontSize: 7.875,
      color: rem > 0 ? PDF_COLORS.dangerText : PDF_COLORS.emeraldText,
    });
  }

  const advVal = Number(receipt.unallocated_amount || ledger_summary?.customer_advance || 0);
  if (advVal > 0) {
    summaryLines.push({
      label: 'Customer Advance',
      value: `+${formatPdfINR(advVal)}`,
      bold: true,
      dividerTop: true,
      color: PDF_COLORS.tealText,
      fontSize: 6.75,
    });
  }

  return (
    <Document title={`Payment Receipt #${receipt.number}`}>
      <DocPage format="A5">
        <DocHeader
          businessName={business?.name || 'SIMPLIFY'}
          tagline={business?.receipt_header}
          address={business?.address}
          mobile={business?.mobile}
          email={business?.email}
          extraMeta={business?.upi_id ? `UPI: ${business.upi_id}` : null}
          pillLabel="PAYMENT RECEIPT"
          pillBg={PDF_COLORS.emeraldBg}
          pillColor={PDF_COLORS.emeraldDark}
          docNumber={`#${receipt.number}`}
          dateText={formatPdfDate(receipt.receipt_date)}
          secondaryDateLabel={receipt.fy_label ? 'FY' : null}
          secondaryDateText={receipt.fy_label || null}
          logoAsset={businessLogo}
        />

        <InfoCard
          leftLabel="Received From"
          leftValue={customer?.name || 'Direct / Walk-in Customer'}
          leftSub={customer?.mobile ? `Mobile: ${customer.mobile}` : null}
          rightLabel="Payment Mode & Details"
          rightBadge={receipt.mode === 'BANK' ? 'Bank Transfer' : receipt.mode}
          rightValue={receipt.bank_name ? `(${receipt.bank_name})` : null}
          rightSub={receipt.reference ? `Ref: ${receipt.reference}` : null}
        />

        {allItems.length > 0 && <DataTable columns={itemCols} rows={allItems} />}

        {/* Allocations & Ledger Accounting Split */}
        <View
          style={{
            flexDirection: 'row',
            alignItems: 'flex-start',
            gap: 9,
            marginBottom: 7.5,
          }}
          wrap={false}
        >
          <View style={{ flex: 1 }}>
            <Text
              style={{
                fontSize: PDF_TYPE.micro,
                fontWeight: 700,
                color: PDF_COLORS.inkSecondary,
                textTransform: 'uppercase',
                letterSpacing: 0.4,
                marginBottom: 3,
                lineHeight: 1.2,
              }}
            >
              Purpose &amp; Bill Allocation
            </Text>

            {receipt.kind === 'INVOICE_PAYMENT' && allocations.length > 0 ? (
              <DataTable columns={allocCols} rows={allocations} compact />
            ) : (
              <View
                style={{
                  backgroundColor: PDF_COLORS.cardSoft,
                  borderWidth: 0.75,
                  borderColor: PDF_COLORS.ruleStrong,
                  borderRadius: PDF_RADII.md,
                  padding: 7.5,
                }}
              >
                <Text
                  style={{
                    fontSize: 6,
                    fontWeight: 700,
                    color: PDF_COLORS.inkSecondary,
                    textTransform: 'uppercase',
                    lineHeight: 1.2,
                  }}
                >
                  Category
                </Text>
                <Text
                  style={{
                    fontSize: PDF_TYPE.xs,
                    fontWeight: 700,
                    color: PDF_COLORS.inkBody,
                    marginTop: 2,
                    lineHeight: 1.25,
                  }}
                >
                  {receipt.income_category || 'Other Business Income'}
                </Text>
                {receipt.notes ? (
                  <Text
                    style={{
                      fontSize: PDF_TYPE.label,
                      color: PDF_COLORS.inkSecondary,
                      marginTop: 3,
                      lineHeight: 1.3,
                    }}
                  >
                    {receipt.notes}
                  </Text>
                ) : null}
              </View>
            )}
          </View>

          <View style={{ flex: 1 }}>
            <TotalsBox lines={summaryLines} />
          </View>
        </View>

        {receipt.notes && receipt.kind === 'INVOICE_PAYMENT' && (
          <View
            style={{
              marginBottom: 7.5,
              padding: 6,
              backgroundColor: PDF_COLORS.amberBg,
              borderWidth: 0.5,
              borderColor: PDF_COLORS.amberBorder,
              borderRadius: PDF_RADII.sm,
            }}
            wrap={false}
          >
            <Text style={{ fontSize: PDF_TYPE.label, color: PDF_COLORS.amberText, lineHeight: 1.3 }}>
              <Text style={{ fontWeight: 700 }}>Remarks: </Text>
              {receipt.notes}
            </Text>
          </View>
        )}

        {/* Signatures & Receipt Footer */}
        <View
          style={{
            borderTopWidth: 0.75,
            borderTopColor: PDF_COLORS.ruleStrong,
            paddingTop: 7.5,
            marginBottom: 4,
            flexDirection: 'row',
            justifyContent: 'space-between',
            alignItems: 'flex-end',
          }}
          wrap={false}
        >
          <View style={{ flex: 1 }}>
            <Text style={{ fontSize: PDF_TYPE.label, fontWeight: 600, color: PDF_COLORS.inkSecondary, lineHeight: 1.3 }}>
              {business?.receipt_footer || 'Thank you for your payment!'}
            </Text>
            <Text style={{ fontSize: PDF_TYPE.label, color: PDF_COLORS.inkMuted, marginTop: 1.5, lineHeight: 1.25 }}>
              Computer generated official receipt.
            </Text>
          </View>

          <View style={{ width: 72, alignItems: 'center' }}>
            <View
              style={{
                width: 72,
                borderBottomWidth: 0.75,
                borderBottomColor: PDF_COLORS.ruleStrong,
                marginBottom: 2,
                height: 12,
              }}
            />
            <Text style={{ fontSize: PDF_TYPE.micro, fontWeight: 700, color: PDF_COLORS.inkSecondary, lineHeight: 1.2 }}>
              Authorized Signatory
            </Text>
            <Text style={{ fontSize: 6, color: PDF_COLORS.inkMuted, lineHeight: 1.2 }}>
              {business?.name || 'SIMPLIFY'}
            </Text>
          </View>
        </View>

        <DocFooter logoAsset={simplifyLogo} showPageNumbers={allItems.length > 8} />
      </DocPage>
    </Document>
  );
};

