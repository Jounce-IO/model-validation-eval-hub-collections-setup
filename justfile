set shell := ["bash", "-euo", "pipefail", "-c"]
set positional-arguments

provider_manifest := "inspect-ai/provider/evalhub-provider-custom-inspectai.yaml"
collection_manifest := "inspect-ai/collection/evalhub-collection-evaluate-model-accuracy.yaml"
single_collection_manifest := "inspect-ai/collection/evalhub-collection-evaluate-model-accuracy-single.yaml"
old_provider_manifest := "inspect-ai/provider/evalhub-provider-custom-inspectai-old.yaml"
old_niah_collection_manifest := "inspect-ai/collection/evalhub-collection-evaluate-model-accuracy-niah-old.yaml"
smoke2_collection_manifest := "inspect-ai/collection/evalhub-collection-evaluate-model-accuracy-smoke2.yaml"
provider_discovery_name := "custom-inspectai"
collection_discovery_name := "evaluate-model-accuracy"
single_collection_discovery_name := "evaluate-model-accuracy-niah"
old_provider_discovery_name := "custom-inspectai-old"
old_niah_collection_discovery_name := "evaluate-model-accuracy-niah-old"
smoke2_collection_discovery_name := "evaluate-model-accuracy-smoke2"
namespace := "redhat-ods-applications"

# Confirm the local tools required by every cluster operation are available.
check-tools:
    @command -v oc >/dev/null || { echo "oc is required" >&2; exit 1; }
    @command -v yq >/dev/null || { echo "yq is required" >&2; exit 1; }
    @command -v jq >/dev/null || { echo "jq is required" >&2; exit 1; }

# Run one oc command against the selected JBenchmark cluster.
_oc CLUSTER +ARGS: check-tools
    #!/usr/bin/env bash
    set -euo pipefail
    cluster="$1"
    shift
    case "$cluster" in
        mvprd-lon) kubeconfig_var="MVPRD_LON_KUBECONFIG" ;;
        mvprd-syd) kubeconfig_var="MVPRD_SYD_KUBECONFIG" ;;
        mvprd-wdc) kubeconfig_var="MVPRD_WDC_KUBECONFIG" ;;
        dev-mv-us) kubeconfig_var="DEV_MV_US_KUBECONFIG" ;;
        mvstg-wdc) kubeconfig_var="MVSTG_WDC_KUBECONFIG" ;;
        *)
            echo "Unknown cluster: $cluster" >&2
            echo "Supported clusters: mvprd-lon, mvprd-syd, mvprd-wdc, dev-mv-us, mvstg-wdc" >&2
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

# Derive a ConfigMap name from a YAML manifest's filename.
_configmap-name MANIFEST:
    #!/usr/bin/env bash
    set -euo pipefail
    filename="$(basename -- "$1")"
    case "$filename" in
        *.yaml|*.yml) printf '%s\n' "${filename%.*}" ;;
        *)
            echo "Manifest must end in .yaml or .yml: $1" >&2
            exit 1
            ;;
    esac

# Add NAME to an EvalHub spec array when it is not already configured.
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

