import React, { useEffect, useLayoutEffect, useRef, useState } from 'react';
import { ZoomIn, ZoomOut, RefreshCw } from 'lucide-react';

export interface PdfPreviewProps {
  blob: Blob | null;
  loading?: boolean;
  error?: string | null;
  onRetry?: () => void;
  className?: string;
}

let cachedPdfjsPromise: Promise<any> | null = null;

async function getPdfjs() {
  if (!cachedPdfjsPromise) {
    cachedPdfjsPromise = import('pdfjs-dist').then((pdfjs) => {
      pdfjs.GlobalWorkerOptions.workerSrc = new URL(
        'pdfjs-dist/build/pdf.worker.min.mjs',
        import.meta.url
      ).toString();
      return pdfjs;
    });
  }
  return await cachedPdfjsPromise;
}

/**
 * In-app vector-sharp PDF preview rendered directly from the generated PDF Blob via pdfjs-dist.
 * Uses offscreen fragment atomic swap, singleton PDFWorker, and scrollbar-jitter filtering
 * so opening/zooming modals never flashes or lags.
 */
export const PdfPreview: React.FC<PdfPreviewProps> = ({
  blob,
  loading = false,
  error = null,
  onRetry,
  className = '',
}) => {
  const containerRef = useRef<HTMLDivElement>(null);
  const stackRef = useRef<HTMLDivElement>(null);
  const lastRenderedWidthRef = useRef<number>(0);

  const [pageCount, setPageCount] = useState(0);
  const [rendering, setRendering] = useState(false);
  const [hasPaintedOnce, setHasPaintedOnce] = useState(false);
  const [renderError, setRenderError] = useState<string | null>(null);
  const [zoom, setZoom] = useState(1);
  const [containerWidth, setContainerWidth] = useState<number>(0);

  // Measure initial width synchronously before paint so we avoid 520px -> realWidth double render
  useLayoutEffect(() => {
    const el = containerRef.current;
    if (!el) return;
    const w = Math.floor(el.clientWidth - 16);
    if (w > 120) {
      setContainerWidth(w);
    }
  }, []);

  // Debounced ResizeObserver that ignores <= 24px jitter (e.g. vertical scrollbar appearing/disappearing)
  useEffect(() => {
    const el = containerRef.current;
    if (!el || typeof ResizeObserver === 'undefined') return;
    let timer: ReturnType<typeof setTimeout> | null = null;

    const ro = new ResizeObserver((entries) => {
      const raw = entries[0]?.contentRect?.width || el.clientWidth;
      const next = Math.floor(raw - 16);
      if (next <= 120) return;

      if (timer) clearTimeout(timer);
      timer = setTimeout(() => {
        setContainerWidth((prev) => {
          if (prev > 0 && Math.abs(next - prev) < 24) return prev;
          return next;
        });
      }, 150);
    });

    ro.observe(el);
    return () => {
      if (timer) clearTimeout(timer);
      ro.disconnect();
    };
  }, []);

  useEffect(() => {
    if (!blob || !stackRef.current || containerWidth <= 0) return;
    let cancelled = false;
    let loadingTask: any = null;
    let pdfDoc: any = null;
    const activeRenderTasks: any[] = [];

    const renderPages = async () => {
      setRendering(true);
      setRenderError(null);
      try {
        const pdfjs = await getPdfjs();
        const bytes = new Uint8Array(await blob.arrayBuffer());
        if (cancelled) return;

        loadingTask = pdfjs.getDocument({ data: bytes });
        pdfDoc = await loadingTask.promise;
        if (cancelled) return;

        const targetNumPages = pdfDoc.numPages;
        const fragment = document.createDocumentFragment();
        const dpr = Math.min(2, Math.max(1, window.devicePixelRatio || 1));

        for (let p = 1; p <= targetNumPages; p++) {
          if (cancelled) return;
          const page = await pdfDoc.getPage(p);
          const unscaledVp = page.getViewport({ scale: 1 });
          // Cap A5 natural preview width cleanly so text isn't over-magnified on wide desktops
          const effectiveWidth =
            unscaledVp.width < 460 ? Math.min(containerWidth, 540) : containerWidth;
          const fitScale = Math.max(0.5, (effectiveWidth / unscaledVp.width) * zoom);
          const cssW = Math.round(unscaledVp.width * fitScale);
          const cssH = Math.round(unscaledVp.height * fitScale);
          const vp = page.getViewport({ scale: fitScale * dpr });

          const pageWrap = document.createElement('div');
          pageWrap.className =
            'bg-white rounded-xl shadow-[0_4px_24px_rgba(0,0,0,0.08),0_1px_4px_rgba(0,0,0,0.04)] overflow-hidden mx-auto';
          pageWrap.style.width = `${cssW}px`;

          const canvas = document.createElement('canvas');
          canvas.width = Math.round(vp.width);
          canvas.height = Math.round(vp.height);
          canvas.style.width = `${cssW}px`;
          canvas.style.height = `${cssH}px`;
          canvas.style.display = 'block';

          const ctx = canvas.getContext('2d');
          if (ctx) {
            ctx.fillStyle = '#FFFFFF';
            ctx.fillRect(0, 0, canvas.width, canvas.height);
            const renderTask = page.render({ canvasContext: ctx, viewport: vp, canvas } as any);
            activeRenderTasks.push(renderTask);
            await renderTask.promise;
          }

          if (cancelled) return;
          pageWrap.appendChild(canvas);
          fragment.appendChild(pageWrap);
        }

        if (cancelled || !stackRef.current) return;
        // Atomic DOM swap keeps previous pages visible until new pages are 100% painted (zero flash)
        stackRef.current.replaceChildren(fragment);
        lastRenderedWidthRef.current = containerWidth;
        setPageCount(targetNumPages);
        setHasPaintedOnce(true);
      } catch (err: any) {
        if (!cancelled && err?.name !== 'RenderingCancelledException') {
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
      for (const task of activeRenderTasks) {
        try {
          task?.cancel?.();
        } catch {
          // ignore
        }
      }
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

  const showInitialLoader = !hasPaintedOnce && (loading || rendering || !blob);

  return (
    <div ref={containerRef} className={`flex flex-col w-full ${className}`}>
      {/* Toolbar: Page Indicator & Zoom Controls */}
      <div className="flex items-center justify-between px-2 pb-2 text-[11px] text-slate-500">
        <span className="font-medium tabular-nums">
          {showInitialLoader
            ? 'Preparing PDF...'
            : pageCount > 0
            ? `${pageCount} ${pageCount === 1 ? 'page' : 'pages'}`
            : 'Ready'}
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
      <div className="relative flex-1 min-h-[380px]">
        {showInitialLoader && (
          <div className="absolute inset-0 flex flex-col items-center justify-center gap-2 text-xs font-medium text-slate-400">
            <div className="w-5 h-5 border-2 border-[#0F766E]/25 border-t-[#0F766E] rounded-full animate-spin" />
            <span>Loading preview...</span>
          </div>
        )}
        <div
          ref={stackRef}
          data-pdf-pages
          className={`space-y-4 pb-2 transition-opacity duration-150 ${
            hasPaintedOnce ? 'opacity-100' : 'opacity-0'
          }`}
        />
      </div>
    </div>
  );
};
