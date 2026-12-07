#!/usr/bin/env bash
# deploy-cluster.sh — Deploy keystone from scratch on a Kubernetes cluster.
#
# Fully automated, air-gapped, idempotent. No secrets files needed.
#
# Flow:
#   Phase 0 — Bootstrap cert-manager, OCM controller, Flux, kro from Keppel infra bundle
#   Steps 1-6 — Namespaces, registry secrets, stub CRDs, kro RGDs, InfraStack (vault+eso+rabbitmq)
#   Step 6b — Vault init + unseal + populate (auto-generates all credentials)
#   Step 6c — ESO ClusterSecretStore + ExternalSecrets (syncs vault → K8s secrets)
#   Steps 7-9 — KeystoneStack deployment via kro
#
# The OCM bundles (keystone + infra) must already be present in ON_SITE_INFRA_REGISTRY.
# Run the GitHub Actions workflows first:
#   1. build-push-ocm-bundle.yaml  →  pushes bundles to JFrog
#   2. deploy.yaml                 →  transfers JFrog → Keppel (ON_SITE_INFRA_REGISTRY)
#
# RUN FROM THE REPO ROOT:
#   cd /path/to/sci-keystone
#   ./ocm/deploy-cluster.sh
#
# REQUIRED environment variables:
#   KUBECONFIG                    Path to the target cluster kubeconfig
#   ON_SITE_KEYSTONE_REGISTRY     OCI registry holding the keystone OCM bundle
#                                 Example: keppel.eu-nl-1.cloud.sap/cloud-infrastructure-release-management
#   ON_SITE_INFRA_REGISTRY        OCI registry holding the infra OCM bundle
#                                 Example: keppel.eu-nl-1.cloud.sap/cloud-infrastructure-release-management
#   DB_BACKUP_CREDENTIAL_ID       OpenStack Application Credential ID for Swift backup storage
#                                 (SCI Horizon: Identity → Application Credentials, role: swiftoperator)
#   DB_BACKUP_CREDENTIAL_SECRET   OpenStack Application Credential secret (shown only at creation time)
#
# OPTIONAL environment variables:
#   KEPPEL_USER                   Username for the on-site Keppel registries.
#   KEPPEL_TOKEN                  Password / token for the on-site Keppel registries.
#   KEYSTONE_COMPONENT_VERSION    Semver constraint for keystone (default: >=0.13.3)
#   INFRA_COMPONENT_VERSION       Semver constraint for infra (default: >=1.1.0)
#   VAULT_INIT_FILE               Where to save vault unseal keys (default: vault/vault-init.json)
#   DB_BACKUP_AUTH_URL            Swift identity endpoint (default: https://identity-3.eu-nl-1.cloud.sap/v3)
#   DB_BACKUP_REGION              Swift region (default: eu-nl-1)
#   DB_BACKUP_CONTAINER           Swift container name (default: keystone-db-backup)
#
# TOOLS REQUIRED (must be on PATH):
#   kubectl, ocm (v0.48+), jq

set -euo pipefail

# ── Defaults ─────────────────────────────────────────────────────────────────
KEYSTONE_COMPONENT_VERSION="${KEYSTONE_COMPONENT_VERSION:->=0.13.3}"
INFRA_COMPONENT_VERSION="${INFRA_COMPONENT_VERSION:->=1.2.1}"
KEPPEL_USER="${KEPPEL_USER:-}"
KEPPEL_TOKEN="${KEPPEL_TOKEN:-}"
VAULT_INIT_FILE="${VAULT_INIT_FILE:-vault/vault-init.json}"
VAULT_NS="vault"
VAULT_POD="vault-0"
DB_BACKUP_AUTH_URL="${DB_BACKUP_AUTH_URL:-https://identity-3.eu-nl-1.cloud.sap/v3}"
DB_BACKUP_REGION="${DB_BACKUP_REGION:-eu-nl-1}"
DB_BACKUP_CONTAINER="${DB_BACKUP_CONTAINER:-keystone-db-backup}"
KEYSTONE_REGION="${KEYSTONE_REGION:-test}"
KEYSTONE_TLD="${KEYSTONE_TLD:-cloud.sap}"

# ── Helpers ───────────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; BOLD='\033[1m'; RESET='\033[0m'
step() { echo -e "\n${BOLD}── $*${RESET}"; }
ok()   { echo -e "${GREEN}✓ $*${RESET}"; }
die()  { echo -e "${RED}✗ $*${RESET}" >&2; exit 1; }

# Fernet/credential key: 32 random bytes as URL-safe base64 WITH padding.
# Python cryptography Fernet requires the trailing '=' (32 bytes → 44-char base64 with 1 '=').
# Stripping '=' produces a 43-char string that base64.urlsafe_b64decode() rejects.
_fernet_key() { openssl rand 32 | base64 | tr '+/' '-_' | tr -d '\n'; }

