import React from 'react';
import { Page, View, Text, Image, Svg, Path, StyleSheet } from '@react-pdf/renderer';
import { PDF_COLORS, PDF_PAGES, PDF_RADII, PDF_TYPE } from '../tokens';
import { LoadedImageAsset } from '../assets';
import { qrPath } from '../qr';

const s = StyleSheet.create({
  pageA5: {
    fontFamily: PDF_TYPE.family,
    backgroundColor: PDF_COLORS.white,
    color: PDF_COLORS.inkBody,
    paddingTop: PDF_PAGES.A5.paddingTop,
    paddingRight: PDF_PAGES.A5.paddingRight,
    paddingBottom: PDF_PAGES.A5.paddingBottom,
    paddingLeft: PDF_PAGES.A5.paddingLeft,
    fontSize: PDF_TYPE.table,
    lineHeight: PDF_TYPE.lineHeight,
  },
  pageA4: {
    fontFamily: PDF_TYPE.family,
    backgroundColor: PDF_COLORS.white,
    color: PDF_COLORS.inkHeading,
    paddingTop: PDF_PAGES.A4.paddingTop,
    paddingRight: PDF_PAGES.A4.paddingRight,
    paddingBottom: 34, // room for fixed footer on multi-page A4
    paddingLeft: PDF_PAGES.A4.paddingLeft,
    fontSize: PDF_TYPE.table,
    lineHeight: PDF_TYPE.lineHeight,
  },
  // Header
  headerRow: {
    flexDirection: 'row',
    justifyContent: 'space-between',
    alignItems: 'flex-start',
    paddingBottom: 7.5,
    marginBottom: 8,
    borderBottomWidth: 0.75,
    borderBottomColor: PDF_COLORS.ruleStrong,
    gap: 8,
  },
  headerLeft: {
    flex: 1,
    paddingRight: 4,
  },
  headerRight: {
    alignItems: 'flex-end',
    flexShrink: 0,
  },
  bizName: {
    fontSize: PDF_TYPE.base,
    fontWeight: 700,
    color: PDF_COLORS.inkBody,
    lineHeight: 1.25,
  },
  tagline: {
    fontSize: PDF_TYPE.sub,
    fontWeight: 500,
    color: PDF_COLORS.inkMuted,
    marginTop: 1.5,
    lineHeight: 1.25,
  },
  addressText: {
    fontSize: PDF_TYPE.sub,
    fontWeight: 400,
    color: PDF_COLORS.inkMuted,
    marginTop: 1.5,
    lineHeight: 1.25,
  },
  metaLine: {
    fontSize: PDF_TYPE.meta,
    fontWeight: 400,
    color: PDF_COLORS.inkMuted,
    marginTop: 1.5,
    lineHeight: 1.25,
  },
  // Fixed-height centered pill (fixes off-centre html2canvas pill defect)
  statusPill: {
    height: 15,
    paddingHorizontal: 8,
    borderRadius: PDF_RADII.pill,
    justifyContent: 'center',
    alignItems: 'center',
    marginBottom: 3,
  },
  statusPillText: {
    fontSize: 6.75,
    fontWeight: 700,
    textTransform: 'uppercase',
    letterSpacing: 0.5,
    lineHeight: 1.0,
  },
  docNumText: {
    fontSize: PDF_TYPE.xs,
    fontWeight: 700,
    color: PDF_COLORS.inkBody,
    lineHeight: 1.25,
  },
  dateLine: {
    fontSize: PDF_TYPE.meta,
    color: PDF_COLORS.inkMuted,
    marginTop: 1.5,
    lineHeight: 1.25,
  },
  dateBold: {
    fontWeight: 700,
    color: PDF_COLORS.inkBody,
  },
  // InfoCard (#EEF0F3 panel)
  infoCard: {
    backgroundColor: PDF_COLORS.panelFill,
    borderWidth: 0.75,
    borderColor: PDF_COLORS.ruleStrong,
    borderRadius: PDF_RADII.md,
    paddingVertical: 7,
    paddingHorizontal: 9,
    marginBottom: 8.5,
    flexDirection: 'row',
    alignItems: 'center',
    justifyContent: 'space-between',
    gap: 8,
  },
  infoLeft: {
    flex: 1,
  },
  infoRight: {
    alignItems: 'flex-end',
    flexShrink: 0,
  },
  microLabel: {
    fontSize: PDF_TYPE.micro,
    fontWeight: 700,
    color: PDF_COLORS.inkMuted,
    textTransform: 'uppercase',
    letterSpacing: 0.4,
    lineHeight: 1.2,
  },
  partyValue: {
    fontSize: PDF_TYPE.xs,
    fontWeight: 700,
    color: PDF_COLORS.inkBody,
    marginTop: 2,
    lineHeight: 1.25,
  },
  partySub: {
    fontSize: PDF_TYPE.meta,
    fontWeight: 500,
    color: PDF_COLORS.inkBody,
    marginTop: 2,
    lineHeight: 1.25,
  },
  // Table — outer wrapper avoids overflow:'hidden' + borderRadius PDFKit clipping artifact;
  // header, body rows, and footer draw their own flush borders + matching corner radii cleanly.
  tableWrap: {
    marginBottom: 8.5,
  },
  tableHead: {
    flexDirection: 'row',
    backgroundColor: PDF_COLORS.cardSoft,
    borderWidth: 0.75,
    borderColor: PDF_COLORS.ruleStrong,
    borderTopLeftRadius: PDF_RADII.md,
    borderTopRightRadius: PDF_RADII.md,
    alignItems: 'center',
  },
  tableThCell: {
    paddingVertical: 6,
    paddingHorizontal: 8,
    justifyContent: 'center',
  },
  tableThText: {
    fontSize: PDF_TYPE.label,
    fontWeight: 600,
    color: PDF_COLORS.inkSecondary,
    textTransform: 'uppercase',
    lineHeight: 1.2,
  },
  tableRow: {
    flexDirection: 'row',
    alignItems: 'center',
    backgroundColor: PDF_COLORS.white,
    borderLeftWidth: 0.75,
    borderLeftColor: PDF_COLORS.ruleStrong,
    borderRightWidth: 0.75,
    borderRightColor: PDF_COLORS.ruleStrong,
    borderBottomWidth: 0.5,
    borderBottomColor: PDF_COLORS.ruleSoft,
  },
  tableRowBeforeFoot: {
    borderBottomWidth: 0,
  },
  tableRowLast: {
    borderBottomWidth: 0.75,
    borderBottomColor: PDF_COLORS.ruleStrong,
    borderBottomLeftRadius: PDF_RADII.md,
    borderBottomRightRadius: PDF_RADII.md,
  },
  tableEmpty: {
    paddingVertical: 14,
    paddingHorizontal: 10,
    alignItems: 'center',
    backgroundColor: PDF_COLORS.white,
    borderLeftWidth: 0.75,
    borderLeftColor: PDF_COLORS.ruleStrong,
    borderRightWidth: 0.75,
    borderRightColor: PDF_COLORS.ruleStrong,
  },
  tableTdCell: {
    paddingVertical: 6,
    paddingHorizontal: 8,
    justifyContent: 'center',
  },
  tableTdText: {
    fontSize: PDF_TYPE.table,
    color: PDF_COLORS.inkBody,
    lineHeight: 1.3,
  },
  tableFoot: {
    flexDirection: 'row',
    backgroundColor: PDF_COLORS.cardSoft,
    borderWidth: 0.75,
    borderColor: PDF_COLORS.ruleStrong,
    borderBottomLeftRadius: PDF_RADII.md,
    borderBottomRightRadius: PDF_RADII.md,
    alignItems: 'center',
  },
  // Totals & QR
  totalsCard: {
    backgroundColor: PDF_COLORS.cardSoft,
    borderWidth: 0.75,
    borderColor: PDF_COLORS.ruleStrong,
    borderRadius: PDF_RADII.md,
    paddingVertical: 7.5,
    paddingHorizontal: 9,
  },
  totalsRow: {
    flexDirection: 'row',
    justifyContent: 'space-between',
    alignItems: 'center',
    paddingVertical: 2.2,
  },
  totalsDivider: {
    borderTopWidth: 0.75,
    borderTopColor: PDF_COLORS.ruleStrong,
    marginTop: 3.5,
    paddingTop: 4.5,
  },
  qrBox: {
    backgroundColor: PDF_COLORS.white,
    borderWidth: 0.75,
    borderColor: PDF_COLORS.ruleStrong,
    borderRadius: PDF_RADII.md,
    padding: 6.5,
    flexDirection: 'row',
    alignItems: 'center',
    gap: 7,
  },
  // Notes & Footer
  notesBox: {
    borderTopWidth: 0.75,
    borderTopColor: PDF_COLORS.ruleStrong,
    paddingTop: 7,
    paddingBottom: 3,
    alignItems: 'center',
  },
  footerRow: {
    borderTopWidth: 0.75,
    borderTopColor: PDF_COLORS.ruleStrong,
    marginTop: 8,
    paddingTop: 7.5,
    paddingBottom: 2,
    flexDirection: 'row',
    alignItems: 'center',
    justifyContent: 'space-between',
  },
  footerFixedA4: {
    position: 'absolute',
    left: PDF_PAGES.A4.paddingLeft,
    right: PDF_PAGES.A4.paddingRight,
    bottom: 14,
    height: 22,
    borderTopWidth: 0.75,
    borderTopColor: PDF_COLORS.ruleSoft,
    paddingTop: 6,
    flexDirection: 'row',
    alignItems: 'center',
    justifyContent: 'space-between',
  },
  footerLeft: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: 4,
  },
  footerText: {
    fontSize: PDF_TYPE.label,
    color: PDF_COLORS.inkMuted,
    lineHeight: 1.2,
  },
  footerRightText: {
    fontSize: PDF_TYPE.micro,
    fontWeight: 500,
    color: PDF_COLORS.inkMuted,
    lineHeight: 1.2,
  },
});

