export const MAX_CHAT_IMAGES = 4;
export const SAME_ORIGIN_CHAT_IMAGE_RE = /^\/api\/chats\/images\/[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/i;

export function isSameOriginChatImageUrl(href) {
  return typeof href === 'string' && SAME_ORIGIN_CHAT_IMAGE_RE.test(href);
}

function escapeAttr(value) {
  return String(value ?? '')
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&#39;');
}

export function renderSafeReplyImageMarkup(src, alt) {
  const cleanAlt = typeof alt === 'string' ? alt.trim() : '';
  if (!isSameOriginChatImageUrl(src)) return escapeAttr(cleanAlt);
  const safeSrc = escapeAttr(src);
  const safeAlt = escapeAttr(cleanAlt || 'Image preview');
  return (
    `<span class="reply-image-wrap">` +
    `<button type="button" class="reply-image-btn" data-image-url="${safeSrc}" data-image-alt="${safeAlt}" aria-label="View ${safeAlt}">` +
    `<img class="reply-image-preview" src="${safeSrc}" alt="${safeAlt}" loading="lazy" decoding="async">` +
    `</button></span>`
  );
}

export const MAX_CHAT_IMAGE_BYTES = 1024 * 1024;
export const MAX_CHAT_IMAGE_INPUT_BYTES = 25 * 1024 * 1024;
export const CHAT_IMAGE_MAX_DIMENSION = 1536;

const IMAGE_FILENAME_PATTERN = /\.(?:png|jpe?g|webp|gif|heic|heif|avif|bmp|tiff?)$/i;
const RASTER_DATA_URL_PATTERN = /^data:(image\/(?:jpeg|png|webp|gif));base64,([A-Za-z0-9+/]+=*)$/;

export function isSupportedChatImageFile(file) {
  if (!file) return false;
  const type = typeof file.type === 'string' ? file.type.toLowerCase() : '';
  if (type.startsWith('image/') && type !== 'image/svg+xml') return true;
  const name = typeof file.name === 'string' ? file.name : '';
  return IMAGE_FILENAME_PATTERN.test(name);
}

export function computeScaledDimensions(width, height, maxDimension = CHAT_IMAGE_MAX_DIMENSION) {
  const w = Math.floor(Number(width));
  const h = Math.floor(Number(height));
  if (!Number.isFinite(w) || !Number.isFinite(h) || w <= 0 || h <= 0) {
    throw new Error('Could not read image dimensions.');
  }
  const longest = Math.max(w, h);
  if (longest <= maxDimension) return { width: w, height: h };
  const scale = maxDimension / longest;
  return {
    width: Math.max(1, Math.round(w * scale)),
    height: Math.max(1, Math.round(h * scale)),
  };
}

export function base64DecodedByteLength(b64) {
  if (typeof b64 !== 'string' || !b64) return 0;
  let pad = 0;
  if (b64.endsWith('==')) pad = 2;
  else if (b64.endsWith('=')) pad = 1;
  return Math.max(0, Math.floor((b64.length * 3) / 4) - pad);
}

export function parseRasterDataUrl(dataUrl) {
  if (typeof dataUrl !== 'string') return null;
  const match = RASTER_DATA_URL_PATTERN.exec(dataUrl);
  if (!match) return null;
  const [, mimeType, dataBase64] = match;
  return {
    mimeType,
    dataBase64,
    byteSize: base64DecodedByteLength(dataBase64),
  };
}

function readFileAsDataURL(file) {
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => resolve(String(reader.result || ''));
    reader.onerror = () => reject(new Error('Could not read the selected image.'));
    reader.readAsDataURL(file);
  });
}

async function defaultDecodeImage(file) {
  if (typeof createImageBitmap === 'function') {
    try {
      const bitmap = await createImageBitmap(file);
      return {
        source: bitmap,
        width: bitmap.width,
        height: bitmap.height,
        close: () => bitmap.close?.(),
      };
    } catch {
      // Fall back to FileReader + HTMLImageElement (covers Safari/WKWebView HEIC edge cases).
    }
  }
  const dataUrl = await readFileAsDataURL(file);
  const img = await new Promise((resolve, reject) => {
    const el = new Image();
    el.onload = () => resolve(el);
    el.onerror = () => reject(new Error('Could not decode that image. Try a PNG, JPEG, HEIC, WebP, or GIF image.'));
    el.src = dataUrl;
  });
  const width = img.naturalWidth || img.width;
  const height = img.naturalHeight || img.height;
  return { source: img, width, height, close: () => {} };
}

