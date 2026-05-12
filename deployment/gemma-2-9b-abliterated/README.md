# Gemma 2 9B Abliterated Deployment

Deploys [IlyaGusev/gemma-2-9b-it-abliterated](https://huggingface.co/IlyaGusev/gemma-2-9b-it-abliterated) on OpenShift using vLLM.

## Prerequisites

1. A HuggingFace account with access to Gemma models (accept license at https://huggingface.co/google/gemma-2-9b-it)
2. A HuggingFace API token (https://huggingface.co/settings/tokens)

## Deployment

1. Edit `secrets.yaml`:
   - Replace `<YOUR_HUGGINGFACE_TOKEN>` with your HuggingFace token
   - Replace `<YOUR_API_KEY>` with a secure API key (generate with `openssl rand -hex 32`)

2. Apply the manifests:
   ```bash
   oc apply -f secrets.yaml
   oc apply -f deployment.yaml
   ```

3. Wait for the model to download and start (takes 10-15 minutes for initial pull):
   ```bash
   oc get pods -n llm-serving -w
   oc logs -n llm-serving -l app=gemma-2-9b-abliterated -f
   ```

4. Get the inference endpoint:
   ```bash
   oc get route gemma-2-9b-abliterated -n llm-serving
   ```

## Authentication

The endpoint is protected with an API key (configured in `secrets.yaml`). Use it via the `Authorization` header:

```bash
curl -X POST "https://gemma-2-9b.apps.rosa.ta-abeltramo.cdvu.p3.openshiftapps.com/v1/completions" \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer <YOUR_API_KEY>" \
  -d '{
    "model": "gemma-2-9b-it-abliterated",
    "prompt": "Hello!",
    "max_tokens": 50
  }'
```

To rotate the API key:
```bash
oc create secret generic vllm-api-secret \
  --from-literal=api-key="$(openssl rand -hex 32)" \
  -n llm-serving --dry-run=client -o yaml | oc apply -f -
oc rollout restart deployment/gemma-2-9b-abliterated -n llm-serving
```

## Configuration Notes

- **dtype=bfloat16**: Gemma 2 requires bfloat16 (float16 causes numerical instability)
- **max-model-len=8192**: Full Gemma 2 context length
- **kv-cache-dtype=fp8**: Faster inference due to reduced memory bandwidth
- **max-num-seqs=64**: High concurrency for better GPU utilization
- **enable-chunked-prefill**: Improves throughput with mixed prompt lengths
- **gpu-memory-utilization=0.95**: Uses 95% of available VRAM
- **PersistentVolumeClaim (50Gi)**: Caches model files to avoid re-downloading on restart
- **readinessProbe delay=600s**: Model takes ~10 minutes to download on first run

## Hardware Requirements

- GPU: NVIDIA L40S with 48GB VRAM (g6e.2xlarge)
- Model size: ~18GB in bfloat16
- Available context: 8192 tokens
- Storage: 50Gi PVC for model cache