export interface DocPageProps {
  format?: 'A5' | 'A4';
  children: React.ReactNode;
}

export const DocPage: React.FC<DocPageProps> = ({ format = 'A5', children }) => (
  <Page size={format} style={format === 'A5' ? s.pageA5 : s.pageA4} wrap>
    {children}
  </Page>
);

export const StatusPill: React.FC<{
  label: string;
  bg?: string;
  color?: string;
}> = ({ label, bg = PDF_COLORS.tealBg, color = PDF_COLORS.tealText }) => (
  <View style={[s.statusPill, { backgroundColor: bg }]}>
    <Text style={[s.statusPillText, { color }]}>{label}</Text>
  </View>
);

export const DocHeader: React.FC<{
  businessName: string;
  tagline?: string | null;
  address?: string | null;
  mobile?: string | null;
  email?: string | null;
  extraMeta?: string | null;
  pillLabel: string;
  pillBg?: string;
  pillColor?: string;
  docNumber: string;
  dateText: string;
  secondaryDateLabel?: string | null;
  secondaryDateText?: string | null;
  logoAsset?: LoadedImageAsset | null;
}> = ({
  businessName,
  tagline,
  address,
  mobile,
  email,
  extraMeta,
  pillLabel,
  pillBg,
  pillColor,
  docNumber,
  dateText,
  secondaryDateLabel,
  secondaryDateText,
  logoAsset,
}) => {
  const contactParts = [
    mobile ? `Phone: ${mobile}` : null,
    email ? `• ${email}` : null,
  ].filter(Boolean);

  return (
    <View style={s.headerRow} wrap={false}>
      <View style={s.headerLeft}>
        <View style={{ flexDirection: 'row', alignItems: 'center', gap: 6 }}>
          {logoAsset?.dataUri && (
            <Image
              src={logoAsset.dataUri}
              style={{
                height: 22,
                width: Math.max(18, Math.round((logoAsset.width / Math.max(1, logoAsset.height)) * 22)),
                objectFit: 'contain',
              }}
            />
          )}
          <Text style={s.bizName}>{businessName}</Text>
        </View>
        {tagline ? <Text style={s.tagline}>{tagline}</Text> : null}
        {address ? <Text style={s.addressText}>{address}</Text> : null}
        {contactParts.length > 0 ? (
          <Text style={s.metaLine}>{contactParts.join('  ')}</Text>
        ) : null}
        {extraMeta ? (
          <Text style={[s.metaLine, { marginTop: 1.5 }]}>• {extraMeta}</Text>
        ) : null}
      </View>

      <View style={s.headerRight}>
        <StatusPill label={pillLabel} bg={pillBg} color={pillColor} />
        <Text style={s.docNumText}>{docNumber}</Text>
        <Text style={s.dateLine}>
          Date: <Text style={s.dateBold}>{dateText}</Text>
        </Text>
        {secondaryDateText ? (
          <Text style={s.dateLine}>
            {secondaryDateLabel ? `${secondaryDateLabel}: ` : ''}
            <Text style={s.dateBold}>{secondaryDateText}</Text>
          </Text>
        ) : null}
      </View>
    </View>
  );
};

