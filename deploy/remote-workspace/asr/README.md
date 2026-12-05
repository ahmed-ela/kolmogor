# Kolmogor Loopback English ASR (`kolmogor-asr`)

Loopback-only English speech-to-text service powered by **NVIDIA Parakeet TDT 0.6B v2 (INT8 ONNX)** via `sherpa-onnx`.

## Architecture
- Runs under unprivileged system user `kolmogor-asr` on the workspace node (`t5810-u01`).
- Binds exclusively to `127.0.0.1:8787` (never exposed publicly).
- `kolmogor-accounts` proxies authenticated requests from `https://accounts.kolmogor.com/api/dictation/{status,transcribe}` after verifying the user's Kolmogor session cookie, `Origin`, rate limits, and payload size (max 10 MiB / 5 minutes).
- Keeps the INT8 model warm in RAM (~1.4 GiB) inside `MemoryMax=4G` and `CPUQuota=600%` bounds.
- Never logs audio payloads or transcript text.

## Install / Upgrade
```sh
sudo /opt/kolmogor-workspace/asr/install
systemctl is-active kolmogor-asr
curl -fsS http://127.0.0.1:8787/health
```

## Tests
```sh
python3 -m unittest discover -s tests -p 'test_*.py'
```
