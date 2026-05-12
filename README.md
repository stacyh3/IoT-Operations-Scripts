# IoT Operations Scripts

Automation scripts for bootstrapping a local K3s cluster and deploying Azure IoT Operations with Azure Arc integration.

## Quick Start

Run this from a Linux shell (or WSL with native Linux `az`):

```bash
chmod +x ./iotops-bootstrap.sh
./iotops-bootstrap.sh
```

Run with custom target settings:

```bash
RG_NAME=my-aio-rg \
LOCATION=westus2 \
CLUSTER_NAME=my-k3s-arc \
AIO_ENV_NAME=my-aio-env \
./iotops-bootstrap.sh
```

Post-deploy spot checks:

```bash
az connectedk8s show -n "$CLUSTER_NAME" -g "$RG_NAME" --query connectivityStatus -o tsv
kubectl get pods -n azure-arc
kubectl get pods -n azure-iot-operations
```

## Repository Contents

- `iotops-bootstrap.sh`: End-to-end bootstrap and deployment script for K3s + Azure Arc + Azure IoT Operations.
- `get-edit.sh`: Convenience installer for the latest `edit` binary from the Microsoft `edit` GitHub releases.

## What `iotops-bootstrap.sh` Does

This script provisions and validates the full control-plane path needed for Azure IoT Operations on a local K3s host:

1. Validates required CLIs and execution context.
1. Ensures Azure login and subscription context.
1. Registers required Azure resource providers.
1. Installs/upgrades Azure CLI extensions.
1. Installs K3s (if missing) and configures kubeconfig.
1. Creates/uses Azure resources (resource group, storage, Event Grid namespace, schema registry, device registry).
1. Connects K3s to Azure Arc and repairs stale Arc state when needed.
1. Enables Arc cluster features (`cluster-connect`, `custom-locations`).
1. Pre-installs cert-manager and trust-manager.
1. Applies a required diagnostics CRD/RBAC for Arc diagnostics.
1. Initializes Azure IoT Operations.
1. Deploys Azure IoT Operations runtime.

The script is designed to be mostly idempotent and safe to rerun.

## Architecture Overview

```mermaid
flowchart LR
  subgraph LocalHost[Local Linux or WSL Host]
    U[Operator]
    S[iotops-bootstrap.sh]
    K[K3s Cluster]
    A[azure-arc namespace]
    C[cert-manager + trust-manager]
    I[Azure IoT Operations Runtime]
  end

  subgraph Azure[Azure Subscription]
    ARC[Azure Arc Connected Cluster]
    RG[Resource Group]
    SA[Storage Account (HNS)]
    EG[Event Grid Namespace]
    SR[Schema Registry]
    DR[Device Registry]
  end

  U --> S
  S --> K
  S --> ARC
  ARC --> A
  S --> C
  S --> RG
  RG --> SA
  RG --> EG
  RG --> SR
  RG --> DR
  S --> I
  I --> SR
  I --> DR
  I --> C
```

## Prerequisites

The script expects:

- Linux host (or WSL with native Linux Azure CLI).
- Internet access to Azure and package/chart endpoints.
- Azure subscription permissions to create/update:
  - Resource groups
  - Storage accounts
  - Event Grid namespaces
  - IoT Operations resources
  - Azure Arc connected cluster resources
- `sudo` access (used for K3s install and kubeconfig copy).

### Required Commands

Validated early by the script:

- `az`
- `kubectl`
- `helm`
- `jq`

If `kubectl` or `helm` are missing later in execution, the script attempts installation via `snap`.

## WSL-Specific Guardrail

When running in WSL, the script rejects a Windows-installed Azure CLI binary mounted under `/mnt/...`.

Reason: Arc onboarding must reach the local K3s API server from Linux userspace. A Windows Azure CLI in WSL path can break local connectivity assumptions.

## Configuration

These environment variables are supported (with defaults):

- `RG_NAME` (default: `aio-k3s-lab-rg`)
- `LOCATION` (default: `eastus`)
- `CLUSTER_NAME` (default: `aio-k3s-cluster`)
- `AIO_ENV_NAME` (default: `aio-env`)

Deterministic names are derived from subscription/resource-group context for:

- Storage account
- Event Grid namespace
- Schema registry
- Device registry

## Usage

Run with defaults:

```bash
chmod +x ./iotops-bootstrap.sh
./iotops-bootstrap.sh
```

Run with custom settings:

```bash
RG_NAME=my-aio-rg \
LOCATION=westus2 \
CLUSTER_NAME=my-k3s-arc \
AIO_ENV_NAME=my-aio-env \
./iotops-bootstrap.sh
```

## Detailed Execution Notes

### 1) Preflight and Authentication

- Enforces strict shell mode (`set -euo pipefail`) with an error trap that prints the failed command and line.
- Verifies command availability.
- Prompts Azure device-code login if no active `az account` context exists.

### 2) Azure Provider and Extension Preparation

Registers (if needed):

