#!/usr/bin/env bash
# Rehearses moving the Cloudflare controllers from the six per-group packages
# (family config, api, d1, dns, r2, zero) to the arsvivendi package on a
# throwaway kind cluster:
#
#   1. install the six packages, activate five kinds and create objects;
#   2. add arsvivendi with revisionActivationPolicy Manual (co-owner, no pod);
#   3. hand over: deactivate the six revisions, then activate arsvivendi;
#   4. roll back, then hand over again;
#   5. delete the six Providers and switch arsvivendi to Automatic.
#
# Each step checks which revision controls every object arsvivendi ships, the
# MRD states, the managed resource UIDs, and which pod reconciles new objects.
# All names are synthetic. Managed resources are paused and Observe-only, and
# the ProviderConfigs carry no credentials, so nothing calls Cloudflare.
set -euo pipefail
export LC_ALL=C

OLD_VERSION=${OLD_VERSION:-v2.0.1-arsvivendi.5}
NEW_VERSION=${NEW_VERSION:?set NEW_VERSION to the arsvivendi release tag}
CROSSPLANE_VERSION=${CROSSPLANE_VERSION:-2.4.2}
REGISTRY=${REGISTRY:-ghcr.io/cwahn}
NS=crossplane-system
APP_NS=rehearsal
OLD=(family api d1 dns r2 zero)
NEW=merged
EXPECTED_OBJECTS=145
KINDS=(
    records.dns.upjet-cloudflare.upbound.io
    trusttunnelcloudflareds.zero.upjet-cloudflare.upbound.io
    buckets.r2.upjet-cloudflare.m.upbound.io
    tokens.api.upjet-cloudflare.m.upbound.io
    databases.d1.upjet-cloudflare.m.upbound.io
)
MR_LIST=$(IFS=,; echo "${KINDS[*]}")

# The objects arsvivendi ships: its ProviderConfig CRDs and the MRDs of its
# five managed resource groups. CRDs that MRDs create are owned by the MRDs.
SHIPPED='select((.kind == "CustomResourceDefinition" and (.spec.group | test("^upjet-cloudflare[.](m[.])?upbound[.]io$")))
    or (.kind == "ManagedResourceDefinition" and (.spec.group | test("^(api|d1|dns|r2|zero)[.]upjet-cloudflare[.](m[.])?upbound[.]io$"))))'
CONTROLLER='((.metadata.ownerReferences // []) | map(select(.controller == true) | .name) | first)'

log() { printf '\n== %s\n' "$*"; }
fail() {
    echo "FAIL: $*" >&2
    exit 1
}

diagnose() {
    local rc=$?
    ((rc == 0)) && return
    log "diagnostics (exit $rc)"
    kubectl get providers.pkg.crossplane.io,providerrevisions.pkg.crossplane.io -o wide || true
    kubectl get providerrevisions.pkg.crossplane.io -o json |
        jq -r '.items[] | "\(.metadata.name) \(.spec.desiredState) \([.status.conditions[]? | "\(.type)=\(.status):\(.reason) \(.message // "")"])"' || true
    echo "controllers of the shipped objects:"
    shipped | jq -r ".[] | $CONTROLLER // \"none\"" | sort | uniq -c || true
    kubectl -n "$NS" get deploy,pods -o wide || true
    kubectl -n "$NS" get events --sort-by=.lastTimestamp | tail -40 || true
    kubectl -n "$NS" logs deploy/crossplane --tail=80 || true
}
trap diagnose EXIT

# wait_until <seconds> <what> <command...> retries the command until it succeeds.
wait_until() {
    local timeout=$1 what=$2
    shift 2
    local deadline=$((SECONDS + timeout))
    until "$@"; do
        ((SECONDS < deadline)) || fail "timed out after ${timeout}s waiting for $what"
        sleep 5
    done
}

