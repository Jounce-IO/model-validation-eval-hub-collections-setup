set shell := ["bash", "-euo", "pipefail", "-c"]
set positional-arguments

provider_manifest := "inspect-ai/evalhub-provider-custom-inspectai.yaml"
collection_manifest := "inspect-ai/evalhub-collection-evaluate-model-accuracy.yaml"
smoke_collection_manifest := "inspect-ai/evalhub-collection-evaluate-model-accuracy-smoke.yaml"
provider_configmap := "evalhub-provider-custom-inspectai"
collection_configmap := "evalhub-collection-evaluate-model-accuracy"
smoke_collection_configmap := "evalhub-collection-evaluate-model-accuracy-smoke"
provider_discovery_name := "custom-inspectai"
collection_discovery_name := "evaluate-model-accuracy"
smoke_collection_discovery_name := "evaluate-model-accuracy-smoke"
namespace := "redhat-ods-applications"

# Check the local parser used by validate.
check-local-tools:
    @command -v yq >/dev/null || { echo "yq is required" >&2; exit 1; }

# Check tools needed for authenticated cluster operations.
check-cluster-tools:
    @command -v oc >/dev/null || { echo "oc is required" >&2; exit 1; }
    @command -v yq >/dev/null || { echo "yq is required" >&2; exit 1; }
    @command -v jq >/dev/null || { echo "jq is required" >&2; exit 1; }

# Run one oc command against a supported JBenchmark cluster.
_oc CLUSTER +ARGS: check-cluster-tools
    #!/usr/bin/env bash
    set -euo pipefail
    cluster="$1"
    shift
    case "$cluster" in
        mvprd-lon) kubeconfig_var="MVPRD_LON_KUBECONFIG" ;;
        mvprd-syd) kubeconfig_var="MVPRD_SYD_KUBECONFIG" ;;
        mvprd-wdc) kubeconfig_var="MVPRD_WDC_KUBECONFIG" ;;
        dev-mv-us) kubeconfig_var="DEV_MV_US_KUBECONFIG" ;;
        *)
            echo "Unknown cluster: $cluster" >&2
            echo "Supported clusters: mvprd-lon, mvprd-syd, mvprd-wdc, dev-mv-us" >&2
            exit 1
            ;;
    esac

    kubeconfig_path="${!kubeconfig_var:-}"
    if [ -z "$kubeconfig_path" ]; then
        echo "${kubeconfig_var} is not set for cluster $cluster" >&2
        exit 1
    fi
    if [ ! -f "$kubeconfig_path" ]; then
        echo "Kubeconfig file does not exist: $kubeconfig_path" >&2
        exit 1
    fi

    export KUBECONFIG="$kubeconfig_path"
    echo "Using kubeconfig: $KUBECONFIG" >&2
    oc "$@"

