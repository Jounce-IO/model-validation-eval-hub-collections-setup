set shell := ["bash", "-euo", "pipefail", "-c"]

provider_manifest := "inspect-ai/evalhub-provider-custom-inspectai.yaml"
collection_manifest := "inspect-ai/evalhub-collection-evaluate-model-accuracy.yaml"
provider_configmap := "evalhub-provider-custom-inspectai"
collection_configmap := "evalhub-collection-evaluate-model-accuracy"
namespace := "redhat-ods-applications"

# Confirm the local tools required by every cluster operation are available.
check-tools:
    @command -v oc >/dev/null || { echo "oc is required" >&2; exit 1; }
    @command -v yq >/dev/null || { echo "yq is required" >&2; exit 1; }

# Run one oc command against the selected JBenchmark cluster.
_oc CLUSTER +ARGS: check-tools
    #!/usr/bin/env bash
    set -euo pipefail
    case "{{ CLUSTER }}" in
        mvprd-lon) kubeconfig_var="MVPRD_LON_KUBECONFIG" ;;
        mvprd-syd) kubeconfig_var="MVPRD_SYD_KUBECONFIG" ;;
        mvprd-wdc) kubeconfig_var="MVPRD_WDC_KUBECONFIG" ;;
        dev-mv-us) kubeconfig_var="DEV_MV_US_KUBECONFIG" ;;
        *)
            echo "Unknown cluster: {{ CLUSTER }}" >&2
            echo "Supported clusters: mvprd-lon, mvprd-syd, mvprd-wdc, dev-mv-us" >&2
            exit 1
            ;;
    esac

    kubeconfig_path="${!kubeconfig_var:-}"
    if [ -z "$kubeconfig_path" ]; then
        echo "${kubeconfig_var} is not set for cluster {{ CLUSTER }}" >&2
        exit 1
    fi
    if [ ! -f "$kubeconfig_path" ]; then
        echo "Kubeconfig file does not exist: $kubeconfig_path" >&2
        exit 1
    fi

    export KUBECONFIG="$kubeconfig_path"
    echo "Using kubeconfig: $KUBECONFIG"
    oc {{ ARGS }}

# Validate both ConfigMap manifests, or one MANIFEST, locally without changing the cluster.
validate MANIFEST="": check-tools
    #!/usr/bin/env bash
    set -euo pipefail
    if [ -n "{{ MANIFEST }}" ]; then
        manifests=("{{ MANIFEST }}")
    else
        manifests=("{{ provider_manifest }}" "{{ collection_manifest }}")
    fi

    for manifest in "${manifests[@]}"; do
        if [ ! -f "$manifest" ]; then
            echo "Manifest not found: $manifest" >&2
            exit 1
        fi
        yq eval '.' "$manifest" >/dev/null
        payload="$(mktemp)"
        trap 'rm -f "$payload"' EXIT
        yq -r '.data[]' "$manifest" > "$payload"
        yq eval '.' "$payload" >/dev/null
        rm -f "$payload"
        trap - EXIT
        echo "Validated: $manifest"
    done
    echo "All EvalHub ConfigMap manifests validated successfully."

# Check authentication and connectivity to CLUSTER.
check-connection CLUSTER:
    just _oc "{{ CLUSTER }}" whoami
    just _oc "{{ CLUSTER }}" whoami --show-server
    echo "Connected to {{ CLUSTER }}."

# Apply the EvalHub provider ConfigMap to CLUSTER.
apply-provider CLUSTER:
    just _oc "{{ CLUSTER }}" apply -f "{{ provider_manifest }}"

# Apply the EvalHub collection ConfigMap to CLUSTER.
apply-collection CLUSTER:
    just _oc "{{ CLUSTER }}" apply -f "{{ collection_manifest }}"

# Apply both the provider and collection ConfigMaps to CLUSTER.
apply CLUSTER: validate
    just apply-provider "{{ CLUSTER }}"
    just apply-collection "{{ CLUSTER }}"

# Confirm both ConfigMaps exist in the EvalHub system namespace on CLUSTER.
verify CLUSTER:
    just _oc "{{ CLUSTER }}" get configmap "{{ provider_configmap }}" -n "{{ namespace }}"
    just _oc "{{ CLUSTER }}" get configmap "{{ collection_configmap }}" -n "{{ namespace }}"
