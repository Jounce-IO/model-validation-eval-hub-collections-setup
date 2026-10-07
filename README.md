# How to update EvalHub ConfigMaps on OpenShift

Choose the target cluster and prepare its kubeconfig under `~/.kube`:

```bash
export MVPRD_SYD_KUBECONFIG=~/.kube/mvprd-syd-kubeconfig
oc whoami --kubeconfig "$MVPRD_SYD_KUBECONFIG"
```

Edit the provider or collection manifest, then run the Justfile commands from the repository root:

```bash
just validate
just validate inspect-ai/provider/evalhub-provider-custom-inspectai.yaml
just check-connection mvprd-syd
# Apply or verify one manifest; the filename determines the ConfigMap name.
just apply inspect-ai/provider/evalhub-provider-custom-inspectai.yaml mvprd-syd
just verify inspect-ai/provider/evalhub-provider-custom-inspectai.yaml mvprd-syd
# The one-argument forms apply or verify both default resources.
just apply mvprd-syd
just verify mvprd-syd
```

Use one of the supported cluster names as the cluster argument: `mvprd-lon`, `mvprd-syd`, `mvprd-wdc`, `dev-mv-us`, or `mvstg-wdc`. For staging, set `MVSTG_WDC_KUBECONFIG` to `~/.kube/mvstg-wdc-kubeconfig`.
The Justfile selects the matching kubeconfig, applies the ConfigMaps to the `redhat-ods-applications` namespace, and ensures their discovery names are configured in the EvalHub custom resource.
`just check-connection <cluster>` authenticates with `oc whoami` before reporting the API server; rerun your `oc login` flow if it reports missing credentials.
Manifest-first `just verify <manifest> <cluster>` confirms the manifest's ConfigMap content and active EvalHub registration. `just verify <cluster>` confirms both default resources are configured and active.

Before committing or submitting another evaluation, check for active EvalHub Jobs that are not
owned by an active Argo workflow:

```bash
just find-orphans mvprd-syd
```

The command correlates `submitted_job_id` from active `run-evalhub` workflow logs with active
Kubernetes Jobs in `evalhub-tenant`. It exits successfully when every active job is accounted for,
with exit code 1 when it finds orphan candidates, and with exit code 2 when an active workflow
cannot be mapped safely. Manually submitted EvalHub jobs appear as orphan candidates because they
have no Argo owner; review ownership before deleting them. It also exits with code 1 when an active
workflow has no active EvalHub Jobs, because the workflow may be stuck retaining its model daemon
after all benchmark pods have completed.

After confirming that a candidate is no longer needed, clean up its owning Jobs with the complete
EvalHub job UUID:

```bash
just cleanup-job mvprd-syd 36a41d07-6009-40d1-976e-7fc95d9c2899
```

The command refuses to delete a job linked to an active workflow or while any active workflow has
an unresolved job mapping. It displays the exact scope and requires typing the complete job ID
before deleting. Delete owning Jobs rather than individual pods; otherwise Kubernetes can recreate
the pods. Cleanup is not recoverable except by rerunning the evaluation.

See [`inspect-ai/README.md`](inspect-ai/README.md) for the Inspect AI provider and collection workflow, or [`garak/README.md`](garak/README.md) for the Garak setup.
