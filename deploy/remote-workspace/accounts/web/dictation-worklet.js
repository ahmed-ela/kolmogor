class KolmogorDictationProcessor extends AudioWorkletProcessor {
  constructor() {
    super();
    this._chunks = [];
    this._buffered = 0;
    // Flush ~80-100ms chunks at 48kHz (~4096 samples) to keep latency low without flooding messages.
    this._targetSamples = Math.max(1024, Math.round(sampleRate * 0.085));
  }

  process(inputs) {
    const input = inputs[0];
    if (!input || !input.length) return true;
    const ch0 = input[0];
    if (!ch0 || !ch0.length) return true;
    let mono;
    if (input.length === 1) {
      mono = new Float32Array(ch0);
    } else {
      mono = new Float32Array(ch0.length);
      const count = input.length;
      for (let i = 0; i < ch0.length; i++) {
        let sum = 0;
        for (let c = 0; c < count; c++) sum += input[c][i] || 0;
        mono[i] = sum / count;
      }
    }
    this._chunks.push(mono);
    this._buffered += mono.length;
    if (this._buffered >= this._targetSamples) {
      const merged = new Float32Array(this._buffered);
      let offset = 0;
      for (const part of this._chunks) {
        merged.set(part, offset);
        offset += part.length;
      }
      this._chunks.length = 0;
      this._buffered = 0;
      this.port.postMessage(merged, [merged.buffer]);
    }
    return true;
  }
}

registerProcessor('kolmogor-dictation-processor', KolmogorDictationProcessor);