package_of() {
    if [[ $1 == family ]]; then
        echo "$REGISTRY/provider-family-cloudflare:$OLD_VERSION"
    else
        echo "$REGISTRY/provider-cloudflare-$1:$OLD_VERSION"
    fi
}

revision_of() { kubectl get providers.pkg.crossplane.io "$1" -o jsonpath='{.status.currentRevision}'; }
revisions_json() {
    local p
    for p in "${OLD[@]}"; do jq -n --arg k "$p" --arg v "$(revision_of "old-$p" 2>/dev/null || true)" '{($k): $v}'; done | jq -s add
}

shipped() {
    local crds mrds
    crds=$(kubectl get crd -o json) && mrds=$(kubectl get managedresourcedefinitions.apiextensions.crossplane.io -o json) || return 1
    jq -s "[.[].items[] | $SHIPPED]" <<<"$crds$mrds"
}

# count_where <jq filter over one object> prints how many shipped objects match.
count_where() { shipped | jq --argjson revs "$(revisions_json)" --arg new "$(revision_of "$NEW" 2>/dev/null || true)" "[.[] | select($1)] | length"; }

expect_none() {
    local n
    n=$(count_where "$1")
    [[ $n == 0 ]] || {
        shipped | jq -r --argjson revs "$(revisions_json)" --arg new "$(revision_of "$NEW" 2>/dev/null || true)" \
            ".[] | select($1) | \"  \(.kind) \(.metadata.name) controller=\($CONTROLLER)\"" | head -10 || true
        fail "$2: $n object(s)"
    }
}

# The controller each object has while the six per-group packages run.
# shellcheck disable=SC2016 # $revs is a jq variable.
OLD_CONTROLLER='(if .kind == "CustomResourceDefinition" then $revs.family else $revs[.spec.group | split(".")[0]] end)'

check_old_layout() {
    expect_none "$CONTROLLER != $OLD_CONTROLLER" "not controlled by their per-group revision"
}
check_new_layout() {
    expect_none "$CONTROLLER != \$new" "not controlled by the $NEW revision"
}
check_co_owned() {
    expect_none "(.metadata.ownerReferences // []) | map(select(.name == \$new and .controller != true)) | length == 0" \
        "without a plain owner reference to the $NEW revision"
}
# Predicates for wait_until. A failed kubectl call makes them false.
all_shipped() { [[ $(count_where 'true') == "$EXPECTED_OBJECTS" ]]; }
no_controllers() { all_shipped && [[ $(count_where "$CONTROLLER != null") == 0 ]]; }
old_layout() { all_shipped && [[ $(count_where "$CONTROLLER != $OLD_CONTROLLER") == 0 ]]; }
new_layout() { all_shipped && [[ $(count_where "$CONTROLLER != \$new") == 0 ]]; }

snapshot() {
    {
        kubectl get managedresourcedefinitions.apiextensions.crossplane.io -o json |
            jq -r '.items[] | select(.spec.group | test("^(api|d1|dns|r2|zero)[.]upjet")) | "mrd \(.metadata.name) \(.spec.state)"'
        kubectl get "$MR_LIST" -A -o json | jq -r '.items[] | "mr \(.kind) \(.metadata.namespace // "-")/\(.metadata.name) \(.metadata.uid)"'
        kubectl get providerconfigs.upjet-cloudflare.upbound.io,providerconfigs.upjet-cloudflare.m.upbound.io -A -o json |
            jq -r '.items[] | "pc \(.metadata.namespace // "-")/\(.metadata.name) \(.metadata.uid)"'
    } | sort
}
# check_snapshot fails unless every MRD keeps its state and every object
# recorded before the hand-over keeps its UID.
check_snapshot() {
    local now missing
    now=$(snapshot)
    missing=$(comm -23 <(echo "$BASE") <(echo "$now"))
    [[ -z $missing ]] || {
        echo "$missing" | head -10 || true
        fail "MRD states or object UIDs changed"
    }
    [[ $(grep -c '^mrd ' <<<"$now") == $(grep -c '^mrd ' <<<"$BASE") ]] || fail "the MRD set changed"
}

