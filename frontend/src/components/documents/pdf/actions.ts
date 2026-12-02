import { sharePdfViaNativeShare } from '../documentSharing';

export function sanitizePdfFilename(raw: string): string {
  return raw
    .trim()
    .replace(/[^a-zA-Z0-9._-]+/g, '-')
    .replace(/-+/g, '-')
    .replace(/^-|-$/g, '') || 'document.pdf';
}

export function buildPdfFilename(prefix: string, docNumber?: string | null, bizName?: string | null): string {
  const parts = [prefix, docNumber, bizName].filter(Boolean).map((p) => sanitizePdfFilename(String(p)));
  const base = parts.join('_').replace(/\.pdf$/i, '');
  return `${base || 'document'}.pdf`;
}

/**
 * Downloads the exact generated PDF Blob to disk.
 * On iOS Safari where <a download> on blob: URLs may be ignored, falls back to navigator.share or new tab.
 */
export async function savePdf(blob: Blob, filename: string): Promise<void> {
  const cleanName = filename.endsWith('.pdf') ? filename : `${filename}.pdf`;
  const isIos =
    typeof navigator !== 'undefined' &&
    /iPad|iPhone|iPod/.test(navigator.userAgent) &&
    !(window as any).MSStream;

  if (isIos && typeof navigator !== 'undefined' && typeof navigator.canShare === 'function') {
    const file = new File([blob], cleanName, { type: 'application/pdf' });
    if (navigator.canShare({ files: [file] })) {
      try {
        await navigator.share({ files: [file], title: cleanName });
        return;
      } catch (err: any) {
        if (err?.name === 'AbortError') return;
      }
    }
  }

  const url = URL.createObjectURL(blob);
  const a = document.createElement('a');
  a.href = url;
  a.download = cleanName;
  a.rel = 'noopener';
  document.body.appendChild(a);
  a.click();
  a.remove();
  setTimeout(() => URL.revokeObjectURL(url), 10000);
}

/**
 * Shares the exact same PDF Blob via Web Share API (Mobile Chrome / iOS Safari / PWA),
 * falling back cleanly on desktop to downloading the file + returning whether downloaded.
 */
export async function sharePdf(
  blob: Blob,
  filename: string,
  title?: string,
  text?: string
): Promise<{ method: 'native_share' | 'download'; cancelled?: boolean }> {
  const cleanName = filename.endsWith('.pdf') ? filename : `${filename}.pdf`;
  const nativeRes = await sharePdfViaNativeShare({
    pdfBlob: blob,
    filename: cleanName,
    title: title || cleanName,
    text: text || title || cleanName,
  });

  if (nativeRes.supported) {
    if (nativeRes.success || nativeRes.cancelled) {
      return { method: 'native_share', cancelled: Boolean(nativeRes.cancelled) };
    }
    if (nativeRes.error) {
      throw new Error(nativeRes.error);
    }
  }

  await savePdf(blob, cleanName);
  return { method: 'download' };
}

/**
 * Prints the exact same PDF Blob:
 * - Desktop: hidden same-origin Blob iframe + contentWindow.print()
 * - Mobile/iOS: opens the Blob URL in a new browser tab for native print/share
 */
export function printPdf(blob: Blob): void {
  const url = URL.createObjectURL(blob);
  const isMobile =
    typeof navigator !== 'undefined' &&
    /Android|iPhone|iPad|iPod|Mobile/i.test(navigator.userAgent);

  if (isMobile) {
    const win = window.open(url, '_blank');
    if (!win) {
      void savePdf(blob, 'document.pdf');
    }
    setTimeout(() => URL.revokeObjectURL(url), 60000);
    return;
  }

  const iframe = document.createElement('iframe');
  iframe.style.position = 'fixed';
  iframe.style.right = '0';
  iframe.style.bottom = '0';
  iframe.style.width = '0';
  iframe.style.height = '0';
  iframe.style.border = '0';
  iframe.style.opacity = '0';
  iframe.src = url;

  const cleanup = () => {
    setTimeout(() => {
      iframe.remove();
      URL.revokeObjectURL(url);
    }, 1000);
  };

  iframe.onload = () => {
    try {
      const cw = iframe.contentWindow;
      if (!cw) {
        cleanup();
        return;
      }
      cw.focus();
      cw.onafterprint = cleanup;
      cw.print();
      setTimeout(cleanup, 60000);
    } catch {
      cleanup();
    }
  };

  document.body.appendChild(iframe);
}

