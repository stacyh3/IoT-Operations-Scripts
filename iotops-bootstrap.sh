#!/usr/bin/env bash
set -euo pipefail

trap 'echo "ERROR: command failed at line ${LINENO}: ${BASH_COMMAND}"' ERR

is_wsl() {
    grep -qi microsoft /proc/sys/kernel/osrelease 2>/dev/null
}

require_native_az_in_wsl() {
    local az_path

    az_path=$(command -v az 2>/dev/null || true)
    if [ -z "$az_path" ]; then
        echo "ERROR: Azure CLI (az) is not installed."
        exit 1
    fi

    if is_wsl && [[ "$az_path" == /mnt/* ]]; then
        echo "ERROR: Detected Windows Azure CLI inside WSL: $az_path"
        echo "Azure Arc onboarding must use a native Linux Azure CLI so it can reach the local k3s API server from WSL."
        echo "Install Azure CLI inside WSL and ensure it appears before /mnt/c/... in PATH, then rerun this script."
        exit 1
    fi
}

wait_for_kube_api() {
    local elapsed
    local timeout_seconds

    elapsed=0
    timeout_seconds=120

    until kubectl cluster-info >/dev/null 2>&1; do
        if [ "$elapsed" -ge "$timeout_seconds" ]; then
            echo "ERROR: Kubernetes API is not reachable via the current kubeconfig after ${timeout_seconds}s."
            echo "Check that k3s is running and that ~/.kube/config points to a reachable API server before continuing."
            exit 1
        fi

        echo "Waiting for Kubernetes API... (${elapsed}s)"
        sleep 5
        elapsed=$((elapsed + 5))
    done
}

require_command() {
    local cmd
    local install_hint

    cmd="$1"
    install_hint="$2"

    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "ERROR: Required command '$cmd' is not installed. ${install_hint}"
        exit 1
    fi
}

ensure_provider_registered() {
    local namespace
    local state

    namespace="$1"
    state=$(az provider show --namespace "$namespace" --query registrationState -o tsv 2>/dev/null || true)

    if [ "$state" = "Registered" ]; then
        echo "  Provider $namespace already registered."
        return 0
    fi

    echo "  Registering provider $namespace..."
    az provider register --namespace "$namespace" --wait >/dev/null
}

ensure_extension_installed() {
    local extension

    extension="$1"
    if az extension show --name "$extension" >/dev/null 2>&1; then
        echo "  Upgrading extension $extension..."
        az extension add --name "$extension" --upgrade --allow-preview >/dev/null
    else
        echo "  Installing extension $extension..."
        az extension add --name "$extension" --upgrade --allow-preview >/dev/null
    fi
}

ensure_storage_account() {
    if az storage account show --name "$STORAGE_NAME" --resource-group "$RG_NAME" >/dev/null 2>&1; then
        echo "Storage account $STORAGE_NAME already exists."
    else
        echo "Creating Storage Account..."
        az storage account create \
            --name "$STORAGE_NAME" \
            --resource-group "$RG_NAME" \
            --location "$LOCATION" \
            --sku Standard_LRS \
            --enable-hierarchical-namespace true >/dev/null
    fi

    STORAGE_ID=$(az storage account show \
        --name "$STORAGE_NAME" \
        --resource-group "$RG_NAME" \
        --query id -o tsv)
}

ensure_eventgrid_namespace() {
    if az eventgrid namespace show --name "$EG_NAMESPACE" --resource-group "$RG_NAME" >/dev/null 2>&1; then
        echo "Event Grid namespace $EG_NAMESPACE already exists."
    else
        echo "Creating Event Grid Namespace..."
        az eventgrid namespace create --name "$EG_NAMESPACE" --resource-group "$RG_NAME" --location "$LOCATION" >/dev/null
    fi

    NS_ID=$(az eventgrid namespace show --name "$EG_NAMESPACE" --resource-group "$RG_NAME" --query id -o tsv)
}

ensure_schema_registry() {
    if az iot ops schema registry show --name "$SCHEMA_REGISTRY" --resource-group "$RG_NAME" >/dev/null 2>&1; then
        echo "Schema Registry $SCHEMA_REGISTRY already exists."
    else
        echo "Creating Schema Registry..."
        az iot ops schema registry create \
            --name "$SCHEMA_REGISTRY" \
            --resource-group "$RG_NAME" \
            --location "$LOCATION" \
            --sa-resource-id "$STORAGE_ID" \
            --registry-namespace "$SCHEMA_NAMESPACE" >/dev/null
    fi

    SR_ID=$(az iot ops schema registry show \
        --name "$SCHEMA_REGISTRY" \
        --resource-group "$RG_NAME" \
        --query id -o tsv)
}

ensure_device_registry() {
    if az iot adr ns show --name "$DEVICE_REGISTRY" --resource-group "$RG_NAME" >/dev/null 2>&1; then
        echo "Device Registry $DEVICE_REGISTRY already exists."
    else
        echo "Creating Device Registry..."
        az iot adr ns create \
            --name "$DEVICE_REGISTRY" \
            --resource-group "$RG_NAME" >/dev/null
    fi

    DR_ID=$(az iot adr ns show \
        --name "$DEVICE_REGISTRY" \
        --resource-group "$RG_NAME" \
        --query id -o tsv)
}

ensure_meta_bundle_crd() {
    echo "Ensuring Bundle CRD required by Arc diagnostics..."
    kubectl apply -f - <<'EOF'
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata:
  name: bundles.meta.k8s.io
  annotations:
    api-approved.kubernetes.io: unapproved, experimental-only
spec:
  group: meta.k8s.io
  scope: Cluster
  names:
    plural: bundles
    singular: bundle
    kind: Bundle
    listKind: BundleList
  versions:
  - name: v1
    served: true
    storage: true
    schema:
      openAPIV3Schema:
        type: object
        x-kubernetes-preserve-unknown-fields: true
  - name: v1beta1
    served: true
    storage: false
    schema:
      openAPIV3Schema:
        type: object
        x-kubernetes-preserve-unknown-fields: true
  - name: v1alpha1
    served: true
    storage: false
    schema:
      openAPIV3Schema:
        type: object
        x-kubernetes-preserve-unknown-fields: true
EOF
    kubectl wait --for=condition=Established crd/bundles.meta.k8s.io --timeout=60s

    kubectl apply -f - <<'EOF'
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: diagnostics-operator-meta-bundle-role
rules:
- apiGroups:
  - meta.k8s.io
  resources:
  - bundles
  verbs:
  - create
  - delete
  - get
  - list
  - patch
  - update
  - watch
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: diagnostics-operator-meta-bundle-rolebinding
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: diagnostics-operator-meta-bundle-role
subjects:
- kind: ServiceAccount
  name: diagnostics-operator-controller-manager
  namespace: azure-arc
EOF
}

ensure_trust_manager() {
    echo "Pre-installing trust-manager..."
    helm upgrade --install trust-manager jetstack/trust-manager \
        --namespace cert-manager \
        --set crds.enabled=true \
        --wait \
        --timeout 5m

    kubectl rollout status deployment/trust-manager -n cert-manager --timeout=120s
}

wait_for_arc_connected() {
    local elapsed
    local status
    local timeout_seconds

    elapsed=0
    timeout_seconds=600

    while true; do
        status=$(az connectedk8s show \
            --name "$CLUSTER_NAME" \
            --resource-group "$RG_NAME" \
            --query connectivityStatus -o tsv 2>/dev/null || true)

        if [ "$status" = "Connected" ]; then
            echo "Arc connected cluster is Connected."
            return 0
        fi

        if [ "$elapsed" -ge "$timeout_seconds" ]; then
            echo "ERROR: Arc connected cluster did not become Connected after ${timeout_seconds}s (last status='$status')."
            echo "Check: az connectedk8s show -n $CLUSTER_NAME -g $RG_NAME --query connectivityStatus -o tsv"
            echo "Check: kubectl get pods -n azure-arc"
            return 1
        fi

        echo "Waiting for Arc connected cluster to report Connected... (status='${status:-unknown}', ${elapsed}s)"
        sleep 15
        elapsed=$((elapsed + 15))
    done
}

ensure_aio_initialized() {
    if kubectl get namespace azure-iot-operations >/dev/null 2>&1; then
        echo "Azure IoT Operations appears initialized (namespace azure-iot-operations exists); skipping init."
        return 0
    fi

    echo "Initializing Azure IoT Operations..."
    if ! run_aio_init_with_retry; then
        echo "ERROR: Azure IoT Operations init failed after retry."
        return 1
    fi
}

ensure_aio_runtime() {
    if az iot ops show --name "$AIO_ENV_NAME" --resource-group "$RG_NAME" >/dev/null 2>&1 \
        || kubectl get pods -n azure-iot-operations -o name 2>/dev/null | grep -q 'aio-broker-operator'; then
        echo "Azure IoT Operations runtime appears deployed; skipping create."
        return 0
    fi

    echo "Deploying Azure IoT Operations runtime..."
    az iot ops create \
        --name "$AIO_ENV_NAME" \
        --cluster "$CLUSTER_NAME" \
        --resource-group "$RG_NAME" \
        --sr-resource-id "$SR_ID" \
        --ns-resource-id "$DR_ID" \
        --trust-settings \
            issuerName=arc-diagnostics-extension-root-ca-cluster-issuer \
            issuerKind=ClusterIssuer \
            configMapName=arc-diagnostics-extension-trust-bundle \
            configMapKey=root-certs.pem
}

# -----------------------------
# Configurable variables
# -----------------------------
RG_NAME=${RG_NAME:-aio-k3s-lab-rg}
LOCATION=${LOCATION:-eastus}
CLUSTER_NAME=${CLUSTER_NAME:-aio-k3s-cluster}
AIO_ENV_NAME=${AIO_ENV_NAME:-aio-env}

echo "======================================"
echo " Azure IoT Operations – K3s Deployment"
echo "======================================"

require_native_az_in_wsl
require_command kubectl "Install kubectl before running this script."
require_command helm "Install helm before running this script."
require_command jq "Install jq before running this script."

# -----------------------------
# Azure Login
# -----------------------------
echo "Checking Azure login..."
if ! az account show >/dev/null 2>&1; then
    echo "Logging in..."
    az login --use-device-code
fi

SUB_ID=$(az account show --query id -o tsv)

# -----------------------------
# Deterministic resource names
# -----------------------------
STORAGE_NAME="aio${SUB_ID//-/}${RG_NAME//-/}sa"
STORAGE_NAME=${STORAGE_NAME:0:24}   # Storage account name limit

EG_NAMESPACE="aio-eg-${RG_NAME//-/}"
SCHEMA_REGISTRY="aio-sr-${RG_NAME//-/}"
SCHEMA_NAMESPACE="aio-k3s-ns"
DEVICE_REGISTRY="aio-dr-${RG_NAME//-/}"

# -----------------------------
# Register providers
# -----------------------------
echo "Registering providers..."
ensure_provider_registered "Microsoft.Kubernetes"
ensure_provider_registered "Microsoft.KubernetesConfiguration"
ensure_provider_registered "Microsoft.IoTOperations"
ensure_provider_registered "Microsoft.EventGrid"
ensure_provider_registered "Microsoft.ExtendedLocation"

# -----------------------------
# Install CLI extensions
# -----------------------------
echo "Installing Azure CLI extensions..."
ensure_extension_installed "connectedk8s"
ensure_extension_installed "k8s-extension"
ensure_extension_installed "azure-iot-ops"
ensure_extension_installed "eventgrid"
ensure_extension_installed "azure-iot"

# -----------------------------
# Install kubectl + helm
# -----------------------------
echo "Installing kubectl + helm..."
command -v kubectl >/dev/null || sudo snap install kubectl --classic
command -v helm >/dev/null || sudo snap install helm --classic

# -----------------------------
# Install K3s
# -----------------------------
echo "Installing k3s..."
if ! command -v k3s &> /dev/null; then
    curl -sfL https://get.k3s.io | sh -
fi

echo "Configuring kubeconfig..."
mkdir -p ~/.kube
if [ -L ~/.kube/config ]; then
    rm ~/.kube/config
fi
sudo cp /etc/rancher/k3s/k3s.yaml ~/.kube/config
sudo chown "$USER:$USER" ~/.kube/config
chmod 600 ~/.kube/config
wait_for_kube_api

# -----------------------------
# Create Resource Group
# -----------------------------
echo "Creating resource group..."
az group create --name "$RG_NAME" --location "$LOCATION" --output none

# -----------------------------
# Connect K3s to Azure Arc
# -----------------------------
echo "Connecting cluster to Azure Arc..."
wait_for_ns_cleanup() {
    NS_NAME="$1"
    FORCE_FINALIZE_TIMEOUT=60
    FORCE_FINALIZE_WAIT=0
    WAIT=0

    NS_PHASE=$(kubectl get namespace "$NS_NAME" -o jsonpath='{.status.phase}' 2>/dev/null || true)
    NS_DELETION_TS=$(kubectl get namespace "$NS_NAME" -o jsonpath='{.metadata.deletionTimestamp}' 2>/dev/null || true)

    if [ -z "$NS_PHASE" ]; then
        echo "  $NS_NAME namespace not found."
        return 0
    fi

    if [ -z "$NS_DELETION_TS" ]; then
        echo "  deleting existing $NS_NAME namespace..."
        kubectl delete namespace "$NS_NAME" --ignore-not-found=true --grace-period=0 --force --wait=false >/dev/null 2>&1 || true
    fi

    # Wait up to 90s for natural cleanup; then force-finalize if still stuck
    while [ $WAIT -lt 90 ]; do
        NS_PHASE=$(kubectl get namespace "$NS_NAME" -o jsonpath='{.status.phase}' 2>/dev/null || true)
        if [ -z "$NS_PHASE" ]; then
            echo "  $NS_NAME namespace is gone."
            return 0
        fi
        echo "  $NS_NAME namespace terminating... waiting (${WAIT}s)"
        sleep 10
        WAIT=$((WAIT + 10))
    done

    # After 90s, force-finalize if still present
    NS_PHASE=$(kubectl get namespace "$NS_NAME" -o jsonpath='{.status.phase}' 2>/dev/null || true)
    if [ -z "$NS_PHASE" ]; then
        echo "  $NS_NAME namespace is gone."
        return 0
    fi

    echo "  $NS_NAME stuck after ${WAIT}s; force-finalizing..."
    helm uninstall azure-arc --namespace azure-arc-release --no-hooks >/dev/null 2>&1 || true

    kubectl get extensionconfigs.clusterconfig.azure.com -n "$NS_NAME" -o name --request-timeout=10s 2>/dev/null | while read -r resource_name; do
        kubectl patch "$resource_name" -n "$NS_NAME" --type=merge -p '{"metadata":{"finalizers":[]}}' --request-timeout=10s >/dev/null 2>&1 || true
        kubectl delete "$resource_name" -n "$NS_NAME" --force --grace-period=0 --wait=false --request-timeout=10s >/dev/null 2>&1 || true
    done

    kubectl get namespace "$NS_NAME" -o json 2>/dev/null \
        | jq '.spec.finalizers=[] | .metadata.finalizers=[]' \
        | kubectl replace --raw "/api/v1/namespaces/$NS_NAME/finalize" -f - >/dev/null 2>&1 || true

    # Final wait up to 60s for namespace to vanish
    while [ $FORCE_FINALIZE_WAIT -lt $FORCE_FINALIZE_TIMEOUT ]; do
        NS_PHASE=$(kubectl get namespace "$NS_NAME" -o jsonpath='{.status.phase}' 2>/dev/null || true)
        if [ -z "$NS_PHASE" ]; then
            echo "  $NS_NAME namespace removed after force-finalize."
            return 0
        fi
        echo "  waiting for $NS_NAME removal after force-finalize... (${FORCE_FINALIZE_WAIT}s)"
        sleep 5
        FORCE_FINALIZE_WAIT=$((FORCE_FINALIZE_WAIT + 5))
    done

    echo "ERROR: $NS_NAME namespace is still present after force-finalize within timeout."
    return 1
}

print_arc_health_debug() {
    echo "Arc pod status snapshot:"
    kubectl get pods -n azure-arc -o wide 2>/dev/null || true

    echo "Recent azure-arc events:"
    kubectl get events -n azure-arc --sort-by=.lastTimestamp 2>/dev/null | tail -n 40 || true

    echo "Recent diagnostics-operator logs:"
    kubectl logs -n azure-arc deployment/diagnostics-operator-controller-manager --tail=120 2>/dev/null || true
    kubectl logs -n azure-arc deployment/diagnostics-operator-controller-manager --previous --tail=120 2>/dev/null || true
}

run_aio_init_with_retry() {
    local attempt
    local max_attempts

    attempt=1
    max_attempts=2

    while [ "$attempt" -le "$max_attempts" ]; do
        if az iot ops init \
            --cluster "$CLUSTER_NAME" \
            --resource-group "$RG_NAME" \
            --user-trust; then
            return 0
        fi

        echo "AIO init failed on attempt ${attempt}/${max_attempts}."
        print_arc_health_debug

        if [ "$attempt" -ge "$max_attempts" ]; then
            return 1
        fi

        echo "Repairing Arc connection before retry..."
        az connectedk8s delete \
            --name "$CLUSTER_NAME" \
            --resource-group "$RG_NAME" \
            --yes >/dev/null 2>&1 || true

        wait_for_ns_cleanup "azure-arc"
        wait_for_ns_cleanup "azure-arc-release"

        az connectedk8s connect \
            --name "$CLUSTER_NAME" \
            --resource-group "$RG_NAME"

        attempt=$((attempt + 1))
    done

    return 1
}

CONNECTED_RESOURCE_EXISTS=false
if az connectedk8s show -n "$CLUSTER_NAME" -g "$RG_NAME" >/dev/null 2>&1; then
    CONNECTED_RESOURCE_EXISTS=true
fi

CONNECTED_STATUS=""
if [ "$CONNECTED_RESOURCE_EXISTS" = true ]; then
    CONNECTED_STATUS=$(az connectedk8s show -n "$CLUSTER_NAME" -g "$RG_NAME" --query connectivityStatus -o tsv 2>/dev/null || true)
fi

ARC_NS_PHASE=$(kubectl get namespace azure-arc -o jsonpath='{.status.phase}' 2>/dev/null || true)
ARC_NS_DELETION_TS=$(kubectl get namespace azure-arc -o jsonpath='{.metadata.deletionTimestamp}' 2>/dev/null || true)
ARC_RELEASE_NS_PHASE=$(kubectl get namespace azure-arc-release -o jsonpath='{.status.phase}' 2>/dev/null || true)
ARC_RELEASE_NS_DELETION_TS=$(kubectl get namespace azure-arc-release -o jsonpath='{.metadata.deletionTimestamp}' 2>/dev/null || true)

ARC_NAMESPACES_HEALTHY=false
if [ "$ARC_NS_PHASE" = "Active" ] && [ -z "$ARC_NS_DELETION_TS" ] \
   && [ "$ARC_RELEASE_NS_PHASE" = "Active" ] && [ -z "$ARC_RELEASE_NS_DELETION_TS" ]; then
    ARC_NAMESPACES_HEALTHY=true
fi

if [ "$CONNECTED_RESOURCE_EXISTS" = true ] \
   && [ "$CONNECTED_STATUS" = "Connected" ] \
   && [ "$ARC_NAMESPACES_HEALTHY" = true ]; then
    echo "Cluster already connected and Arc namespaces are healthy."
else
    if [ "$CONNECTED_RESOURCE_EXISTS" = true ]; then
        echo "Connected cluster state is not healthy (status='$CONNECTED_STATUS', azure-arc='$ARC_NS_PHASE', azure-arc-release='$ARC_RELEASE_NS_PHASE'); repairing Arc connection..."
        az connectedk8s delete \
            --name "$CLUSTER_NAME" \
            --resource-group "$RG_NAME" \
            --yes >/dev/null 2>&1 || true
    fi

    # Arc onboarding can fail if either namespace from a previous run is stale.
    echo "Checking for stale Arc namespaces..."
    wait_for_ns_cleanup "azure-arc"
    wait_for_ns_cleanup "azure-arc-release"

    az connectedk8s connect \
        --name "$CLUSTER_NAME" \
        --resource-group "$RG_NAME"
fi

wait_for_arc_connected

# -----------------------------
# Create Storage Account (idempotent)
# -----------------------------
ensure_storage_account

# -----------------------------
# Create Event Grid Namespace (idempotent)
# -----------------------------
ensure_eventgrid_namespace

# -----------------------------
# Create Schema Registry (idempotent)
# -----------------------------
ensure_schema_registry
    
    
# -----------------------------
# Create Device Registry (idempotent)
# -----------------------------
ensure_device_registry
    
# -----------------------------
# Set custom location and cluster features
# -----------------------------

# Resolve Custom Locations OID explicitly to avoid permissions warning
echo "Resolving Custom Locations OID..."
CL_OID=$(az ad sp list \
    --display-name "Custom Locations RP" \
    --query "[0].id" -o tsv 2>/dev/null) || true

echo "Enabling cluster-connect and custom-locations..."
ENABLE_FEATURES_ARGS="--name $CLUSTER_NAME --resource-group $RG_NAME --features cluster-connect custom-locations"
if [ -n "$CL_OID" ]; then
    az connectedk8s enable-features $ENABLE_FEATURES_ARGS --custom-locations-oid $CL_OID
else
    echo "Warning: Could not resolve Custom Locations OID — proceeding without it."
    az connectedk8s enable-features $ENABLE_FEATURES_ARGS
fi

# -----------------------------
# Pre-install cert-manager
# (avoids Arc extension timeout during AIO init)
# -----------------------------
echo "Pre-installing cert-manager..."
helm repo add jetstack https://charts.jetstack.io --force-update
helm repo update

helm upgrade --install cert-manager jetstack/cert-manager \
    --namespace cert-manager \
    --create-namespace \
    --set crds.enabled=true \
    --wait \
    --timeout 5m

echo "Waiting for cert-manager to be ready..."
kubectl rollout status deployment/cert-manager -n cert-manager --timeout=120s
kubectl rollout status deployment/cert-manager-webhook -n cert-manager --timeout=120s
kubectl rollout status deployment/cert-manager-cainjector -n cert-manager --timeout=120s

ensure_trust_manager
ensure_meta_bundle_crd

# -----------------------------
# Verify Arc agents before AIO init
# -----------------------------
echo "Verifying Arc agents are healthy..."
RETRY=0
MAX_RETRIES=12
until kubectl get pods -n azure-arc --field-selector=status.phase=Running \
    -o jsonpath='{.items[*].metadata.name}' | grep -q "config-agent"; do
    if [ $RETRY -ge $MAX_RETRIES ]; then
        echo "ERROR: Arc agents not healthy after $((MAX_RETRIES * 10))s. Check:"
        echo "  kubectl get pods -n azure-arc"
        echo "  kubectl logs -n azure-arc -l app=config-agent --tail=50"
        exit 1
    fi
    echo "  Arc agents not ready yet... (attempt $((RETRY+1))/$MAX_RETRIES)"
    sleep 10
    RETRY=$((RETRY + 1))
done

if kubectl get pods -n azure-arc --no-headers 2>/dev/null | grep -E -q 'CrashLoopBackOff|ImagePullBackOff|ErrImagePull|Error'; then
    echo "ERROR: One or more Arc pods are unhealthy before AIO init. Check:"
    echo "  kubectl get pods -n azure-arc"
    echo "  kubectl get events -n azure-arc --sort-by=.lastTimestamp"
    echo "  kubectl logs -n azure-arc deployment/diagnostics-operator-controller-manager --tail=100"
    exit 1
fi

echo "Arc agents healthy."

# -----------------------------
# Initialize AIO
# -----------------------------
ensure_aio_initialized

# -----------------------------
# Deploy AIO
# -----------------------------
ensure_aio_runtime

echo ""
echo "======================================"
echo " Deployment Complete!"
echo "======================================"
echo "Verify with:"
echo "  kubectl get pods -A"
echo ""
echo "Expected namespaces:"
echo "  azure-iot-operations"
echo "  aio-broker"
echo "  aio-dataflow"
echo "  aio-identity"
