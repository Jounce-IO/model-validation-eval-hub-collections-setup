# EvalHub Collections Setup

This repository contains OpenShift ConfigMaps that register EvalHub providers and collections for model validation.

## Update an EvalHub provider or collection

1. Choose one supported cluster and prepare its kubeconfig. The names and environment-variable mapping follow the [Jounce JBenchmark cluster catalog](https://github.com/Jounce-IO/jounce/blob/main/apps/jbenchmark/configs/clusters.json):
   - `mvprd-lon` → `MVPRD_LON_KUBECONFIG`
   - `mvprd-syd` → `MVPRD_SYD_KUBECONFIG`
   - `mvprd-wdc` → `MVPRD_WDC_KUBECONFIG`
   - `dev-mv-us` → `DEV_MV_US_KUBECONFIG`
2. Log in to the target OpenShift cluster with `oc login --kubeconfig <path>` and export the matching environment variable. Store kubeconfigs under the default `~/.kube` directory. For example:

   ```bash
   export MVPRD_SYD_KUBECONFIG=~/.kube/mvprd-syd-kubeconfig
   oc whoami --kubeconfig "$MVPRD_SYD_KUBECONFIG"
   ```

   Use your normal authenticated `oc login` flow to populate that kubeconfig before running the Justfile commands.

3. Edit the appropriate manifest:
   - `inspect-ai/evalhub-provider-custom-inspectai.yaml` registers the `custom-inspect` provider.
   - `inspect-ai/evalhub-collection-evaluate-model-accuracy.yaml` registers the `evaluate-model-accuracy` collection.
   - `garak/deployment/deploy-garak-provider.yml` registers the `dev-garak-kfp` Garak provider.
4. Keep the ConfigMap namespace as `redhat-ods-applications`, preserve the EvalHub labels, and keep the IDs in the embedded YAML consistent with the metadata labels.
5. Run the Justfile targets from the repository root. Pass the cluster explicitly; do not apply these manifests directly with `oc` from an agent task:

   ```bash
   just validate
   just check-connection mvprd-syd
   just apply-provider mvprd-syd
   just apply-collection mvprd-syd
   # or apply both:
   just apply mvprd-syd
   ```

6. Verify the resulting ConfigMaps on the same cluster with:

   ```bash
   just verify mvprd-syd
   ```

The Justfile resolves the selected cluster to its kubeconfig environment variable, prints the selected kubeconfig path, and sets `KUBECONFIG` for each `oc` invocation. Applying an edited manifest updates the existing ConfigMap when its name is unchanged. Confirm the cluster and kubeconfig before running `just apply`.

## Provider/collection consistency

The collection benchmark `provider_id` must match the provider `id` registered in the provider ConfigMap. The current Inspect AI provider manifest uses `custom-inspect`; check the collection manifest's `provider_id` before deployment and update it if the collection is intended to use that provider.

## Validation and review

- Use `just validate` to parse both outer ConfigMap manifests and their embedded YAML payloads locally with `yq`, or pass one manifest path to validate only that file: `just validate inspect-ai/evalhub-provider-custom-inspectai.yaml`.
- Use `just check-connection <cluster>` to verify credentials and the selected OpenShift API connection before applying changes. The command must complete successfully; `oc whoami --show-server` alone only displays the server URL and does not validate credentials.
- Use `just verify <cluster>` after applying to confirm the provider and collection ConfigMaps exist in `redhat-ods-applications`.
- Review the diff before applying: `git diff -- inspect-ai garak`.
- Do not commit cluster credentials, tokens, API keys, or generated secrets.
