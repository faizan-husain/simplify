import React from 'react';

let warmupPromise: Promise<void> | null = null;

/**
 * Warms up the client-side vector PDF engine & fonts during idle time so opening
 * Invoice, Receipt, Statement, and Report modals feels instantaneous.
 */
export function warmupPdfEngine(): Promise<void> {
  if (typeof window === 'undefined') return Promise.resolve();
  if (warmupPromise) return warmupPromise;

  warmupPromise = (async () => {
    try {
      const [{ registerPdfFonts }, { simplifyScriptLogo }] = await Promise.all([
        import('./fonts'),
        import('./assets'),
        import('@react-pdf/renderer'),
        import('pdfjs-dist'),
      ]);
      registerPdfFonts();
      await Promise.all([
        simplifyScriptLogo(),
        fetch('/fonts/Inter-Regular.ttf', { cache: 'force-cache' }).catch(() => null),
        fetch('/fonts/Inter-Medium.ttf', { cache: 'force-cache' }).catch(() => null),
        fetch('/fonts/Inter-SemiBold.ttf', { cache: 'force-cache' }).catch(() => null),
        fetch('/fonts/Inter-Bold.ttf', { cache: 'force-cache' }).catch(() => null),
      ]);
    } catch {
      warmupPromise = null;
    }
  })();

  return warmupPromise;
}

/**
 * Dynamically imports @react-pdf/renderer and renders a React-PDF <Document>
 * element into an exact deterministic client-side vector PDF Blob.
 * Never loaded in the initial main bundle.
 */
export async function renderPdf(element: React.ReactElement): Promise<Blob> {
  const { pdf } = await import('@react-pdf/renderer');
  const { registerPdfFonts } = await import('./fonts');
  registerPdfFonts();
  return await pdf(element).toBlob();
}
