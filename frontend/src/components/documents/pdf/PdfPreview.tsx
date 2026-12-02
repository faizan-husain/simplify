import React, { useEffect, useRef, useState } from 'react';
import { ZoomIn, ZoomOut, RefreshCw } from 'lucide-react';

export interface PdfPreviewProps {
  blob: Blob | null;
  loading?: boolean;
  error?: string | null;
  onRetry?: () => void;
  className?: string;
}

/**
 * In-app vector-sharp PDF preview rendered directly from the generated PDF Blob via pdfjs-dist.
 * Guarantees Preview === Save === Share === Print (zero <iframe>/<embed> mobile bugs).
 */
export const PdfPreview: React.FC<PdfPreviewProps> = ({
  blob,
  loading = false,
  error = null,
  onRetry,
  className = '',
}) => {
  const containerRef = useRef<HTMLDivElement>(null);
  const [pageCount, setPageCount] = useState(0);
  const [rendering, setRendering] = useState(false);
  const [renderError, setRenderError] = useState<string | null>(null);
  const [zoom, setZoom] = useState(1);
  const [containerWidth, setContainerWidth] = useState(520);

  useEffect(() => {
    const el = containerRef.current;
    if (!el || typeof ResizeObserver === 'undefined') return;
    const ro = new ResizeObserver((entries) => {
      const w = entries[0]?.contentRect?.width;
      if (w && w > 120) {
        setContainerWidth(Math.floor(w - 24));
      }
    });
    ro.observe(el);
    return () => ro.disconnect();
  }, []);

  useEffect(() => {
    if (!blob || !containerRef.current) return;
    let cancelled = false;
    let loadingTask: any = null;
    let pdfDoc: any = null;

    const renderPages = async () => {
      setRendering(true);
      setRenderError(null);
      try {
        const pdfjs = await import('pdfjs-dist');
        pdfjs.GlobalWorkerOptions.workerSrc = new URL(
          'pdfjs-dist/build/pdf.worker.min.mjs',
          import.meta.url
        ).toString();

        const bytes = new Uint8Array(await blob.arrayBuffer());
        if (cancelled) return;

        loadingTask = pdfjs.getDocument({ data: bytes });
        pdfDoc = await loadingTask.promise;
        if (cancelled) return;

        setPageCount(pdfDoc.numPages);
        const host = containerRef.current;
        if (!host) return;
        const canvasStack = host.querySelector('[data-pdf-pages]') as HTMLDivElement | null;
        if (!canvasStack) return;

        canvasStack.innerHTML = '';
        const dpr = Math.min(2.5, Math.max(1, window.devicePixelRatio || 1));

        for (let p = 1; p <= pdfDoc.numPages; p++) {
          if (cancelled) break;
          const page = await pdfDoc.getPage(p);
          const unscaledVp = page.getViewport({ scale: 1 });
          const fitScale = Math.max(0.5, (containerWidth / unscaledVp.width) * zoom);
          const vp = page.getViewport({ scale: fitScale * dpr });

          const pageWrap = document.createElement('div');
          pageWrap.className =
            'bg-white rounded-xl shadow-[0_4px_24px_rgba(0,0,0,0.08),0_1px_4px_rgba(0,0,0,0.04)] overflow-hidden mx-auto';
          pageWrap.style.width = `${Math.round(unscaledVp.width * fitScale)}px`;

          const canvas = document.createElement('canvas');
          canvas.width = Math.round(vp.width);
          canvas.height = Math.round(vp.height);
          canvas.style.width = `${Math.round(unscaledVp.width * fitScale)}px`;
          canvas.style.height = `${Math.round(unscaledVp.height * fitScale)}px`;
          canvas.style.display = 'block';

          const ctx = canvas.getContext('2d');
          if (ctx) {
            ctx.fillStyle = '#FFFFFF';
            ctx.fillRect(0, 0, canvas.width, canvas.height);
            await page.render({ canvasContext: ctx, viewport: vp, canvas } as any).promise;
          }

          pageWrap.appendChild(canvas);
          canvasStack.appendChild(pageWrap);
        }
      } catch (err: any) {
        if (!cancelled) {
          setRenderError(err?.message || 'Failed to render PDF preview');
        }
      } finally {
        if (!cancelled) setRendering(false);
        try {
          await pdfDoc?.cleanup?.();
          await loadingTask?.destroy?.();
        } catch {
          // ignore cleanup errors
        }
      }
    };

    void renderPages();

    return () => {
      cancelled = true;
      try {
        pdfDoc?.cleanup?.();
        loadingTask?.destroy?.();
      } catch {
        // ignore
      }
    };
  }, [blob, zoom, containerWidth]);

  if (error || renderError) {
    return (
      <div className={`flex flex-col items-center justify-center p-8 text-center bg-slate-50 rounded-xl ${className}`}>
        <p className="text-xs font-medium text-rose-600 mb-3">{error || renderError}</p>
        {onRetry && (
          <button
            type="button"
            onClick={onRetry}
            className="inline-flex items-center gap-1.5 px-3 py-1.5 rounded-lg bg-slate-900 text-white text-xs font-semibold cursor-pointer"
          >
            <RefreshCw className="w-3.5 h-3.5" />
            Retry
          </button>
        )}
      </div>
    );
  }

  return (
    <div ref={containerRef} className={`flex flex-col w-full ${className}`}>
      {/* Toolbar: Page Indicator & Zoom Controls */}
      <div className="flex items-center justify-between px-2 pb-2 text-[11px] text-slate-500">
        <span className="font-medium tabular-nums">
          {loading || rendering
            ? 'Rendering crisp PDF...'
            : pageCount > 0
            ? `${pageCount} ${pageCount === 1 ? 'page' : 'pages'}`
            : 'Preparing PDF'}
        </span>
        <div className="flex items-center gap-1">
          <button
            type="button"
            onClick={() => setZoom((z) => Math.max(0.7, Number((z - 0.15).toFixed(2))))}
            title="Zoom out"
            className="p-1 rounded-md hover:bg-slate-200/70 text-slate-600 cursor-pointer"
          >
            <ZoomOut className="w-3.5 h-3.5" />
          </button>
          <span className="w-10 text-center font-semibold text-slate-700 tabular-nums">
            {Math.round(zoom * 100)}%
          </span>
          <button
            type="button"
            onClick={() => setZoom((z) => Math.min(1.6, Number((z + 0.15).toFixed(2))))}
            title="Zoom in"
            className="p-1 rounded-md hover:bg-slate-200/70 text-slate-600 cursor-pointer"
          >
            <ZoomIn className="w-3.5 h-3.5" />
          </button>
        </div>
      </div>

      {/* Rendered PDF Canvas Stack */}
      <div className="relative flex-1 min-h-[260px]">
        {(loading || (rendering && pageCount === 0)) && (
          <div className="flex items-center justify-center py-16 text-xs font-medium text-slate-500">
            Generating vector PDF preview...
          </div>
        )}
        <div data-pdf-pages className="space-y-4 pb-2" />
      </div>
    </div>
  );
};