# Run a vault command inside the vault pod using the root token
_vault() { kubectl exec "${VAULT_POD}" -n "${VAULT_NS}" -- env VAULT_TOKEN="${ROOT_TOKEN}" vault "$@"; }

# _bootstrap_tool: download a Helm chart from an OCM component in Keppel and install it.
# Skips if any Running pod already exists in the target namespace (idempotent).
# Usage: _bootstrap_tool <namespace> <ocm-component> <ocm-resource> <helm-release> [helm-flags...]
_bootstrap_tool() {

  local ns="$1" component="$2" resource="$3" release="$4"
  shift 4

  if kubectl get pods -n "${ns}" --field-selector=status.phase=Running \
       --no-headers 2>/dev/null | grep -q .; then
    ok "${release} already running in ${ns}, skipping"
    return 0
  fi

  local ver
  ver=$(ocm get componentversion \
    --repo "oci://${ON_SITE_INFRA_REGISTRY}" "${component}" \
    -o json \
    | jq -r '[.items[].component.version] | sort | last // empty') || true
  [[ -n "${ver}" ]] || die "${release}: cannot find component ${component} in ${ON_SITE_INFRA_REGISTRY}. Has deploy.yaml run successfully? (tip: ocm transfer needs --recursive for sub-components)"

  local chart="${TMP}/bootstrap/${release}.tgz"
  mkdir -p "${TMP}/bootstrap"

  echo "  Downloading ${release} ${ver} chart from Keppel..."
  ocm download resources \
    --repo "oci://${ON_SITE_INFRA_REGISTRY}" \
    "${component}:${ver}" "${resource}" \
    -O "${chart}" \
  || die "${release}: chart download failed. Check registry credentials and that the bundle was transferred."

  # Adopt any CRDs that exist without Helm ownership (from previous partial runs)
  # so that helm upgrade --install can manage them without failing.
  local chart_crds
  chart_crds=$(helm show crds "${chart}" 2>/dev/null | grep "^  name:" | awk '{print $2}' || true)
  for crd_name in ${chart_crds}; do
    if kubectl get crd "${crd_name}" >/dev/null 2>&1; then
      kubectl annotate crd "${crd_name}" \
        meta.helm.sh/release-name="${release}" \
        meta.helm.sh/release-namespace="${ns}" \
        --overwrite 2>/dev/null || true
      kubectl label crd "${crd_name}" \
        app.kubernetes.io/managed-by=Helm \
        --overwrite 2>/dev/null || true
    fi
  done

  helm upgrade --install "${release}" "${chart}" \
    --namespace "${ns}" --create-namespace \
    "$@" --wait --timeout 5m
  ok "${release} ${ver} installed from Keppel"
}

# ── Validate ──────────────────────────────────────────────────────────────────
step "Validating prerequisites"

for var in KUBECONFIG ON_SITE_KEYSTONE_REGISTRY ON_SITE_INFRA_REGISTRY DB_BACKUP_CREDENTIAL_ID DB_BACKUP_CREDENTIAL_SECRET; do
  [[ -n "${!var:-}" ]] || die "Required env var \$${var} is not set"
done

[[ -d "ocm/deploy" ]] || die "Run this script from the repo root (ocm/deploy/ not found)"
[[ -d "eso" ]]        || die "eso/ directory not found — run from repo root"

for tool in kubectl ocm jq; do
  command -v "${tool}" >/dev/null 2>&1 || die "Required tool '${tool}' not found on PATH"
done

TMP=$(mktemp -d)
trap 'rm -rf "${TMP}"' EXIT

ok "All checks passed"
echo "  ON_SITE_KEYSTONE_REGISTRY = ${ON_SITE_KEYSTONE_REGISTRY}"
echo "  ON_SITE_INFRA_REGISTRY    = ${ON_SITE_INFRA_REGISTRY}"
echo "  KUBECONFIG                = ${KUBECONFIG}"
echo "  VAULT_INIT_FILE           = ${VAULT_INIT_FILE}"
if [[ -n "${KEPPEL_TOKEN}" ]]; then
  echo "  AUTH                      = authenticated (${KEPPEL_USER})"
else
  echo "  AUTH                      = anonymous"
fi
echo "  DB_BACKUP_AUTH_URL        = ${DB_BACKUP_AUTH_URL}"
echo "  DB_BACKUP_CONTAINER       = ${DB_BACKUP_CONTAINER}"
echo "  DB_BACKUP_CREDENTIAL_ID   = ${DB_BACKUP_CREDENTIAL_ID}"