# Apply a manifest, deriving its ConfigMap name and resource type from the manifest.
_apply-evalhub-resource CLUSTER MANIFEST FIELD="" DISCOVERY_NAME="": (validate MANIFEST)
    #!/usr/bin/env bash
    set -euo pipefail
    cluster="$1"
    manifest="$2"
    field="${3:-}"
    discovery_name="${4:-}"
    configmap_name="$(just _configmap-name "$manifest")"

    provider_discovery_name="$(yq -r '.metadata.labels["trustyai.opendatahub.io/evalhub-provider-name"] // ""' "$manifest")"
    collection_discovery_name="$(yq -r '.metadata.labels["trustyai.opendatahub.io/evalhub-collection-name"] // ""' "$manifest")"
    if [ -z "$field" ] && [ -z "$discovery_name" ]; then
        if [ -n "$provider_discovery_name" ] && [ -z "$collection_discovery_name" ]; then
            field="providers"
            discovery_name="$provider_discovery_name"
        elif [ -n "$collection_discovery_name" ] && [ -z "$provider_discovery_name" ]; then
            field="collections"
            discovery_name="$collection_discovery_name"
        else
            echo "Manifest must have exactly one EvalHub provider or collection discovery label: $manifest" >&2
            exit 1
        fi
    elif [ -z "$field" ] || [ -z "$discovery_name" ]; then
        echo "FIELD and DISCOVERY_NAME must either both be supplied or both be omitted" >&2
        exit 1
    fi

    case "$field" in
        providers) label_key="trustyai.opendatahub.io/evalhub-provider-name" ;;
        collections) label_key="trustyai.opendatahub.io/evalhub-collection-name" ;;
        *)
            echo "FIELD must be providers or collections: $field" >&2
            exit 1
            ;;
    esac

    embedded_id="$(yq -r '.data[] | from_yaml | .id' "$manifest")"
    if [ -z "$embedded_id" ] || [ "$embedded_id" = "null" ]; then
        echo "Manifest has no embedded EvalHub resource ID: $manifest" >&2
        exit 1
    fi
    if [ "$field" = "collections" ] && [ "$embedded_id" != "$discovery_name" ]; then
        echo "Collection ID '$embedded_id' must match discovery name '$discovery_name'" >&2
        exit 1
    fi

    generated_manifest="$(mktemp)"
    trap 'rm -f "$generated_manifest"' EXIT
    CONFIGMAP_NAME="$configmap_name" DISCOVERY_NAME="$discovery_name" LABEL_KEY="$label_key" \
        yq eval '.metadata.name = strenv(CONFIGMAP_NAME) | .metadata.labels[strenv(LABEL_KEY)] = strenv(DISCOVERY_NAME)' \
        "$manifest" > "$generated_manifest"
    just _oc "$cluster" apply -f "$generated_manifest"
    just _configure-evalhub-resource "$cluster" "$field" "$discovery_name"

# Verify one deployed ConfigMap's content and its EvalHub registration.
_verify-evalhub-resource CLUSTER MANIFEST FIELD="" DISCOVERY_NAME="":
    #!/usr/bin/env bash
    set -euo pipefail
    cluster="$1"
    manifest="$2"
    field="${3:-}"
    discovery_name="${4:-}"
    configmap_name="$(just _configmap-name "$manifest")"

    provider_discovery_name="$(yq -r '.metadata.labels["trustyai.opendatahub.io/evalhub-provider-name"] // ""' "$manifest")"
    collection_discovery_name="$(yq -r '.metadata.labels["trustyai.opendatahub.io/evalhub-collection-name"] // ""' "$manifest")"
    if [ -z "$field" ] && [ -z "$discovery_name" ]; then
        if [ -n "$provider_discovery_name" ] && [ -z "$collection_discovery_name" ]; then
            field="providers"
            discovery_name="$provider_discovery_name"
        elif [ -n "$collection_discovery_name" ] && [ -z "$provider_discovery_name" ]; then
            field="collections"
            discovery_name="$collection_discovery_name"
        else
            echo "Manifest must have exactly one EvalHub provider or collection discovery label: $manifest" >&2
            exit 1
        fi
    elif [ -z "$field" ] || [ -z "$discovery_name" ]; then
        echo "FIELD and DISCOVERY_NAME must either both be supplied or both be omitted" >&2
        exit 1
    fi

    case "$field" in
        providers)
            label_key="trustyai.opendatahub.io/evalhub-provider-name"
            active_field="activeProviders"
            ;;
        collections)
            label_key="trustyai.opendatahub.io/evalhub-collection-name"
            active_field="activeCollections"
            ;;
        *)
            echo "FIELD must be providers or collections: $field" >&2
            exit 1
            ;;
    esac

    configmap_json="$(just _oc "$cluster" get configmap "$configmap_name" -n "{{ namespace }}" -o json)"
    actual_label="$(jq -r --arg key "$label_key" '.metadata.labels[$key] // ""' <<<"$configmap_json")"
    if [ "$actual_label" != "$discovery_name" ]; then
        echo "ConfigMap $configmap_name has discovery label '$actual_label', expected '$discovery_name'" >&2
        exit 1
    fi
    data_key="$(jq -r '(.data // {} | keys | .[0]) // ""' <<<"$configmap_json")"
    if [ -z "$data_key" ]; then
        echo "ConfigMap $configmap_name has no embedded YAML payload" >&2
        exit 1
    fi
    actual_payload="$(jq -r --arg key "$data_key" '.data[$key]' <<<"$configmap_json")"
    expected_payload="$(yq -r '.data[]' "$manifest")"
    if ! diff -u <(yq -P '.' <<<"$expected_payload") <(yq -P '.' <<<"$actual_payload"); then
        echo "Deployed ConfigMap $configmap_name differs from $manifest" >&2
        exit 1
    fi

    evalhub_json="$(just _oc "$cluster" get evalhub evalhub -n "{{ namespace }}" -o json)"
    phase="$(jq -r '.status.phase // "unknown"' <<<"$evalhub_json")"
    if [ "$phase" != "Ready" ]; then
        echo "EvalHub is not Ready; phase=$phase" >&2
        exit 1
    fi
    for path in "spec.$field" "status.$active_field"; do
        if ! jq -e --arg path "$path" --arg name "$discovery_name" \
            'getpath($path | split(".")) // [] | index($name) != null' \
            <<<"$evalhub_json" >/dev/null; then
            echo "EvalHub $path does not contain '$discovery_name'" >&2
            exit 1
        fi
        echo "Verified EvalHub $path: $discovery_name"
    done
    echo "Verified $field resource $discovery_name from $manifest as ConfigMap $configmap_name."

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
        payload="$(mktemp)"
        trap 'rm -f "$payload"' EXIT
        yq -r '.data[]' "$manifest" > "$payload"
        yq eval '.' "$payload" >/dev/null
        rm -f "$payload"
        trap - EXIT
        echo "Validated: $manifest"
    done

    if [ -z "{{ MANIFEST }}" ]; then
        provider_id="$(yq -r '.data[] | from_yaml | .id' "{{ provider_manifest }}")"
        collection_provider_ids="$(yq -r '.data[] | from_yaml | .benchmarks[].provider_id' "{{ collection_manifest }}" | sort -u)"
        if [ "$collection_provider_ids" != "$provider_id" ]; then
            echo "Collection provider IDs do not match provider ID '$provider_id':" >&2
            echo "$collection_provider_ids" >&2
            exit 1
        fi
        echo "Validated provider linkage: {{ collection_discovery_name }} -> $provider_id"
    fi
    echo "All EvalHub ConfigMap manifests validated successfully."

