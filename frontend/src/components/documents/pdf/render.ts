import React from 'react';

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