# Log in to Keppel so docker and OCM CLI can authenticate.
if [[ -n "${KEPPEL_TOKEN}" ]]; then
  REGISTRY_HOST="${ON_SITE_INFRA_REGISTRY%%/*}"
  echo "${KEPPEL_TOKEN}" | docker login "${REGISTRY_HOST}" \
    -u "${KEPPEL_USER}" --password-stdin

  # Also handle keystone registry if it is on a different host
  KEYSTONE_HOST="${ON_SITE_KEYSTONE_REGISTRY%%/*}"
  if [[ "${KEYSTONE_HOST}" != "${REGISTRY_HOST}" ]]; then
    echo "${KEPPEL_TOKEN}" | docker login "${KEYSTONE_HOST}" \
      -u "${KEPPEL_USER}" --password-stdin
  fi

  ok "Logged in to ${REGISTRY_HOST}"
fi

# ── Step 1: Verify cluster connectivity ───────────────────────────────────────
step "Step 1 — Verifying cluster connectivity"
kubectl cluster-info
ok "Cluster reachable"

# ── Phase 0: Bootstrap platform tools from Keppel (air-gapped) ───────────────
# Downloads cert-manager, OCM controller, Flux, and kro charts from the infra
# OCM bundle already in ON_SITE_INFRA_REGISTRY. Each tool is skipped if its
# namespace already has Running pods (safe to re-run on an existing cluster).
step "Phase 0 — Bootstrapping platform tools from Keppel (air-gapped)"

# 1. cert-manager — required by OCM controller (webhook TLS certs)
_bootstrap_tool cert-manager \
  "ocm.software/sap/keystone/infra/cert-manager" \
  "cert-manager-chart" \
  "cert-manager" \
  --set installCRDs=true

# 2. OCM controller — provides delivery.ocm.software/v1alpha1 CRDs used by kro RGDs
_bootstrap_tool ocm-system \
  "ocm.software/sap/keystone/infra/ocm-controller" \
  "ocm-controller-chart" \
  "ocm-controller"

# 3. Flux — provides OCIRepository and HelmRelease CRDs used by kro RGDs
_bootstrap_tool flux-system \
  "ocm.software/sap/keystone/infra/flux" \
  "flux-chart" \
  "flux"

# 4. kro — provides ResourceGraphDefinition CRD (required for KeystoneStack/InfraStack)
_bootstrap_tool kro-system \
  "ocm.software/sap/keystone/infra/kro" \
  "kro-chart" \
  "kro"

ok "All platform tools ready"

# ── Step 2: Create namespaces ─────────────────────────────────────────────────
step "Step 2 — Creating namespaces"
for ns in monsoon3 vault external-secrets; do
  kubectl create namespace "${ns}" --dry-run=client -o yaml | kubectl apply -f -
  ok "Namespace ${ns} ready"
done

# ── Step 3: Create registry pull secret ───────────────────────────────────────
# Always create the secret — OCM controller and Flux resolve secretRef at startup
# and will fail if the secret is absent, even when the registry allows anonymous pull.
# For anonymous pull we create a placeholder with empty auths so controllers skip auth.
step "Step 3 — Creating registry pull secret"
REGISTRY_HOST="${ON_SITE_KEYSTONE_REGISTRY%%/*}"
for ns in monsoon3 vault external-secrets; do
  if [[ -n "${KEPPEL_TOKEN}" ]]; then
    kubectl create secret docker-registry keystone-ocm-registry-creds \
      --namespace "${ns}" \
      --docker-server="${REGISTRY_HOST}" \
      --docker-username="${KEPPEL_USER}" \
      --docker-password="${KEPPEL_TOKEN}" \
      --dry-run=client -o yaml | kubectl apply -f -
  else
    # Empty dockerconfigjson — controllers find no credentials and fall back to anonymous pull.
    kubectl create secret generic keystone-ocm-registry-creds \
      --namespace "${ns}" \
      --from-literal='.dockerconfigjson={"auths":{}}' \
      --type=kubernetes.io/dockerconfigjson \
      --dry-run=client -o yaml | kubectl apply -f -
  fi
done
ok "Registry secret keystone-ocm-registry-creds ready in monsoon3, vault, external-secrets"

# ── Step 4: Apply stub CRDs ────────────────────────────────────────────────────
step "Step 4 — Applying stub CRDs"
# openstackseed: required by keystone chart; prometheusrule/sentryproject: avoid
# admission webhook failures; priority-classes: required scheduling guarantees.
kubectl apply -f crds/
ok "Stub CRDs applied"

# ── Step 5: Apply kro ResourceGraphDefinitions ────────────────────────────────
step "Step 5 — Applying kro ResourceGraphDefinitions"
kubectl apply -k ocm/deploy/

echo "Waiting for KeystoneStack and InfraStack CRDs (kro processes RGDs)..."
for crd in keystonestacks.kro.run infrastacks.kro.run; do
  echo "  waiting for CRD ${crd} to appear..."
  until kubectl get crd "${crd}" >/dev/null 2>&1; do sleep 3; done
  kubectl wait --for=condition=Established crd/"${crd}" --timeout=60s
  echo "  ✓ ${crd}"
done
ok "RGDs applied, CRDs registered"

