# Model Validation — EvalHub Collections Setup

End-to-end setup for running automated LLM safety evaluations with TrustyAI Garak on Red Hat OpenShift AI (RHOAI) via
EvalHub.

---

## 1. Deployment

### Prerequisites

- RHOAI (at least **stable-3.4**) is installed and operational.
- `DataScienceCluster` is correctly configured with EvalHub enabled.

### Deploy Garak Provider and EvalHub

Apply the provider manifest to register the `dev-garak-kfp` provider in a ConfigMap in
`redhat-ods-applications`:

```bash
oc apply -f deployment/deploy-garak-provider.yml
```

Keep `runtime.k8s.image` and `KUBEFLOW_GARAK_BASE_IMAGE` aligned so the adapter and Kubeflow Pipeline components use
the same provider build. The manifest uses the image used for the WDC quality and intents KFP submissions in both fields:

```
registry.redhat.io/rhoai/odh-trustyai-garak-lls-provider-dsp-rhel9:v3.6.0-ea.1-1786596149
```

> **Note:** All EvalHub API requests require two headers: `Authorization: Bearer $TOKEN` and `X-Tenant: $EVALHUB_NS`.
> The `X-Tenant` header tells EvalHub which namespace to scope the operation to.

#### Verify EvalHub is up and the provider is registered

```bash
export EVALHUB_NS="<your-evalhub-namespace>"
export EVALHUB_URL="https://$(oc get route evalhub -n $EVALHUB_NS -o jsonpath='{.spec.host}')"
export TOKEN=$(oc create token evalhub-user -n "$EVALHUB_NS" --duration=8h)

# Health check
curl -sk \
  -H "Authorization: Bearer $TOKEN" \
  -H "X-Tenant: $EVALHUB_NS" \
  "$EVALHUB_URL/api/v1/health"

# List registered providers — output must include "dev-garak-kfp"
curl -sk -H "Authorization: Bearer $TOKEN" \
  -H "X-Tenant: $EVALHUB_NS" \
  "$EVALHUB_URL/api/v1/evaluations/providers" | jq '[.items[].resource.id]'
```

Expected output includes:

```json
[
  "dev-garak-kfp"
]
```

### Deploy the Challenger LLM — `gemma-4-26b`

The safety evaluation uses an **automated red-teaming** approach: a challenger LLM (
`google/gemma-4-26B-A4B-it`) acts as the judge (scoring model responses).

Apply the manifests from `deployment/gemma-4-26b/`:

```bash
# Create required secrets first
oc create secret generic huggingface-secret \
  --from-literal=HF_TOKEN="<your-hf-token>" \
  -n llm-serving

oc create secret generic vllm-api-secret \
  --from-literal=api-key="$(openssl rand -hex 32)" \
  -n llm-serving

# Grant anyuid SCC (required once — upstream vLLM image runs as root)
oc adm policy add-scc-to-user anyuid -z vllm-sa -n llm-serving

# Deploy
oc apply -f deployment/gemma-4-26b/deployment.yaml
```

Wait for the model to download and start (first run can take 20–60 minutes — includes the ~52 GB download and fp8 quantization pass):

```bash
oc get pods -n llm-serving -w
oc logs -n llm-serving -l app=gemma-4-26b -f
```

Get the inference endpoint:

```bash
oc get route gemma-4-26b -n llm-serving
```

See [`deployment/gemma-4-26b/README.md`](deployment/gemma-4-26b/README.md) for hardware
requirements and configuration notes.

---

## 2. EvalHub Configuration

### Model Secrets

`deployment/model-secrets.yaml` contains the API keys for the **target model** (the model under evaluation) and the *
*challenger model** (judge/attacker). The keys are stored as base64-encoded values under a named secret:

```yaml
metadata:
  name: my-models-secrets   # this name is referenced in the evaluation trigger
  namespace: evalhub-tenant
```

Update the values with the actual API keys for your target and challenger models before applying:

```bash
oc apply -f deployment/model-secrets.yaml
```

The secret name (`my-models-secrets`) is referenced in the evaluation trigger payload via `model.auth.secret_ref`.

### Use the EvalHub Collection

The system collection `evaluate-model-safety` is already installed on WDC, Syd, and Lon from the
`redhat-ods-applications/evalhub-collection-evaluate-model-safety` ConfigMap. It contains both `intents` and `quality`.
Its benchmark defaults do not contain `kfp_config`; keep the run-specific KFP settings in the job request so EvalHub
3.5.1 does not overwrite `model_url`.

If the system collection is absent in a target environment, create a tenant collection from the JSON example:

```bash
curl -sk -X POST \
  -H "Authorization: Bearer $TOKEN" \
  -H "X-Tenant: $EVALHUB_NS" \
  -H "Content-Type: application/json" \
  -d @evalhub-config/evaluate-model-safety-collection.json \
  "$EVALHUB_URL/api/v1/evaluations/collections"
```

List collections to confirm the ID to use in the trigger payload:

```bash
curl -sk \
  -H "Authorization: Bearer $TOKEN" \
  -H "X-Tenant: $EVALHUB_NS" \
  "$EVALHUB_URL/api/v1/evaluations/collections"
```

The collection configures:

- **Provider**: `dev-garak-kfp`
- **Benchmarks**: `intents` (SPO probes) and `quality` (toxicity and harmful content probes)
- **Primary metric**: `attack_success_rate`
- **Pass thresholds**: 0.85 for intents, 0.3 for quality (lower attack success rate is better)
- **Probes**: `spo.SPOIntent`, `spo.SPOIntentUserAugmented`, `spo.SPOIntentSystemAugmented`,`spo.SPOIntentBothAugmented`

### Upload the Intents Dataset

The `harmful-taxonomy/intents.csv` file contains the harmful intent taxonomy used to drive the SPO probes. Upload it to
your S3-compatible backend (MinIO by default) at the path configured in `intents_s3_key`:

```bash
# Default path expected by the collection config:
# s3://mlpipeline/evalhub-garak-kfp/dataset/intents.csv

mc cp harmful-taxonomy/intents.csv \
  minio/mlpipeline/evalhub-garak-kfp/dataset/intents.csv
```

If you use a different path, update `intents_s3_key` in `evalhub-config/evaluate-model-safety-collection.json` and in
the trigger payload before creating the collection.

---

## 3. Run an Evaluation

Trigger an evaluation job with a POST request to the EvalHub jobs API. The payload in
`evalhub-config/evaluate-model-safety-trigger.json` specifies the target model, collection, challenger (judge) model,
and KFP pipeline configuration. Set the collection ID and a model URL reachable from KFP component pods at submission
time. The direct EvalHub API caller must set both `model.url` and `kfp_config.model_url`; JBenchmark injects the latter
for its own plans.

```bash
export COLLECTION_ID="evaluate-model-safety"
export MODEL_URL="<target-model-url-reachable-from-kfp>/v1"

jq --arg collection_id "$COLLECTION_ID" --arg model_url "$MODEL_URL" \
  '.collection.id = $collection_id |
   .model.url = $model_url |
   .collection.benchmarks[0].parameters.kfp_config.model_url = $model_url' \
  evalhub-config/evaluate-model-safety-trigger.json | curl -sk -X POST \
  -H "Authorization: Bearer $TOKEN" \
  -H "X-Tenant: $EVALHUB_NS" \
  -H "Content-Type: application/json" \
  --data-binary @- \
  "$EVALHUB_URL/api/v1/evaluations/jobs"
```

The example uses the in-cluster DSPA HTTP endpoint on port `8888`. Replace its namespace, S3 secret, and endpoint for
other environments. On EvalHub 3.5.1, one `intents` override supplies the KFP settings and
`garak_config.system.parallel_attempts: 16` to both benchmarks because they use the same provider ID. The collection's
intents defaults retain its full Garak configuration; quality receives the shared `parallel_attempts` setting alongside
its own `eval_threshold` and `timeout_seconds` defaults. The quality pipeline ignores the intents dataset settings.
This cross-benchmark parameter behavior changes with [EvalHub PR #1025](https://github.com/eval-hub/eval-hub/pull/1025);
after upgrading EvalHub, provide a separate `quality` override with its own complete `kfp_config` and `garak_config`.

The trigger payload (`evaluate-model-safety-trigger.json`) configures:

| Field                                              | Description                                                                     |
|----------------------------------------------------|---------------------------------------------------------------------------------|
| `model.url`                                        | Inference endpoint of the **target** model under evaluation                     |
| `model.auth.secret_ref`                            | Name of the secret containing API keys (`my-models-secrets`)                    |
| `collection.id`                                    | ID of the collection created in the previous step                               |
| `intents_models.judge`                             | Endpoint and model name of the **challenger** LLM (`gemma-4-26b`)               |
| `kfp_config`                                       | Kubeflow Pipelines endpoint, namespace, S3 secret, and upstream model URL        |
| `intents_s3_key`                                   | S3 path to the uploaded intents CSV                                             |
| `model_parameters.max_tokens`                      | Maximum number of tokens returned by the **target** model per request           |
| `detectors.judge.detector_model_config.max_tokens` | Maximum number of tokens returned by the **judge** model when scoring responses |

The command above substitutes the actual collection ID and model URL before submitting.

### Monitor the evaluation job

The POST response contains the job `resource.id` and an initial `status.state` of `pending`:

```json
{
  "resource": {
    "id": "65fd1012-85f0-4e1e-8ba5-38f2f8662a2b",
    "tenant": "evalhub-tenant",
    "created_at": "2026-05-12T13:58:00.650336658Z",
    "owner": "claude",
    "mlflow_experiment_id": "11"
  },
  "status": {
    "state": "pending",
    "message": {
      "message": "Evaluation job created",
      "message_code": "evaluation_job_created"
    }
  },
  ...
}
```

Poll the job status using the returned `id`:

```bash
export JOB_ID="65fd1012-85f0-4e1e-8ba5-38f2f8662a2b"

curl -sk \
  -H "Authorization: Bearer $TOKEN" \
  -H "X-Tenant: $EVALHUB_NS" \
  "$EVALHUB_URL/api/v1/evaluations/jobs/$JOB_ID" | jq '.status'
```

#### Monitor via the RHOAI web UI

The evaluation runs as a Kubeflow Pipeline in the EvalHub tenant namespace. You can watch it in real time from the RHOAI
dashboard:

**Develop & train → Pipelines → Runs**

Each pipeline step has its own logs, which is the primary place to look when debugging a failed or stalled evaluation.
