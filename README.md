# How to update EvalHub ConfigMaps on OpenShift

Choose the target cluster and prepare its kubeconfig under `~/.kube`:

```bash
export MVPRD_SYD_KUBECONFIG=~/.kube/mvprd-syd-kubeconfig
oc whoami --kubeconfig "$MVPRD_SYD_KUBECONFIG"
```

Edit the provider or collection manifest, then run the Justfile commands from the repository root:

```bash
just validate
just validate inspect-ai/evalhub-provider-custom-inspectai.yaml
just check-connection mvprd-syd
just apply mvprd-syd
just verify mvprd-syd
```

Use one of the supported cluster names as the argument: `mvprd-lon`, `mvprd-syd`, `mvprd-wdc`, or `dev-mv-us`.
The Justfile selects the matching kubeconfig and applies the ConfigMaps to the `redhat-ods-applications` namespace.
`just check-connection <cluster>` authenticates with `oc whoami` before reporting the API server; rerun your `oc login` flow if it reports missing credentials.