# ── Step 6: Deploy InfraStack ─────────────────────────────────────────────────
# Charts land in the on-site registry as proper OCI artifacts after `ocm transfer --copy-resources`.
# The OCM controller resolves resource.access.toOCI() and feeds the URL to Flux OCIRepository.
# No manual staging step needed.
step "Step 6 — Deploying InfraStack"

echo "Applying InfraStack kro instance..."
sed \
  -e "s|<on-site-infra-registry>|${ON_SITE_INFRA_REGISTRY}|g" \
  ocm/deploy/infra-instance.yaml | kubectl apply -f -

# Give kro a moment to create the OCIRepositories, then trigger immediate reconciliation
# so Flux doesn't wait up to interval (10m) before the first chart fetch.
echo "Waiting for kro to create OCIRepositories..."
sleep 10
for ocirepo in vault-oci eso-oci rabbitmq-oci; do
  until kubectl get ocirepository "${ocirepo}" -n monsoon3 >/dev/null 2>&1; do
    echo "  waiting for OCIRepository/${ocirepo}..."
    sleep 5
  done
  kubectl annotate ocirepository "${ocirepo}" -n monsoon3 \
    reconcile.fluxcd.io/requestedAt="$(date +%s)" --overwrite 2>/dev/null || true
done

echo "Waiting for HelmRelease/vault to be created by kro..."
until kubectl get helmrelease vault -n monsoon3 >/dev/null 2>&1; do
  echo "  waiting for HelmRelease/vault..."
  sleep 10
done
echo "Waiting for vault HelmRelease to be Ready (up to 8m)..."
kubectl wait helmrelease/vault --namespace monsoon3 \
  --for=condition=Ready --timeout=480s
ok "vault ready"

# ── Step 6b: Vault init + unseal + populate ────────────────────────────────────
# Must happen before ESO CRs are applied — ESO needs Vault populated to sync secrets.
step "Step 6b — Initializing Vault"

kubectl wait pod/"${VAULT_POD}" -n "${VAULT_NS}" \
  --for=jsonpath='{.status.phase}'=Running --timeout=120s

VAULT_INITIALIZED=$(kubectl exec "${VAULT_POD}" -n "${VAULT_NS}" -- \
  vault status -format=json 2>/dev/null | jq -r '.initialized' || echo "false")

if [[ "${VAULT_INITIALIZED}" == "true" ]]; then
  [[ -f "${VAULT_INIT_FILE}" ]] \
    || die "Vault is already initialized but ${VAULT_INIT_FILE} is missing. Cannot unseal."
  ok "Vault already initialized — using existing ${VAULT_INIT_FILE}"
else
  mkdir -p "$(dirname "${VAULT_INIT_FILE}")"
  kubectl exec "${VAULT_POD}" -n "${VAULT_NS}" -- \
    vault operator init -key-shares=1 -key-threshold=1 -format=json \
    > "${VAULT_INIT_FILE}"
  ok "Vault initialized — keys saved to ${VAULT_INIT_FILE} (do NOT commit this file)"
fi

ROOT_TOKEN=$(jq -r '.root_token'          "${VAULT_INIT_FILE}")
UNSEAL_KEY=$(jq -r '.unseal_keys_b64[0]'  "${VAULT_INIT_FILE}")

# Always run unseal — idempotent (no-op if already unsealed, succeeds if sealed).
# Avoids a fragile sealed-state check that can misfire under set -o pipefail.
kubectl exec "${VAULT_POD}" -n "${VAULT_NS}" -- vault operator unseal "${UNSEAL_KEY}"
ok "Vault unsealed"

kubectl exec "${VAULT_POD}" -n "${VAULT_NS}" -- \
  env VAULT_TOKEN="${ROOT_TOKEN}" \
  vault secrets enable -path=secrets kv-v2 2>/dev/null || true
ok "KV v2 at 'secrets/' ready"

# ── Step 6c: Populate Vault with keystone credentials ─────────────────────────
# Skips if admin password already exists (idempotent re-runs won't rotate secrets).
step "Step 6c — Populating Vault with keystone credentials"

ALREADY_POPULATED=$(_vault kv get -field=password secrets/test/keystone/keystone-user/admin \
  2>/dev/null && echo "yes" || echo "no")

if [[ "${ALREADY_POPULATED}" == "yes" ]]; then
  ok "Vault secrets already populated, skipping (run with VAULT_REPOPULATE=true to overwrite)"