# Validate the isolated alternate-image provider and its one-benchmark NIAH collection.
validate-old-niah: (validate old_provider_manifest) (validate old_niah_collection_manifest)
    #!/usr/bin/env bash
    set -euo pipefail
    provider_id="$(yq -r '.data[] | from_yaml | .id' "{{ old_provider_manifest }}")"
    collection_provider_ids="$(yq -r '.data[] | from_yaml | .benchmarks[].provider_id' "{{ old_niah_collection_manifest }}" | sort -u)"
    benchmark_count="$(yq -r '.data[] | from_yaml | .benchmarks | length' "{{ old_niah_collection_manifest }}")"
    task="$(yq -r '.data[] | from_yaml | .benchmarks[0].parameters.task' "{{ old_niah_collection_manifest }}")"
    max_context="$(yq -r '.data[] | from_yaml | .benchmarks[0].parameters.task_args.max_context' "{{ old_niah_collection_manifest }}")"
    image="$(yq -r '.data[] | from_yaml | .runtime.k8s.image' "{{ old_provider_manifest }}")"
    expected_image="quay.io/nmmlops/community-inspect-upgrade:latest"
    if [ "$collection_provider_ids" != "$provider_id" ]; then
        echo "Old NIAH collection provider IDs do not match provider ID '$provider_id': $collection_provider_ids" >&2
        exit 1
    fi
    if [ "$benchmark_count" != "1" ] || [ "$task" != "inspect_evals/niah" ]; then
        echo "Old NIAH collection must contain exactly one inspect_evals/niah benchmark" >&2
        exit 1
    fi
    if [ "$max_context" != "32000" ]; then
        echo "Old NIAH collection max_context must be 32000, found: $max_context" >&2
        exit 1
    fi
    if [ "$image" != "$expected_image" ]; then
        echo "Unexpected alternate canary image: $image" >&2
        exit 1
    fi
    echo "Validated alternate-image NIAH linkage: {{ old_niah_collection_discovery_name }} -> $provider_id"