function defaultEncodeCanvas(source, targetWidth, targetHeight, mimeType, quality) {
  const canvas = document.createElement('canvas');
  canvas.width = targetWidth;
  canvas.height = targetHeight;
  const ctx = canvas.getContext('2d');
  if (!ctx) throw new Error('Image processing is unavailable in this browser.');
  ctx.imageSmoothingEnabled = true;
  ctx.imageSmoothingQuality = 'high';
  ctx.clearRect(0, 0, targetWidth, targetHeight);
  if (mimeType === 'image/jpeg') {
    ctx.fillStyle = '#ffffff';
    ctx.fillRect(0, 0, targetWidth, targetHeight);
  }
  ctx.drawImage(source, 0, 0, targetWidth, targetHeight);
  return quality === undefined ? canvas.toDataURL(mimeType) : canvas.toDataURL(mimeType, quality);
}

/**
 * Resizes and compresses a user-selected image file so it fits cleanly within
 * the server's 1 MB binary per-image limit while preserving aspect ratio.
 */
export async function normalizeChatImageFile(
  file,
  {
    decode = defaultDecodeImage,
    encodeCanvas = defaultEncodeCanvas,
    maxBytes = MAX_CHAT_IMAGE_BYTES,
    maxInputBytes = MAX_CHAT_IMAGE_INPUT_BYTES,
    maxDimension = CHAT_IMAGE_MAX_DIMENSION,
  } = {},
) {
  if (!file) throw new Error('Choose an image first.');
  if (!isSupportedChatImageFile(file)) {
    throw new Error('Choose a PNG, JPEG, HEIC, WebP, or GIF image.');
  }
  if (typeof file.size === 'number' && file.size > maxInputBytes) {
    throw new Error('Image is too large. Choose an image under 25 MB.');
  }

  const decoded = await decode(file);
  try {
    const baseDims = computeScaledDimensions(decoded.width, decoded.height, maxDimension);
    const inputType = typeof file.type === 'string' ? file.type.toLowerCase() : '';
    const isPngLike = inputType === 'image/png' || /\.png$/i.test(file.name || '');

    const attempts = [];
    if (isPngLike) {
      attempts.push({ maxDim: maxDimension, mime: 'image/png', quality: undefined });
    }
    for (const quality of [0.86, 0.74, 0.60, 0.46]) {
      attempts.push({ maxDim: maxDimension, mime: 'image/jpeg', quality });
    }
    for (const dim of [1280, 1024, 768]) {
      if (dim >= Math.max(baseDims.width, baseDims.height)) continue;
      for (const quality of [0.76, 0.60, 0.45]) {
        attempts.push({ maxDim: dim, mime: 'image/jpeg', quality });
      }
    }

    for (const attempt of attempts) {
      const dims = computeScaledDimensions(decoded.width, decoded.height, attempt.maxDim);
      const dataUrl = encodeCanvas(decoded.source, dims.width, dims.height, attempt.mime, attempt.quality);
      const parsed = parseRasterDataUrl(dataUrl);
      if (parsed && parsed.byteSize > 0 && parsed.byteSize <= maxBytes) {
        const rawName = typeof file.name === 'string' && file.name.trim() ? file.name.trim() : '';
        const ext = parsed.mimeType === 'image/png' ? 'png' : 'jpg';
        const stem = rawName ? rawName.replace(/\.[^.]+$/, '') : 'photo';
        return {
          mimeType: parsed.mimeType,
          dataBase64: parsed.dataBase64,
          dataUrl,
          filename: `${stem}.${ext}`,
          width: dims.width,
          height: dims.height,
          byteSize: parsed.byteSize,
        };
      }
    }
    throw new Error('Could not compress that image below 1 MB. Try a smaller image.');
  } finally {
    decoded.close?.();
  }
}
