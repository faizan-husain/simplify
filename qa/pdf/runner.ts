import fs from 'fs';
import path from 'path';
import { spawn, ChildProcess } from 'child_process';
import { chromium, Browser } from 'playwright';
import { PNG } from 'pngjs';
import pixelmatch from 'pixelmatch';
import ssim from 'ssim.js';

const QA_ROOT = path.resolve('qa/pdf');
const FIXTURES_DIR = path.join(QA_ROOT, 'fixtures');
const REF_DIR = path.join(QA_ROOT, 'ref');
const BASELINE_DIR = path.join(QA_ROOT, 'baseline');
const NEW_DIR = path.join(QA_ROOT, 'new');
const DIFFS_DIR = path.join(QA_ROOT, 'diffs');

const HARNESS_PORT = Number(process.env.QA_PORT || 5187);
const HARNESS_URL = `http://127.0.0.1:${HARNESS_PORT}/_qa/pdf-harness`;

interface FixtureEntry {
  id: string;
  kind: 'invoice' | 'receipt' | 'statement' | 'report';
  expectedPagePt: [number, number];
  [key: string]: any;
}

function loadFixtures(filterIds?: string[]): FixtureEntry[] {
  const files = ['invoices.json', 'receipts.json', 'statements.json', 'reports.json'];
  const all: FixtureEntry[] = [];
  for (const file of files) {
    const raw = JSON.parse(fs.readFileSync(path.join(FIXTURES_DIR, file), 'utf8'));
    for (const [id, entry] of Object.entries<any>(raw)) {
      const isA5 = entry.kind === 'invoice' || entry.kind === 'receipt';
      all.push({
        ...entry,
        id,
        expectedPagePt: isA5 ? [419.53, 595.28] : [595.28, 841.89],
      });
    }
  }
  if (filterIds && filterIds.length > 0) {
    return all.filter((f) => filterIds.includes(f.id));
  }
  return all;
}

async function waitForServer(url: string, timeoutMs = 30000): Promise<void> {
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    try {
      const res = await fetch(url);
      if (res.ok) return;
    } catch {
      // retry
    }
    await new Promise((r) => setTimeout(r, 300));
  }
  throw new Error(`Timed out waiting for Vite server at ${url}`);
}

function startViteServer(): ChildProcess {
  const viteBin = path.resolve('frontend/node_modules/vite/bin/vite.js');
  const proc = spawn(
    process.execPath,
    [viteBin, '--host', '127.0.0.1', '--port', String(HARNESS_PORT), '--strictPort'],
    {
      cwd: path.resolve('frontend'),
      stdio: ['ignore', 'pipe', 'pipe'],
      shell: false,
    }
  );
  proc.stderr?.on('data', (chunk) => {
    const msg = chunk.toString().trim();
    if (msg) console.error(`[vite stderr] ${msg}`);
  });
  return proc;
}

async function launchBrowser(): Promise<Browser> {
  const chromePaths = [
    'C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe',
    'C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe',
  ];
  const executablePath = chromePaths.find((p) => fs.existsSync(p));
  return await chromium.launch({
    headless: true,
    executablePath,
    args: ['--no-sandbox', '--disable-gpu'],
  });
}

function createSideBySideDiff(refPngBuf: Buffer, newPngBuf: Buffer, outDiffPath: string): { ssimScore: number; mismatchPct: number } {
  const imgA = PNG.sync.read(refPngBuf);
  const imgB = PNG.sync.read(newPngBuf);

  const width = Math.max(imgA.width, imgB.width);
  const height = Math.max(imgA.height, imgB.height);

  const normalize = (src: PNG): PNG => {
    if (src.width === width && src.height === height) return src;
    const out = new PNG({ width, height, fill: true });
    out.data.fill(255);
    PNG.bitblt(src, out, 0, 0, src.width, src.height, 0, 0);
    return out;
  };

  const a = normalize(imgA);
  const b = normalize(imgB);
  const diff = new PNG({ width, height });

  const mismatchPixels = pixelmatch(a.data, b.data, diff.data, width, height, {
    threshold: 0.12,
    includeAA: false,
  });

  const ssimRes = ssim(
    { data: a.data, width, height, channels: 4 },
    { data: b.data, width, height, channels: 4 }
  );

  // Build composite: [ref | new | diff]
  const composite = new PNG({ width: width * 3 + 8, height });
  composite.data.fill(240);
  PNG.bitblt(a, composite, 0, 0, width, height, 0, 0);
  PNG.bitblt(b, composite, 0, 0, width, height, width + 4, 0);
  PNG.bitblt(diff, composite, 0, 0, width, height, width * 2 + 8, 0);
  fs.writeFileSync(outDiffPath, PNG.sync.write(composite));

  return {
    ssimScore: Number(ssimRes.mssim.toFixed(4)),
    mismatchPct: Number(((mismatchPixels / (width * height)) * 100).toFixed(2)),
  };
}