# Validate the two-benchmark BFCL and IFEval smoke collection.
validate-smoke2-collection: (validate smoke2_collection_manifest)
    #!/usr/bin/env bash
    set -euo pipefail
    provider_id="$(yq -r '.data[] | from_yaml | .id' "{{ provider_manifest }}")"
    collection_id="$(yq -r '.data[] | from_yaml | .id' "{{ smoke2_collection_manifest }}")"
    configmap_name="$(yq -r '.metadata.name' "{{ smoke2_collection_manifest }}")"
    filename_configmap_name="$(just _configmap-name "{{ smoke2_collection_manifest }}")"
    discovery_name="$(yq -r '.metadata.labels["trustyai.opendatahub.io/evalhub-collection-name"]' "{{ smoke2_collection_manifest }}")"
    benchmark_count="$(yq -r '.data[] | from_yaml | .benchmarks | length' "{{ smoke2_collection_manifest }}")"
    collection_provider_ids="$(yq -r '.data[] | from_yaml | .benchmarks[].provider_id' "{{ smoke2_collection_manifest }}" | sort -u)"
    tasks="$(yq -r '.data[] | from_yaml | .benchmarks[].parameters.task' "{{ smoke2_collection_manifest }}" | sort)"
    expected_tasks="$(printf '%s\n' inspect_evals/bfcl inspect_evals/ifeval | sort)"

    if [ "$collection_id" != "{{ smoke2_collection_discovery_name }}" ] || \
        [ "$discovery_name" != "$collection_id" ] || \
        [ "$configmap_name" != "$filename_configmap_name" ]; then
        echo "Smoke2 collection IDs and ConfigMap metadata do not match" >&2
        exit 1
    fi
    if [ "$benchmark_count" != "2" ] || [ "$tasks" != "$expected_tasks" ]; then
        echo "Smoke2 collection must contain exactly BFCL and IFEval; found $benchmark_count benchmarks: $tasks" >&2
        exit 1
    fi
    if [ "$collection_provider_ids" != "$provider_id" ]; then
        echo "Smoke2 provider IDs do not match provider ID '$provider_id': $collection_provider_ids" >&2
        exit 1
    fi
    echo "Validated smoke2 collection: $collection_id ($benchmark_count benchmarks) -> $provider_id"

# Check authentication and connectivity to CLUSTER.
check-connection CLUSTER:
    just _oc "{{ CLUSTER }}" whoami
    just _oc "{{ CLUSTER }}" whoami --show-server
    echo "Connected to {{ CLUSTER }}."