# Validate the provider and both collections, or one MANIFEST, without contacting a cluster.
validate MANIFEST="": check-local-tools
    #!/usr/bin/env bash
    set -euo pipefail
    if [ -n "{{ MANIFEST }}" ]; then
        manifests=("{{ MANIFEST }}")
    else
        manifests=("{{ provider_manifest }}" "{{ collection_manifest }}" "{{ smoke_collection_manifest }}")
    fi

    for manifest in "${manifests[@]}"; do
        if [ ! -f "$manifest" ]; then
            echo "Manifest not found: $manifest" >&2
            exit 1
        fi
        yq eval '.' "$manifest" >/dev/null
        if [ "$(yq -r '.kind' "$manifest")" != "ConfigMap" ]; then
            echo "Manifest is not a ConfigMap: $manifest" >&2
            exit 1
        fi
        if [ "$(yq -r '.metadata.namespace' "$manifest")" != "{{ namespace }}" ]; then
            echo "Manifest namespace must be {{ namespace }}: $manifest" >&2
            exit 1
        fi
        if [ "$(yq -r '.data | length' "$manifest")" != "1" ]; then
            echo "Manifest must contain exactly one embedded YAML document: $manifest" >&2
            exit 1
        fi
        payload="$(yq -r '.data[]' "$manifest")"
        yq eval '.' <<<"$payload" >/dev/null
        echo "Validated: $manifest"
    done

    if [ -z "{{ MANIFEST }}" ]; then
        provider_id="$(yq -r '.data[] | from_yaml | .id' "{{ provider_manifest }}")"
        provider_discovery_name="$(yq -r '.metadata.labels["trustyai.opendatahub.io/evalhub-provider-name"]' "{{ provider_manifest }}")"
        if [ "$(yq -r '.metadata.name' "{{ provider_manifest }}")" != "{{ provider_configmap }}" ] || [ "$provider_discovery_name" != "{{ provider_discovery_name }}" ]; then
            echo "Provider ConfigMap name or discovery label is inconsistent" >&2
            exit 1
        fi
        if [ "$provider_id" = "$provider_discovery_name" ]; then
            echo "Provider ID and EvalHub discovery name must remain distinct" >&2
            exit 1
        fi

        provider_metrics="$(yq -r '.data[] | from_yaml | .benchmarks[] | select(.id == "inspect/custom") | .metrics[]' "{{ provider_manifest }}" | sort -u)"
        for collection_spec in \
            "{{ collection_manifest }}:{{ collection_configmap }}:{{ collection_discovery_name }}" \
            "{{ smoke_collection_manifest }}:{{ smoke_collection_configmap }}:{{ smoke_collection_discovery_name }}"; do
            IFS=: read -r current_manifest expected_configmap expected_discovery_name <<<"$collection_spec"
            collection_id="$(yq -r '.data[] | from_yaml | .id' "$current_manifest")"
            collection_discovery_name="$(yq -r '.metadata.labels["trustyai.opendatahub.io/evalhub-collection-name"]' "$current_manifest")"
            if [ "$(yq -r '.metadata.name' "$current_manifest")" != "$expected_configmap" ] || [ "$collection_discovery_name" != "$expected_discovery_name" ] || [ "$collection_id" != "$collection_discovery_name" ]; then
                echo "Collection ConfigMap name, ID, or discovery label is inconsistent: $current_manifest" >&2
                exit 1
            fi
            collection_provider_ids="$(yq -r '.data[] | from_yaml | .benchmarks[].provider_id' "$current_manifest" | sort -u)"
            if [ "$collection_provider_ids" != "$provider_id" ]; then
                echo "Collection provider IDs do not match provider ID '$provider_id' in $current_manifest:" >&2
                echo "$collection_provider_ids" >&2
                exit 1
            fi
            collection_metrics="$(yq -r '.data[] | from_yaml | .benchmarks[].primary_score.metric' "$current_manifest" | sort -u)"
            while IFS= read -r metric; do
                [ -n "$metric" ] || continue
                if ! grep -Fxq -- "$metric" <<<"$provider_metrics"; then
                    echo "Collection metric '$metric' is not declared by provider inspect/custom in $current_manifest" >&2
                    exit 1
                fi
            done <<<"$collection_metrics"
            echo "Validated provider linkage: $expected_discovery_name -> $provider_id"
        done
    fi
    echo "All EvalHub ConfigMap manifests validated successfully."

# Check authentication and connectivity before applying anything.
check-connection CLUSTER:
    just _oc "{{ CLUSTER }}" whoami
    just _oc "{{ CLUSTER }}" whoami --show-server
    echo "Connected to {{ CLUSTER }}."

# Add a discovery name to an EvalHub spec array if it is not already present.
_configure-evalhub-resource CLUSTER FIELD NAME:
    #!/usr/bin/env bash
    set -euo pipefail
    cluster="$1"
    field="$2"
    name="$3"
    evalhub_json="$(just _oc "$cluster" get evalhub evalhub -n "{{ namespace }}" -o json)"
    if jq -e --arg field "$field" --arg name "$name" \
        'getpath(["spec", $field]) // [] | index($name) != null' \
        <<<"$evalhub_json" >/dev/null; then
        echo "EvalHub spec.$field already contains: $name"
        exit 0
    fi

    patch_payload="$(jq -cn --arg field "$field" --arg name "$name" \
        '[{"op":"add","path":("/spec/" + $field + "/-"),"value":$name}]')"
    just _oc "$cluster" patch evalhub evalhub -n "{{ namespace }}" \
        --type=json --patch "$patch_payload"
    echo "Added to EvalHub spec.$field: $name"

