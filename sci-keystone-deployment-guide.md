# SAP SCI Keystone Deployment Guide

> Deploying SAP's Keystone on a Gardener shoot cluster
> using HashiCorp Vault + ESO + OCM + kro + Flux
> instead of Concourse CI/CD.

---

## Why this guide exists

SAP's SCI production deploys Keystone via Concourse pipelines.
This guide replaces that with a **single automated script** on a personal or on-site cluster, using:

- **HashiCorp Vault** (on-cluster) — replaces SAP's central Vault for secrets
- **External Secrets Operator (ESO)** — syncs Vault secrets → K8s Secrets
- **Local RabbitMQ** — replaces Hermes (SAP's audit notification bus)
- **OCM k8s toolkit** (`delivery.ocm.software/v1alpha1`) — resolves chart OCI URLs from Keppel
- **kro** (`ResourceGraphDefinition`) — expands a single CR into the full OCM + Flux resource graph
- **Flux** (helm-controller) — deploys HelmReleases from OCIRepository sources

---

## Comparison: Concourse (production) vs this guide

| Step | Concourse (production) | This guide (OCM + kro + Flux) |
|---|---|---|
| Secrets storage | SAP central Vault | On-cluster HashiCorp Vault |
| Secret injection | Vault agent / pipeline resolves `vault+kvv2:///` URIs | ESO → K8s Secret → HelmRelease `valuesFrom` |
| Audit notifications | SAP Hermes (`hermes-rabbitmq-notifications.hermes`) | On-cluster RabbitMQ in `monsoon3` |
| Chart source | `keppel.eu-de-1.cloud.sap/ccloud-helm` (direct OCI pull) | OCM bundle in on-site Keppel (air-gapped) |
| Deploy trigger | Concourse pipeline job | `./ocm/deploy-cluster.sh` (single script) |
| Signature verification | None | OCM component provenance |
| Bootstrap (admin user) | Concourse pipeline | Automated in `deploy-cluster.sh` Step 9b |
| Immutable role fix | Manual or Concourse | Automated in `deploy-cluster.sh` Step 9b |
| Seeding | Concourse runs seeder pipeline | openstack-seeder Helm chart (kro-managed) |
| Upgrade trigger | Concourse pipeline re-run | OCM detects new version in Keppel → Flux upgrades |

---

## Full Architecture

```
Keppel (on-site OCI registry)
  ├── ocm.software/sap/keystone/core         keystone chart + seeder chart
  └── ocm.software/sap/keystone/infra/*      cert-manager, OCM controller,
                                              Flux, kro, Vault, ESO, RabbitMQ

Target cluster (Gardener shoot / on-site)
  │
  ├── Phase 0  deploy-cluster.sh bootstraps platform tools from Keppel
  │               cert-manager → OCM controller → Flux → kro
  │               (skipped if namespace already has Running pods)
  │
  ├── Steps 2-5  namespaces, registry secret, stub CRDs, kro RGDs
  │               kubectl apply -k ocm/deploy/
  │               → registers InfraStack CRD  (from infra-kro-rgd.yaml)
  │               → registers KeystoneStack CRD (from keystone-kro-rgd.yaml)
  │
  ├── Step 6   InfraStack CR applied
  │               kro expands →
  │                 OCM Repository → OCM Component → OCM Resource (vault-chart)
  │                   resource.access.toOCI() → Flux OCIRepository → vault HelmRelease
  │               (same for eso, rabbitmq)
  │
  ├── Steps 6b-6e  Vault init + populate + ESO sync
  │               All credentials auto-generated (no manual secret files)
  │               ESO syncs → keystone-helm-values, seeder-values, rabbitmq-secrets
  │
  ├── Steps 7-9  KeystoneStack CR applied
  │               kro expands →
  │                 OCM Repository → OCM Component → OCM Resource (keystone-chart)
  │                   resource.access.toOCI() → Flux OCIRepository → keystone HelmRelease
  │                 OCM Resource (seeder-chart)
  │                   resource.access.toOCI() → Flux OCIRepository → openstack-seeder HelmRelease
  │
  └── Steps 9b-9c  Bootstrap + seed
        keystone-manage bootstrap
        PATCH immutable roles to immutable:false
        OpenstackSeed seeded successfully ✓
        Patch cloudAdminProjectId with real admin project UUID

  ── vault namespace ───────────────────────────────────────────────────
  HashiCorp Vault (standalone, file backend)
  └── KV v2 mount: secrets/
       ├── test/keystone/keystone-user/admin
       ├── test/keystone/mariadb-user/{keystone,root,backup,metis}
       ├── test/keystone/keystone-fernet-secrets/default  (0, 1, 2)
       ├── test/keystone/keystone-credentials-secrets/default (0, 1)
       ├── test/hermes/rabbitmq-user/notifications-keystone
       ├── test/shared/radius-auth/default
       └── test/keystone/db-backup/swift  (Swift App Credential for backup)

  ── external-secrets namespace ────────────────────────────────────────
  External Secrets Operator
  ClusterSecretStore: vault-store (token auth via vault-token secret)
  ExternalSecrets → K8s Secrets in monsoon3:
    keystone-helm-values  (all keystone + MariaDB secrets in one YAML)
    seeder-values         (admin password for seeder auth)
    rabbitmq-secrets      (RabbitMQ credentials)
    keystone-fernet       (Fernet keys — creationPolicy: Merge)
```

---

## Prerequisites

- [ ] Gardener shoot cluster running, kubeconfig available
- [ ] OCM CLI (`ocm` v0.48.0+) installed locally
- [ ] `kubectl`, `jq` on PATH
- [ ] OCM bundles (keystone + infra) already in `ON_SITE_INFRA_REGISTRY` / `ON_SITE_KEYSTONE_REGISTRY`
  - In practice: GitHub Actions CI/CD (`build-push-ocm-bundle.yaml` → `deploy.yaml`) handles this
- [ ] OpenStack Application Credential for Swift DB backup (`DB_BACKUP_CREDENTIAL_ID` + `DB_BACKUP_CREDENTIAL_SECRET`)

> The deploy script bootstraps cert-manager, OCM controller, Flux, and kro from Keppel itself — you do **not** need to install them manually before running the script.

---

## Phase CI — GitHub Actions ARC Runner (once per CI cluster)

The CI workflow (`build-push-ocm-bundle.yaml`) needs to pull the keystone Helm chart from
`keppel.eu-nl-1.cloud.sap`, which is only resolvable within SAP's internal network. GitHub's
hosted runners (`ubuntu-latest`) cannot reach it.

**Solution:** Deploy a self-hosted GitHub Actions runner as a pod inside your Gardener shoot.

### Install

```bash
export GITHUB_TOKEN=<your-fine-grained-PAT>  # Actions: Read and Write on this repo
make -f Makefile.scikeystone arc-runner-install
```

### Verify

```bash
make -f Makefile.scikeystone arc-runner-status
```

### GitHub Actions secrets required

| Secret / Variable | Value |
|---|---|
| `ARTIFACTORY_USER` | JFrog username |
| `ARTIFACTORY_TOKEN` | JFrog API token |
| `KEPPEL_USER` | Keppel username |
| `KEPPEL_TOKEN` | Keppel token |
| `ON_SITE_REGISTRY` (variable) | `keppel.eu-nl-1.cloud.sap/cloud-infrastructure-release-management` |

---

## Vault Secrets Structure

All secrets mirror SAP production Vault paths (`vault+kvv2:///secrets/<region>/...`),
replacing `<region>` with `test` for this deployment. `deploy-cluster.sh` auto-generates
all passwords/keys — you never need to set them manually.

```
secrets/test/keystone/keystone-user/admin
  password          — Keystone admin password (20 chars, alphanumeric)

secrets/test/keystone/mariadb-user/keystone
  password          — MariaDB keystone user password

secrets/test/keystone/mariadb-user/root
  password          — MariaDB root password

secrets/test/keystone/mariadb-user/backup
  user              — MariaDB backup username ("keystone-backup")
  password          — MariaDB backup password

secrets/test/keystone/mariadb-user/metis
  username          — MariaDB metis username ("keystone-metis")
  password          — MariaDB metis password

secrets/test/keystone/keystone-fernet-secrets/default
  0, 1, 2           — Fernet keys (token encryption, URL-safe base64 with padding)

secrets/test/keystone/keystone-credentials-secrets/default
  0, 1              — Credential encryption keys (same format)

secrets/test/hermes/rabbitmq-user/notifications-keystone
  username          — RabbitMQ user ("keystone-notifications")
  password          — RabbitMQ password

secrets/test/shared/radius-auth/default
  secret            — RADIUS secret (stub "dummy-radius-secret")

secrets/test/keystone/db-backup/swift
  auth_url, application_credential_id, application_credential_secret,
  region_name, container_name  — Swift object store for MariaDB backups
```

---

## File Inventory

| File | Purpose |
|---|---|
| `ocm/deploy-cluster.sh` | **Main deploy script** — single automated, idempotent, air-gapped entry point |
| `ocm/deploy/keystone-kro-rgd.yaml` | kro ResourceGraphDefinition for `KeystoneStack` |
| `ocm/deploy/infra-kro-rgd.yaml` | kro ResourceGraphDefinition for `InfraStack` |
| `ocm/deploy/keystone-instance.yaml` | `KeystoneStack` CR — applied by deploy script Step 8 |
| `ocm/deploy/infra-instance.yaml` | `InfraStack` CR — applied by deploy script Step 6 |
| `ocm/deploy/kustomization.yaml` | kustomize overlay — applies RGDs + namespace |
| `ocm/keystone-component.yaml` | OCM component descriptor for keystone + seeder charts |
| `ocm/infra-component.yaml` | OCM component descriptor for infra charts |
| `eso/clusterstore.yaml` | ESO `ClusterSecretStore` → Vault token auth |
| `eso/externalsecrets.yaml` | ESO `ExternalSecret` CRs (keystone-helm-values, seeder-values, rabbitmq-secrets, keystone-fernet) |
| `crds/` | Stub CRDs: OpenstackSeed, SentryProject, PrometheusRule, PriorityClasses |
| `vault/vault-init.json` | Vault unseal keys + root token — **gitignored, never commit** |
| `Makefile.scikeystone` | Make targets for manual ops, status checks, recovery |

---

## Step-by-Step Deployment

### The automated path (recommended)

```bash
export KUBECONFIG=/path/to/gardener-shoot-kubeconfig.yaml
export ON_SITE_KEYSTONE_REGISTRY=keppel.eu-nl-1.cloud.sap/cloud-infrastructure-release-management
export ON_SITE_INFRA_REGISTRY=keppel.eu-nl-1.cloud.sap/cloud-infrastructure-release-management
export DB_BACKUP_CREDENTIAL_ID=<app-credential-id>
export DB_BACKUP_CREDENTIAL_SECRET=<app-credential-secret>

# Optional — set if Keppel requires auth
export KEPPEL_USER=<username>
export KEPPEL_TOKEN=<token>

./ocm/deploy-cluster.sh
```

The script is idempotent — safe to re-run if interrupted. Each step checks whether it has already been completed.

---

### What the script does (phase by phase)

#### Phase 0 — Bootstrap platform tools from Keppel

Downloads cert-manager, OCM controller, Flux, and kro Helm charts directly from the infra OCM bundle in Keppel. Installs each via `helm upgrade --install`. Skips any tool that already has Running pods in its namespace.

This is the **only** step that requires Keppel to be reachable. Everything that follows runs entirely within the cluster.

#### Step 2 — Namespaces

Creates `monsoon3`, `vault`, `external-secrets` with `--dry-run=client -o yaml | kubectl apply -f -` (idempotent).

#### Step 3 — Registry pull secret

Creates `keystone-ocm-registry-creds` in all three namespaces. With auth credentials this is a `docker-registry` secret; without credentials it is an empty `dockerconfigjson` secret (anonymous pull).

The secret name `keystone-ocm-registry-creds` matches what `KeystoneStack.spec.registrySecretName` references in the kro RGD.

#### Step 4 — Stub CRDs

Applies `crds/` — OpenstackSeed, PrometheusRule, SentryProject, and PriorityClass stub CRDs. Required before the keystone chart deploys (the chart references these types).

#### Step 5 — kro ResourceGraphDefinitions

```bash
kubectl apply -k ocm/deploy/
```

Applies the namespace and both RGDs. kro processes each RGD and registers the corresponding CRD (`infrastacks.kro.run`, `keystonestacks.kro.run`). The script waits for both CRDs to reach `Established`.

#### Step 6 — InfraStack

Applies `ocm/deploy/infra-instance.yaml` (after substituting `ON_SITE_INFRA_REGISTRY`). kro immediately creates the OCM Repository, Component, and three Resource objects. The script triggers an immediate Flux reconciliation by annotating the OCIRepositories, then waits for the vault HelmRelease to be Ready.

#### Step 6b — Vault init + unseal

Checks whether Vault is already initialized (`vault status -format=json`). If not, runs:
```bash
vault operator init -key-shares=1 -key-threshold=1 -format=json > vault/vault-init.json
```

Saves the output to `vault/vault-init.json` (gitignored). Then unconditionally runs `vault operator unseal` (idempotent — no-op if already unsealed). Enables KV v2 at `secrets/`.

#### Step 6c — Populate Vault

Checks whether `secrets/test/keystone/keystone-user/admin` already exists. If not, generates all credentials using `openssl rand` and `_fernet_key()`, then writes them to Vault.

Fernet keys: generated with `openssl rand 32 | base64 | tr '+/' '-_'` — URL-safe base64 with `=` padding preserved. Valid Fernet keys are exactly 44 chars (32 bytes → base64 with one trailing `=`).

#### Step 6d-e — ESO

Waits for the ESO HelmRelease, then applies `eso/clusterstore.yaml` and `eso/externalsecrets.yaml`. Waits for each ExternalSecret to show `Ready=True` before continuing.

#### Step 7b — MariaDB PVC

Pre-creates the `db-keystone-pvclaim` PVC. The SAP MariaDB subchart uses `autoprovision: false` and expects a PVC to already exist before the MariaDB pod starts.

#### Steps 8-9 — KeystoneStack

Applies `ocm/deploy/keystone-instance.yaml`, waits for the keystone HelmRelease, then waits for the openstack-seeder HelmRelease.

If the keystone HelmRelease enters `InstallFailed` or `UpgradeFailed`:
- Deletes stale Helm hook Jobs (immutable `spec.template` workaround)
- Forces retry via `suspend:true → suspend:false`

#### Step 9b — Bootstrap + immutable role fix

Checks if bootstrap already ran by attempting an admin token request. If HTTP 201 is returned, skips bootstrap. Otherwise runs:

```bash
keystone-manage bootstrap \
  --bootstrap-password "$ADMIN_PASS" \
  --bootstrap-admin-url    "http://keystone.monsoon3.svc.cluster.local:5000/v3" \
  --bootstrap-internal-url "http://keystone.monsoon3.svc.cluster.local:5000/v3" \
  --bootstrap-public-url   "http://identity-3.${REGION}.${TLD}:5000/v3" \
  --bootstrap-region-id    "${REGION}"
```

Then obtains a **system-scoped** token (`scope: {system: {all: true}}`) and PATCHes each immutable role to `{"role":{"options":{"immutable":false}}}`. Annotates the `OpenstackSeed` to trigger immediate reconciliation. Waits for `seeded successfully` (up to 5 minutes).

#### Step 9c — cloudAdminProjectId

Queries the admin project UUID from the Keystone API, then patches the live `KeystoneStack` instance:

```bash
kubectl patch keystonestack keystone -n monsoon3 --type=merge \
  -p '{"spec":{"cloudAdminProjectId":"<uuid>"}}'
```

This propagates through kro to the keystone HelmRelease values, updating `api.cloudAdminProjectId` for Keystone's policy engine.

---

## Upgrading Keystone

When a new chart version or image tag is available:

**1. Update the CI bundle**

Bump `KEYSTONE_VERSION` and/or image tags in `ocm/keystone-component.yaml` (and `Makefile.scikeystone` for local builds), then push. GitHub Actions builds the new OCM bundle and transfers it to Keppel.

**2. Cluster picks it up automatically** (if `suspend: false`)

The OCM Component CR uses a semver lower bound (`>=0.13.3`). When a higher matching version lands in Keppel, the OCM controller resolves it, the Resource CR gets a new digest, and Flux's OCIRepository triggers a HelmRelease upgrade. No manual action needed.

**To gate an upgrade** (defer until you're ready):
```bash
kubectl patch keystonestack keystone -n monsoon3 --type=merge -p '{"spec":{"suspend":true}}'
# ... validate new bundle in staging ...
kubectl patch keystonestack keystone -n monsoon3 --type=merge -p '{"spec":{"suspend":false}}'
```

**If the upgrade gets stuck** (HelmRelease in terminal error):
```bash
make -f Makefile.scikeystone ocm-fresh-install
```

---

## Concourse → this guide step mapping

| Concourse step | This guide |
|---|---|
| Generate admin password → update `keystone.yaml` | Automated — `deploy-cluster.sh` Step 6c |
| Update DB/rabbitmq passwords | Automated — `deploy-cluster.sh` Step 6c |
| Run Concourse deploy task | `./ocm/deploy-cluster.sh` |
| Keystone bootstrap (admin user) | Automated — `deploy-cluster.sh` Step 9b |
| Unset immutable roles | Automated — `deploy-cluster.sh` Step 9b |
| Run seeder pipeline | Automated — openstack-seeder HelmRelease via kro |
| `kubectl get openstackseeds` | `make -f Makefile.scikeystone seeder-status` |
| Get `cloud_admin` project ID → redeploy | Automated — `deploy-cluster.sh` Step 9c |

---

## Lessons Learned

### Infrastructure

| Issue | Root Cause | Fix |
|---|---|---|
| Vault `vault-init` timed out waiting for `condition=Ready` | Vault readiness probe always fails when sealed | Wait for `status.phase=Running` instead |
| ESO `ClusterSecretStore` `InvalidProviderConfig` | `vault-token` secret didn't exist when ESO first validated | Run vault-token-secret before eso-apply-clusterstore |
| RabbitMQ `Init:ImagePullBackOff` | Bitnami restricted free DockerHub pulls after Aug 2025 | Switch to official `rabbitmq:3.13-management` image |
| MariaDB crash loop (4 restarts) | Default CPU limit 250m caused `mariadb-admin status --timeout=5s` probe to time out under 32 Apache worker connections | Raise limits: `cpu: 1`, `memory: 1Gi` in `mariadb.resources` |

### OCM

| Issue | Root Cause | Fix |
|---|---|---|
| `normalization algorithm "jsonNormalisation/v4alpha1" is unknown` | OCM controller supports only v1/v2/v3 | Re-sign with `--normalization jsonNormalisation/v3` |
| OCM controller cached old chart for same version | Controller caches by version string | Bump version whenever chart content changes |

### kro / Helm chart / Flux

| Issue | Root Cause | Fix |
|---|---|---|
| `Invalid Value: "keystone-0.13.3+f7345bba2a8c"` in K8s labels | Flux OCI appends `+<digest>` to chart version; `+` invalid in label values | Patch chart templates with `\| replace "+" "_"` on `Chart.Version` |
| `cannot marshal integer map key` in Flux post-renderer | `secret-fernet.yaml` renders Fernet key indices as bare integers (`0:`, `1:`); `yaml.v2 → json.Marshal` cannot handle `map[interface{}]interface{}` | Add `$patch: replace` kustomize postRenderer to clear `keystone-fernet.data` before marshal; ESO fills keys via `creationPolicy: Merge` |
| Seeder HTTP 504 (Gateway Timeout) | keystone-api not Ready — MariaDB crash loop backed up Apache request queue | Fix MariaDB crash loop first (resource limits) |
| Seeder HTTP 403 "Unable to update immutable role" | `keystone-manage bootstrap` creates roles with `options.immutable: true` | Obtain system-scoped token; PATCH each immutable role to `immutable: false` before seeder runs |
| System-scoped token PATCH rejected (403) | First token was unscoped (no scope → not a system token) | Use `"scope":{"system":{"all":true}}` in auth request |
| Fernet key `Incorrect padding` error in Keystone | Stripped `=` from base64 key; valid Fernet key is 44 chars with trailing `=` | Keep `=` padding in `_fernet_key()` |
| Helm hook Job immutable `spec.template` on retry | ConfigMap hash changed between install attempts; Kubernetes rejects PATCH on existing Job | Delete hook Jobs before retry; Helm can CREATE fresh |
| HelmRelease stuck in `Running 'upgrade'` past timeout | helm-controller goroutine frozen | `make -f Makefile.scikeystone flux-restart-controller` |
| `keystone-cron` Pending — Insufficient memory | Default cron memory request (2Gi) exceeds available node memory | Override: `cron.resources.requests.memory: 128Mi` |

### Seeder

| Issue | Root Cause | Fix |
|---|---|---|
| Seeder HTTP 401 (no admin user) | `keystone-manage bootstrap` not run | Automated in deploy-cluster.sh Step 9b |
| Seeder HTTP 403 (immutable roles) | Bootstrap creates immutable roles | Automated in deploy-cluster.sh Step 9b |
| Seeder loops on retry after success | Old seeder pod didn't see the annotation trigger | Annotate `OpenstackSeed` to force immediate reconciliation |

---

## Troubleshooting

```bash
make -f Makefile.scikeystone status              # kro instances + all components
make -f Makefile.scikeystone ocm-status          # OCM + HelmRelease + kro status
make -f Makefile.scikeystone vault-status        # Vault seal status
make -f Makefile.scikeystone eso-status          # ESO sync status
make -f Makefile.scikeystone flux-watch          # live HelmRelease reconciliation
make -f Makefile.scikeystone flux-restart-controller   # unfreeze stuck helm-controller
make -f Makefile.scikeystone ocm-fresh-install   # clear Helm history + re-apply kro instances
make -f Makefile.scikeystone logs-keystone       # keystone-api logs
make -f Makefile.scikeystone seeder-logs         # openstack-seeder logs
```

| Symptom | Cause | Fix |
|---|---|---|
| `KeystoneStack` or `InfraStack` not Ready | kro dependency chain stalled | `kubectl describe keystonestack keystone -n monsoon3`; check OCM Resource Ready state |
| OCM `Resource` not Ready | OCM Component not resolved or Keppel unreachable | `kubectl describe component keystone-component -n monsoon3`; verify Keppel connectivity |
| `OCIRepository ArtifactFailed` | Digest mismatch or missing registry credentials | Verify bundle was transferred; check `keystone-ocm-registry-creds` |
| `HelmRelease` stuck in `Running 'install/upgrade'` past timeout | helm-controller goroutine frozen | `make flux-restart-controller` |
| `HelmRelease` terminal error after failed install | Stale Helm history | `make ocm-fresh-install` |
| `ClusterSecretStore InvalidProviderConfig` | `vault-token` secret missing | `kubectl exec vault-0 -n vault -- vault status`; re-run vault-token-secret step |
| `ExternalSecret` not syncing | Vault sealed or wrong path | Check `vault status`; verify Vault is unsealed |
| Seeder HTTP 401 | Bootstrap not run | Re-run `deploy-cluster.sh` (idempotent — will run bootstrap) |
| Seeder HTTP 403 on role update | Immutable bootstrap roles | `make fix-immutable-roles` (or re-run `deploy-cluster.sh`) |
| MariaDB crash loop | Liveness probe timeout under load — resource limits too tight | Check `mariadb.resources.limits` in `keystone-kro-rgd.yaml`; must be `cpu: 1`, `memory: 1Gi` |
| `Table 'keystone.project' doesn't exist` after MariaDB restart | MariaDB uses ephemeral storage — schema lost on restart | Add PVC; re-run `keystone-manage db_sync` then `keystone-manage bootstrap` |
