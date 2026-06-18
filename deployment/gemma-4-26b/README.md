# Gemma 4 26B-A4B Deployment

Deploys [google/gemma-4-26B-A4B](https://huggingface.co/google/gemma-4-26B-A4B) on OpenShift using vLLM.
Runs on its own dedicated L40S GPU (the cluster has two).

Gemma 4 26B-A4B is a Mixture-of-Experts model: 26B total parameters, ~4B active per forward pass.
Inference compute cost is similar to a 4B dense model while retaining 26B-scale knowledge.

## Why fp8 is required

The bf16 weights are ~52GB, which exceeds the 48GB L40S. fp8 compresses to ~26GB.
L40S (Ada Lovelace) has native fp8 tensor cores so there is no throughput penalty.

After loading fp8 weights: `0.95 × 48GB = 45.6GB total − ~26GB weights ≈ 19GB for KV cache`.
This comfortably supports `--max-model-len=32768` with room to push toward 64K if needed.

## Why upstream vLLM instead of the Red Hat image

Red Hat RHAIS 3.4-EA2 (the latest available, released 2026-03-31) ships with a transformers
version that predates Gemma 4 model support. The upstream `vllm/vllm-openai:v0.20.2` image
(2026-05-08) is used instead. The image is pinned by digest for reproducibility.

Because the upstream image runs as root, it needs `anyuid` SCC — see prerequisites below.

## Prerequisites

1. Accept the Gemma 4 license at https://huggingface.co/google/gemma-4-26B-A4B
2. `huggingface-secret` and `vllm-api-secret` must exist in `llm-serving`
   (created by `deployments/gemma-2-9b-abliterated/secrets.yaml` — reused here)
3. Grant `anyuid` SCC to the `vllm-sa` service account (one-time, requires cluster-admin):
   ```bash
   oc adm policy add-scc-to-user anyuid -z vllm-sa -n llm-serving
   ```

## Deployment

```bash
oc apply -f deployment.yaml
```

Watch startup (expect 20–60 min on first run for the ~52GB model download):

```bash
oc get pods -n llm-serving -w
oc logs -n llm-serving -l app=gemma-4-26b -f
```

## Usage

```bash
curl -X POST "https://gemma-4-26b.apps.rosa.ta-abeltramo.cdvu.p3.openshiftapps.com/v1/chat/completions" \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer <YOUR_API_KEY>" \
  -d '{
    "model": "gemma-4-26b",
    "messages": [{"role": "user", "content": "Hello!"}],
    "max_tokens": 256
  }'
```

## Troubleshooting

**Pod stuck in `CreateContainerConfigError` / SCC violation**
The `anyuid` SCC grant (prerequisite 3 above) hasn't been applied yet, or was applied to the
wrong service account / namespace.

**Model requires license acceptance**
If HF download fails with a 401/403, accept the Gemma 4 license at
https://huggingface.co/google/gemma-4-26B-A4B and confirm the `HF_TOKEN` in `huggingface-secret`
belongs to that account.

**Increasing context length**
If `vllm-stats.sh` shows low KV cache utilization, increase `--max-model-len` toward `65536`.
