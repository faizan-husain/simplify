export interface LoadedImageAsset {
  dataUri: string;
  width: number;
  height: number;
}

const imageCache = new Map<string, Promise<LoadedImageAsset | null>>();

/**
 * Fetches an image URL (e.g. /simplify-logo.png or business logo URL) and converts it
 * to a base64 Data URI with measured natural dimensions for crisp aspect-ratio rendering.
 */
export async function toDataUri(url: string): Promise<LoadedImageAsset | null> {
  if (!url) return null;
  if (imageCache.has(url)) {
    return imageCache.get(url)!;
  }

  const promise = (async (): Promise<LoadedImageAsset | null> => {
    try {
      const res = await fetch(url);
      if (!res.ok) return null;
      const blob = await res.blob();
      const dataUri = await new Promise<string>((resolve, reject) => {
        const reader = new FileReader();
        reader.onload = () => resolve(String(reader.result || ''));
        reader.onerror = () => reject(new Error('Failed reading image blob'));
        reader.readAsDataURL(blob);
      });

      const dims = await new Promise<{ width: number; height: number }>((resolve) => {
        if (typeof Image === 'undefined') {
          resolve({ width: 120, height: 36 });
          return;
        }
        const img = new Image();
        img.onload = () =>
          resolve({
            width: img.naturalWidth || 120,
            height: img.naturalHeight || 36,
          });
        img.onerror = () => resolve({ width: 120, height: 36 });
        img.src = dataUri;
      });

      return { dataUri, width: dims.width, height: dims.height };
    } catch {
      return null;
    }
  })();

  imageCache.set(url, promise);
  return promise;
}

export async function simplifyScriptLogo(): Promise<LoadedImageAsset | null> {
  return await toDataUri('/simplify-logo.png');
}

export async function loadLogo(logoUrl?: string | null): Promise<LoadedImageAsset | null> {
  if (!logoUrl) return null;
  return await toDataUri(logoUrl);
}

