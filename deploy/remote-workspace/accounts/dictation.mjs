const ALLOWED_WAV_TYPES = new Set(['audio/wav', 'audio/wave', 'audio/x-wav']);
const DEFAULT_MAX_BYTES = 10 * 1024 * 1024; // 10 MiB
const DEFAULT_RATE_LIMIT = 30;
const DEFAULT_RATE_WINDOW_MS = 5 * 60_000;
const DEFAULT_MAX_CONCURRENT = 2;
const DEFAULT_TIMEOUT_MS = 60_000;

function assertLoopbackURL(raw) {
  const parsed = new URL(raw);
  const host = parsed.hostname.toLowerCase();
  if (
    parsed.protocol !== 'http:' ||
    (host !== '127.0.0.1' && host !== '::1' && host !== '[::1]' && host !== 'localhost')
  ) {
    throw Error('ASR upstream URL must be a loopback http:// address.');
  }
  return parsed.origin;
}

async function readBinaryBody(req, maxBytes) {
  const declared = req.headers['content-length'];
  if (declared !== undefined) {
    const length = Number(declared);
    if (!Number.isFinite(length) || length < 0) {
      return { error: { status: 400, message: 'Invalid Content-Length header.' } };
    }
    if (length > maxBytes) {
      return { error: { status: 413, message: 'Audio recording exceeds the maximum dictation size.' } };
    }
  }
  const chunks = [];
  let total = 0;
  for await (const chunk of req) {
    total += chunk.length;
    if (total > maxBytes) {
      return { error: { status: 413, message: 'Audio recording exceeds the maximum dictation size.' } };
    }
    chunks.push(chunk);
  }
  if (total === 0) {
    return { error: { status: 400, message: 'Audio recording is empty.' } };
  }
  return { buffer: Buffer.concat(chunks, total) };
}

export function dictationProxy({
  baseUrl = process.env.ASR_URL || 'http://127.0.0.1:8787',
  maxBytes = DEFAULT_MAX_BYTES,
  rateLimit = DEFAULT_RATE_LIMIT,
  rateWindowMs = DEFAULT_RATE_WINDOW_MS,
  maxConcurrentPerUser = DEFAULT_MAX_CONCURRENT,
  timeoutMs = DEFAULT_TIMEOUT_MS,
  fetchImpl = fetch,
} = {}) {
  const upstreamOrigin = assertLoopbackURL(baseUrl);
  const windows = new Map();
  const inflight = new Map();

  function allowRequest(workspace) {
    const now = Date.now();
    for (const [key, entry] of windows) {
      if (entry.until <= now) windows.delete(key);
    }
    let entry = windows.get(workspace);
    if (!entry) {
      if (windows.size >= 4096) return false;
      entry = { count: 0, until: now + rateWindowMs };
      windows.set(workspace, entry);
    }
    if (entry.count >= rateLimit) return false;
    entry.count += 1;
    return true;
  }

  async function status() {
    try {
      const response = await fetchImpl(upstreamOrigin + '/health', {
        method: 'GET',
        signal: AbortSignal.timeout(2_000),
      });
      if (!response.ok) return { available: false, language: 'en' };
      const data = await response.json();
      return {
        available: Boolean(data?.ready),
        model: typeof data?.model === 'string' ? data.model : undefined,
        language: typeof data?.language === 'string' ? data.language : 'en',
        maxBytes: typeof data?.maxBytes === 'number' ? data.maxBytes : maxBytes,
        maxDurationSeconds:
          typeof data?.maxDurationSeconds === 'number' ? data.maxDurationSeconds : 300,
      };
    } catch {
      return { available: false, language: 'en' };
    }
  }

  async function route({ workspace, path, req, res, json }) {
    if (req.method === 'GET' && path === '/api/dictation/status') {
      return json(200, await status());
    }
    if (req.method !== 'POST' || path !== '/api/dictation/transcribe') {
      return json(404, { error: 'Unknown action.' });
    }

    const contentType = String(req.headers['content-type'] || '')
      .split(';')[0]
      .trim()
      .toLowerCase();
    if (!ALLOWED_WAV_TYPES.has(contentType)) {
      return json(415, { error: 'Unsupported media type. Send audio/wav.' });
    }

    if (!allowRequest(workspace)) {
      res.setHeader('Retry-After', String(Math.ceil(rateWindowMs / 1000)));
      return json(429, { error: 'Too many dictation requests. Try again shortly.' });
    }

    const active = inflight.get(workspace) || 0;
    if (active >= maxConcurrentPerUser) {
      return json(429, { error: 'Another dictation request is still transcribing.' });
    }
    inflight.set(workspace, active + 1);
    if (typeof req.setTimeout === 'function') req.setTimeout(timeoutMs + 5_000);

    try {
      const parsed = await readBinaryBody(req, maxBytes);
      if (parsed.error) return json(parsed.error.status, { error: parsed.error.message });

      const upstream = await fetchImpl(upstreamOrigin + '/transcribe', {
        method: 'POST',
        headers: {
          'Content-Type': 'audio/wav',
          'Content-Length': String(parsed.buffer.length),
        },
        body: parsed.buffer,
        signal: AbortSignal.timeout(timeoutMs),
      });

      const rawText = await upstream.text();
      let payload = {};
      try {
        payload = rawText ? JSON.parse(rawText) : {};
      } catch {
        payload = {};
      }

      if (!upstream.ok) {
        if ([400, 413, 415].includes(upstream.status)) {
          return json(upstream.status, {
            error: typeof payload.error === 'string' ? payload.error : 'Invalid audio upload.',
          });
        }
        return json(503, { error: 'Voice dictation server is currently unavailable.' });
      }

      return json(200, {
        text: typeof payload.text === 'string' ? payload.text : '',
        model: typeof payload.model === 'string' ? payload.model : 'parakeet-tdt-0.6b-v2-int8',
        language: typeof payload.language === 'string' ? payload.language : 'en',
        durationMs: typeof payload.durationMs === 'number' ? payload.durationMs : 0,
        inferenceMs: typeof payload.inferenceMs === 'number' ? payload.inferenceMs : 0,
      });
    } catch {
      return json(503, { error: 'Voice dictation server is currently unavailable.' });
    } finally {
      const remaining = (inflight.get(workspace) || 1) - 1;
      if (remaining <= 0) inflight.delete(workspace);
      else inflight.set(workspace, remaining);
    }
  }

  return { status, route };
}