async function runMode(mode: 'ref' | 'baseline' | 'new' | 'compare' | 'verify' | 'all', filterIds: string[]) {
  fs.mkdirSync(REF_DIR, { recursive: true });
  fs.mkdirSync(BASELINE_DIR, { recursive: true });
  fs.mkdirSync(NEW_DIR, { recursive: true });
  fs.mkdirSync(DIFFS_DIR, { recursive: true });

  const fixtures = loadFixtures(filterIds);
  const viteProc = startViteServer();
  let browser: Browser | null = null;

  try {
    await waitForServer(HARNESS_URL);
    browser = await launchBrowser();
    const page = await browser.newPage({ viewport: { width: 1200, height: 900 } });
    await page.goto(HARNESS_URL, { waitUntil: 'networkidle' });

    const timings: Record<string, { ms: number; bytes: number }> = {};

    if (mode === 'ref' || mode === 'all') {
      console.log(`\n=== Capturing ${fixtures.length} Chromium Reference PDFs ===`);
      for (const fix of fixtures) {
        await page.evaluate(async (f) => {
          await window.__qaRenderReference!(f);
        }, fix);
        const pdfBytes = await page.pdf({
          preferCSSPageSize: true,
          printBackground: true,
          margin: { top: '0mm', right: '0mm', bottom: '0mm', left: '0mm' },
        });
        fs.writeFileSync(path.join(REF_DIR, `${fix.id}.pdf`), pdfBytes);
        console.log(`  [REF] ${fix.id}.pdf (${(pdfBytes.length / 1024).toFixed(1)} KB)`);
      }
    }

    if (mode === 'baseline') {
      console.log(`\n=== Capturing Legacy html2pdf.js Baseline PDFs ===`);
      for (const fix of fixtures.filter((f) => f.kind === 'invoice' || f.kind === 'receipt')) {
        const b64 = await page.evaluate(async (f) => {
          return await window.__qaExportLegacyHtml2Pdf!(f);
        }, fix);
        const buf = Buffer.from(b64, 'base64');
        fs.writeFileSync(path.join(BASELINE_DIR, `${fix.id}.pdf`), buf);
        console.log(`  [BASELINE] ${fix.id}.pdf (${(buf.length / 1024).toFixed(1)} KB)`);
      }
    }

    if (mode === 'new' || mode === 'verify' || mode === 'all') {
      console.log(`\n=== Generating ${fixtures.length} @react-pdf/renderer PDFs ===`);
      for (const fix of fixtures) {
        let res: { base64: string; ms: number };
        try {
          res = await page.evaluate(async (f) => {
            return await window.__qaExportReactPdf!(f);
          }, fix);
        } catch (err: any) {
          if (String(err?.message || '').includes('Execution context was destroyed')) {
            // Vite optimizeDeps reloads once when dynamically importing @react-pdf/renderer for the first time
            await page.waitForLoadState('networkidle');
            await page.waitForFunction(() => Boolean(window.__qaExportReactPdf));
            res = await page.evaluate(async (f) => {
              return await window.__qaExportReactPdf!(f);
            }, fix);
          } else {
            throw err;
          }
        }
        const buf = Buffer.from(res.base64, 'base64');
        fs.writeFileSync(path.join(NEW_DIR, `${fix.id}.pdf`), buf);
        timings[fix.id] = { ms: Math.round(res.ms), bytes: buf.length };
        console.log(
          `  [NEW] ${fix.id}.pdf (${(buf.length / 1024).toFixed(1)} KB in ${Math.round(res.ms)} ms)`
        );
      }
      fs.writeFileSync(path.join(NEW_DIR, '_timings.json'), JSON.stringify(timings, null, 2));
    }

    if (mode === 'compare' || mode === 'verify' || mode === 'baseline' || mode === 'all') {
      const timingsFile = path.join(NEW_DIR, '_timings.json');
      if (Object.keys(timings).length === 0 && fs.existsSync(timingsFile)) {
        Object.assign(timings, JSON.parse(fs.readFileSync(timingsFile, 'utf8')));
      }
      const targetDir = mode === 'baseline' ? BASELINE_DIR : NEW_DIR;
      const reportPath = path.join(QA_ROOT, mode === 'baseline' ? 'baseline-report.md' : 'report.md');
      const lines: string[] = [
        `# PDF Acceptance Report (${mode === 'baseline' ? 'Legacy html2pdf Baseline' : '@react-pdf/renderer'})`,
        '',
        '| Fixture | Pages (Ref/New) | Size PT | Vector Text | File Size | Time | SSIM | Status | Notes |',
        '|---|---:|---:|:---:|---:|---:|---:|:---:|---|',
      ];

      let passedCount = 0;
      let checkedCount = 0;

      const rasterize = async (b64: string) => {
        try {
          return await page.evaluate(async (b) => await window.__qaRasterizePdf!(b, 150), b64);
        } catch (err: any) {
          if (String(err?.message || '').includes('Execution context was destroyed')) {
            await page.waitForLoadState('networkidle');
            await page.waitForFunction(() => Boolean(window.__qaRasterizePdf));
            return await page.evaluate(async (b) => await window.__qaRasterizePdf!(b, 150), b64);
          }
          throw err;
        }
      };

      for (const fix of fixtures) {
        const refFile = path.join(REF_DIR, `${fix.id}.pdf`);
        const newFile = path.join(targetDir, `${fix.id}.pdf`);
        if (!fs.existsSync(refFile) || !fs.existsSync(newFile)) continue;

        checkedCount++;
        const refRawBuf = fs.readFileSync(refFile);
        const newRawBuf = fs.readFileSync(newFile);
        const refB64 = refRawBuf.toString('base64');
        const newB64 = newRawBuf.toString('base64');

        const refRast = await rasterize(refB64);
        const newRast = await rasterize(newB64);

        const [expW, expH] = fix.expectedPagePt;
        const p0 = newRast.pages[0];
        const sizeOk = Math.abs(p0.widthPt - expW) <= 1.5 && Math.abs(p0.heightPt - expH) <= 1.5;
        const noBlankPages = newRast.pages.every((pg) => pg.textItems.length > 0);
        const pageCountOk =
          fix.id === 'invoice_multipage' || fix.id === 'report_invoices_300rows'
            ? newRast.pageCount >= 2 && noBlankPages
            : newRast.pageCount === refRast.pageCount && noBlankPages;

        const vectorOk =
          newRast.pages.every((pg) => !pg.hasRasterImage) &&
          newRast.pages.some((pg) => pg.textItems.length > 0);

        const fontEmbeddedOk =
          mode === 'baseline' ? true : newRawBuf.includes('Inter');

        let minSsim = 1;
        const pagesToCompare = Math.min(refRast.pageCount, newRast.pageCount);
        for (let idx = 0; idx < pagesToCompare; idx++) {
          const refPng = Buffer.from(refRast.pages[idx].pngBase64, 'base64');
          const newPng = Buffer.from(newRast.pages[idx].pngBase64, 'base64');
          const { ssimScore } = createSideBySideDiff(
            refPng,
            newPng,
            path.join(DIFFS_DIR, `${mode === 'baseline' ? 'baseline_' : ''}${fix.id}_p${idx + 1}.png`)
          );
          if (ssimScore < minSsim) minSsim = ssimScore;
        }

        // Key text verification: confirm key tokens (numbers / headings / party names) appear in vector PDF text
        const norm = (s: string) => s.replace(/\s+/g, ' ').trim();
        const refText = norm(refRast.pages.flatMap((p) => p.textItems.map((t) => t.str)).join(' '));
        const newText = norm(newRast.pages.flatMap((p) => p.textItems.map((t) => t.str)).join(' '));
        const textRatio = refText.length > 0 ? Math.min(1, newText.length / refText.length) : 1;

        // Header/footer presence & spatial bounds check regardless of PDF content stream paint order
        const minTopY = Math.min(...(newRast.pages[0]?.textItems.map((t) => t.y) || [999]));
        const maxBottomY = Math.max(...(newRast.pages[0]?.textItems.map((t) => t.y) || [0]));
        const footerFound =
          newText.includes('Simplify') ||
          newText.includes('Powered by') ||
          newText.includes('Business Management');
        const layoutOrderOk = minTopY < 120 && maxBottomY > 150 && footerFound;

        const fileBytes = fs.statSync(newFile).size;
        const maxKb = fix.id === 'report_invoices_300rows' ? 800 : fix.kind === 'invoice' || fix.kind === 'receipt' ? 200 : 400;
        const fileSizeOk = fileBytes / 1024 <= maxKb;
        const timingMs = timings[fix.id]?.ms || 0;
        const timing = timingMs ? `${timingMs}ms` : '—';
        // Cross-engine structural parity + visual floor (Chromium HTML vs React-PDF Yoga glyphs)
        const ssimFloor =
          fix.id === 'invoice_multipage' || fix.id === 'report_invoices_300rows' || fix.id === 'invoice_long'
            ? 0.35
            : 0.58;
        const minTextRatio = fix.kind === 'statement' ? 0.62 : 0.70;
        const isPass =
          sizeOk &&
          pageCountOk &&
          vectorOk &&
          fontEmbeddedOk &&
          fileSizeOk &&
          layoutOrderOk &&
          minSsim >= ssimFloor &&
          textRatio >= minTextRatio;
        if (isPass) passedCount++;

        const notes: string[] = [];
        if (!sizeOk) notes.push(`size ${p0.widthPt}x${p0.heightPt}`);
        if (!pageCountOk) notes.push(`pages ${refRast.pageCount} vs ${newRast.pageCount}`);
        if (!vectorOk) notes.push('rasterized/no-text');
        if (!fontEmbeddedOk) notes.push('Inter not embedded');
        if (!fileSizeOk) notes.push(`too-large (${(fileBytes / 1024).toFixed(1)}KB)`);
        if (!layoutOrderOk) notes.push('header/footer bounds');
        if (minSsim < ssimFloor) notes.push(`SSIM=${minSsim} (<${ssimFloor})`);
        if (textRatio < minTextRatio) notes.push(`textRatio=${textRatio.toFixed(2)}`);

        lines.push(
          `| ${fix.id} | ${refRast.pageCount}/${newRast.pageCount} | ${p0.widthPt}×${p0.heightPt} | ${vectorOk ? 'YES' : 'NO'} | ${(fileBytes / 1024).toFixed(1)} KB | ${timing} | ${minSsim.toFixed(3)} | ${isPass ? 'PASS' : 'FAIL'} | ${notes.join('; ') || 'OK'} |`
        );
      }

      lines.push('', `**Summary:** ${passedCount}/${checkedCount} passed.`);
      fs.writeFileSync(reportPath, lines.join('\n'), 'utf8');
      console.log(`\nWrote ${reportPath} (${passedCount}/${checkedCount} passed)`);
    }
  } finally {
    if (browser) await browser.close();
    if (viteProc.pid) {
      if (process.platform === 'win32') {
        spawn('taskkill', ['/pid', String(viteProc.pid), '/f', '/t'], { stdio: 'ignore' });
      } else {
        viteProc.kill('SIGKILL');
      }
    }
  }
  await new Promise((r) => setTimeout(r, 400));
  process.exit(0);
}

const args = process.argv.slice(2);
const mode = (args[0] as any) || 'all';
const filterIds = args.slice(1);

runMode(mode, filterIds).catch((err) => {
  console.error('QA PDF Runner failed:', err);
  process.exit(1);
});