# create_objects <suffix> creates one paused, Observe-only object of each kind.
create_objects() {
    local s=$1
    kubectl apply -f - <<YAML
apiVersion: dns.upjet-cloudflare.upbound.io/v1alpha1
kind: Record
metadata: {name: "rehearsal-$s", annotations: {crossplane.io/paused: "true"}}
spec: {managementPolicies: [Observe], forProvider: {}, providerConfigRef: {name: synthetic}}
---
apiVersion: zero.upjet-cloudflare.upbound.io/v1alpha1
kind: TrustTunnelCloudflared
metadata: {name: "rehearsal-$s", annotations: {crossplane.io/paused: "true"}}
spec: {managementPolicies: [Observe], forProvider: {}, providerConfigRef: {name: synthetic}}
---
apiVersion: r2.upjet-cloudflare.m.upbound.io/v1alpha1
kind: Bucket
metadata: {name: "rehearsal-$s", namespace: $APP_NS, annotations: {crossplane.io/paused: "true"}}
spec: {managementPolicies: [Observe], forProvider: {}, providerConfigRef: {kind: ProviderConfig, name: synthetic}}
---
apiVersion: api.upjet-cloudflare.m.upbound.io/v1alpha1
kind: Token
metadata: {name: "rehearsal-$s", namespace: $APP_NS, annotations: {crossplane.io/paused: "true"}}
spec: {managementPolicies: [Observe], forProvider: {}, providerConfigRef: {kind: ProviderConfig, name: synthetic}}
---
apiVersion: d1.upjet-cloudflare.m.upbound.io/v1alpha1
kind: Database
metadata: {name: "rehearsal-$s", namespace: $APP_NS, annotations: {crossplane.io/paused: "true"}}
spec: {managementPolicies: [Observe], forProvider: {}, providerConfigRef: {kind: ProviderConfig, name: synthetic}}
YAML
}

# A controller marks a paused object ReconcilePaused, which shows that the
# controller for its kind runs, without any call to Cloudflare.
all_paused() {
    local n
    n=$(kubectl get "$MR_LIST" -A -o json |
        jq --arg n "rehearsal-$1" '[.items[] | select(.metadata.name == $n)
            | select([.status.conditions[]? | select(.type == "Synced" and .reason == "ReconcilePaused")] | length == 1)] | length')
    [[ $n == "${#KINDS[@]}" ]]
}

# deployments_of <revision> prints the runtime Deployments a revision owns.
deployments_of() {
    kubectl -n "$NS" get deploy -o json |
        jq -r --arg r "$1" '.items[] | select(any(.metadata.ownerReferences[]?; .name == $r)) | "\(.metadata.name) \(.status.readyReplicas // 0)"'
}
no_deployment() { [[ -z $(deployments_of "$1") ]]; }
deployment_ready() { deployments_of "$1" | grep -q -E ' [1-9][0-9]*$'; }
revision_healthy() {
    [[ $(kubectl get providerrevisions.pkg.crossplane.io "$1" \
        -o jsonpath='{.status.conditions[?(@.type=="RevisionHealthy")].status}') == True ]]
}
set_state() { kubectl patch providerrevisions.pkg.crossplane.io "$1" --type merge -p "{\"spec\":{\"desiredState\":\"$2\"}}" >/dev/null; }