else
  ADMIN_PASS=$( openssl rand -base64 20 | tr -d '+/=' | cut -c1-20)
  MARIADB_ROOT=$(openssl rand -base64 20 | tr -d '+/=' | cut -c1-20)
  MARIADB_KS=$(  openssl rand -base64 20 | tr -d '+/=' | cut -c1-20)
  MARIADB_BK=$(  openssl rand -base64 20 | tr -d '+/=' | cut -c1-20)
  MARIADB_MT=$(  openssl rand -base64 20 | tr -d '+/=' | cut -c1-20)
  RABBITMQ_PASS=$(openssl rand -base64 20 | tr -d '+/=' | cut -c1-20)
  FERNET_0=$(_fernet_key); FERNET_1=$(_fernet_key); FERNET_2=$(_fernet_key)
  CRED_0=$(_fernet_key);   CRED_1=$(_fernet_key)

  echo "  Writing secrets to Vault..."
  _vault kv put secrets/test/keystone/keystone-user/admin            password="${ADMIN_PASS}"
  _vault kv put secrets/test/keystone/mariadb-user/keystone          password="${MARIADB_KS}"
  _vault kv put secrets/test/keystone/mariadb-user/root              password="${MARIADB_ROOT}"
  _vault kv put secrets/test/keystone/mariadb-user/backup            user="keystone-backup"    password="${MARIADB_BK}"
  _vault kv put secrets/test/keystone/mariadb-user/metis             username="keystone-metis" password="${MARIADB_MT}"
  _vault kv put secrets/test/keystone/keystone-fernet-secrets/default      0="${FERNET_0}" 1="${FERNET_1}" 2="${FERNET_2}"
  _vault kv put secrets/test/keystone/keystone-credentials-secrets/default 0="${CRED_0}"   1="${CRED_1}"
  _vault kv put secrets/test/hermes/rabbitmq-user/notifications-keystone   username="keystone-notifications" password="${RABBITMQ_PASS}"
  _vault kv put secrets/test/shared/radius-auth/default             secret="dummy-radius-secret"
  _vault kv put secrets/test/keystone/db-backup/swift \
    auth_url="${DB_BACKUP_AUTH_URL}" \
    application_credential_id="${DB_BACKUP_CREDENTIAL_ID}" \
    application_credential_secret="${DB_BACKUP_CREDENTIAL_SECRET}" \
    region_name="${DB_BACKUP_REGION}" \
    container_name="${DB_BACKUP_CONTAINER}"
  ok "All secrets written to Vault"
fi

# vault-token K8s secret for ESO auth (safe to re-apply)
kubectl create secret generic vault-token \
  --from-literal=token="${ROOT_TOKEN}" \
  --namespace "${VAULT_NS}" \
  --dry-run=client -o yaml | kubectl apply -f -
ok "vault-token K8s secret ready"

# ── Step 6d: ESO must be Ready before ExternalSecrets CRD is available ────────
echo "Waiting for HelmRelease/eso to be created by kro..."
until kubectl get helmrelease eso -n monsoon3 >/dev/null 2>&1; do
  echo "  waiting for HelmRelease/eso..."
  sleep 10
done
echo "Waiting for eso HelmRelease to be Ready (up to 8m)..."
kubectl wait helmrelease/eso --namespace monsoon3 \
  --for=condition=Ready --timeout=480s
ok "external-secrets ready"

# ── Step 6e: ESO ClusterSecretStore + ExternalSecrets → K8s secrets ───────────
# ESO must be running before applying ExternalSecrets (CRD ships with ESO chart).
# Vault must be populated before ESO can sync secrets.
step "Step 6e — Applying ESO ClusterSecretStore and ExternalSecrets"
kubectl apply -f eso/clusterstore.yaml
kubectl apply -f eso/externalsecrets.yaml

echo "Waiting for ExternalSecrets to sync (creates keystone-helm-values, seeder-values, rabbitmq-secrets)..."
for es in keystone-helm-values seeder-values rabbitmq-secrets; do
  echo "  waiting for ExternalSecret/${es} to be Ready..."
  until kubectl get externalsecret "${es}" -n monsoon3 \
      -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' \
      2>/dev/null | grep -q "True"; do
    sleep 5
  done
  ok "ExternalSecret/${es} synced → K8s secret created"
done

echo "Waiting for HelmRelease/rabbitmq to be created by kro..."
until kubectl get helmrelease rabbitmq -n monsoon3 >/dev/null 2>&1; do
  echo "  waiting for HelmRelease/rabbitmq..."
  sleep 10
done

# rabbitmq HelmRelease may have already failed (InstallFailed) if the pod started
# before rabbitmq-secrets existed. Force a retry via suspend+unsuspend.
RABBITMQ_REASON=$(kubectl get helmrelease rabbitmq -n monsoon3 \
  -o jsonpath='{.status.conditions[?(@.type=="Ready")].reason}' 2>/dev/null || echo "")
if [[ "${RABBITMQ_REASON}" == "InstallFailed" || "${RABBITMQ_REASON}" == "RetriesExceeded" ]]; then
  echo "rabbitmq HelmRelease previously failed — retrying now that rabbitmq-secrets exists..."
  kubectl patch helmrelease rabbitmq -n monsoon3 --type=merge -p '{"spec":{"suspend":true}}'
  sleep 5
  kubectl patch helmrelease rabbitmq -n monsoon3 --type=merge -p '{"spec":{"suspend":false}}'
fi

