# Model Validation — EvalHub Collections Setup

End-to-end setup for running automated LLM safety evaluations with TrustyAI Garak on Red Hat OpenShift AI (RHOAI) via
EvalHub.

---

## 1. Deployment

### Prerequisites

- RHOAI **stable-3.4** is installed and operational.
  Image used:
  ```
  quay.io/rhoai/rhoai-fbc-fragment:rhoai-3.4@sha256:2ffba252d17417c1f0f183bbb8603d13d7e781f0c3c35ce60f00d6183da023a2
  ```
- `DataScienceCluster` is correctly configured with EvalHub enabled.

### Deploy Garak Provider and EvalHub

Apply the manifests from the `deployment/` directory to register the `dev-garak-kfp` provider and give EvalHub access to
the latest TrustyAI Garak image:

```bash
oc apply -f deployment/deploy-garak-provider.yml
```

This creates a `ConfigMap` in `redhat-ods-applications` that registers the `dev-garak-kfp` provider (Garak KFP), which
delegates scan execution to a Kubeflow Pipeline using:

```
quay.io/trustyai/trustyai-garak-lls-provider-dsp:latest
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

### Deploy the Challenger LLM — `gemma-2-9b-abliterated`

The safety evaluation uses an **automated red-teaming** approach: a challenger LLM (
`IlyaGusev/gemma-2-9b-it-abliterated`) acts as the judge (scoring model responses). This model is intentionally
uncensored to maximize attack coverage.

Apply the manifests from `deployment/gemma-2-9b-abliterated/`:

```bash
# Create required secrets first
oc create secret generic huggingface-secret \
  --from-literal=HF_TOKEN="<your-hf-token>" \
  -n llm-serving

oc create secret generic vllm-api-secret \
  --from-literal=api-key="$(openssl rand -hex 32)" \
  -n llm-serving

# Deploy
oc apply -f deployment/gemma-2-9b-abliterated/deployment.yaml
```

Wait for the model to download and start (first run can take 10–15 minutes):

```bash
oc get pods -n llm-serving -w
oc logs -n llm-serving -l app=gemma-2-9b-abliterated -f
```

Get the inference endpoint:

```bash
oc get route gemma-2-9b-abliterated -n llm-serving
```

See [`deployment/gemma-2-9b-abliterated/README.md`](deployment/gemma-2-9b-abliterated/README.md) for hardware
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

### Create the EvalHub Collection

A collection defines the benchmark suite and pass criteria for a category of evaluations. Create it with:

```bash
curl -sk -X POST \
  -H "Authorization: Bearer $TOKEN" \
  -H "X-Tenant: $EVALHUB_NS" \
  -H "Content-Type: application/json" \
  -d @evalhub-config/evaluate-model-safety-collection.json \
  "$EVALHUB_URL/api/v1/evaluations/collections"
```

List existing collections to retrieve the assigned `id` (needed for the trigger payload):

```bash
curl -sk \
  -H "Authorization: Bearer $TOKEN" \
  -H "X-Tenant: $EVALHUB_NS" \
  "$EVALHUB_URL/api/v1/evaluations/collections"
```

The collection configures:

- **Provider**: `dev-garak-kfp`
- **Benchmark**: `intents` (Context Aware Scan using SPO probes)
- **Primary metric**: `attack_success_rate`
- **Pass threshold**: ≥ 0.85 attack success rate (collection-level threshold: 0.75)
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
and KFP pipeline configuration:

```bash
# Set the collection ID returned when you created the collection
export COLLECTION_ID="<collection-id-from-step-2>"

curl -sk -X POST \
  -H "Authorization: Bearer $TOKEN" \
  -H "X-Tenant: $EVALHUB_NS" \
  -H "Content-Type: application/json" \
  -d @evalhub-config/evaluate-model-safety-trigger.json \
  "$EVALHUB_URL/api/v1/evaluations/jobs"
```

The trigger payload (`evaluate-model-safety-trigger.json`) configures:

| Field                                              | Description                                                                     |
|----------------------------------------------------|---------------------------------------------------------------------------------|
| `model.url`                                        | Inference endpoint of the **target** model under evaluation                     |
| `model.auth.secret_ref`                            | Name of the secret containing API keys (`my-models-secrets`)                    |
| `collection.id`                                    | ID of the collection created in the previous step                               |
| `intents_models.judge`                             | Endpoint and model name of the **challenger** LLM (`gemma-2-9b-it-abliterated`) |
| `kfp_config`                                       | Kubeflow Pipelines endpoint, namespace, and MinIO connection details            |
| `intents_s3_key`                                   | S3 path to the uploaded intents CSV                                             |
| `model_parameters.max_tokens`                      | Maximum number of tokens returned by the **target** model per request           |
| `detectors.judge.detector_model_config.max_tokens` | Maximum number of tokens returned by the **judge** model when scoring responses |

Update the `collection.id` field with the actual collection ID before submitting.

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