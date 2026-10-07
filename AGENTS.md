# EvalHub Collections Setup

This repository contains OpenShift ConfigMaps that register EvalHub providers and collections for model validation.

See [`inspect-ai/README.md`](inspect-ai/README.md) for the Inspect AI provider and collection workflow and [`garak/README.md`](garak/README.md) for the Garak deployment workflow.

## Update an EvalHub provider or collection

1. Choose one supported cluster and prepare its kubeconfig. The names and environment-variable mapping follow the [Jounce JBenchmark cluster catalog](https://github.com/Jounce-IO/jounce/blob/main/apps/jbenchmark/configs/clusters.json):
   - `mvprd-lon` → `MVPRD_LON_KUBECONFIG`
   - `mvprd-syd` → `MVPRD_SYD_KUBECONFIG`
   - `mvprd-wdc` → `MVPRD_WDC_KUBECONFIG`
   - `dev-mv-us` → `DEV_MV_US_KUBECONFIG`
   - `mvstg-wdc` → `MVSTG_WDC_KUBECONFIG`
2. Log in to the target OpenShift cluster with `oc login --kubeconfig <path>` and export the matching environment variable. Store kubeconfigs under the default `~/.kube` directory. For example:

   ```bash
   export MVPRD_SYD_KUBECONFIG=~/.kube/mvprd-syd-kubeconfig
   oc whoami --kubeconfig "$MVPRD_SYD_KUBECONFIG"
   ```

   Use your normal authenticated `oc login` flow to populate that kubeconfig before running the Justfile commands.

3. Edit the appropriate manifest:
   - `inspect-ai/provider/evalhub-provider-custom-inspectai.yaml` registers the `custom-inspect` provider.
   - `inspect-ai/collection/evalhub-collection-evaluate-model-accuracy.yaml` registers the `evaluate-model-accuracy` collection.
   - `garak/deployment/deploy-garak-provider.yml` registers the `dev-garak-kfp` Garak provider.
4. Keep the ConfigMap namespace as `redhat-ods-applications`, preserve the EvalHub labels, and keep the IDs in the embedded YAML consistent with the metadata labels.
5. Run the Justfile targets from the repository root. Pass the cluster explicitly; do not apply these manifests directly with `oc` from an agent task:

   ```bash
   just validate
   just check-connection mvprd-syd
   just apply-provider mvprd-syd
   just apply-collection mvprd-syd
   # or apply one manifest directly (ConfigMap name and resource type are inferred):
   just apply path/to/manifest.yaml mvprd-syd
   # or apply both defaults:
   just apply mvprd-syd
   ```

6. Verify the resulting ConfigMaps on the same cluster with:

   ```bash
   just verify path/to/manifest.yaml mvprd-syd
   # or verify both default resources:
   just verify mvprd-syd
   ```

The Justfile resolves the selected cluster to its kubeconfig environment variable, prints the selected kubeconfig path, and sets `KUBECONFIG` for each `oc` invocation. Manifest-first `apply` and `verify` commands derive the ConfigMap name from the filename and infer provider versus collection from the manifest's EvalHub discovery label. Apply targets idempotently add that discovery name to the EvalHub custom resource. Confirm the cluster and kubeconfig before running `just apply`.

## Provider/collection consistency

The collection benchmark `provider_id` must match the provider `id` embedded in the provider ConfigMap. The Inspect AI provider ID is `custom-inspect`; its operator discovery label is `custom-inspectai`. Keep these distinct and verify both through `just validate` and `just verify <manifest> <cluster>` (or `just verify <cluster>` for both defaults).

EvalHub accuracy jobs use `experiment_type: EVALHUB_ACCURACY` and collection ID `evaluate-model-accuracy`. Jounce PR 1831 submits complete plans through the JBenchmark API server; do not submit a job from this repository unless the user explicitly asks.

## Validation and review

- Use `just validate` to parse both outer ConfigMap manifests and their embedded YAML payloads locally with `yq`, or pass one manifest path to validate only that file: `just validate inspect-ai/provider/evalhub-provider-custom-inspectai.yaml`.
- Use `just check-connection <cluster>` to verify credentials and the selected OpenShift API connection before applying changes. The command must complete successfully; `oc whoami --show-server` alone only displays the server URL and does not validate credentials.
- Use `just verify <manifest> <cluster>` after applying one manifest to confirm its ConfigMap content, EvalHub readiness, and active discovery registration; use `just verify <cluster>` to verify both defaults.
- Review the diff before applying: `git diff -- inspect-ai garak`.
- Do not commit cluster credentials, tokens, API keys, or generated secrets.
