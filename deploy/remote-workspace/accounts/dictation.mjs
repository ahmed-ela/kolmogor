import WebSocket from 'ws';

const ALLOWED_WAV_TYPES = new Set(['audio/wav', 'audio/wave', 'audio/x-wav']);
const DEFAULT_MAX_BYTES = 10 * 1024 * 1024; // 10 MiB
const DEFAULT_RATE_LIMIT = 30;
const DEFAULT_RATE_WINDOW_MS = 5 * 60_000;
const DEFAULT_MAX_CONCURRENT = 2;
const DEFAULT_TIMEOUT_MS = 60_000;
const DEFAULT_STREAM_TIMEOUT_MS = 330_000; // 5.5 min hard cap
const MAX_PENDING_CLIENT_FRAMES = 64;

function assertAllowedUpstreamURL(raw, label = 'ASR upstream URL', allowClusterInternal = false) {
  const parsed = new URL(raw);
  const host = parsed.hostname.toLowerCase();
  const isLoopback = host === '127.0.0.1' || host === '::1' || host === '[::1]' || host === 'localhost';
  const isClusterInternal =
    allowClusterInternal &&
    /^[a-z0-9-]+\.[a-z0-9-]+\.svc\.cluster\.local$/.test(host) &&
    !parsed.username &&
    !parsed.password;
  if (parsed.protocol !== 'http:' || (!isLoopback && !isClusterInternal)) {
    throw Error(`${label} must be a loopback http:// address.`);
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
  streamUrl = process.env.ASR_STREAM_URL || 'http://127.0.0.1:8788',
  maxBytes = DEFAULT_MAX_BYTES,
  rateLimit = DEFAULT_RATE_LIMIT,
  rateWindowMs = DEFAULT_RATE_WINDOW_MS,
  maxConcurrentPerUser = DEFAULT_MAX_CONCURRENT,
  timeoutMs = DEFAULT_TIMEOUT_MS,
  streamTimeoutMs = DEFAULT_STREAM_TIMEOUT_MS,
  allowClusterInternal = process.env.ASR_ALLOW_CLUSTER_INTERNAL === '1',
  fetchImpl = fetch,
} = {}) {
  const upstreamOrigin = assertAllowedUpstreamURL(baseUrl, 'ASR upstream URL', allowClusterInternal);
  const streamOrigin = assertAllowedUpstreamURL(streamUrl, 'ASR stream upstream URL', allowClusterInternal);
  const streamWsOrigin = streamOrigin.replace(/^http:/, 'ws:');
  const windows = new Map();
  const inflight = new Map();
  const streamInflight = new Map();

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

  async function probeHealth(origin) {
    try {
      const response = await fetchImpl(origin + '/health', {
        method: 'GET',
        signal: AbortSignal.timeout(1_500),
      });
      if (!response.ok) return null;
      return await response.json();
    } catch {
      return null;
    }
  }

  async function status() {
    const [batchData, streamData] = await Promise.all([
      probeHealth(upstreamOrigin),
      probeHealth(streamOrigin),
    ]);
    const batchReady = Boolean(batchData?.ready);
    const streamReady = Boolean(streamData?.ready && streamData?.streaming);
    return {
      available: batchReady || streamReady,
      streaming: streamReady,
      model: typeof batchData?.model === 'string' ? batchData.model : undefined,
      streamingModel: typeof streamData?.model === 'string' ? streamData.model : undefined,
      streamingChunkMs: typeof streamData?.chunkMs === 'number' ? streamData.chunkMs : undefined,
      language:
        typeof streamData?.language === 'string'
          ? streamData.language
          : typeof batchData?.language === 'string'
            ? batchData.language
            : 'en',
      maxBytes: typeof batchData?.maxBytes === 'number' ? batchData.maxBytes : maxBytes,
      maxDurationSeconds:
        typeof batchData?.maxDurationSeconds === 'number' ? batchData.maxDurationSeconds : 300,
    };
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
      let data = null;
      try {
        data = JSON.parse(rawText);
      } catch {
        data = null;
      }

      if (!upstream.ok) {
        const message =
          typeof data?.error === 'string' && data.error
            ? data.error
            : 'Voice dictation service could not transcribe this audio.';
        const statusCode = upstream.status >= 400 && upstream.status < 500 ? upstream.status : 503;
        return json(statusCode, { error: message });
      }

      return json(200, {
        text: typeof data?.text === 'string' ? data.text : '',
        model: typeof data?.model === 'string' ? data.model : undefined,
        language: typeof data?.language === 'string' ? data.language : 'en',
        durationMs: typeof data?.durationMs === 'number' ? data.durationMs : 0,
        inferenceMs: typeof data?.inferenceMs === 'number' ? data.inferenceMs : 0,
      });
    } catch (err) {
      const timedOut = err?.name === 'TimeoutError' || err?.name === 'AbortError';
      return json(
        timedOut ? 504 : 503,
        {
          error: timedOut
            ? 'Voice dictation timed out. Try a shorter recording.'
            : 'Voice dictation service is temporarily unavailable.',
        }
      );
    } finally {
      const next = (inflight.get(workspace) || 1) - 1;
      if (next <= 0) inflight.delete(workspace);
      else inflight.set(workspace, next);
    }
  }

  function handleUpgrade({ wss, workspace, req, socket, head, isAuthorized }) {
    if (!allowRequest(workspace)) {
      socket.end('HTTP/1.1 429 Too Many Requests\r\nConnection: close\r\n\r\n');
      return;
    }
    const active = streamInflight.get(workspace) || 0;
    if (active >= maxConcurrentPerUser) {
      socket.end('HTTP/1.1 429 Too Many Requests\r\nConnection: close\r\n\r\n');
      return;
    }
    streamInflight.set(workspace, active + 1);

    let released = false;
    function releaseSlot() {
      if (released) return;
      released = true;
      const next = (streamInflight.get(workspace) || 1) - 1;
      if (next <= 0) streamInflight.delete(workspace);
      else streamInflight.set(workspace, next);
    }

    wss.handleUpgrade(req, socket, head, (clientWs) => {
      const upstreamWs = new WebSocket(streamWsOrigin + '/stream', {
        perMessageDeflate: false,
        handshakeTimeout: 5_000,
      });
      const pendingFrames = [];
      let closed = false;

      const authCheck = setInterval(() => {
        if (!isAuthorized()) teardown(1008, 'unauthorized');
      }, 1_000);
      const hardTimeout = setTimeout(() => teardown(1000, 'timeout'), streamTimeoutMs);

      function teardown(code = 1000, reason = '') {
        if (closed) return;
        closed = true;
        clearInterval(authCheck);
        clearTimeout(hardTimeout);
        pendingFrames.length = 0;
        releaseSlot();
        try {
          if (clientWs.readyState === WebSocket.OPEN || clientWs.readyState === WebSocket.CONNECTING) {
            clientWs.close(code, reason);
          }
        } catch {
          clientWs.terminate();
        }
        try {
          if (upstreamWs.readyState === WebSocket.OPEN || upstreamWs.readyState === WebSocket.CONNECTING) {
            upstreamWs.close(1000);
          }
        } catch {
          upstreamWs.terminate();
        }
      }

      clientWs.on('message', (data, isBinary) => {
        if (closed) return;
        if (upstreamWs.readyState === WebSocket.OPEN) {
          upstreamWs.send(data, { binary: isBinary });
        } else if (upstreamWs.readyState === WebSocket.CONNECTING) {
          if (pendingFrames.length >= MAX_PENDING_CLIENT_FRAMES) {
            teardown(1013, 'backpressure');
            return;
          }
          pendingFrames.push({ data, isBinary });
        }
      });

      upstreamWs.on('open', () => {
        if (closed) {
          upstreamWs.terminate();
          return;
        }
        for (const frame of pendingFrames.splice(0)) {
          if (upstreamWs.readyState === WebSocket.OPEN) {
            upstreamWs.send(frame.data, { binary: frame.isBinary });
          }
        }
      });

      upstreamWs.on('message', (data, isBinary) => {
        if (closed || clientWs.readyState !== WebSocket.OPEN) return;
        clientWs.send(data, { binary: isBinary });
      });

      upstreamWs.on('close', (code) => {
        const safeCode = code >= 1000 && code <= 4999 && code !== 1005 && code !== 1006 ? code : 1000;
        teardown(safeCode);
      });
      upstreamWs.on('error', () => {
        if (!closed && clientWs.readyState === WebSocket.OPEN) {
          try {
            clientWs.send(JSON.stringify({ type: 'error', error: 'Streaming dictation service is unavailable.' }));
          } catch {}
        }
        teardown(1011, 'upstream_error');
      });

      clientWs.on('close', () => teardown(1000));
      clientWs.on('error', () => teardown(1011));
    });
  }

  return { route, status, handleUpgrade };
}