echo "Waiting for rabbitmq HelmRelease to be Ready (up to 8m)..."
kubectl wait helmrelease/rabbitmq --namespace monsoon3 \
  --for=condition=Ready --timeout=480s
ok "rabbitmq ready"

# ── Step 7: Verify secrets exist (created by ESO above) ──────────────────────
step "Step 7 — Verifying keystone values secrets"
kubectl get secret keystone-helm-values -n monsoon3 -o name \
  || die "keystone-helm-values secret missing — check ESO logs: kubectl logs -n external-secrets -l app.kubernetes.io/name=external-secrets"
kubectl get secret seeder-values -n monsoon3 -o name \
  || die "seeder-values secret missing — check ESO logs"
ok "keystone-helm-values and seeder-values secrets present"

# ── Step 7b: Pre-create MariaDB PVC ──────────────────────────────────────────
# The SAP MariaDB subchart uses autoprovision: false and expects a pre-existing PVC.
# Helm cannot create the PVC itself because it must exist before the mariadb Pod starts.
step "Step 7b — Pre-creating MariaDB PVC (db-keystone-pvclaim)"
kubectl apply -f - <<'PVEOF'
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: db-keystone-pvclaim
  namespace: monsoon3
spec:
  accessModes: [ReadWriteOnce]
  resources:
    requests:
      storage: 10Gi
  storageClassName: default
PVEOF
ok "db-keystone-pvclaim PVC ready"

# ── Step 8: Deploy KeystoneStack ─────────────────────────────────────────────
step "Step 8 — Deploying KeystoneStack"

echo "Applying KeystoneStack kro instance..."
sed \
  -e "s|<on-site-keystone-registry>|${ON_SITE_KEYSTONE_REGISTRY}|g" \
  ocm/deploy/keystone-instance.yaml | kubectl apply -f -

# Trigger immediate OCIRepository reconciliation after kro creates them.
echo "Waiting for kro to create keystone OCIRepositories..."
sleep 10
for ocirepo in keystone-oci seeder-oci; do
  until kubectl get ocirepository "${ocirepo}" -n monsoon3 >/dev/null 2>&1; do
    echo "  waiting for OCIRepository/${ocirepo}..."
    sleep 5
  done
  kubectl annotate ocirepository "${ocirepo}" -n monsoon3 \
    reconcile.fluxcd.io/requestedAt="$(date +%s)" --overwrite 2>/dev/null || true
done

echo "Waiting for HelmRelease/keystone to be created by kro..."
until kubectl get helmrelease keystone -n monsoon3 >/dev/null 2>&1; do
  echo "  waiting for HelmRelease/keystone..."
  sleep 10
done
ok "HelmRelease/keystone created"

# ── Step 9: Wait for keystone HelmRelease ────────────────────────────────────
step "Step 9 — Waiting for keystone HelmRelease (up to 15m)"
if ! kubectl wait helmrelease/keystone -n monsoon3 \
    --for=condition=Ready --timeout=480s 2>/dev/null; then
  HR_REASON=$(kubectl get helmrelease keystone -n monsoon3 \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].reason}' 2>/dev/null || echo "")
  echo "HelmRelease not ready (reason: ${HR_REASON}) — checking if retry is needed..."
  if [[ "${HR_REASON}" == "InstallFailed" || "${HR_REASON}" == "UpgradeFailed" ]]; then
    # Helm hook Jobs have an immutable spec.template. If the keystone-etc configmap
    # hash changed (e.g. after a values fix), Helm tries to PATCH the existing job
    # and Kubernetes rejects it. Deleting the job before retry lets Helm CREATE it
    # fresh instead of patching — the before-hook-creation policy cannot help here
    # because the patch happens before hooks execute.
    echo "Deleting stale Helm hook jobs before retry (immutable spec.template workaround)..."
    kubectl get jobs -n monsoon3 --no-headers 2>/dev/null \
      | awk '/^keystone-job-/{print $1}' \
      | xargs -r kubectl delete job -n monsoon3 --ignore-not-found
    echo "Forcing HelmRelease retry via suspend+unsuspend..."
    kubectl patch helmrelease keystone -n monsoon3 --type=merge -p '{"spec":{"suspend":true}}'
    sleep 5
    kubectl patch helmrelease keystone -n monsoon3 --type=merge -p '{"spec":{"suspend":false}}'
    echo "Waiting for HelmRelease retry (up to 8m)..."
    kubectl wait helmrelease/keystone -n monsoon3 --for=condition=Ready --timeout=480s
  else
    kubectl describe helmrelease keystone -n monsoon3 | tail -20
    die "HelmRelease/keystone not ready (reason: ${HR_REASON})"
  fi
fi
ok "keystone HelmRelease ready"

echo "Waiting for HelmRelease/openstack-seeder to be created by kro..."
until kubectl get helmrelease openstack-seeder -n monsoon3 >/dev/null 2>&1; do
  echo "  waiting for HelmRelease/openstack-seeder..."
  sleep 10
