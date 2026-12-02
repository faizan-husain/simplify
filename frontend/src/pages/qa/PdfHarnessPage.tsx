import React, { useState, useRef, useEffect } from 'react';
import { flushSync } from 'react-dom';
import { InvoiceDocument } from '../../components/documents/InvoiceDocument';
import { ReceiptDocument } from '../../components/documents/ReceiptDocument';
import { BankStatementPrintDocument } from '../../components/banks/BankStatementPrintDocument';
import {
  setPrintPageSize,
  generateDocumentPdfBlob,
  generateReportPdfBlob,
} from '../../components/documents/pdfExport';
import { formatINR } from '../../lib/money';
import { formatDate } from '../../lib/dates';

declare global {
  interface Window {
    __qaRenderReference?: (fixture: any) => Promise<void>;
    __qaExportLegacyHtml2Pdf?: (fixture: any) => Promise<string>;
    __qaExportReactPdf?: (fixture: any) => Promise<{ base64: string; ms: number }>;
    __qaRasterizePdf?: (
      base64: string,
      dpi?: number
    ) => Promise<{
      pageCount: number;
      pages: Array<{
        widthPt: number;
        heightPt: number;
        pngBase64: string;
        textItems: Array<{
          str: string;
          x: number;
          y: number;
          width: number;
          height: number;
          fontName: string;
        }>;
        fonts: string[];
        hasRasterImage: boolean;
      }>;
    }>;
  }
}

async function blobToBase64(blob: Blob): Promise<string> {
  const buf = await blob.arrayBuffer();
  const bytes = new Uint8Array(buf);
  let binary = '';
  const chunk = 0x8000;
  for (let i = 0; i < bytes.length; i += chunk) {
    binary += String.fromCharCode(...bytes.subarray(i, i + chunk));
  }
  return btoa(binary);
}

function normalizeFixture(raw: any) {
  if (!raw) return raw;
  const f = structuredClone(raw);
  if (f.kind === 'invoice' && f.invoice?.invoice_items_count && !f.invoice.invoice_items) {
    const count = Number(f.invoice.invoice_items_count);
    f.invoice.invoice_items = Array.from({ length: count }, (_, idx) => ({
      id: `item-${idx + 1}`,
      description: `Document Service Deliverable #${idx + 1}`,
      applicant_name: idx % 3 === 0 ? `Batch Ref ${idx + 101}` : undefined,
      quantity: 1,
      rate: 1000,
      amount: 1000,
    }));
  }
  if (f.kind === 'report' && f.generateRowsCount && f.data) {
    const count = Number(f.generateRowsCount);
    f.data.rows = Array.from({ length: count }, (_, idx) => ({
      id: `r-${idx + 1}`,
      number: `INV-${String(idx + 1).padStart(4, '0')}`,
      invoice_date: '2026-11-20',
      due_date: '2026-11-30',
      party_name: `Customer Account ${idx + 1}`,
      party_mobile: `98765${String(10000 + idx).slice(-5)}`,
      total: 1500,
      paid_amount: idx % 3 === 0 ? 0 : 1500,
      balance: idx % 3 === 0 ? 1500 : 0,
      status: 'ACTIVE',
      is_overdue: false,
    }));
  }
  return f;
}