deactivate_old() {
    local p
    for p in "${OLD[@]}"; do set_state "$(revision_of "old-$p")" Inactive; done
    wait_until 300 "the per-group revisions to release every object" no_controllers
    for p in "${OLD[@]}"; do wait_until 300 "old-$p pod to stop" no_deployment "$(revision_of "old-$p")"; done
}
activate_old() {
    local p
    for p in "${OLD[@]}"; do set_state "$(revision_of "old-$p")" Active; done
    for p in "${OLD[@]}"; do
        wait_until 300 "old-$p to be healthy" revision_healthy "$(revision_of "old-$p")"
        wait_until 300 "old-$p pod" deployment_ready "$(revision_of "old-$p")"
    done
    wait_until 300 "the per-group revisions to control every object" old_layout
}
deactivate_new() {
    set_state "$(revision_of "$NEW")" Inactive
    wait_until 300 "the $NEW revision to release every object" no_controllers
    wait_until 300 "$NEW pod to stop" no_deployment "$(revision_of "$NEW")"
}
activate_new() {
    set_state "$(revision_of "$NEW")" Active
    wait_until 300 "$NEW to be healthy" revision_healthy "$(revision_of "$NEW")"
    wait_until 300 "$NEW pod" deployment_ready "$(revision_of "$NEW")"
    wait_until 300 "the $NEW revision to control every object" new_layout
}

for t in kind helm kubectl jq docker; do command -v "$t" >/dev/null || fail "$t is not installed"; done

log "kind cluster and Crossplane $CROSSPLANE_VERSION"
kind create cluster --name handover --wait 180s
helm repo add crossplane-stable https://charts.crossplane.io/stable >/dev/null
# Like production, activate no MRD by default.
values=$(mktemp)
printf 'provider:\n  defaultActivations: []\n' >"$values"
helm install crossplane crossplane-stable/crossplane --namespace "$NS" --create-namespace \
    --version "$CROSSPLANE_VERSION" --wait --timeout 10m -f "$values"
kubectl -n "$NS" create secret docker-registry ghcr-pull --docker-server=ghcr.io \
    --docker-username="${GHCR_USER:?}" --docker-password="${GHCR_TOKEN:?}" >/dev/null

log "six per-group packages at $OLD_VERSION"
for p in "${OLD[@]}"; do
    skip=true
    [[ $p == family ]] && skip=false
    kubectl apply -f - <<YAML
apiVersion: pkg.crossplane.io/v1
kind: Provider
metadata: {name: old-$p}
spec: {package: "$(package_of "$p")", skipDependencyResolution: $skip}
YAML
done
kubectl wait providers.pkg.crossplane.io --all --for=condition=Healthy --timeout=15m
kubectl apply -f - <<YAML
apiVersion: apiextensions.crossplane.io/v1alpha1
kind: ManagedResourceActivationPolicy
metadata: {name: rehearsal}
spec:
  activate: [$(IFS=,; echo "${KINDS[*]}")]
YAML
for k in "${KINDS[@]}"; do
    wait_until 300 "CRD $k" kubectl get crd "$k"
    kubectl wait crd "$k" --for=condition=Established --timeout=120s >/dev/null
done
kubectl create namespace "$APP_NS"
kubectl apply -f - <<YAML
apiVersion: upjet-cloudflare.upbound.io/v1beta1
kind: ProviderConfig
metadata: {name: synthetic}
spec: {credentials: {source: None}}
---
apiVersion: upjet-cloudflare.m.upbound.io/v1beta1
kind: ProviderConfig
metadata: {name: synthetic, namespace: $APP_NS}
spec: {credentials: {source: None}}
YAML
create_objects before
wait_until 300 "the per-group pods to reconcile the first objects" all_paused before
all_shipped || fail "expected $EXPECTED_OBJECTS shipped objects, found $(count_where 'true')"
check_old_layout
BASE=$(snapshot)
echo "baseline: $(grep -c '^mrd ' <<<"$BASE") MRDs ($(grep -c '^mrd .* Active$' <<<"$BASE") Active), $(grep -c '^mr ' <<<"$BASE") managed resources, $(grep -c '^pc ' <<<"$BASE") ProviderConfigs"

log "PR1: old Providers Manual, $NEW added with Manual"
for p in "${OLD[@]}"; do
    kubectl patch providers.pkg.crossplane.io "old-$p" --type merge -p '{"spec":{"revisionActivationPolicy":"Manual"}}' >/dev/null
