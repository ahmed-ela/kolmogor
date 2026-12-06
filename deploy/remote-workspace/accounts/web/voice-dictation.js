const TARGET_SAMPLE_RATE = 16_000;
const MAX_PCM_BYTES = 10 * 1024 * 1024 - 64; // Matches server 10 MiB WAV cap
const MAX_RECORDING_MS = 295_000;
const STREAM_FINISH_TIMEOUT_MS = 6_000;
const NO_LEADING_SPACE_BEFORE = /[\s([{"'“‘/-]$/;
const NO_TRAILING_SPACE_AFTER = /^[\s.,!?;:)\]}"'”’/-]/;
const BAR_WEIGHTS = [0.55, 0.85, 1.0, 0.82, 0.58];

export function insertDictationTranscript(current, selectionStart, selectionEnd, rawTranscript) {
  const transcript = String(rawTranscript || '').trim();
  const text = String(current || '');
  const length = text.length;
  const rawStart = typeof selectionStart === 'number' && Number.isFinite(selectionStart) ? selectionStart : length;
  const rawEnd = typeof selectionEnd === 'number' && Number.isFinite(selectionEnd) ? selectionEnd : rawStart;
  const start = Math.max(0, Math.min(length, Math.min(rawStart, rawEnd)));
  const end = Math.max(0, Math.min(length, Math.max(rawStart, rawEnd)));
  if (!transcript) return { value: text, caret: end };

  const prefix = text.slice(0, start);
  const suffix = text.slice(end);
  const needsLeadingSpace =
    prefix.length > 0 && !NO_LEADING_SPACE_BEFORE.test(prefix) && !NO_TRAILING_SPACE_AFTER.test(transcript);
  const needsTrailingSpace = suffix.length > 0 && !NO_TRAILING_SPACE_AFTER.test(suffix);
  const inserted = (needsLeadingSpace ? ' ' : '') + transcript + (needsTrailingSpace ? ' ' : '');
  const value = prefix + inserted + suffix;
  const caret = prefix.length + (needsLeadingSpace ? 1 : 0) + transcript.length;
  return { value, caret };
}

export function beginLiveDictation(currentDraft, selectionStart, selectionEnd) {
  const text = String(currentDraft || '');
  const length = text.length;
  const rawStart = typeof selectionStart === 'number' && Number.isFinite(selectionStart) ? selectionStart : length;
  const rawEnd = typeof selectionEnd === 'number' && Number.isFinite(selectionEnd) ? selectionEnd : rawStart;
  const start = Math.max(0, Math.min(length, Math.min(rawStart, rawEnd)));
  const end = Math.max(0, Math.min(length, Math.max(rawStart, rawEnd)));
  return {
    baseValue: text,
    start,
    end,
    lastRenderedValue: text,
    hasPartial: false,
    detached: false,
  };
}

export function applyLiveDictationPartial(anchor, rawText) {
  if (!anchor || anchor.detached) return null;
  const trimmed = String(rawText || '').trim();
  if (!trimmed) return null;
  const result = insertDictationTranscript(anchor.baseValue, anchor.start, anchor.end, trimmed);
  return {
    anchor: { ...anchor, lastRenderedValue: result.value, hasPartial: true },
    result,
  };
}

export function commitLiveDictation(anchor, currentDraft, selectionStart, selectionEnd, rawText) {
  if (anchor && !anchor.detached) {
    return insertDictationTranscript(anchor.baseValue, anchor.start, anchor.end, rawText);
  }
  return insertDictationTranscript(currentDraft, selectionStart, selectionEnd, rawText);
}

export function cancelLiveDictation(anchor) {
  if (!anchor || anchor.detached || !anchor.hasPartial) return null;
  return { value: anchor.baseValue, caret: anchor.end };
}

export function detachLiveDictationIfEdited(anchor, nextValue) {
  if (!anchor || anchor.detached) return anchor;
  if (nextValue === anchor.lastRenderedValue) return anchor;
  return { ...anchor, detached: true };
}

export function formatDictationElapsed(seconds) {
  const clamped = Math.max(0, Math.floor(Number.isFinite(seconds) ? seconds : 0));
  const mins = Math.floor(clamped / 60);
  const secs = clamped % 60;
  return mins + ':' + String(secs).padStart(2, '0');
}

export function dictationMeterHeights(level, phaseTick = 0) {
  const clamped = Math.max(0, Math.min(1, Number.isFinite(level) ? level : 0));
  return BAR_WEIGHTS.map((weight, index) => {
    const ripple = clamped > 0.03 ? 0.86 + 0.14 * Math.sin(phaseTick * 0.9 + index * 1.35) : 1;
    return Math.round(4 + clamped * weight * ripple * 14);
  });
}

/**
 * Downsample mono Float32 samples from any device sample rate (e.g. 48kHz iPhone, 44.1kHz, 16kHz)
 * to 16kHz signed 16-bit little-endian PCM using box-averaged decimation / linear interpolation.
 */
export function downsampleToPCM16(float32, inputSampleRate, targetSampleRate = TARGET_SAMPLE_RATE) {
  if (!float32 || !float32.length || !inputSampleRate || inputSampleRate <= 0) {
    return new Int16Array(0);
  }
  if (Math.abs(inputSampleRate - targetSampleRate) < 1) {
    const out = new Int16Array(float32.length);
    for (let i = 0; i < float32.length; i++) {
      const s = Math.max(-1, Math.min(1, float32[i]));
      out[i] = s < 0 ? Math.round(s * 32768) : Math.round(s * 32767);
    }
    return out;
  }
  const ratio = inputSampleRate / targetSampleRate;
  const outLength = Math.max(1, Math.floor(float32.length / ratio));
  const out = new Int16Array(outLength);
  for (let i = 0; i < outLength; i++) {
    const start = Math.floor(i * ratio);
    const end = Math.min(float32.length, Math.max(start + 1, Math.floor((i + 1) * ratio)));
    let sum = 0;
    for (let j = start; j < end; j++) sum += float32[j];
    const sample = Math.max(-1, Math.min(1, sum / (end - start)));
    out[i] = sample < 0 ? Math.round(sample * 32768) : Math.round(sample * 32767);
  }
  return out;
}

export function computeRMSLevel(float32) {
  if (!float32 || !float32.length) return 0;
  let sumSq = 0;
  for (let i = 0; i < float32.length; i++) {
    const v = float32[i];
    sumSq += v * v;
  }
  const rms = Math.sqrt(sumSq / float32.length);
  // Map typical speech RMS (~0.01..0.22) smoothly onto 0..1 visual meter range.
  return Math.max(0, Math.min(1, (rms - 0.008) / 0.18));
}

export function encodeWAV(pcmChunks, sampleRate = TARGET_SAMPLE_RATE) {
  let dataBytes = 0;
  for (const chunk of pcmChunks) dataBytes += chunk.byteLength;
  const buffer = new ArrayBuffer(44 + dataBytes);
  const view = new DataView(buffer);
  const writeStr = (offset, str) => {
    for (let i = 0; i < str.length; i++) view.setUint8(offset + i, str.charCodeAt(i));
  };
  writeStr(0, 'RIFF');
  view.setUint32(4, 36 + dataBytes, true);
  writeStr(8, 'WAVE');
  writeStr(12, 'fmt ');
  view.setUint32(16, 16, true); // PCM chunk size
  view.setUint16(20, 1, true); // PCM format
  view.setUint16(22, 1, true); // mono
  view.setUint32(24, sampleRate, true);
  view.setUint32(28, sampleRate * 2, true); // byte rate
  view.setUint16(32, 2, true); // block align
  view.setUint16(34, 16, true); // bits per sample
  writeStr(36, 'data');
  view.setUint32(40, dataBytes, true);
  const dst = new Uint8Array(buffer, 44);
  let offset = 0;
  for (const chunk of pcmChunks) {
    dst.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return buffer;
}

export function unsupportedDictationMessage({ isPhoneUI = false, userAgent = '' } = {}) {
  const inApp = isPhoneUI || /KolmogorPhoneUI\//.test(userAgent) || (/AppleWebKit/.test(userAgent) && /iPhone|iPad|iPod/.test(userAgent) && !/Safari\//.test(userAgent));
  return inApp
    ? 'Update the Kolmogor iOS app in TestFlight to enable microphone dictation.'
    : 'Voice dictation needs microphone access. Open in Safari or update the Kolmogor iOS app.';
}

export function createMobileDictationController({
  input,
  micButton,
  bar,
  meter,
  timerEl,
  labelEl,
  cancelButton,
  onInputChanged,
  onStateChanged,
}) {
  let state = 'idle'; // 'idle' | 'starting' | 'recording' | 'transcribing'
  let anchor = null;
  let audioCtx = null;
  let mediaStream = null;
  let sourceNode = null;
  let captureNode = null;
  let silentGain = null;
  let ws = null;
  let wsOpen = false;
  let wsFailed = false;
  let pendingFrames = [];
  let pcmChunks = [];
  let totalPCMBytes = 0;
  let latestPartial = '';
  let startedAt = 0;
  let elapsedTimer = null;
  let maxDurationTimer = null;
  let phaseTick = 0;
  let currentLevel = 0;
  let errorResetTimer = null;
  let finishResolver = null;
  let generation = 0;

  const bars = meter ? Array.from(meter.querySelectorAll('.bar')) : [];

  function supported() {
    return Boolean(
      typeof navigator !== 'undefined' &&
        navigator.mediaDevices &&
        typeof navigator.mediaDevices.getUserMedia === 'function' &&
        (typeof AudioContext === 'function' || typeof webkitAudioContext === 'function'),
    );
  }

  function renderMeter(level) {
    if (!bars.length) return;
    phaseTick++;
    const heights = dictationMeterHeights(level, phaseTick);
    for (let i = 0; i < bars.length; i++) {
      bars[i].style.height = (heights[i] ?? 4) + 'px';
    }
  }

  function setError(message) {
    clearTimeout(errorResetTimer);
    if (!bar || !labelEl) return;
    bar.hidden = false;
    bar.dataset.state = 'error';
    if (meter) meter.hidden = true;
    if (timerEl) timerEl.hidden = true;
    if (cancelButton) cancelButton.hidden = true;
    labelEl.textContent = message;
    errorResetTimer = setTimeout(() => {
      if (state === 'idle' && bar.dataset.state === 'error') {
        bar.hidden = true;
        delete bar.dataset.state;
        labelEl.textContent = '';
      }
    }, 5000);
  }

  function updateUI() {
    clearTimeout(errorResetTimer);
    const active = state !== 'idle';
    if (micButton) {
      micButton.hidden = false;
      micButton.disabled = state === 'starting' || state === 'transcribing';
      micButton.classList.toggle('recording', state === 'recording');
      micButton.classList.toggle('is-unsupported', !supported());
      micButton.setAttribute('aria-pressed', String(state === 'recording'));
      const title =
        state === 'recording'
          ? 'Finish dictation'
          : state === 'transcribing'
            ? 'Finishing dictation…'
            : 'Dictate message';
      micButton.setAttribute('aria-label', title);
      micButton.title = title;
      const use = micButton.querySelector('use');
      if (use) use.setAttribute('href', state === 'recording' ? '#i-stop-rec' : '#i-mic');
    }
    if (bar) {
      bar.hidden = !active;
      if (active) bar.dataset.state = state;
      else delete bar.dataset.state;
    }
    if (meter) meter.hidden = state !== 'recording';
    if (timerEl) timerEl.hidden = state !== 'recording';
    if (cancelButton) {
      cancelButton.hidden = !active;
      cancelButton.disabled = state === 'transcribing';
    }
    if (labelEl) {
      labelEl.textContent =
        state === 'starting'
          ? 'Starting mic…'
          : state === 'recording'
            ? 'Listening…'
            : state === 'transcribing'
              ? 'Finishing…'
              : '';
    }
    onStateChanged?.(state);
  }

  function releaseAudio() {
    clearInterval(elapsedTimer);
    elapsedTimer = null;
    clearTimeout(maxDurationTimer);
    maxDurationTimer = null;
    try { captureNode?.disconnect(); } catch {}
    try { sourceNode?.disconnect(); } catch {}
    try { silentGain?.disconnect(); } catch {}
    captureNode = null;
    sourceNode = null;
    silentGain = null;
    if (mediaStream) {
      for (const track of mediaStream.getTracks()) {
        try { track.stop(); } catch {}
      }
      mediaStream = null;
    }
    if (audioCtx) {
      const ctx = audioCtx;
      audioCtx = null;
      ctx.close().catch(() => {});
    }
    renderMeter(0);
  }

  function closeSocket() {
    const socket = ws;
    ws = null;
    wsOpen = false;
    pendingFrames.length = 0;
    if (socket) {
      socket.onopen = socket.onmessage = socket.onerror = socket.onclose = null;
      try {
        if (socket.readyState === WebSocket.OPEN || socket.readyState === WebSocket.CONNECTING) {
          socket.close(1000);
        }
      } catch {}
    }
  }

  function applyValue(result) {
    if (!input || !result) return;
    input.value = result.value;
    try {
      input.setSelectionRange(result.caret, result.caret);
    } catch {}
    input.scrollTop = input.scrollHeight;
    onInputChanged?.();
  }

  function handlePCMChunk(float32, sampleRate) {
    if (state !== 'recording') return;
    currentLevel = currentLevel * 0.4 + computeRMSLevel(float32) * 0.6;
    renderMeter(currentLevel);
    const pcm16 = downsampleToPCM16(float32, sampleRate, TARGET_SAMPLE_RATE);
    if (!pcm16.length) return;
    const bytes = new Uint8Array(pcm16.buffer);
    if (totalPCMBytes + bytes.byteLength <= MAX_PCM_BYTES) {
      pcmChunks.push(bytes);
      totalPCMBytes += bytes.byteLength;
    }
    if (ws && !wsFailed) {
      if (wsOpen && ws.readyState === WebSocket.OPEN) {
        try {
          ws.send(bytes.buffer);
        } catch {
          wsFailed = true;
        }
      } else if (ws.readyState === WebSocket.CONNECTING && pendingFrames.length < 48) {
        pendingFrames.push(bytes.buffer);
      }
    }
  }

  function openStream(gen) {
    wsOpen = false;
    wsFailed = false;
    pendingFrames = [];
    const wsURL = (location.protocol === 'https:' ? 'wss://' : 'ws://') + location.host + '/api/dictation/stream';
    const socket = new WebSocket(wsURL);
    socket.binaryType = 'arraybuffer';
    ws = socket;

    socket.onopen = () => {
      if (gen !== generation || ws !== socket) {
        try { socket.close(1000); } catch {}
        return;
      }
      wsOpen = true;
      for (const frame of pendingFrames.splice(0)) {
        if (socket.readyState === WebSocket.OPEN) {
          try { socket.send(frame); } catch { wsFailed = true; break; }
        }
      }
    };

    socket.onmessage = (event) => {
      if (gen !== generation || ws !== socket || typeof event.data !== 'string') return;
      let msg;
      try {
        msg = JSON.parse(event.data);
      } catch {
        return;
      }
      if (msg.type === 'partial' && typeof msg.text === 'string') {
        const trimmed = msg.text.trim();
        if (trimmed) {
          latestPartial = trimmed;
          const updated = applyLiveDictationPartial(anchor, trimmed);
          if (updated) {
            anchor = updated.anchor;
            applyValue(updated.result);
          }
        }
      } else if (msg.type === 'final') {
        const text = typeof msg.text === 'string' ? msg.text.trim() : '';
        if (finishResolver) {
          const resolve = finishResolver;
          finishResolver = null;
          resolve({ ok: true, text });
        }
      } else if (msg.type === 'error') {
        wsFailed = true;
        if (finishResolver) {
          const resolve = finishResolver;
          finishResolver = null;
          resolve({ ok: false, error: msg.error || 'Streaming dictation failed.' });
        }
      }
    };

    socket.onerror = () => {
      if (ws !== socket) return;
      wsFailed = true;
      if (finishResolver) {
        const resolve = finishResolver;
        finishResolver = null;
        resolve({ ok: false, error: 'Streaming connection interrupted.' });
      }
    };

    socket.onclose = () => {
      if (ws !== socket) return;
      wsOpen = false;
      if (finishResolver) {
        const resolve = finishResolver;
        finishResolver = null;
        resolve({ ok: false, error: 'Streaming connection closed.' });
      }
    };
  }

  async function transcribeBatchWAV(chunks) {
    const wav = encodeWAV(chunks, TARGET_SAMPLE_RATE);
    const response = await fetch('/api/dictation/transcribe', {
      method: 'POST',
      headers: { 'Content-Type': 'audio/wav' },
      body: wav,
    });
    const body = await response.json().catch(() => ({}));
    if (response.status === 401) {
      location.replace('/');
      throw new Error('Sign in to use voice dictation.');
    }
    if (!response.ok) {
      throw new Error(body.error || 'Voice dictation failed.');
    }
    return typeof body.text === 'string' ? body.text.trim() : '';
  }

  async function start() {
    if (state !== 'idle') return;
    if (!supported()) {
      const isPhoneUI = typeof document !== 'undefined' && document.documentElement?.dataset?.ui === 'iphone';
      const userAgent = typeof navigator !== 'undefined' ? navigator.userAgent || '' : '';
      setError(unsupportedDictationMessage({ isPhoneUI, userAgent }));
      return;
    }
    const gen = ++generation;
    state = 'starting';
    pcmChunks = [];
    totalPCMBytes = 0;
    latestPartial = '';
    currentLevel = 0;
    anchor = beginLiveDictation(input?.value ?? '', input?.selectionStart, input?.selectionEnd);
    updateUI();

    try {
      // Create and resume AudioContext synchronously within the tap gesture for iOS Safari/WKWebView.
      const AudioCtx = window.AudioContext || window.webkitAudioContext;
      let ctx;
      try {
        ctx = new AudioCtx({ sampleRate: TARGET_SAMPLE_RATE });
      } catch {
        ctx = new AudioCtx();
      }
      audioCtx = ctx;
      if (ctx.state === 'suspended') {
        await ctx.resume();
      }
      const stream = await navigator.mediaDevices.getUserMedia({
        audio: {
          channelCount: 1,
          echoCancellation: true,
          noiseSuppression: true,
          autoGainControl: true,
        },
      });
      if (gen !== generation) {
        for (const t of stream.getTracks()) t.stop();
        ctx.close().catch(() => {});
        return;
      }
      mediaStream = stream;
      const sampleRate = ctx.sampleRate || 48_000;
      sourceNode = ctx.createMediaStreamSource(stream);
      silentGain = ctx.createGain();
      silentGain.gain.value = 0;

      if (ctx.audioWorklet && typeof ctx.audioWorklet.addModule === 'function') {
        try {
          await ctx.audioWorklet.addModule('/dictation-worklet.js');
          if (gen !== generation) {
            releaseAudio();
            return;
          }
          const worklet = new AudioWorkletNode(ctx, 'kolmogor-dictation-processor', {
            numberOfInputs: 1,
            numberOfOutputs: 1,
            channelCount: 1,
          });
          worklet.port.onmessage = (e) => {
            if (e.data instanceof Float32Array) handlePCMChunk(e.data, sampleRate);
          };
          captureNode = worklet;
          sourceNode.connect(worklet);
          worklet.connect(silentGain);
          silentGain.connect(ctx.destination);
        } catch {
          captureNode = null;
        }
      }

      if (!captureNode && typeof ctx.createScriptProcessor === 'function') {
        const processor = ctx.createScriptProcessor(4096, 1, 1);
        processor.onaudioprocess = (event) => {
          const ch = event.inputBuffer.getChannelData(0);
          if (ch && ch.length) handlePCMChunk(new Float32Array(ch), sampleRate);
        };
        captureNode = processor;
        sourceNode.connect(processor);
        processor.connect(silentGain);
        silentGain.connect(ctx.destination);
      }

      if (!captureNode) {
        throw new Error('Could not start audio capture on this device.');
      }

      openStream(gen);
      state = 'recording';
      startedAt = Date.now();
      if (timerEl) timerEl.textContent = '0:00';
      elapsedTimer = setInterval(() => {
        if (state !== 'recording') return;
        const elapsed = (Date.now() - startedAt) / 1000;
        if (timerEl) timerEl.textContent = formatDictationElapsed(elapsed);
      }, 250);
      maxDurationTimer = setTimeout(() => {
        if (state === 'recording') void stop();
      }, MAX_RECORDING_MS);
      updateUI();
    } catch (err) {
      if (gen !== generation) return;
      releaseAudio();
      closeSocket();
      anchor = null;
      state = 'idle';
      updateUI();
      const name = err?.name || '';
      if (name === 'NotAllowedError' || name === 'PermissionDeniedError') {
        setError('Microphone access was denied. Enable Microphone for Kolmogor in Settings.');
      } else if (name === 'NotFoundError' || name === 'DevicesNotFoundError') {
        setError('No microphone was found on this device.');
      } else {
        setError(err?.message || 'Could not start voice dictation.');
      }
    }
  }

  async function stop() {
    if (state !== 'recording') return;
    const gen = generation;
    const recordedChunks = pcmChunks.slice();
    const savedAnchor = anchor;
    const partialBackup = latestPartial;
    state = 'transcribing';
    releaseAudio();
    updateUI();

    let finalText = '';
    let errorMessage = '';
    try {
      if (ws && !wsFailed && (ws.readyState === WebSocket.OPEN || ws.readyState === WebSocket.CONNECTING)) {
        const result = await new Promise((resolve) => {
          finishResolver = resolve;
          const timer = setTimeout(() => {
            if (finishResolver === resolve) {
              finishResolver = null;
              resolve({ ok: false, error: 'timeout' });
            }
          }, STREAM_FINISH_TIMEOUT_MS);
          const done = (val) => {
            clearTimeout(timer);
            resolve(val);
          };
          finishResolver = done;
          const sendFinish = () => {
            try {
              ws?.send(JSON.stringify({ type: 'finish' }));
            } catch {
              if (finishResolver === done) {
                finishResolver = null;
                done({ ok: false, error: 'send_failed' });
              }
            }
          };
          if (ws.readyState === WebSocket.OPEN) {
            sendFinish();
          } else {
            const prevOpen = ws.onopen;
            ws.onopen = (ev) => {
              prevOpen?.(ev);
              sendFinish();
            };
          }
        });
        if (gen !== generation) return;
        if (result.ok && result.text) {
          finalText = result.text;
        }
      }
      closeSocket();

      // Fallback to batch Parakeet WAV transcription if stream didn't deliver final text.
      if (!finalText && recordedChunks.length > 0 && totalPCMBytes >= 3200) {
        try {
          finalText = await transcribeBatchWAV(recordedChunks);
        } catch (err) {
          if (partialBackup) finalText = partialBackup;
          else errorMessage = err?.message || 'Could not transcribe recording.';
        }
      } else if (!finalText && partialBackup) {
        finalText = partialBackup;
      }
    } finally {
      closeSocket();
    }

    if (gen !== generation) return;
    anchor = null;
    pcmChunks = [];
    totalPCMBytes = 0;
    latestPartial = '';
    state = 'idle';
    updateUI();

    if (finalText) {
      const committed = commitLiveDictation(
        savedAnchor,
        input?.value ?? '',
        input?.selectionStart,
        input?.selectionEnd,
        finalText,
      );
      applyValue(committed);
      input?.focus();
    } else if (errorMessage) {
      setError(errorMessage);
    } else {
      const reverted = cancelLiveDictation(savedAnchor);
      if (reverted) applyValue(reverted);
      setError('No speech detected.');
    }
  }

  function cancel({ revert = true } = {}) {
    if (state === 'idle') return;
    generation++;
    const savedAnchor = anchor;
    if (finishResolver) {
      const resolve = finishResolver;
      finishResolver = null;
      resolve({ ok: false, error: 'cancelled' });
    }
    releaseAudio();
    closeSocket();
    anchor = null;
    pcmChunks = [];
    totalPCMBytes = 0;
    latestPartial = '';
    state = 'idle';
    updateUI();
    if (revert) {
      const reverted = cancelLiveDictation(savedAnchor);
      if (reverted) applyValue(reverted);
    }
  }

  function toggle() {
    if (state === 'idle') void start();
    else if (state === 'recording') void stop();
  }

  function observeManualInput(nextValue) {
    anchor = detachLiveDictationIfEdited(anchor, nextValue);
  }

  if (micButton) {
    micButton.onclick = (event) => {
      event.preventDefault();
      toggle();
    };
  }
  if (cancelButton) {
    cancelButton.onclick = (event) => {
      event.preventDefault();
      cancel({ revert: true });
    };
  }
  updateUI();

  return {
    get state() { return state; },
    get isActive() { return state !== 'idle'; },
    start,
    stop,
    cancel,
    toggle,
    observeManualInput,
  };
}