export const InfoCard: React.FC<{
  leftLabel: string;
  leftValue: string;
  leftSub?: string | null;
  rightLabel?: string | null;
  rightValue?: string | null;
  rightSub?: string | null;
  rightBadge?: string | null;
}> = ({ leftLabel, leftValue, leftSub, rightLabel, rightValue, rightSub, rightBadge }) => (
  <View style={s.infoCard} wrap={false}>
    <View style={s.infoLeft}>
      <Text style={s.microLabel}>{leftLabel}</Text>
      <Text style={s.partyValue}>{leftValue}</Text>
      {leftSub ? <Text style={s.metaLine}>{leftSub}</Text> : null}
    </View>

    {(rightValue || rightBadge || rightSub) && (
      <View style={s.infoRight}>
        {rightLabel ? <Text style={s.microLabel}>{rightLabel}</Text> : null}
        {rightBadge ? (
          <View
            style={{
              flexDirection: 'row',
              alignItems: 'center',
              gap: 4,
              marginTop: 2,
            }}
          >
            <View
              style={{
                backgroundColor: PDF_COLORS.white,
                borderWidth: 0.5,
                borderColor: PDF_COLORS.ruleStrong,
                borderRadius: 3,
                paddingHorizontal: 4,
                height: 13,
                justifyContent: 'center',
                alignItems: 'center',
              }}
            >
              <Text style={{ fontSize: 6.75, fontWeight: 600, color: PDF_COLORS.inkBody, lineHeight: 1 }}>
                {rightBadge}
              </Text>
            </View>
            {rightValue ? <Text style={[s.metaLine, { marginTop: 0 }]}>{rightValue}</Text> : null}
          </View>
        ) : rightValue ? (
          <Text style={s.partySub}>{rightValue}</Text>
        ) : null}
        {rightSub ? <Text style={s.metaLine}>{rightSub}</Text> : null}
      </View>
    )}
  </View>
);