# Print active Argo workflow to submitted EvalHub job-ID mappings.
_active-evalhub-links CLUSTER:
    #!/usr/bin/env bash
    set -euo pipefail
    cluster="$1"
    workflows_json="$(just _oc "$cluster" get workflows -n jbenchmark -o json)"
    pods_json="$(just _oc "$cluster" get pods -n jbenchmark \
        -l workflows.argoproj.io/workflow -o json)"
    active_workflows="$(jq -r '
        .items[]
        | select((.status.phase // "") == "Running" or (.status.phase // "") == "Pending")
        | .metadata.name
    ' <<<"$workflows_json")"

    [ -n "$active_workflows" ] || exit 0

    while IFS= read -r workflow; do
        [ -n "$workflow" ] || continue
        run_pods="$(jq -r --arg workflow "$workflow" '
            .items[]
            | select(.metadata.labels["workflows.argoproj.io/workflow"] == $workflow)
            | select((.metadata.annotations["workflows.argoproj.io/node-name"] // "") | contains("run-evalhub"))
            | .metadata.name
        ' <<<"$pods_json")"
        found_job_id=0

        while IFS= read -r pod; do
            [ -n "$pod" ] || continue
            job_ids="$({
                just _oc "$cluster" logs "$pod" -n jbenchmark -c main 2>/dev/null || true
                just _oc "$cluster" logs "$pod" -n jbenchmark -c main --previous 2>/dev/null || true
            } | sed -nE 's/.*submitted_job_id=([0-9a-fA-F-]{36}).*/\1/p' | sort -u)"
            while IFS= read -r job_id; do
                [ -n "$job_id" ] || continue
                printf '%s\t%s\n' "$workflow" "$job_id"
                found_job_id=1
            done <<<"$job_ids"
        done <<<"$run_pods"

        if [ "$found_job_id" -eq 0 ]; then
            printf '%s\t%s\n' "$workflow" "UNKNOWN:no-submitted-job-id"
        fi
    done <<<"$active_workflows"

# Find active EvalHub Kubernetes Jobs that are not linked to an active Argo workflow.
find-orphans CLUSTER:
    #!/usr/bin/env bash
    set -euo pipefail
    cluster="$1"
    links_file="$(mktemp)"
    jobs_file="$(mktemp)"
    pods_file="$(mktemp)"
    trap 'rm -f "$links_file" "$jobs_file" "$pods_file"' EXIT

    just _active-evalhub-links "$cluster" >"$links_file"
    just _oc "$cluster" get jobs -n evalhub-tenant \
        -l component=evaluation-job -o json >"$jobs_file"
    just _oc "$cluster" get pods -n evalhub-tenant \
        -l component=evaluation-job -o json >"$pods_file"

    active_groups="$(jq -r '
        [.items[]
            | select((.status.active // 0) > 0)
            | {
                job_id: (.metadata.labels.job_id // "unknown"),
                created: .metadata.creationTimestamp
            }
        ]
        | group_by(.job_id)[]
        | [.[0].job_id, (length | tostring), (map(.created) | min)]
        | @tsv
    ' "$jobs_file")"

    unknown_links="$(awk -F '\t' '$2 ~ /^UNKNOWN:/ {count++} END {print count+0}' "$links_file")"
    orphan_count=0
    workflow_without_active_jobs=0

    if [ -n "$active_groups" ]; then
        printf '%-18s %-36s %-11s %-24s %s\n' "STATUS" "JOB_ID" "ACTIVE_JOBS" "PODS" "ACTIVE_WORKFLOW"
        while IFS=$'\t' read -r job_id job_count created; do
            [ -n "$job_id" ] || continue
            workflow="$(awk -F '\t' -v id="$job_id" '$2 == id {print $1; exit}' "$links_file")"
            pod_summary="$(jq -r --arg id "$job_id" '
                [.items[]
                    | select((.metadata.labels.job_id // "") == $id)
                    | (.status.phase // "Unknown")
                ]
                | if length == 0 then "none"
                  else group_by(.) | map("\(.[0])=\(length)") | join(",")
                  end
            ' "$pods_file")"

            if [ -n "$workflow" ]; then
                status="IN_USE"
            elif [ "$unknown_links" -gt 0 ]; then
                status="UNKNOWN"
                workflow="active workflow mapping incomplete"
            else
                status="ORPHAN_CANDIDATE"
                workflow="-"
                orphan_count=$((orphan_count + 1))
            fi

            printf '%-18s %-36s %-11s %-24s %s\n' \
                "$status" "$job_id" "$job_count" "$pod_summary" "$workflow"
            printf '  created: %s\n' "$created"
        done <<<"$active_groups"
    else
        echo "No active EvalHub Kubernetes Jobs found on $cluster."
    fi

    while IFS=$'\t' read -r workflow job_id; do
        [ -n "$workflow" ] || continue
        [[ "$job_id" == UNKNOWN:* ]] && continue
        active_count="$(jq -r --arg id "$job_id" '
            [.items[]
                | select((.metadata.labels.job_id // "") == $id)
                | (.status.active // 0)
            ] | add // 0
        ' "$jobs_file")"
        [ "$active_count" -eq 0 ] || continue

        if [ "$workflow_without_active_jobs" -eq 0 ]; then
            echo
            echo "ACTIVE WORKFLOWS WITHOUT ACTIVE EVALHUB JOBS"
            printf '%-20s %-36s %-8s %s\n' "WORKFLOW" "JOB_ID" "JOBS" "PODS"
        fi
        job_count="$(jq -r --arg id "$job_id" '
            [.items[] | select((.metadata.labels.job_id // "") == $id)] | length
        ' "$jobs_file")"
        pod_summary="$(jq -r --arg id "$job_id" '
            [.items[]
                | select((.metadata.labels.job_id // "") == $id)
                | (.status.phase // "Unknown")
            ]
            | if length == 0 then "none"
              else group_by(.) | map("\(.[0])=\(length)") | join(",")
              end
        ' "$pods_file")"
        printf '%-20s %-36s %-8s %s\n' "$workflow" "$job_id" "$job_count" "$pod_summary"
        workflow_without_active_jobs=$((workflow_without_active_jobs + 1))
    done <"$links_file"

    if [ "$unknown_links" -gt 0 ]; then
        echo "Cannot prove orphan status: $unknown_links active workflow(s) have no discoverable submitted_job_id." >&2
        echo "No job is safe to clean automatically until those mappings are resolved." >&2
        exit 2
    fi
    if [ "$orphan_count" -gt 0 ] || [ "$workflow_without_active_jobs" -gt 0 ]; then
        [ "$orphan_count" -eq 0 ] || \
            echo "Found $orphan_count orphan candidate(s). Review ownership before cleanup." >&2
        [ "$workflow_without_active_jobs" -eq 0 ] || \
            echo "Found $workflow_without_active_jobs active workflow(s) with no active EvalHub Jobs; they may be finalizing or stuck while retaining model resources." >&2
        exit 1
    fi
    echo "No orphaned EvalHub Jobs found on $cluster."

# Delete one unowned EvalHub job group after an exact-ID confirmation.
cleanup-job CLUSTER JOB_ID:
    #!/usr/bin/env bash
    set -euo pipefail
    cluster="$1"
    job_id="$2"

    if [[ ! "$job_id" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]; then
        echo "JOB_ID must be a complete EvalHub UUID: $job_id" >&2
        exit 1
    fi

    links_file="$(mktemp)"
    jobs_file="$(mktemp)"
    trap 'rm -f "$links_file" "$jobs_file"' EXIT
    just _active-evalhub-links "$cluster" >"$links_file"

    workflow="$(awk -F '\t' -v id="$job_id" '$2 == id {print $1; exit}' "$links_file")"
    if [ -n "$workflow" ]; then
        echo "Refusing cleanup: EvalHub job $job_id belongs to active workflow $workflow." >&2
        exit 1
    fi
    if awk -F '\t' '$2 ~ /^UNKNOWN:/ {found=1} END {exit !found}' "$links_file"; then
        echo "Refusing cleanup: at least one active workflow has an unresolved EvalHub job ID." >&2
        echo "Run 'just find-orphans $cluster' and resolve the UNKNOWN mapping first." >&2
        exit 1
    fi

    just _oc "$cluster" get jobs -n evalhub-tenant \
        -l "job_id=$job_id" -o json >"$jobs_file"
    job_count="$(jq '.items | length' "$jobs_file")"
    if [ "$job_count" -eq 0 ]; then
        echo "No Kubernetes Jobs found for EvalHub job ID $job_id." >&2
        exit 1
    fi

    active_count="$(jq '[.items[].status.active // 0] | add // 0' "$jobs_file")"
    echo "Cleanup target: $job_id"
    echo "Cluster: $cluster"
    echo "Kubernetes Jobs: $job_count (active: $active_count)"
    echo "This deletes the owning Jobs and their pods; recovery requires rerunning the evaluation."

    confirmation="${EVALHUB_CLEANUP_CONFIRM:-}"
    if [ "$confirmation" != "$job_id" ]; then
        read -r -p "Type the complete job ID to confirm: " confirmation
    fi
    if [ "$confirmation" != "$job_id" ]; then
        echo "Confirmation did not match; no resources were deleted." >&2
        exit 1
    fi

    just _oc "$cluster" delete jobs -n evalhub-tenant \
        -l "job_id=$job_id" --wait=true --timeout=120s

    remaining_jobs="$(just _oc "$cluster" get jobs -n evalhub-tenant \
        -l "job_id=$job_id" -o json | jq '.items | length')"
    remaining_pods="$(just _oc "$cluster" get pods -n evalhub-tenant \
        -l "job_id=$job_id" -o json | jq '.items | length')"
    if [ "$remaining_jobs" -ne 0 ] || [ "$remaining_pods" -ne 0 ]; then
        echo "Cleanup incomplete: jobs=$remaining_jobs pods=$remaining_pods" >&2
        exit 1
    fi
    echo "Deleted EvalHub job group $job_id and verified that no Jobs or pods remain."

# Apply a provider manifest to CLUSTER; the ConfigMap name comes from the filename.
apply-provider CLUSTER MANIFEST="inspect-ai/provider/evalhub-provider-custom-inspectai.yaml" DISCOVERY_NAME="custom-inspectai":
    just check-connection "{{ CLUSTER }}"
    just _apply-evalhub-resource "{{ CLUSTER }}" "{{ MANIFEST }}" providers "{{ DISCOVERY_NAME }}"

# Apply a collection manifest to CLUSTER; the ConfigMap name comes from the filename.
apply-collection CLUSTER MANIFEST="inspect-ai/collection/evalhub-collection-evaluate-model-accuracy.yaml" DISCOVERY_NAME="evaluate-model-accuracy":
    just check-connection "{{ CLUSTER }}"
    just _apply-evalhub-resource "{{ CLUSTER }}" "{{ MANIFEST }}" collections "{{ DISCOVERY_NAME }}"

# Apply the single-benchmark NIAH collection ConfigMap to CLUSTER.
apply-single-collection CLUSTER:
    just apply-collection "{{ CLUSTER }}" "{{ single_collection_manifest }}" "{{ single_collection_discovery_name }}"

# Apply the isolated alternate-image provider to CLUSTER.
apply-old-provider CLUSTER:
    just apply-provider "{{ CLUSTER }}" "{{ old_provider_manifest }}" "{{ old_provider_discovery_name }}"

# Apply the isolated alternate-image NIAH collection to CLUSTER.
apply-old-niah-collection CLUSTER:
    just apply-collection "{{ CLUSTER }}" "{{ old_niah_collection_manifest }}" "{{ old_niah_collection_discovery_name }}"

# Apply the BFCL and IFEval smoke collection to CLUSTER.
apply-smoke2-collection CLUSTER: validate-smoke2-collection
    just apply-collection "{{ CLUSTER }}" "{{ smoke2_collection_manifest }}" "{{ smoke2_collection_discovery_name }}"

# Apply both isolated alternate-image NIAH resources to CLUSTER.
apply-old-niah CLUSTER: validate-old-niah
    just apply-old-provider "{{ CLUSTER }}"
    just apply-old-niah-collection "{{ CLUSTER }}"

# Usage: just apply path/to/file.yaml mvprd-syd. The one-argument form keeps the default apply behavior.
apply ARG1 ARG2="":
    #!/usr/bin/env bash
    set -euo pipefail
    if [ -n "$2" ]; then
        manifest="$1"
        cluster="$2"
        just check-connection "$cluster"
        just _apply-evalhub-resource "$cluster" "$manifest"
    else
        cluster="$1"
        just validate
        just apply-provider "$cluster" "{{ provider_manifest }}" "{{ provider_discovery_name }}"
        just apply-collection "$cluster" "{{ collection_manifest }}" "{{ collection_discovery_name }}"
    fi

# Verify a provider manifest by its filename-derived ConfigMap name and discovery name.
verify-provider CLUSTER MANIFEST DISCOVERY_NAME: (validate MANIFEST)
    just check-connection "{{ CLUSTER }}"
    just _verify-evalhub-resource "{{ CLUSTER }}" "{{ MANIFEST }}" providers "{{ DISCOVERY_NAME }}"

# Verify a collection manifest by its filename-derived ConfigMap name and discovery name.
verify-collection CLUSTER MANIFEST DISCOVERY_NAME: (validate MANIFEST)
    just check-connection "{{ CLUSTER }}"
    just _verify-evalhub-resource "{{ CLUSTER }}" "{{ MANIFEST }}" collections "{{ DISCOVERY_NAME }}"

# Usage: just verify path/to/file.yaml mvprd-syd. The one-argument form verifies the defaults.
verify ARG1 ARG2="":
    #!/usr/bin/env bash
    set -euo pipefail
    if [ -n "$2" ]; then
        manifest="$1"
        cluster="$2"
        just validate "$manifest"
        just check-connection "$cluster"
        just _verify-evalhub-resource "$cluster" "$manifest"
    else
        cluster="$1"
        just verify-provider "$cluster" "{{ provider_manifest }}" "{{ provider_discovery_name }}"
        just verify-collection "$cluster" "{{ collection_manifest }}" "{{ collection_discovery_name }}"
        echo "EvalHub provider and collection are configured and active on $cluster."
    fi

# Confirm the single-benchmark NIAH collection is installed and active on CLUSTER.
verify-single-collection CLUSTER:
    #!/usr/bin/env bash
    set -euo pipefail
    just verify-collection "{{ CLUSTER }}" "{{ single_collection_manifest }}" "{{ single_collection_discovery_name }}"
    configmap_name="$(just _configmap-name "{{ single_collection_manifest }}")"
    benchmark_count="$(just _oc "{{ CLUSTER }}" get configmap "$configmap_name" \
        -n "{{ namespace }}" -o json | jq -r '.data[]' | yq -r '.benchmarks | length')"
    if [ "$benchmark_count" != "1" ]; then
        echo "Single-benchmark collection contains $benchmark_count benchmarks" >&2
        exit 1
    fi
    task="$(just _oc "{{ CLUSTER }}" get configmap "$configmap_name" \
        -n "{{ namespace }}" -o json | jq -r '.data[]' | yq -r '.benchmarks[0].parameters.task')"
    if [ "$task" != "inspect_evals/niah" ]; then
        echo "Single-benchmark collection task is '$task', expected 'inspect_evals/niah'" >&2
        exit 1
    fi
    echo "Verified one NIAH benchmark in {{ single_collection_discovery_name }} on {{ CLUSTER }}."

# Confirm the BFCL and IFEval smoke collection is installed and active on CLUSTER.
verify-smoke2-collection CLUSTER:
    #!/usr/bin/env bash
    set -euo pipefail
    just verify-collection "{{ CLUSTER }}" "{{ smoke2_collection_manifest }}" "{{ smoke2_collection_discovery_name }}"
    configmap_name="$(just _configmap-name "{{ smoke2_collection_manifest }}")"
    collection_payload="$(just _oc "{{ CLUSTER }}" get configmap "$configmap_name" \
        -n "{{ namespace }}" -o json | jq -r '.data[]')"
    collection_id="$(yq -r '.id' <<<"$collection_payload")"
    benchmark_count="$(yq -r '.benchmarks | length' <<<"$collection_payload")"
    tasks="$(yq -r '.benchmarks[].parameters.task' <<<"$collection_payload" | sort)"
    expected_tasks="$(printf '%s\n' inspect_evals/bfcl inspect_evals/ifeval | sort)"
    if [ "$collection_id" != "{{ smoke2_collection_discovery_name }}" ] || \
        [ "$benchmark_count" != "2" ] || [ "$tasks" != "$expected_tasks" ]; then
        echo "Deployed smoke2 collection is incorrect: id=$collection_id benchmarks=$benchmark_count tasks=$tasks" >&2
        exit 1
    fi

    echo "Verified BFCL and IFEval smoke collection on {{ CLUSTER }}."

# Confirm the isolated alternate-image provider and NIAH collection are active on CLUSTER.
verify-old-niah CLUSTER:
    #!/usr/bin/env bash
    set -euo pipefail
    just verify-provider "{{ CLUSTER }}" "{{ old_provider_manifest }}" "{{ old_provider_discovery_name }}"
    just verify-collection "{{ CLUSTER }}" "{{ old_niah_collection_manifest }}" "{{ old_niah_collection_discovery_name }}"
    provider_configmap="$(just _configmap-name "{{ old_provider_manifest }}")"
    collection_configmap="$(just _configmap-name "{{ old_niah_collection_manifest }}")"
    provider_payload="$(just _oc "{{ CLUSTER }}" get configmap "$provider_configmap" -n "{{ namespace }}" -o json | jq -r '.data[]')"
    collection_payload="$(just _oc "{{ CLUSTER }}" get configmap "$collection_configmap" -n "{{ namespace }}" -o json | jq -r '.data[]')"
    provider_id="$(yq -r '.id' <<<"$provider_payload")"
    collection_provider_id="$(yq -r '.benchmarks[0].provider_id' <<<"$collection_payload")"
    benchmark_count="$(yq -r '.benchmarks | length' <<<"$collection_payload")"
    task="$(yq -r '.benchmarks[0].parameters.task' <<<"$collection_payload")"
    max_context="$(yq -r '.benchmarks[0].parameters.task_args.max_context' <<<"$collection_payload")"
    image="$(yq -r '.runtime.k8s.image' <<<"$provider_payload")"
    expected_image="quay.io/nmmlops/community-inspect-upgrade:latest"
    if [ "$provider_id" != "custom-inspect-old" ] || [ "$collection_provider_id" != "$provider_id" ]; then
        echo "Old-image provider linkage is invalid: provider=$provider_id collection=$collection_provider_id" >&2
        exit 1
    fi
    if [ "$benchmark_count" != "1" ] || [ "$task" != "inspect_evals/niah" ]; then
        echo "Old-image collection does not contain exactly one inspect_evals/niah benchmark" >&2
        exit 1
    fi
    if [ "$max_context" != "32000" ]; then
        echo "Alternate-image NIAH collection max_context is '$max_context', expected '32000'" >&2
        exit 1
    fi
    if [ "$image" != "$expected_image" ]; then
        echo "Alternate-image provider uses unexpected image: $image" >&2
        exit 1
    fi
    echo "Verified isolated alternate-image NIAH resources on {{ CLUSTER }}."
