import React from 'react';
import { Document, View, Text } from '@react-pdf/renderer';
import {
  DocPage,
  DocHeader,
  InfoCard,
  DataTable,
  TotalsBox,
  QrBlock,
  NotesBlock,
  DocFooter,
  TableColumn,
  TotalsLine,
} from '../primitives';
import { PDF_COLORS, PDF_TYPE, formatPdfDate, formatPdfINR } from '../tokens';
import { LoadedImageAsset } from '../assets';

export interface InvoicePdfProps {
  invoice: {
    number: string;
    invoice_date: string;
    due_date?: string | null;
    party_name: string;
    party_mobile?: string | null;
    subtotal: number;
    discount_type?: string | null;
    discount_amount?: number | null;
    total: number;
    paid_amount: number;
    notes?: string | null;
    invoice_items?: Array<{
      id?: string;
      description: string;
      quantity: number;
      rate: number;
      amount: number;
      applicant_name?: string | null;
    }>;
  };
  business?: {
    name: string;
    owner_name?: string | null;
    mobile?: string | null;
    email?: string | null;
    address?: string | null;
    upi_id?: string | null;
    footer_text?: string | null;
    receipt_header?: string | null;
    receipt_footer?: string | null;
  } | null;
  simplifyLogo?: LoadedImageAsset | null;
  businessLogo?: LoadedImageAsset | null;
}

export const InvoicePdf: React.FC<InvoicePdfProps> = ({
  invoice,
  business,
  simplifyLogo,
  businessLogo,
}) => {
  const balance = Math.max(0, Number(invoice.total || 0) - Number(invoice.paid_amount || 0));
  const upiQrString =
    business?.upi_id && balance > 0
      ? `upi://pay?pa=${encodeURIComponent(business.upi_id)}&pn=${encodeURIComponent(
          business.name
        )}&am=${balance.toFixed(2)}&cu=INR&tn=${encodeURIComponent(invoice.number)}`
      : null;

  const items = invoice.invoice_items || [];

  const columns: TableColumn<(typeof items)[number]>[] = [
    {
      key: 'description',
      header: 'Description',
      width: '50%',
      align: 'left',
      bold: true,
      format: (r) => r.description,
      subText: (r) => (r.applicant_name ? `Particular: ${r.applicant_name}` : null),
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

  const totalsLines: TotalsLine[] = [
    {
      label: 'Subtotal',
      value: formatPdfINR(invoice.subtotal),
    },
  ];

  if (invoice.discount_amount && Number(invoice.discount_amount) > 0) {
    totalsLines.push({
      label: `Discount (${invoice.discount_type || 'FLAT'})`,
      value: `-${formatPdfINR(invoice.discount_amount)}`,
      color: PDF_COLORS.dangerText,
    });
  }

  totalsLines.push({
    label: 'Total Amount',
    value: formatPdfINR(invoice.total),
    bold: true,
    dividerTop: true,
    fontSize: 8.25,
  });

  totalsLines.push({
    label: 'Paid Amount',
    value: formatPdfINR(invoice.paid_amount),
    color: PDF_COLORS.emeraldText,
  });

  totalsLines.push({
    label: 'Balance Due',
    value: formatPdfINR(balance),
    bold: true,
    dividerTop: true,
    fontSize: 8.25,
    color: balance > 0 ? PDF_COLORS.dangerText : PDF_COLORS.emeraldText,
  });

  return (
    <Document title={`Invoice #${invoice.number}`}>
      <DocPage format="A5">
        <DocHeader
          businessName={business?.name || 'SIMPLIFY'}
          tagline={business?.receipt_header}
          address={business?.address}
          mobile={business?.mobile}
          email={business?.email}
          pillLabel="INVOICE"
          pillBg={PDF_COLORS.tealBg}
          pillColor={PDF_COLORS.tealText}
          docNumber={`#${invoice.number}`}
          dateText={formatPdfDate(invoice.invoice_date)}
          secondaryDateLabel={invoice.due_date ? 'Due' : null}
          secondaryDateText={invoice.due_date ? formatPdfDate(invoice.due_date) : null}
          logoAsset={businessLogo}
        />

        <InfoCard
          leftLabel="Billed To"
          leftValue={invoice.party_name || 'Walk-in'}
          rightLabel={invoice.party_mobile ? 'Mobile' : null}
          rightValue={invoice.party_mobile || null}
        />

        <DataTable columns={columns} rows={items} />

        {/* Totals & UPI QR Code Split */}
        <View
          style={{
            flexDirection: 'row',
            alignItems: 'flex-start',
            gap: 9,
            marginBottom: 9,
          }}
          wrap={false}
        >
          <View style={{ flex: 1 }}>
            {upiQrString && business?.upi_id ? (
              <QrBlock
                upiString={upiQrString}
                amountText={formatPdfINR(balance)}
                upiId={business.upi_id}
              />
            ) : (
              <View style={{ padding: 7.5, justifyContent: 'center' }}>
                <Text
                  style={{
                    fontSize: PDF_TYPE.meta,
                    color: PDF_COLORS.inkLight,
                    lineHeight: 1.3,
                  }}
                >
                  {balance === 0
                    ? 'Paid in full — Thank you!'
                    : 'Verified computer generated invoice'}
                </Text>
              </View>
            )}
          </View>

          <View style={{ flex: 1 }}>
            <TotalsBox lines={totalsLines} />
          </View>
        </View>

        <NotesBlock notes={invoice.notes} footerText={business?.footer_text} />

        <DocFooter logoAsset={simplifyLogo} showPageNumbers={items.length > 10} />
      </DocPage>
    </Document>
  );
};

