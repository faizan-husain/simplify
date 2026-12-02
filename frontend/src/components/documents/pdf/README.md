# Client-Side Vector PDF Architecture (`@react-pdf/renderer` + `pdfjs-dist`)

SIMPLIFY generates every downloadable, shareable, previewable, and printable PDF 100% client-side in the user's browser — **with zero external backend services** and **offline PWA support**.

## Single Source of Truth Pipeline

```
data ──▶ <TemplatePdf /> (@react-pdf/renderer) ──▶ PDF Blob ─┬─ Preview (<PdfPreview /> via pdfjs-dist)
                                                             ├─ Save (savePdf)
                                                             ├─ Share (sharePdf via Web Share / WhatsApp)
                                                             └─ Print (printPdf via Blob iframe / mobile tab)
```

Because **Preview, Save, Share, and Print** all consume the exact same generated `Blob`, what the user sees in the modal preview is byte-for-byte identical to the saved or shared PDF on desktop Chrome/Edge/Firefox/Safari, Android Chrome, and iOS Safari.

- **Thermal 58 mm / 80 mm receipts** keep their native ESC/POS CSS `@page` HTML print path (`window.print()`).

## Directory Structure

- `fonts.ts` — Registers static Inter TTF fonts (`Inter-Regular/Medium/SemiBold/Bold.ttf` from `/public/fonts/`, supporting `₹` `U+20B9`) and disables hyphenation.
- `tokens.ts` — Point-space colors, page dimensions (`A5`, `A4`), typography (`1px = 0.75pt`), and INR/date formatters.
- `assets.ts` — Fetches & caches logo images (`/simplify-logo.png`, business logos) as base64 Data URIs with aspect ratios.
- `qr.ts` — Vector `<Svg><Path/></Svg>` UPI QR code path generator via `qrcode`.
- `primitives/` — Shared vector UI primitives (`DocPage`, `StatusPill`, `DocHeader`, `InfoCard`, `DataTable` with `fixed` repeating multi-page table headers, `TotalsBox`, `QrBlock`, `NotesBlock`, `DocFooter`).
- `templates/` — Document templates:
  - `InvoicePdf.tsx` (A5)
  - `ReceiptPdf.tsx` (A5)
  - `StatementPdf.tsx` (A4: Customer, Vendor, Bank Passbook, Cash Passbook, Contra Transfers, Staff Account, Staff FY Statement)
  - `ReportPdf.tsx` (A4: all 11 Reports tabs)
- `render.ts` — Lazy-loaded `renderPdf(element): Promise<Blob>` (`await import('@react-pdf/renderer')`).
- `actions.ts` — `savePdf`, `sharePdf`, `printPdf`, `buildPdfFilename`.
- `PdfPreview.tsx` — Lazy-loaded `pdfjs-dist` multi-page `<canvas>` viewer with ResizeObserver fit-width, DPR sharpness, and zoom controls.

## How to Add a New Document Template

1. Create `templates/MyDocPdf.tsx` importing layout primitives from `../primitives` and tokens from `../tokens`.
2. Set `<DocPage format="A4">` or `"A5"`. Always place `wrap={false}` on summary cards/signatures and `fixed` on repeating headers/footers.
3. At the call site, call `renderPdf(<MyDocPdf ... simplifyLogo={await simplifyScriptLogo()} />)` dynamically so `@react-pdf/renderer` never enters the main bundle.
4. Pass the returned `Blob` directly to `<PdfPreview blob={blob} />`, `savePdf()`, `sharePdf()`, and `printPdf()`.
5. Add a fixture in `/qa/pdf/fixtures/` and run `npm run qa:pdf` from the workspace root to verify dimensions, vector text, Inter font embedding, multi-page breaking, and visual diffs.

