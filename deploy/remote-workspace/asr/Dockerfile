FROM docker.io/library/python:3.12-slim

ARG PARAKEET_MODEL=sherpa-onnx-nemo-parakeet-tdt-0.6b-v2-int8
ARG NEMOTRON_MODEL=sherpa-onnx-nemotron-speech-streaming-en-0.6b-560ms-int8-2026-04-25
ARG MODEL_BASE_URL=https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    ORT_LOG_SEVERITY_LEVEL=3

RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl bzip2 \
 && groupadd --gid 1000 asr \
 && useradd --uid 1000 --gid 1000 --create-home --shell /usr/sbin/nologin asr \
 && pip install --no-cache-dir \
      "sherpa-onnx==2.0.3" \
      "numpy>=2,<3" \
      "websockets>=14,<16" \
 && mkdir -p /models \
 && curl -fsSL --retry 3 "${MODEL_BASE_URL}/${PARAKEET_MODEL}.tar.bz2" | tar -xj -C /models \
 && mv "/models/${PARAKEET_MODEL}" /models/parakeet-tdt-0.6b-v2-int8 \
 && curl -fsSL --retry 3 "${MODEL_BASE_URL}/${NEMOTRON_MODEL}.tar.bz2" | tar -xj -C /models \
 && mv "/models/${NEMOTRON_MODEL}" /models/nemotron-speech-streaming-en-0.6b-560ms-int8 \
 && chown -R asr:asr /models \
 && apt-get purge -y --auto-remove curl bzip2 \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY --chown=asr:asr asr_server.py asr_stream_server.py /app/
COPY --chown=asr:asr tests /app/tests

USER 1000:1000
EXPOSE 8787 8788
CMD ["python3", "/app/asr_server.py"]