- `Microsoft.Kubernetes`
- `Microsoft.KubernetesConfiguration`
- `Microsoft.IoTOperations`
- `Microsoft.EventGrid`
- `Microsoft.ExtendedLocation`

Installs or upgrades extensions:

- `connectedk8s`
- `k8s-extension`
- `azure-iot-ops`
- `eventgrid`
- `azure-iot`

### 3) K3s Installation and kubeconfig Wiring

- Installs K3s if absent (`https://get.k3s.io`).
- Copies `/etc/rancher/k3s/k3s.yaml` into `~/.kube/config`.
- Corrects ownership and permissions.
- Waits up to 120 seconds for Kubernetes API readiness.

### 4) Arc Connection Health and Repair Logic

Before connecting/reconnecting, the script evaluates:

- Existence of connected cluster resource in Azure.
- Connectivity status (`Connected` expected).
- Namespace health for `azure-arc` and `azure-arc-release`.

If unhealthy, it:

- Deletes connected cluster resource (best effort).
- Cleans stale Arc namespaces.
- Reconnects via `az connectedk8s connect`.

Namespace cleanup includes:

- Forced namespace delete attempts.
- Waiting windows for natural termination.
- Finalizer removal paths for stuck resources.
- Additional force-finalize flow when needed.

### 5) Supporting Azure Resources (Idempotent)

Ensures presence of:

- Storage account (with hierarchical namespace enabled)
- Event Grid namespace
- IoT Ops schema registry
- Device registry namespace

Resource IDs are captured and reused in later deployment steps.

### 6) Cluster Feature Enablement

- Enables Arc features: `cluster-connect`, `custom-locations`.
- Attempts to resolve `Custom Locations RP` service principal OID and passes it when available.

### 7) cert-manager, trust-manager, and Diagnostics CRD

The script proactively installs:

- `cert-manager` (Jetstack chart)
- `trust-manager`

Then applies:

- `bundles.meta.k8s.io` CRD (needed by Arc diagnostics behavior in this flow)
- ClusterRole + ClusterRoleBinding for diagnostics operator access

This is done before IoT Ops init to reduce extension timeout and trust/bootstrap failures.

### 8) Arc Agent Readiness Gate

Before IoT Ops initialization:

- Waits for running Arc pods containing `config-agent`.
- Fails fast if Arc pods show known unhealthy states (`CrashLoopBackOff`, `ImagePullBackOff`, etc.).

### 9) IoT Ops Init with Retry and Arc Reconnect Recovery

Initialization path (`az iot ops init --user-trust`) has retry logic:

- Up to 2 attempts.
- On first failure, prints Arc diagnostics snapshots and logs.
- Performs Arc delete/namespace cleanup/reconnect, then retries.

### 10) IoT Ops Runtime Deployment

Deploys runtime with:

- Environment name (`AIO_ENV_NAME`)
- Arc cluster and resource group
- Schema registry and device registry resource IDs
- Trust settings referencing Arc diagnostics trust bundle/issuer

Skips runtime creation when it appears already deployed.

## Verification

At completion, script prints:

- `kubectl get pods -A`
- Expected namespaces:
  - `azure-iot-operations`
  - `aio-broker`
  - `aio-dataflow`
  - `aio-identity`

Suggested manual checks:

```bash
az connectedk8s show -n "$CLUSTER_NAME" -g "$RG_NAME" --query connectivityStatus -o tsv
kubectl get pods -n azure-arc
kubectl get pods -n azure-iot-operations
```

## Known Operational Characteristics

- Requires elevated privileges at multiple points (`sudo`).
- Assumes `snap` is available if `kubectl`/`helm` installation is needed.
- Includes force-delete/finalizer-removal behavior for stuck Arc namespaces.
- Designed for reruns, but reruns can still be lengthy due to cloud and Helm operations.

## Troubleshooting Quick Notes

If bootstrap fails, check:

```bash
kubectl get pods -A
kubectl get events -n azure-arc --sort-by=.lastTimestamp | tail -n 50
kubectl logs -n azure-arc deployment/diagnostics-operator-controller-manager --tail=150
az connectedk8s show -n "$CLUSTER_NAME" -g "$RG_NAME"
```

Common causes:

- Missing permissions in Azure subscription/resource group.
- Network/proxy restrictions pulling charts/images.
- Stuck Arc namespaces from previous runs.
- Non-native Azure CLI usage inside WSL.

## `get-edit.sh` Notes

This helper script:

1. Queries latest `microsoft/edit` release tag from GitHub API.
1. Downloads Linux x86_64 tarball.
1. Extracts `edit` into `/usr/local/bin` (requires `sudo`).
1. Removes downloaded archive.

Run it with:

```bash
chmod +x ./get-edit.sh
./get-edit.sh
```

## Safety

Review scripts before running in production-like environments. These scripts create and modify cloud resources and perform forceful Kubernetes namespace cleanup in specific recovery scenarios.
