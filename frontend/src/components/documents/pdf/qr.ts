import QRCode from 'qrcode';

export interface VectorQrData {
  size: number;
  d: string;
}

/**
 * Generates crisp pure-vector SVG path commands for a QR code matrix.
 * Renders cleanly at any zoom/DPI inside @react-pdf/renderer <Svg>.
 */
export function qrPath(text: string): VectorQrData {
  const qr = QRCode.create(text, { errorCorrectionLevel: 'M' });
  const n = qr.modules.size;
  const d: string[] = [];
  for (let y = 0; y < n; y++) {
    for (let x = 0; x < n; x++) {
      if (qr.modules.get(y, x)) {
        d.push(`M${x} ${y}h1v1h-1z`);
      }
    }
  }
  return { size: n, d: d.join('') };
}