done

echo "Waiting for seeder HelmRelease (up to 10m)..."
kubectl wait helmrelease/openstack-seeder -n monsoon3 \
  --for=condition=Ready --timeout=600s
ok "openstack-seeder HelmRelease ready"

# ── Step 9b: Bootstrap keystone (admin user, Default domain, initial roles) ───
# keystone-manage db_sync only creates tables. Bootstrap creates the initial
# admin user, Default domain, admin/service projects, and default roles.
# Without this, the seeder gets HTTP 401 (no admin user to authenticate as).
#
# keystone-manage bootstrap creates roles (admin, member, reader, service,
# manager) with options.immutable=true. The seeder tries to update their
# descriptions and gets HTTP 403. We must unset the immutable flag first.
step "Step 9b — Running keystone-manage bootstrap and clearing immutable roles"

echo "Waiting for keystone-api pod to be fully Ready (2/2)..."
KS_POD=""
until KS_POD=$(kubectl get pods -n monsoon3 --no-headers \
      | awk '/keystone-api.*Running/{split($2,r,"/"); if(r[1]==r[2]) print $1}' \
      | head -1) && [[ -n "${KS_POD}" ]]; do
  echo "  waiting for keystone-api pod 2/2 Ready..."
  sleep 5
done
echo "  keystone-api pod: ${KS_POD}"

ADMIN_PASS=$(kubectl get secret seeder-values -n monsoon3 \
  -o jsonpath='{.data.values\.yaml}' | base64 -d \
  | awk '/password:/{print $2}' | tr -d '"')

# Check if bootstrap already ran by trying to authenticate as admin.
echo "Checking if bootstrap already ran..."
BOOTSTRAP_HTTP=$(kubectl exec -n monsoon3 "${KS_POD}" -c keystone-api -- \
  curl -s -o /dev/null -w "%{http_code}" \
    -X POST http://localhost:5000/v3/auth/tokens \
    -H 'Content-Type: application/json' \
    -d "{\"auth\":{\"identity\":{\"methods\":[\"password\"],\"password\":{\"user\":{\"name\":\"admin\",\"domain\":{\"name\":\"Default\"},\"password\":\"${ADMIN_PASS}\"}}}}}" \
  2>/dev/null || echo "000")

if [[ "${BOOTSTRAP_HTTP}" == "201" ]]; then
  ok "Bootstrap already done (admin can authenticate)"
else
  echo "  Token request returned HTTP ${BOOTSTRAP_HTTP} — running bootstrap..."
  kubectl exec -n monsoon3 "${KS_POD}" -c keystone-api -- \
    keystone-manage \
      --config-file=/etc/keystone/keystone.conf \
      --config-file=/etc/keystone/keystone.conf.d/secrets.conf \
      bootstrap \
      --bootstrap-password "${ADMIN_PASS}" \
      --bootstrap-admin-url    "http://keystone.monsoon3.svc.cluster.local:5000/v3" \
      --bootstrap-internal-url "http://keystone.monsoon3.svc.cluster.local:5000/v3" \
      --bootstrap-public-url   "http://identity-3.${KEYSTONE_REGION}.${KEYSTONE_TLD}:5000/v3" \
      --bootstrap-region-id    "${KEYSTONE_REGION}"
  ok "keystone bootstrap complete"
fi

# Unset immutable flag on all bootstrap-created roles so the seeder can update
# their descriptions. The flag is options.immutable=true on admin, member,
# reader, service, manager. PATCH to false is idempotent (safe to repeat).
echo "Clearing immutable flag on bootstrap-created roles..."
SYS_TOKEN=$(kubectl exec -n monsoon3 "${KS_POD}" -c keystone-api -- \
  curl -si -X POST http://localhost:5000/v3/auth/tokens \
    -H 'Content-Type: application/json' \
    -d "{\"auth\":{\"identity\":{\"methods\":[\"password\"],\"password\":{\"user\":{\"name\":\"admin\",\"domain\":{\"name\":\"Default\"},\"password\":\"${ADMIN_PASS}\"}}},\"scope\":{\"system\":{\"all\":true}}}}" \
  2>/dev/null | grep -i "x-subject-token" | tr -d '\r' | awk '{print $2}')

[[ -n "${SYS_TOKEN}" ]] || die "Failed to obtain system-scoped admin token for immutable role fix"

