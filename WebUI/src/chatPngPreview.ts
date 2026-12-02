// Replies are untrusted. Never resolve paths, follow URLs, or hand SVG/HTML to
// the chat WebView. Only self-contained, bounded, still PNGs get an img src.
const prefix = 'data:image/png;base64,';
const maxBytes = 256 * 1024;
const maxPixels = 2 * 1024 * 1024;

function isSmallStillPng(src: string): boolean {
  if (!src.startsWith(prefix) || src.length > prefix.length + 4 * Math.ceil(maxBytes / 3)) return false;
  const encoded = src.slice(prefix.length);
  if (encoded.length % 4 || !/^[A-Za-z0-9+/]+={0,2}$/.test(encoded)) return false;
  let bytes: string;
  try { bytes = atob(encoded); } catch { return false; }
  if (bytes.length > maxBytes || !bytes.startsWith('\x89PNG\r\n\x1a\n')) return false;
  const uint32 = (at: number) => bytes.charCodeAt(at) * 0x1000000 +
    bytes.charCodeAt(at + 1) * 0x10000 + bytes.charCodeAt(at + 2) * 256 + bytes.charCodeAt(at + 3);
  // Frame the chunks before letting the platform PNG decoder validate pixels
  // and CRCs. Refuse animations and compressed metadata with independent sizes.
  let hasPixels = false;
  for (let at = 8; at + 12 <= bytes.length;) {
    const length = uint32(at), kind = bytes.slice(at + 4, at + 8), next = at + 12 + length;
    if (next > bytes.length) return false;
    if (at === 8) {
      if (kind !== 'IHDR' || length !== 13) return false;
      const width = uint32(at + 8), height = uint32(at + 12);
      if (!width || !height || width > 4096 || height > 4096 || width * height > maxPixels) return false;
    } else if (kind === 'IEND') {
      return length === 0 && next === bytes.length && hasPixels;
    } else if (kind === 'IDAT') {
      hasPixels ||= length > 0;
    } else if (!['PLTE', 'tRNS', 'sRGB', 'gAMA', 'cHRM', 'pHYs', 'bKGD', 'tIME', 'sBIT', 'tEXt'].includes(kind)) {
      return false;
    }
    at = next;
  }
  return false;
}

export function chatPngBudget(): (src: string) => boolean {
  let remaining = 4;
  return src => {
    if (!remaining || !isSmallStillPng(src)) return false;
    remaining--;
    return true;
  };
}