export interface TableColumn<T = any> {
  key: string;
  header: string;
  width?: string | number;
  flex?: number;
  align?: 'left' | 'center' | 'right';
  bold?: boolean;
  color?: (row: T) => string | undefined;
  subText?: (row: T) => string | null | undefined;
  subTextColor?: (row: T) => string | undefined;
  renderSub?: (row: T) => React.ReactNode;
  renderCell?: (row: T, meta: { fontSize: number }) => React.ReactNode;
  badgeText?: (row: T) => string | null | undefined;
  format?: (row: T, index: number) => string;
}

export function DataTable<T = any>({
  columns,
  rows,
  compact = false,
  footerRow,
  emptyText = 'No records available.',
}: {
  columns: TableColumn<T>[];
  rows: T[];
  compact?: boolean;
  footerRow?: Record<string, string>;
  emptyText?: string;
}) {
  const padV = compact ? 3.5 : 6.5;
  const padH = compact ? 5.5 : 8;
  const fontSize = compact ? 7.125 : PDF_TYPE.table;

  const colStyle = (col: TableColumn<T>) =>
    col.width !== undefined ? { width: col.width } : { flex: col.flex ?? 1 };

  const textAlignStyle = (align?: 'left' | 'center' | 'right') => ({
    textAlign: align || 'left',
  });

  return (
    <View style={s.tableWrap}>
      <View style={s.tableHead} fixed>
        {columns.map((col, ci) => (
          <View
            key={col.key}
            style={[
              s.tableThCell,
              colStyle(col),
              {
                paddingVertical: padV,
                paddingHorizontal:
                  ci === 0 || ci === columns.length - 1 ? padH : Math.max(3, padH - 2),
              },
            ]}
          >
            <Text style={[s.tableThText, textAlignStyle(col.align)]}>{col.header}</Text>
          </View>
        ))}
      </View>

      {rows.length === 0 ? (
        <View style={[s.tableEmpty, !footerRow ? s.tableRowLast : {}]}>
          <Text style={{ fontSize: PDF_TYPE.meta, color: PDF_COLORS.inkLight }}>{emptyText}</Text>
        </View>
      ) : (
        rows.map((row, idx) => {
          const isLastRow = idx === rows.length - 1;
          return (
            <View
              key={idx}
              style={[
                s.tableRow,
                isLastRow && footerRow ? s.tableRowBeforeFoot : {},
                isLastRow && !footerRow ? s.tableRowLast : {},
              ]}
              wrap={false}
            >
              {columns.map((col, ci) => {
                const customCell = col.renderCell ? col.renderCell(row, { fontSize }) : null;
                const rawVal = col.format ? col.format(row, idx) : String((row as any)?.[col.key] ?? '');
                const customSub = !customCell && col.renderSub ? col.renderSub(row) : null;
                const sub = !customCell && !customSub && col.subText ? col.subText(row) : null;
                const subColor = col.subTextColor ? col.subTextColor(row) : undefined;
                const badge = col.badgeText ? col.badgeText(row) : null;
                const customColor = col.color ? col.color(row) : undefined;
                return (
                  <View
                    key={col.key}
                    style={[
                      s.tableTdCell,
                      colStyle(col),
                      {
                        paddingVertical: padV,
                        paddingHorizontal:
                          ci === 0 || ci === columns.length - 1 ? padH : Math.max(3, padH - 2),
                      },
                    ]}
                  >
                    {customCell ? (
                      customCell
                    ) : (
                      <Text
                        style={[
                          s.tableTdText,
                          textAlignStyle(col.align),
                          {
                            fontSize,
                            fontWeight: col.bold ? 600 : 400,
                            color: customColor || PDF_COLORS.inkBody,
                          },
                        ]}
                      >
                        {rawVal}
                      </Text>
                    )}
                    {customSub}
                    {sub ? (
                      <Text
                        style={[
                          textAlignStyle(col.align),
                          {
                            fontSize: 6.75,
                            color: subColor || PDF_COLORS.inkMuted,
                            marginTop: 1.5,
                            lineHeight: 1.25,
                          },
                        ]}
                      >
                        {sub}
                      </Text>
                    ) : null}
                    {badge ? (
                      <View
                        style={{
                          alignSelf: 'flex-start',
                          backgroundColor: PDF_COLORS.badgeBg,
                          borderRadius: 2.5,
                          paddingHorizontal: 3.5,
                          height: 11,
                          justifyContent: 'center',
                          marginTop: 2,
                        }}
                      >
                        <Text style={{ fontSize: 6, fontWeight: 600, color: PDF_COLORS.inkSecondary, lineHeight: 1 }}>
                          {badge}
                        </Text>
                      </View>
                    ) : null}
                  </View>
                );
              })}
            </View>
          );
        })
      )}

      {footerRow && (
        <View style={s.tableFoot} wrap={false}>
          {columns.map((col, ci) => (
            <View
              key={col.key}
              style={[
                s.tableTdCell,
                colStyle(col),
                {
                  paddingVertical: padV,
                  paddingHorizontal:
                    ci === 0 || ci === columns.length - 1 ? padH : Math.max(3, padH - 2),
                },
              ]}
            >
              <Text
                style={[
                  textAlignStyle(col.align),
                  {
                    fontSize: compact ? 7.125 : PDF_TYPE.table,
                    fontWeight: 700,
                    color: PDF_COLORS.inkHeading,
                    lineHeight: 1.25,
                  },
                ]}
              >
                {footerRow[col.key] ?? ''}
              </Text>
            </View>
          ))}
        </View>
      )}
    </View>
  );
}