kubectl exec -n monsoon3 "${KS_POD}" -c keystone-api -- bash -s <<ROLESCRIPT
set -euo pipefail
TOKEN="${SYS_TOKEN}"
ROLES=\$(curl -sf -H "X-Auth-Token: \$TOKEN" http://localhost:5000/v3/roles 2>/dev/null)
for ROLE_ID in \$(echo "\$ROLES" | python3 -c "
import sys,json
roles=json.load(sys.stdin)
for r in roles.get('roles',[]):
    if r.get('options',{}).get('immutable'):
        print(r['id'])
"); do
  NAME=\$(echo "\$ROLES" | python3 -c "
import sys,json
r=json.load(sys.stdin)
print(next((x['name'] for x in r.get('roles',[]) if x['id']=='\$ROLE_ID'),'?'))
")
  curl -sf -X PATCH "http://localhost:5000/v3/roles/\$ROLE_ID" \
    -H "X-Auth-Token: \$TOKEN" \
    -H 'Content-Type: application/json' \
    -d '{"role":{"options":{"immutable":false}}}' >/dev/null 2>&1
  echo "  Cleared immutable on role: \$NAME (\$ROLE_ID)"
done
ROLESCRIPT

ok "Immutable roles cleared"

# Touch the OpenstackSeed to trigger an immediate seeder reconciliation now that
# bootstrap has run and roles are mutable. Without this the controller retries on
# exponential backoff (minutes).
echo "Triggering seeder reconciliation..."
kubectl annotate openstackseed keystone-seed -n monsoon3 \
  "last-bootstrap=$(date -u +%Y-%m-%dT%H:%M:%SZ)" --overwrite 2>/dev/null || true

# Wait for the seeder to successfully seed
echo "Waiting for OpenstackSeed to be seeded successfully (up to 5m)..."
SEED_TIMEOUT=300
SEED_ELAPSED=0
until kubectl get events -n monsoon3 \
    --field-selector reason=Synced,involvedObject.name=keystone-seed \
    --no-headers 2>/dev/null | grep -q "seeded successfully"; do
  sleep 10
  SEED_ELAPSED=$((SEED_ELAPSED + 10))
  if [[ "${SEED_ELAPSED}" -ge "${SEED_TIMEOUT}" ]]; then
    echo "Seeder logs:"
    kubectl logs -n monsoon3 deployment/openstack-seeder 2>/dev/null | tail -20
    die "OpenstackSeed timed out after ${SEED_TIMEOUT}s — check seeder logs above"
  fi
  echo "  waiting for seeder... (${SEED_ELAPSED}s)"
done
ok "OpenstackSeed seeded successfully"

# ── Step 9c: Update cloudAdminProjectId with the real admin project UUID ───────
# The KeystoneStack instance was deployed with cloudAdminProjectId: "default"
# (a placeholder). Now that bootstrap and the seeder have run, we can look up the
# real admin project UUID and patch the live instance. Keystone policy rules use
# this ID to identify cloud administrators.
step "Step 9c — Updating cloudAdminProjectId with real admin project UUID"

ADMIN_PROJECT_ID=$(kubectl exec -n monsoon3 "${KS_POD}" -c keystone-api -- \
  bash -c "
    TOKEN=\$(curl -si -X POST http://localhost:5000/v3/auth/tokens \
      -H 'Content-Type: application/json' \
      -d '{\"auth\":{\"identity\":{\"methods\":[\"password\"],\"password\":{\"user\":{\"name\":\"admin\",\"domain\":{\"name\":\"Default\"},\"password\":\"${ADMIN_PASS}\"}}}}}' 2>/dev/null \
      | grep -i 'x-subject-token' | tr -d '\r' | awk '{print \$2}')
    curl -sf -H \"X-Auth-Token: \$TOKEN\" \
      'http://localhost:5000/v3/projects?name=admin' 2>/dev/null \
      | python3 -c 'import sys,json; r=json.load(sys.stdin); print(r[\"projects\"][0][\"id\"])' 2>/dev/null
  " 2>/dev/null || echo "")

if [[ -n "${ADMIN_PROJECT_ID}" ]]; then
  kubectl patch keystonestack keystone -n monsoon3 --type=merge \
    -p "{\"spec\":{\"cloudAdminProjectId\":\"${ADMIN_PROJECT_ID}\"}}"
  ok "cloudAdminProjectId updated to ${ADMIN_PROJECT_ID}"
else
  echo "  Warning: could not resolve admin project UUID — cloudAdminProjectId remains 'default'"
fi

# ── Verify ────────────────────────────────────────────────────────────────────
step "Verify"
echo ""
echo "=== HelmReleases (monsoon3) ==="
kubectl get helmrelease -n monsoon3

echo ""
echo "=== Pods (monsoon3) ==="
kubectl get pods -n monsoon3

echo ""
echo "=== Pods (vault) ==="
kubectl get pods -n vault

echo ""
echo "=== Pods (external-secrets) ==="
kubectl get pods -n external-secrets

echo ""
echo "=== KeystoneStack ==="
kubectl get keystonestack keystone -n monsoon3 2>/dev/null \
  || echo "(KeystoneStack not found — kro status may still be reconciling)"

echo ""
echo "=== InfraStack ==="
kubectl get infrastack infra -n monsoon3 2>/dev/null \
  || echo "(InfraStack not found — kro status may still be reconciling)"

echo ""
ok "Deploy complete."
