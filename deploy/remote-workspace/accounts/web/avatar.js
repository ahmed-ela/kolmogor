export const MAX_AVATAR_BYTES = 262_144;
export const MAX_AVATAR_INPUT_BYTES = 15 * 1024 * 1024;
export const AVATAR_MAX_DIMENSION = 256;

const RASTER_DATA_URL_PATTERN = /^data:image\/(?:png|jpeg|webp|gif);base64,[A-Za-z0-9+/]+=*$/;
const IMAGE_FILENAME_PATTERN = /\.(?:png|jpe?g|webp|gif|heic|heif|avif|svg|bmp|tiff?)$/i;

export function computeSquareCrop(width, height) {
  const w = Number(width);
  const h = Number(height);
  if (!Number.isFinite(w) || !Number.isFinite(h) || w <= 0 || h <= 0) {
    throw new Error('Could not read image dimensions.');
  }
  const side = Math.min(w, h);
  return {
    sx: Math.floor((w - side) / 2),
    sy: Math.floor((h - side) / 2),
    side,
  };
}

export function chooseAvatarDimension(side, maxDimension = AVATAR_MAX_DIMENSION) {
  const n = Math.floor(Number(side));
  if (!Number.isFinite(n) || n <= 0) return maxDimension;
  return Math.max(1, Math.min(n, maxDimension));
}

export function utf8ByteLength(value) {
  if (typeof value !== 'string') return 0;
  if (typeof TextEncoder !== 'undefined') return new TextEncoder().encode(value).length;
  return value.length;
}

export function isValidAvatarDataUrl(value, maxBytes = MAX_AVATAR_BYTES) {
  return typeof value === 'string' && utf8ByteLength(value) <= maxBytes && RASTER_DATA_URL_PATTERN.test(value);
}

export function isSupportedImageFile(file) {
  if (!file) return false;
  const type = typeof file.type === 'string' ? file.type.toLowerCase() : '';
  if (type.startsWith('image/')) return true;
  const name = typeof file.name === 'string' ? file.name : '';
  return IMAGE_FILENAME_PATTERN.test(name);
}

function readFileAsDataURL(file) {
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => resolve(String(reader.result || ''));
    reader.onerror = () => reject(new Error('Could not read the selected photo.'));
    reader.readAsDataURL(file);
  });
}

async function defaultDecodeImage(file) {
  const type = typeof file.type === 'string' ? file.type.toLowerCase() : '';
  const isSvg = type === 'image/svg+xml' || /\.svg$/i.test(file.name || '');
  if (!isSvg && typeof createImageBitmap === 'function') {
    try {
      const bitmap = await createImageBitmap(file);
      return {
        source: bitmap,
        width: bitmap.width,
        height: bitmap.height,
        close: () => bitmap.close?.(),
      };
    } catch {
      // Fall through to FileReader + HTMLImageElement (handles SVG and Safari/WKWebView edge cases).
    }
  }
  const dataUrl = await readFileAsDataURL(file);
  const img = await new Promise((resolve, reject) => {
    const el = new Image();
    el.onload = () => resolve(el);
    el.onerror = () => reject(new Error('Could not decode that image. Try a PNG, JPEG, HEIC, WebP, or SVG photo.'));
    el.src = dataUrl;
  });
  const width = img.naturalWidth || img.width || AVATAR_MAX_DIMENSION;
  const height = img.naturalHeight || img.height || AVATAR_MAX_DIMENSION;
  return { source: img, width, height, close: () => {} };
}

function defaultEncodeCanvas(source, crop, targetSize, mimeType, quality) {
  const canvas = document.createElement('canvas');
  canvas.width = targetSize;
  canvas.height = targetSize;
  const ctx = canvas.getContext('2d');
  if (!ctx) throw new Error('Image processing is unavailable in this browser.');
  ctx.imageSmoothingEnabled = true;
  ctx.imageSmoothingQuality = 'high';
  ctx.clearRect(0, 0, targetSize, targetSize);
  if (mimeType === 'image/jpeg') {
    ctx.fillStyle = '#ffffff';
    ctx.fillRect(0, 0, targetSize, targetSize);
  }
  ctx.drawImage(source, crop.sx, crop.sy, crop.side, crop.side, 0, 0, targetSize, targetSize);
  return quality === undefined ? canvas.toDataURL(mimeType) : canvas.toDataURL(mimeType, quality);
}

/**
 * Center-crops and normalizes a user-selected image file into a square data URL
 * guaranteed to fit within the server's 256 KB avatar limit.
 * Prefers 256×256 PNG (matching Mac AgentAvatarStore) and falls back cleanly
 * to smaller PNG or JPEG if needed for noisy photographs.
 */
export async function normalizeAvatarFile(
  file,
  {
    decode = defaultDecodeImage,
    encodeCanvas = defaultEncodeCanvas,
    maxBytes = MAX_AVATAR_BYTES,
    maxInputBytes = MAX_AVATAR_INPUT_BYTES,
    maxDimension = AVATAR_MAX_DIMENSION,
  } = {},
) {
  if (!file) throw new Error('Choose an image first.');
  if (!isSupportedImageFile(file)) {
    throw new Error('Choose a PNG, JPEG, HEIC, WebP, GIF, or SVG image.');
  }
  if (typeof file.size === 'number' && file.size > maxInputBytes) {
    throw new Error('That image is larger than 15 MB. Choose a smaller photo.');
  }
  const decoded = await decode(file);
  try {
    const crop = computeSquareCrop(decoded.width, decoded.height);
    const baseSize = chooseAvatarDimension(crop.side, maxDimension);
    const attempts = [
      { size: baseSize, mime: 'image/png', quality: undefined },
      ...(baseSize > 192 ? [{ size: 192, mime: 'image/png', quality: undefined }] : []),
      { size: baseSize, mime: 'image/jpeg', quality: 0.88 },
      { size: baseSize, mime: 'image/jpeg', quality: 0.76 },
      ...(baseSize > 160 ? [{ size: 160, mime: 'image/jpeg', quality: 0.72 }] : []),
      { size: Math.min(baseSize, 128), mime: 'image/png', quality: undefined },
      { size: Math.min(baseSize, 128), mime: 'image/jpeg', quality: 0.65 },
    ];
    for (const attempt of attempts) {
      const dataUrl = encodeCanvas(decoded.source, crop, attempt.size, attempt.mime, attempt.quality);
      if (isValidAvatarDataUrl(dataUrl, maxBytes)) return dataUrl;
    }
    throw new Error('Could not compress that photo under 256 KB. Choose a smaller image.');
  } finally {
    decoded.close?.();
  }
}