const ReferenceStatementHtml: React.FC<{ fixture: any }> = ({ fixture }) => {
  const { subtype, business, party, periodLabel, summary } = fixture;

  if (subtype === 'bank_passbook' || subtype === 'cash_passbook' || subtype === 'bank_transfers') {
    const formatAccountDisplay = (_id?: string | null, fallback?: string | null) => fallback || 'Bank';
    const getEntryParticulars = (e: any) => {
      if (e.txn_type === 'OPENING_BALANCE') {
        return {
          title: 'Opening Balance',
          subtitle: e.entry_source === 'AUTO_FY_ROLLOVER' ? 'FY Rollover Carried Forward' : 'Manual Opening Entry',
        };
      }
      return {
        title: `${e.txn_type === 'RECEIPT' ? 'Receipt' : 'Expense'} · ${e.party_name || ''}`,
        subtitle: e.ref_no || e.description || e.mode || '',
      };
    };

    return (
      <BankStatementPrintDocument
        business={business}
        activeSubView={subtype === 'bank_transfers' ? 'TRANSFERS' : 'LEDGER'}
        periodLabel={periodLabel}
        isCashSelected={subtype === 'cash_passbook'}
        selectedBank={fixture.selectedBank || null}
        bankBal={fixture.closingBalance || 0}
        cashBal={fixture.closingBalance || 0}
        liquidFunds={fixture.closingBalance || 0}
        openingBalance={fixture.openingBalance || 0}
        closingBalance={fixture.closingBalance || 0}
        totalIn={fixture.totalIn || 0}
        totalOut={fixture.totalOut || 0}
        netFlow={fixture.netFlow || 0}
        entries={fixture.entries || []}
        transfers={fixture.transfers || []}
        formatAccountDisplay={formatAccountDisplay}
        getEntryParticulars={getEntryParticulars}
      />
    );
  }

  // Generic A4 Reference Wrapper for Customer Ledger, Vendor Ledger, Staff Account, Staff FY Earnings
  return (
    <div className="w-[194mm] p-2 bg-white text-slate-900 font-sans text-xs space-y-4">
      <div className="p-3.5 bg-[#EEF0F3] rounded-xl flex items-center justify-between gap-3">
        <div>
          <h3 className="font-bold text-sm text-slate-900 uppercase">{business?.name || 'SIMPLIFY'}</h3>
          <p className="text-[11px] text-slate-500 mt-0.5">
            {business?.address} {business?.mobile ? `· Phone: ${business.mobile}` : ''}
          </p>
        </div>
        <div className="text-right">
          <div className="flex items-center justify-end gap-2 mb-1">
            <img src="/simplify-logo.png" alt="Simplify" className="h-4 w-auto object-contain" />
            <span className="text-[10px] uppercase font-bold tracking-wider px-2 py-0.5 rounded-full bg-white text-slate-700">
              {subtype.replace(/_/g, ' ')}
            </span>
          </div>
          <div className="text-xs font-bold text-slate-900">{party?.name || fixture.staffInfo?.name}</div>
          <div className="text-[10.5px] text-slate-500">{periodLabel || `FY ${fixture.selectedFY}`}</div>
        </div>
      </div>

      {subtype === 'customer_ledger' && (
        <>
          <div className="grid grid-cols-4 gap-2.5">
            <div className="bg-white p-3 rounded-xl border border-slate-200"><div className="text-[10px] text-slate-500">Opening Balance</div><div className="text-sm font-bold mt-0.5">{formatINR(summary.opening_balance)}</div></div>
            <div className="bg-white p-3 rounded-xl border border-slate-200"><div className="text-[10px] text-slate-500">Period Billed</div><div className="text-sm font-bold mt-0.5">{formatINR(summary.period_billed)}</div></div>
            <div className="bg-white p-3 rounded-xl border border-slate-200"><div className="text-[10px] text-slate-500">Period Paid</div><div className="text-sm font-bold mt-0.5">{formatINR(summary.period_paid)}</div></div>
            <div className="bg-white p-3 rounded-xl border border-slate-200"><div className="text-[10px] text-slate-500">Balance Due</div><div className="text-sm font-bold text-rose-600 mt-0.5">{formatINR(summary.balance)}</div></div>
          </div>
          <table className="w-full text-left text-[10.5px] border border-slate-200 rounded-xl overflow-hidden">
            <thead className="bg-slate-50 text-slate-500 uppercase text-[9.5px] border-b border-slate-200">
              <tr>
                <th className="py-2 px-3">Date</th>
                <th className="py-2 px-3">Type</th>
                <th className="py-2 px-3">Ref / Details</th>
                <th className="py-2 px-3 text-right">Debit</th>
                <th className="py-2 px-3 text-right">Credit</th>
                <th className="py-2 px-3 text-right">Balance</th>
              </tr>
            </thead>
            <tbody className="divide-y divide-slate-100">
              {(fixture.entries || []).map((e: any, i: number) => (
                <tr key={i}>
                  <td className="py-2 px-3">{formatDate(e.entry_date)}</td>
                  <td className="py-2 px-3">{e.type}</td>
                  <td className="py-2 px-3">{e.ref} {e.details ? `(${e.details})` : ''}</td>
                  <td className="py-2 px-3 text-right">{e.debit > 0 ? formatINR(e.debit) : '—'}</td>
                  <td className="py-2 px-3 text-right">{e.credit > 0 ? formatINR(e.credit) : '—'}</td>
                  <td className="py-2 px-3 text-right font-semibold">{formatINR(e.running_balance)}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </>
      )}

      {subtype === 'vendor_ledger' && (
        <table className="w-full text-left text-[10.5px] border border-slate-200 rounded-xl overflow-hidden">
          <thead className="bg-slate-50 text-slate-500 uppercase text-[9.5px] border-b border-slate-200">
            <tr>
              <th className="py-2 px-3">Date</th>
              <th className="py-2 px-3">Description</th>
              <th className="py-2 px-3">Mode</th>
              <th className="py-2 px-3 text-right">Amount</th>
            </tr>
          </thead>
          <tbody className="divide-y divide-slate-100">
            {(fixture.payments || []).map((p: any, i: number) => (
              <tr key={i}>
                <td className="py-2 px-3">{formatDate(p.payment_date)}</td>
                <td className="py-2 px-3">{p.description}</td>
                <td className="py-2 px-3">{p.mode}</td>
                <td className="py-2 px-3 text-right font-semibold">{formatINR(p.amount)}</td>
              </tr>
            ))}
          </tbody>
        </table>
      )}

      {subtype === 'staff_account' && (
        <table className="w-full text-left text-[10.5px] border border-slate-200 rounded-xl overflow-hidden">
          <thead className="bg-slate-50 text-slate-500 uppercase text-[9.5px] border-b border-slate-200">
            <tr>
              <th className="py-2 px-3">Date</th>
              <th className="py-2 px-3">Job Type</th>
              <th className="py-2 px-3">Bill</th>
              <th className="py-2 px-3 text-right">Commission</th>
            </tr>
          </thead>
          <tbody className="divide-y divide-slate-100">
            {(fixture.entries || []).map((e: any, i: number) => (
              <tr key={i}>
                <td className="py-2 px-3">{formatDate(e.completed_at)}</td>
                <td className="py-2 px-3">{e.job_type_name}</td>
                <td className="py-2 px-3">#{e.invoice_number}</td>
                <td className="py-2 px-3 text-right font-semibold">{formatINR(e.commission_amount)}</td>
              </tr>
            ))}
          </tbody>
        </table>
      )}

      {subtype === 'staff_fy_earnings' && (
        <table className="w-full text-left text-[10.5px] border border-slate-200 rounded-xl overflow-hidden">
          <thead className="bg-slate-50 text-slate-500 uppercase text-[9.5px] border-b border-slate-200">
            <tr>
              <th className="py-2 px-3">Month</th>
              <th className="py-2 px-3 text-center">Jobs</th>
              <th className="py-2 px-3 text-right">Earned</th>
              <th className="py-2 px-3 text-right">Paid</th>
              <th className="py-2 px-3 text-right">Balance</th>
            </tr>
          </thead>
          <tbody className="divide-y divide-slate-100">
            {(fixture.monthlyRows || []).map((r: any, i: number) => (
              <tr key={i}>
                <td className="py-2 px-3">{r.month_label}</td>
                <td className="py-2 px-3 text-center">{r.jobs_count}</td>
                <td className="py-2 px-3 text-right">{formatINR(r.earned)}</td>
                <td className="py-2 px-3 text-right">{formatINR(r.paid)}</td>
                <td className="py-2 px-3 text-right font-semibold">{formatINR(r.balance)}</td>
              </tr>
            ))}
          </tbody>
        </table>
      )}

      <div className="pt-2.5 border-t border-slate-200 flex items-center justify-between text-[9.5px] text-slate-400">
        <div className="flex items-center gap-1.5">
          <span>Powered by</span>
          <img src="/simplify-logo.png" alt="Simplify" className="h-3.5 w-auto object-contain" />
          <span>Business Management &amp; Billing Software</span>
        </div>
        <div>Verified Business Records</div>
      </div>
    </div>
  );
};

const ReferenceReportHtml: React.FC<{ fixture: any }> = ({ fixture }) => {
  const { title, periodLabel, data } = fixture;
  const biz = data?.business || {};
  const rows: any[] = data?.rows || data?.monthly_trend || [];
  return (
    <div className="w-[194mm] p-2 bg-white text-slate-900 font-sans text-xs space-y-3">
      <div className="p-3.5 bg-[#EEF0F3] rounded-xl flex items-center justify-between">
        <div>
          <h1 className="text-sm font-bold text-slate-900 uppercase">{biz.name || 'SIMPLIFY'}</h1>
          {biz.mobile && <div className="text-[10.5px] text-slate-500">Phone: {biz.mobile}</div>}
        </div>
        <div className="text-right">
          <div className="text-xs font-bold text-slate-900">{title}</div>
          <div className="text-[10.5px] text-slate-500">{periodLabel}</div>
        </div>
      </div>
      <div className="text-[10px] text-slate-500">Records: {rows.length}</div>
      {rows.length > 0 && (
        <table className="w-full text-left text-[9.5px] border border-slate-200">
          <thead className="bg-slate-50 text-slate-500 uppercase border-b border-slate-200">
            <tr>
              <th className="py-1.5 px-2">#</th>
              <th className="py-1.5 px-2">Record</th>
              <th className="py-1.5 px-2 text-right">Amount</th>
            </tr>
          </thead>
          <tbody className="divide-y divide-slate-100">
            {rows.map((r: any, idx: number) => (
              <tr key={idx}>
                <td className="py-1.5 px-2">{idx + 1}</td>
                <td className="py-1.5 px-2">
                  {r.number || r.month || r.account_name || r.customer_name || r.vendor_name || r.job_type_name || r.staff_name || r.lender_name || r.category_name || r.description || r.party_name || `Row ${idx + 1}`}
                </td>
                <td className="py-1.5 px-2 text-right font-semibold">
                  {formatINR(r.total ?? r.amount ?? r.closing_balance ?? r.closing_due ?? r.total_paid ?? r.net_profit ?? r.profit ?? r.balance ?? r.outstanding ?? r.earned ?? 0)}
                </td>
              </tr>
            ))}
          </tbody>
        </table>
      )}
      <div className="pt-2 border-t border-slate-200 flex items-center justify-between text-[9.5px] text-slate-400">
        <div className="flex items-center gap-1.5">
          <span>Powered by</span>
          <img src="/simplify-logo.png" alt="Simplify" className="h-3.5 w-auto object-contain" />
        </div>
        <div>Business Management &amp; Billing Software</div>
      </div>
    </div>
  );
};

export const PdfHarnessPage: React.FC = () => {
  const [fixture, setFixture] = useState<any>(null);
  const docRef = useRef<HTMLDivElement>(null);

  useEffect(() => {
    window.__qaRenderReference = async (raw: any) => {
      const f = normalizeFixture(raw);
      const isA5 = f.kind === 'invoice' || f.kind === 'receipt';
      setPrintPageSize(isA5 ? 'a5' : 'a4', isA5 ? 0 : 8);
      flushSync(() => setFixture(f));
      await document.fonts.ready;
      const imgs = Array.from(document.querySelectorAll('img'));
      await Promise.all(
        imgs.map((img) =>
          img.complete
            ? Promise.resolve()
            : new Promise<void>((res) => {
                img.onload = () => res();
                img.onerror = () => res();
              })
        )
      );
      await new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r)));
    };

    window.__qaExportLegacyHtml2Pdf = async (raw: any) => {
      await window.__qaRenderReference!(raw);
      if (!docRef.current) throw new Error('Harness ref missing');
      const isA5 = raw.kind === 'invoice' || raw.kind === 'receipt';
      const blob = isA5
        ? await generateDocumentPdfBlob(docRef.current, `${raw.id}.pdf`)
        : await generateReportPdfBlob(docRef.current, `${raw.id}.pdf`);
      return await blobToBase64(blob);
    };

    window.__qaExportReactPdf = async (raw: any) => {
      const f = normalizeFixture(raw);
      const t0 = performance.now();
      const [{ renderPdf }, { simplifyScriptLogo }] = await Promise.all([
        import('../../components/documents/pdf/render'),
        import('../../components/documents/pdf/assets'),
      ]);
      const simplifyLogo = await simplifyScriptLogo();
      let element: React.ReactElement;

      if (f.kind === 'invoice') {
        const { InvoicePdf } = await import('../../components/documents/pdf/templates/InvoicePdf');
        element = (
          <InvoicePdf
            invoice={f.invoice}
            business={f.business}
            simplifyLogo={simplifyLogo}
          />
        );
      } else if (f.kind === 'receipt') {
        const { ReceiptPdf } = await import('../../components/documents/pdf/templates/ReceiptPdf');
        element = (
          <ReceiptPdf
            receipt={f.data.receipt}
            customer={f.data.customer}
            items={f.data.items}
            allocations={f.data.allocations}
            ledger_summary={f.data.ledger_summary}
            business={f.data.business}
            simplifyLogo={simplifyLogo}
          />
        );
      } else if (f.kind === 'statement') {
        const stmt = await import('../../components/documents/pdf/templates/StatementPdf');
        const { StatementPdf } = stmt;
        let props: any;
        if (f.subtype === 'customer_ledger') {
          props = stmt.buildCustomerLedgerStatementProps({
            business: f.business,
            customer: f.party,
            periodLabel: f.periodLabel,
            showOpening: Boolean(f.showOpening),
            summary: f.summary,
            entries: f.entries || [],
          });
        } else if (f.subtype === 'vendor_ledger') {
          props = stmt.buildVendorLedgerStatementProps({
            business: f.business,
            vendor: f.party,
            periodLabel: f.periodLabel,
            summary: f.summary,
            payments: f.payments || [],
          });
        } else if (
          f.subtype === 'bank_passbook' ||
          f.subtype === 'cash_passbook' ||
          f.subtype === 'bank_transfers'
        ) {
          props = stmt.buildBankStatementProps({
            business: f.business,
            activeSubView: f.subtype === 'bank_transfers' ? 'TRANSFERS' : 'LEDGER',
            periodLabel: f.periodLabel,
            isCashSelected: f.subtype === 'cash_passbook',
            selectedBank: f.selectedBank || null,
            openingBalance: f.openingBalance || 0,
            closingBalance: f.closingBalance || 0,
            totalIn: f.totalIn || 0,
            totalOut: f.totalOut || 0,
            netFlow: f.netFlow ?? (f.totalIn || 0) - (f.totalOut || 0),
            entries: f.entries || [],
            transfers: f.transfers || [],
            formatAccountDisplay: (_id, fallback) => fallback || 'Bank',
            getEntryParticulars: (e: any) =>
              e.txn_type === 'OPENING_BALANCE'
                ? {
                    title: 'Opening Balance',
                    subtitle:
                      e.entry_source === 'AUTO_FY_ROLLOVER'
                        ? 'FY Rollover Carried Forward'
                        : 'Manual Opening Entry',
                  }
                : {
                    title: `${e.txn_type === 'RECEIPT' ? 'Receipt' : 'Expense'} · ${e.party_name || ''}`,
                    subtitle: e.ref_no || e.description || e.mode || '',
                  },
          });
        } else if (f.subtype === 'staff_account') {
          props = stmt.buildStaffAccountStatementProps({
            business: f.business,
            staffInfo: f.staffInfo,
            periodLabel: f.periodLabel,
            totalDue: f.totalDue || 0,
            totalPaid: f.totalPaid || 0,
            balancePayable: f.balancePayable || 0,
            upcomingComm: f.upcomingComm || 0,
            isSalaried: Boolean(f.isSalaried),
            monthlySalary: f.monthlySalary || 0,
            entries: f.entries || [],
            payouts: f.payouts || [],
            salaryMonths: f.salaryMonths || [],
          });
        } else {
          props = stmt.buildStaffFyEarningsStatementProps({
            business: f.business,
            staffName: f.staffInfo?.name || 'Staff',
            staffMobile: f.staffInfo?.mobile || null,
            selectedFY: f.selectedFY || '2026-27',
            isSalaried: Boolean(f.isSalaried),
            compensationModel: f.isSalaried ? 'Monthly Salary' : 'Commission Based',
            summary: f.summary,
            monthlyRows: f.monthlyRows || [],
          });
        }
        element = <StatementPdf {...props} simplifyLogo={simplifyLogo} />;
      } else {
        const { ReportPdf } = await import('../../components/documents/pdf/templates/ReportPdf');
        element = (
          <ReportPdf
            reportType={f.reportType}
            reportTitle={f.title}
            periodLabel={f.periodLabel}
            reportData={f.data}
            ledgerSubTab={f.reportType === 'vendor_ledger' ? 'vendor' : 'customer'}
            simplifyLogo={simplifyLogo}
          />
        );
      }

      const blob = await renderPdf(element);
      const ms = performance.now() - t0;
      const base64 = await blobToBase64(blob);
      return { base64, ms };
    };

    window.__qaRasterizePdf = async (base64: string, dpi = 150) => {
      const pdfjs = await import('pdfjs-dist');
      pdfjs.GlobalWorkerOptions.workerSrc = new URL(
        'pdfjs-dist/build/pdf.worker.min.mjs',
        import.meta.url
      ).toString();

      const raw = atob(base64);
      const bytes = new Uint8Array(raw.length);
      for (let i = 0; i < raw.length; i++) bytes[i] = raw.charCodeAt(i);

      const loadingTask = pdfjs.getDocument({ data: bytes });
      const doc = await loadingTask.promise;
      const scale = dpi / 72;
      const pages = [];

      for (let p = 1; p <= doc.numPages; p++) {
        const page = await doc.getPage(p);
        const vp1 = page.getViewport({ scale: 1 });
        const vp = page.getViewport({ scale });

        const canvas = document.createElement('canvas');
        canvas.width = Math.round(vp.width);
        canvas.height = Math.round(vp.height);
        const ctx = canvas.getContext('2d')!;
        ctx.fillStyle = '#ffffff';
        ctx.fillRect(0, 0, canvas.width, canvas.height);

        await page.render({ canvasContext: ctx, viewport: vp, canvas } as any).promise;

        const textContent = await page.getTextContent();
        const fontSet = new Set<string>();
        const textItems = (textContent.items as any[])
          .filter((item) => typeof item.str === 'string' && item.str.length > 0)
          .map((item) => {
            if (item.fontName) fontSet.add(item.fontName);
            const tx = item.transform || [1, 0, 0, 1, 0, 0];
            // Convert PDF bottom-left coords to top-left points
            const x = Number(tx[4] || 0);
            const yTop = vp1.height - Number(tx[5] || 0) - Number(item.height || Math.abs(tx[3]) || 8);
            return {
              str: item.str,
              x,
              y: yTop,
              width: Number(item.width || 0),
              height: Number(item.height || Math.abs(tx[3]) || 8),
              fontName: String(item.fontName || ''),
            };
          });

        // Inspect operator list for large full-page raster images
        const ops = await page.getOperatorList();
        const OPS = (pdfjs as any).OPS || {};
        let hasLargeRaster = false;
        if (ops && Array.isArray(ops.fnArray)) {
          for (const fn of ops.fnArray) {
            if (fn === OPS.paintImageXObject || fn === OPS.paintInlineImageXObject) {
              // Small logos are allowed; full-page canvas screenshots would show here if rasterized
              // We verify size separately on textItems > 0 + low image count
            }
          }
        }
        if (textItems.length === 0 && ops.fnArray.includes(OPS.paintImageXObject)) {
          hasLargeRaster = true;
        }

        const pngDataUrl = canvas.toDataURL('image/png');
        const pngBase64 = pngDataUrl.split(',')[1] || '';

        pages.push({
          widthPt: Number(vp1.width.toFixed(2)),
          heightPt: Number(vp1.height.toFixed(2)),
          pngBase64,
          textItems,
          fonts: Array.from(fontSet),
          hasRasterImage: hasLargeRaster,
        });
      }

      await doc.cleanup?.();
      await loadingTask.destroy();
      return { pageCount: pages.length, pages };
    };
  }, []);

  if (!fixture) {
    return (
      <div id="qa-harness-ready" className="p-6 text-xs text-slate-500 bg-white min-h-screen">
        SIMPLIFY PDF QA Harness Ready
      </div>
    );
  }

  return (
    <div id="qa-harness-root" className="bg-white min-h-screen m-0 p-0">
      <div ref={docRef} id="qa-doc-node" className="bg-white">
        {fixture.kind === 'invoice' && (
          <InvoiceDocument
            invoice={fixture.invoice}
            business={fixture.business}
            format={fixture.format || 'a5'}
          />
        )}
        {fixture.kind === 'receipt' && (
          <ReceiptDocument
            receipt={fixture.data.receipt}
            customer={fixture.data.customer}
            items={fixture.data.items}
            allocations={fixture.data.allocations}
            ledger_summary={fixture.data.ledger_summary}
            business={fixture.data.business}
            format={fixture.format || 'a5'}
          />
        )}
        {fixture.kind === 'statement' && <ReferenceStatementHtml fixture={fixture} />}
        {fixture.kind === 'report' && <ReferenceReportHtml fixture={fixture} />}
      </div>
    </div>
  );
};
