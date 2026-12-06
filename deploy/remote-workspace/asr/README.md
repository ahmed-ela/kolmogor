# Kolmogor English Voice ASR (`kolmogor-asr`)

Containerized, horizontally scalable English speech-to-text services powered by `sherpa-onnx`:
- **`asr-batch` (port `8787`, HTTP):** **NVIDIA Parakeet TDT 0.6B v2 (INT8 ONNX)** for batch `/transcribe` and fallback.
- **`asr-stream` (port `8788`, WebSocket):** **NVIDIA Nemotron Speech Streaming 0.6B (`560 ms` INT8 ONNX)** for real-time live streaming over `/stream` with native punctuation and capitalization.

## Kubernetes Deployment (Default)
Both services run from a single immutable non-root OCI image (`localhost/kolmogor-asr:v1`) in namespace `kolmogor-asr` with `pod-security: restricted`, `readOnlyRootFilesystem: true`, air-gapped `NetworkPolicy` (`egress: []`, ingress only from `kolmogor-control` / `kolmogor`), and `HorizontalPodAutoscaler` (`1–4` replicas per deployment).

```sh
podman build -t localhost/kolmogor-asr:v1 .
podman save --format oci-archive -o /tmp/kolmogor-asr.oci localhost/kolmogor-asr:v1
sudo k3s ctr images import /tmp/kolmogor-asr.oci
sudo k3s kubectl apply -f ../k3s/asr.yaml
sudo k3s kubectl -n kolmogor-asr get pods,svc,hpa,netpol
```

To scale horizontally across nodes, push `kolmogor-asr:v1` to your private registry, update `image:` in `../k3s/asr.yaml`, and enable `metrics-server` for CPU-driven HPA scaling (or scale directly with `kubectl -n kolmogor-asr scale deployment/asr-stream --replicas=3`).

## Tests
```sh
python3 -m unittest discover -s tests -p 'test_*.py' -v
```