export interface TotalsLine {
  label: string;
  value: string;
  bold?: boolean;
  dividerTop?: boolean;
  color?: string;
  fontSize?: number;
}

export const TotalsBox: React.FC<{ lines: TotalsLine[] }> = ({ lines }) => (
  <View style={s.totalsCard} wrap={false}>
    {lines.map((line, i) => (
      <View key={i} style={[s.totalsRow, line.dividerTop ? s.totalsDivider : {}]}>
        <Text
          style={{
            fontSize: line.fontSize ?? (line.bold ? 8.25 : PDF_TYPE.table),
            fontWeight: line.bold ? 700 : 400,
            color: line.bold ? PDF_COLORS.inkHeading : PDF_COLORS.inkSecondary,
            lineHeight: 1.25,
          }}
        >
          {line.label}
        </Text>
        <Text
          style={{
            fontSize: line.fontSize ?? (line.bold ? 8.25 : PDF_TYPE.table),
            fontWeight: line.bold ? 700 : 500,
            color: line.color || PDF_COLORS.inkHeading,
            lineHeight: 1.25,
          }}
        >
          {line.value}
        </Text>
      </View>
    ))}
  </View>
);

export const QrBlock: React.FC<{
  upiString: string;
  amountText: string;
  upiId: string;
}> = ({ upiString, amountText, upiId }) => {
  const { size, d } = qrPath(upiString);
  const upiFontSize = upiId.length > 30 ? 5.6 : 6.25;

  return (
    <View style={s.qrBox} wrap={false}>
      <Svg width={42} height={42} viewBox={`0 0 ${size} ${size}`}>
        <Path d={d} fill={PDF_COLORS.inkHeading} />
      </Svg>
      <View style={{ flex: 1 }}>
        <Text style={{ fontSize: 7.125, fontWeight: 700, color: PDF_COLORS.inkBody, lineHeight: 1.25 }}>
          Scan &amp; Pay UPI
        </Text>
        <Text
          style={{
            fontSize: 8.25,
            fontWeight: 700,
            color: PDF_COLORS.tealAccent,
            marginTop: 1.5,
            lineHeight: 1.2,
          }}
        >
          {amountText}
        </Text>
        <Text
          style={{
            fontSize: upiFontSize,
            fontWeight: 500,
            color: PDF_COLORS.inkSecondary,
            marginTop: 1.5,
            lineHeight: 1.2,
          }}
        >
          {upiId}
        </Text>
        <Text
          style={{
            fontSize: PDF_TYPE.tiny,
            color: PDF_COLORS.inkLight,
            marginTop: 1.5,
            lineHeight: 1.2,
          }}
        >
          GPay · PhonePe · Paytm · BHIM
        </Text>
      </View>
    </View>
  );
};

