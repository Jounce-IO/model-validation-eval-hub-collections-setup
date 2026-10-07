# Model Validation — EvalHub Collections Setup

End-to-end setup for running model evaluations with Inspect AI on Red Hat OpenShift AI (RHOAI) via
EvalHub.

## 1. Deployment

### Prerequisites

- RHOAI is installed and operational.
- EvalHub is enabled in the `DataScienceCluster`.
- The target cluster kubeconfig is available under `~/.kube`.

### Select and verify the OpenShift cluster

The repository supports the cluster names and kubeconfig variables documented in the
[JBenchmark cluster catalog](https://github.com/Jounce-IO/jounce/blob/main/apps/jbenchmark/configs/clusters.json):

| Cluster | Kubeconfig environment variable |
|---|---|
| `mvprd-lon` | `MVPRD_LON_KUBECONFIG` |
| `mvprd-syd` | `MVPRD_SYD_KUBECONFIG` |
| `mvprd-wdc` | `MVPRD_WDC_KUBECONFIG` |
| `dev-mv-us` | `DEV_MV_US_KUBECONFIG` |

Store kubeconfigs under `~/.kube`. For example:

```bash
export MVPRD_SYD_KUBECONFIG=~/.kube/mvprd-syd-kubeconfig
just check-connection mvprd-syd
```

The connection check must complete successfully before applying a ConfigMap. It confirms the
authenticated OpenShift user and the API server selected by the cluster argument.

### Deploy the Inspect AI Provider and EvalHub

Run the Justfile commands from the repository root. The cluster argument selects the target
OpenShift cluster:

```bash
just validate
just check-connection mvprd-syd
just apply-provider mvprd-syd
```

## 2. EvalHub Configuration

### Provider and collection ConfigMaps

Both ConfigMaps are installed in the `redhat-ods-applications` namespace:

| Manifest | ConfigMap | EvalHub discovery name | Embedded resource ID |
|---|---|---|---|
| `provider/evalhub-provider-custom-inspectai.yaml` | `evalhub-provider-custom-inspectai` | `custom-inspectai` | Provider `custom-inspect` |
| `collection/evalhub-collection-evaluate-model-accuracy.yaml` | `evalhub-collection-evaluate-model-accuracy` | `evaluate-model-accuracy` | Collection `evaluate-model-accuracy` |

The provider manifest configures the Inspect AI runtime and its supported benchmarks, including
Petri, Bloom, and inspect-evals tasks. The collection manifest selects the accuracy benchmarks and
their pass thresholds, including GSM8K, MMLU Pro, GPQA Diamond, HumanEval, MBPP, IFEval, and BFCL.
NIAH is intentionally excluded because its unmeasured grid metrics are not compatible with the
current provider adapter's strict JSON result serialization.

Every collection benchmark uses `provider_id: custom-inspect`, matching the embedded provider ID.
The provider's discovery label is `custom-inspectai`; this is the name that must appear in the
EvalHub custom resource's configured and active provider lists.

### Create or update the EvalHub Collection

The collection defines the Inspect AI benchmark suite and pass thresholds. Apply it with:

```bash
just apply-collection mvprd-syd
```

To validate only the provider or collection manifest before applying:

```bash
just validate inspect-ai/provider/evalhub-provider-custom-inspectai.yaml
just validate inspect-ai/collection/evalhub-collection-evaluate-model-accuracy.yaml
```

The Justfile resolves the cluster argument to its kubeconfig environment variable, sets
`KUBECONFIG`, applies the ConfigMap in `redhat-ods-applications`, and idempotently adds the
resource's discovery name to `EvalHub.spec.providers` or `EvalHub.spec.collections`. A ConfigMap
alone is not active until its discovery name is present in the EvalHub custom resource.

## 3. Run an Evaluation

Job submission is implemented by
[Jounce PR 1831](https://github.com/Jounce-IO/jounce/pull/1831). Its CLI submits a complete plan to
the JBenchmark API server; the API server creates and executes the EvalHub workflow. This
configuration repository does not submit jobs directly.

For this collection, the relevant plan fields are:

```json
{
  "experiment_type": "EVALHUB_ACCURACY",
  "experiment_config": {
    "client_configs": [
      {
        "type": "evalhub",
        "collection": {"id": "evaluate-model-accuracy"}
      }
    ]
  }
}
```

This is a fragment, not a complete plan. The complete plan must also include `name`,
`created_by_user`, `deployment_configs`, and the remaining EvalHub client settings described by
the JBenchmark schema.
From a checkout of PR 1831, submit a prepared plan through the JBenchmark API with:

```bash
uv run scripts/run_evalhub_experiment.py --plan-file /path/to/evalhub-accuracy-plan.json
```

Do not submit until `just verify <cluster>` confirms that both the provider and collection are
configured and active.

### Verify the deployment

After applying, verify both ConfigMaps on the same cluster:

```bash
just verify mvprd-syd
```

The command verifies the ConfigMaps, the EvalHub `Ready` phase, and both resources in the
configured and active lists. A failure means the resource is missing or reconciliation has not
completed.

## 4. Alternate-image NIAH comparison

For a controlled NIAH comparison, this repository includes an isolated provider and collection:

| Manifest | ConfigMap | EvalHub discovery name | Embedded resource ID |
|---|---|---|---|
| `provider/evalhub-provider-custom-inspectai-old.yaml` | `evalhub-provider-custom-inspectai-old` | `custom-inspectai-old` | Provider `custom-inspect-old` |
| `collection/evalhub-collection-evaluate-model-accuracy-niah-old.yaml` | `evalhub-collection-evaluate-model-accuracy-niah-old` | `evaluate-model-accuracy-niah-old` | Collection `evaluate-model-accuracy-niah-old` |

The canary provider currently uses `quay.io/nmmlops/community-inspect-upgrade:latest` and otherwise
keeps the current provider's entrypoint and resource requests. The collection contains only
`inspect_evals/niah` and points to `custom-inspect-old`, so it does not replace or alter the
production provider or collection. The resource IDs retain the `old` suffix so the existing
isolated canary can be updated without creating another EvalHub resource.

The collection sets `task_args.max_context: 32000`, below the Qwen3-8B endpoint's 40,960-token
limit. Experiment plans should reference only the collection ID; embedding `benchmarks` in a plan
creates an inline override and bypasses the benchmark parameters registered by this ConfigMap.

Validate locally first:

```bash
just validate-old-niah
```

Only when an alternate-image cluster comparison is explicitly required, apply and verify it with:

```bash
just apply-old-niah mvprd-syd
just verify-old-niah mvprd-syd
```

Because `latest` is mutable, this canary is suitable for short-lived debugging but should be pinned
to an immutable digest before it is used as release evidence. The test determines whether this
upgrade image filters NIAH's non-finite metrics before result serialization.