# Apply the provider ConfigMap and configure its discovery name.
apply-provider CLUSTER: validate
    just check-connection "{{ CLUSTER }}"
    just _oc "{{ CLUSTER }}" apply -f "{{ provider_manifest }}"
    just _configure-evalhub-resource "{{ CLUSTER }}" providers "{{ provider_discovery_name }}"

# Apply the collection ConfigMap and configure its discovery name.
apply-collection CLUSTER: validate
    just check-connection "{{ CLUSTER }}"
    just _oc "{{ CLUSTER }}" apply -f "{{ collection_manifest }}"
    just _configure-evalhub-resource "{{ CLUSTER }}" collections "{{ collection_discovery_name }}"

# Apply the fast smoke collection and configure its discovery name.
apply-smoke-collection CLUSTER: validate
    just check-connection "{{ CLUSTER }}"
    just _oc "{{ CLUSTER }}" apply -f "{{ smoke_collection_manifest }}"
    just _configure-evalhub-resource "{{ CLUSTER }}" collections "{{ smoke_collection_discovery_name }}"

# Apply both provider and collection after local validation.
apply CLUSTER: validate
    just apply-provider "{{ CLUSTER }}"
    just apply-collection "{{ CLUSTER }}"

# Confirm the ConfigMaps exist and both discovery entries are active.
verify CLUSTER:
    #!/usr/bin/env bash
    set -euo pipefail
    just check-connection "{{ CLUSTER }}"
    just _oc "{{ CLUSTER }}" get configmap "{{ provider_configmap }}" -n "{{ namespace }}"
    just _oc "{{ CLUSTER }}" get configmap "{{ collection_configmap }}" -n "{{ namespace }}"
    evalhub_json="$(just _oc "{{ CLUSTER }}" get evalhub evalhub -n "{{ namespace }}" -o json)"
    phase="$(jq -r '.status.phase // "unknown"' <<<"$evalhub_json")"
    if [ "$phase" != "Ready" ]; then
        echo "EvalHub is not Ready; phase=$phase" >&2
        exit 1
    fi

    for field_and_name in \
        "spec.providers:{{ provider_discovery_name }}" \
        "status.activeProviders:{{ provider_discovery_name }}" \
        "spec.collections:{{ collection_discovery_name }}" \
        "status.activeCollections:{{ collection_discovery_name }}"; do
        field="${field_and_name%%:*}"
        name="${field_and_name#*:}"
        if ! jq -e --arg field "$field" --arg name "$name" \
            'getpath($field | split(".")) // [] | index($name) != null' \
            <<<"$evalhub_json" >/dev/null; then
            echo "EvalHub $field does not contain '$name'" >&2
            exit 1
        fi
        echo "Verified EvalHub $field: $name"
    done
    echo "EvalHub provider and collection are configured and active on {{ CLUSTER }}."

# Confirm the smoke ConfigMap exists and its collection discovery entry is active.
verify-smoke-collection CLUSTER:
    #!/usr/bin/env bash
    set -euo pipefail
    just check-connection "{{ CLUSTER }}"
    just _oc "{{ CLUSTER }}" get configmap "{{ smoke_collection_configmap }}" -n "{{ namespace }}"
    evalhub_json="$(just _oc "{{ CLUSTER }}" get evalhub evalhub -n "{{ namespace }}" -o json)"
    phase="$(jq -r '.status.phase // "unknown"' <<<"$evalhub_json")"
    if [ "$phase" != "Ready" ]; then
        echo "EvalHub is not Ready; phase=$phase" >&2
        exit 1
    fi
    for field in spec.collections status.activeCollections; do
        if ! jq -e --arg field "$field" --arg name "{{ smoke_collection_discovery_name }}" \
            'getpath($field | split(".")) // [] | index($name) != null' \
            <<<"$evalhub_json" >/dev/null; then
            echo "EvalHub $field does not contain '{{ smoke_collection_discovery_name }}'" >&2
            exit 1
        fi
        echo "Verified EvalHub $field: {{ smoke_collection_discovery_name }}"
    done
    echo "EvalHub smoke collection is configured and active on {{ CLUSTER }}."