done
kubectl apply -f - <<YAML
apiVersion: pkg.crossplane.io/v1beta1
kind: DeploymentRuntimeConfig
metadata: {name: $NEW-runtime}
spec:
  deploymentTemplate:
    spec:
      selector: {}
      template:
        spec:
          containers:
          - name: package-runtime
            args: [--enable-secret-cache=false, --max-reconcile-rate=1]
---
apiVersion: pkg.crossplane.io/v1
kind: Provider
metadata: {name: $NEW}
spec:
  package: "$REGISTRY/provider-cloudflare-arsvivendi:$NEW_VERSION"
  packagePullSecrets: [{name: ghcr-pull}]
  revisionActivationPolicy: Manual
  runtimeConfigRef: {name: $NEW-runtime}
YAML
wait_until 300 "$NEW revision" bash -c "[[ -n \$(kubectl get providers.pkg.crossplane.io $NEW -o jsonpath='{.status.currentRevision}') ]]"
NEW_REV=$(revision_of "$NEW")
wait_until 600 "$NEW revision to be healthy" revision_healthy "$NEW_REV"
state=$(kubectl get providerrevisions.pkg.crossplane.io "$NEW_REV" -o jsonpath='{.spec.desiredState}')
echo "$NEW revision $NEW_REV desiredState='$state'"
[[ $state != Active ]] || fail "$NEW revision is Active before the hand-over"
sleep 30
no_deployment "$NEW_REV" || fail "$NEW started a pod before the hand-over"
check_co_owned
check_old_layout
check_snapshot
echo "ok: $NEW co-owns all $EXPECTED_OBJECTS objects without a pod; per-group revisions still control them"

log "hand-over"
deactivate_old
echo "ok: every object released, per-group pods gone"
activate_new
check_new_layout
check_snapshot
create_objects after
wait_until 300 "$NEW to reconcile new objects" all_paused after
echo "ok: $NEW controls all $EXPECTED_OBJECTS objects; states and UIDs unchanged; its pod reconciles every kind"

log "rollback"
deactivate_new
activate_old
check_old_layout
check_snapshot
create_objects rollback
wait_until 300 "the per-group pods to reconcile new objects" all_paused rollback
echo "ok: per-group revisions control every object again and reconcile every kind"

log "hand-over again"
deactivate_old
activate_new
check_new_layout
check_snapshot
create_objects again
wait_until 300 "$NEW to reconcile new objects" all_paused again
echo "ok"

log "PR2: delete the six Providers, $NEW to Automatic"
for p in "${OLD[@]}"; do kubectl delete providers.pkg.crossplane.io "old-$p" --wait=true --timeout=5m; done
wait_until 300 "per-group revisions to be deleted" bash -c \
    "[[ -z \$(kubectl get providerrevisions.pkg.crossplane.io -o name | grep -v '/$NEW-') ]]"
sleep 60
[[ $(count_where 'true') == "$EXPECTED_OBJECTS" ]] || fail "objects lost after deleting the Providers: $(count_where 'true') left"
check_new_layout
for k in "${KINDS[@]}"; do kubectl get crd "$k" >/dev/null || fail "CRD $k was deleted"; done
check_snapshot
kubectl patch providers.pkg.crossplane.io "$NEW" --type merge -p '{"spec":{"revisionActivationPolicy":"Automatic"}}' >/dev/null
sleep 30
[[ $(revision_of "$NEW") == "$NEW_REV" ]] || fail "switching to Automatic created a new revision"
[[ $(kubectl get providerrevisions.pkg.crossplane.io "$NEW_REV" -o jsonpath='{.spec.desiredState}') == Active ]] ||
    fail "$NEW revision is no longer Active"
create_objects final
wait_until 300 "$NEW to reconcile new objects" all_paused final
kubectl get providers.pkg.crossplane.io,providerrevisions.pkg.crossplane.io
echo "ok: every object, CRD and managed resource survived; $NEW controls all $EXPECTED_OBJECTS"
log "rehearsal passed"