export const NotesBlock: React.FC<{
  notes?: string | null;
  footerText?: string | null;
}> = ({ notes, footerText }) => {
  if (!notes && !footerText) return null;
  return (
    <View style={s.notesBox} wrap={false}>
      {notes ? (
        <Text style={{ fontSize: PDF_TYPE.meta, color: PDF_COLORS.inkMuted, textAlign: 'center', lineHeight: 1.35 }}>
          <Text style={{ fontWeight: 700, color: PDF_COLORS.inkSecondary }}>Notes: </Text>
          {notes}
        </Text>
      ) : null}
      {footerText ? (
        <Text
          style={{
            fontSize: PDF_TYPE.label,
            color: PDF_COLORS.inkMuted,
            textAlign: 'center',
            marginTop: notes ? 2 : 0,
            lineHeight: 1.35,
          }}
        >
          {footerText}
        </Text>
      ) : null}
    </View>
  );
};

export const DocFooter: React.FC<{
  logoAsset?: LoadedImageAsset | null;
  fixed?: boolean;
  rightText?: string;
  showPageNumbers?: boolean;
}> = ({
  logoAsset,
  fixed = false,
  rightText = 'Business Management & Billing Software',
  showPageNumbers = false,
}) => {
  const logoH = 10.5;
  const logoW = logoAsset
    ? Math.round((logoAsset.width / Math.max(1, logoAsset.height)) * logoH)
    : 30;

  return (
    <View style={fixed ? s.footerFixedA4 : s.footerRow} fixed={fixed} wrap={fixed ? undefined : false}>
      <View style={s.footerLeft}>
        <Text style={s.footerText}>Powered by</Text>
        {logoAsset?.dataUri ? (
          <Image src={logoAsset.dataUri} style={{ height: logoH, width: logoW, objectFit: 'contain' }} />
        ) : (
          <Text style={[s.footerText, { fontWeight: 700, color: PDF_COLORS.inkHeading }]}>Simplify</Text>
        )}
      </View>
      {showPageNumbers ? (
        <Text
          style={s.footerRightText}
          render={({ pageNumber, totalPages }) =>
            `${rightText}  ·  Page ${pageNumber} of ${totalPages}`
          }
        />
      ) : (
        <Text style={s.footerRightText}>{rightText}</Text>
      )}
    </View>
  );
};
