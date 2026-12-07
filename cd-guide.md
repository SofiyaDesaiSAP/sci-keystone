# CD Guide: Deploying and Upgrading Keystone on a Cluster

> CD is everything in the `ocm/` folder. The bundles arrive in Keppel (CI's job).
> From there, two paths:
>
> | Scenario | How |
> |---|---|
> | **First time on a new cluster** | `ocm/deploy-cluster.sh` — single automated, idempotent script |
> | **Updates and upgrades** | Flux — automatic when OCM controller detects a new version in Keppel |

---

## Architecture

```
Keppel (on-site OCI registry — bundles delivered here by CI)
  ├── ocm.software/sap/keystone/core         keystone chart + seeder chart
  └── ocm.software/sap/keystone/infra/*      cert-manager, OCM controller,
                                              Flux, kro, Vault, ESO, RabbitMQ

Target cluster (Gardener shoot)
  │
  ├── Phase 0  deploy-cluster.sh bootstraps platform tools from Keppel
  │               cert-manager → OCM controller → Flux → kro
  │               (skipped on subsequent runs — pods already Running)
  │
  ├── Steps 2-5  namespaces, registry secret, stub CRDs, kro RGDs
  │               kubectl apply -k ocm/deploy/
  │               → registers InfraStack CRD  (from ocm/deploy/infra-kro-rgd.yaml)
  │               → registers KeystoneStack CRD (from ocm/deploy/keystone-kro-rgd.yaml)
  │
  ├── Step 6   InfraStack CR applied  (ocm/deploy/infra-instance.yaml)
  │               kro expands →
  │                 OCM Repository → OCM Component → OCM Resource (vault-chart)
  │                   resource.access.toOCI() → Flux OCIRepository → vault HelmRelease
  │               (same chain for eso, rabbitmq)
  │
  ├── Steps 6b-6e  Vault init + populate + ESO sync
  │               All credentials auto-generated — no manual secret files
  │               ESO syncs → keystone-helm-values, seeder-values, rabbitmq-secrets
  │
  ├── Steps 7-9  KeystoneStack CR applied  (ocm/deploy/keystone-instance.yaml)
  │               kro expands →
  │                 OCM Resource (keystone-chart) → Flux OCIRepository → keystone HelmRelease
  │                 OCM Resource (seeder-chart)   → Flux OCIRepository → seeder HelmRelease
  │
  └── Steps 9b-9c  Bootstrap + seed
        keystone-manage bootstrap (admin user, Default domain, initial roles)
        PATCH immutable roles → immutable:false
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

## First-Time Deploy: `ocm/deploy-cluster.sh`

### Prerequisites

- [ ] OCM bundles (keystone + infra) already in Keppel — CI must have run first
- [ ] Gardener shoot cluster running, kubeconfig available
- [ ] `kubectl`, `jq` on PATH
- [ ] OpenStack Application Credential for Swift DB backup

### Run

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

The script is **idempotent** — safe to re-run if interrupted. Each step checks whether its
work is already done before doing anything.

### Script phases

#### Phase 0 — Bootstrap platform tools

Downloads cert-manager, OCM controller, Flux, and kro Helm charts from the infra OCM bundle
in Keppel. Installs each via `helm upgrade --install`. Skips any tool that already has
Running pods.

This is the **only** step that requires Keppel to be reachable. Everything that follows
runs entirely within the cluster.

#### Step 2 — Namespaces

Creates `monsoon3`, `vault`, `external-secrets` (idempotent via `--dry-run=client`).

#### Step 3 — Registry pull secret

Creates `keystone-ocm-registry-creds` in all three namespaces. With auth credentials this is
a `docker-registry` secret; without credentials it is an empty `dockerconfigjson` secret
for anonymous pull. The name matches `KeystoneStack.spec.registrySecretName` in the kro RGD.

#### Step 4 — Stub CRDs

Applies `crds/` — OpenstackSeed, PrometheusRule, SentryProject, PriorityClass stub CRDs.
Required before the keystone chart deploys (the chart references these types).

#### Step 5 — kro ResourceGraphDefinitions

```bash
kubectl apply -k ocm/deploy/
```

Applies both RGDs from `ocm/deploy/`. kro registers `infrastacks.kro.run` and
`keystonestacks.kro.run`. The script waits for both CRDs to reach `Established`.

#### Step 6 — InfraStack CR

Applies `ocm/deploy/infra-instance.yaml`. kro immediately creates the OCM Repository,
Component, and three Resource objects (vault, eso, rabbitmq). Waits for the vault
HelmRelease to be Ready.

#### Step 6b — Vault init + unseal

If not already initialized:
```bash
vault operator init -key-shares=1 -key-threshold=1 -format=json > vault/vault-init.json
```

Then unconditionally unseals (idempotent — no-op if already unsealed) and enables KV v2
at `secrets/`. `vault/vault-init.json` is gitignored — never commit it.

#### Step 6c — Populate Vault

Checks if `secrets/test/keystone/keystone-user/admin` already exists. If not, generates
all credentials with `openssl rand` and writes them to Vault.

Fernet keys: `openssl rand 32 | base64 | tr '+/' '-_'` — URL-safe base64, `=` padding
kept. Valid Fernet keys are exactly 44 chars.

#### Steps 6d-e — ESO

Waits for the ESO HelmRelease, then applies `eso/clusterstore.yaml` and
`eso/externalsecrets.yaml`. Waits for each ExternalSecret to show `Ready=True`.

#### Step 7b — MariaDB PVC

Pre-creates `db-keystone-pvclaim`. The SAP MariaDB subchart uses `autoprovision: false`
and expects a PVC to already exist before the MariaDB pod starts.

#### Steps 8-9 — KeystoneStack CR

Applies `ocm/deploy/keystone-instance.yaml`, waits for the keystone HelmRelease, then
waits for the openstack-seeder HelmRelease.

If the keystone HelmRelease enters `InstallFailed` or `UpgradeFailed`:
- Deletes stale Helm hook Jobs (immutable `spec.template` workaround)
- Forces retry via `suspend:true → suspend:false`

#### Step 9b — Bootstrap + immutable role fix

Checks if bootstrap already ran. If not:

```bash
keystone-manage bootstrap \
  --bootstrap-password "$ADMIN_PASS" \
  --bootstrap-admin-url    "http://keystone.monsoon3.svc.cluster.local:5000/v3" \
  --bootstrap-internal-url "http://keystone.monsoon3.svc.cluster.local:5000/v3" \
  --bootstrap-public-url   "http://identity-3.${REGION}.${TLD}:5000/v3" \
  --bootstrap-region-id    "${REGION}"
```

Then obtains a **system-scoped** token (`scope: {system: {all: true}}`) and PATCHes each
immutable role to `{role: {options: {immutable: false}}}`. Triggers seeder reconciliation.
Waits for `seeded successfully`.

Why system-scoped: an unscoped token is not a system token and cannot modify role options.
The scope must be explicitly set.

#### Step 9c — cloudAdminProjectId

Queries the admin project UUID, then patches the live `KeystoneStack`:

```bash
kubectl patch keystonestack keystone -n monsoon3 --type=merge \
  -p '{"spec":{"cloudAdminProjectId":"<uuid>"}}'
```

This propagates through kro to `api.cloudAdminProjectId` in the keystone HelmRelease values.
The `ocm/deploy/keystone-instance.yaml` in git keeps `"default"` as placeholder — do not
commit the real UUID there.

---

## Updates and Upgrades: Flux

After the first deploy, **all future upgrades are automatic**. No `deploy-cluster.sh` needed.

```
CI builds new bundle → JFrog → deploy.yaml transfers → Keppel
                                                          │
                                              OCM controller polls every 10m
                                              New semver detected (>=0.13.3)
                                              Resource CR digest updated
                                                          │
                                              Flux OCIRepository sees new digest
                                              HelmRelease upgrade triggered automatically
```

### Gating an upgrade

Set `suspend: true` on the `KeystoneStack` to hold all upgrades until you're ready:

```bash
kubectl patch keystonestack keystone -n monsoon3 --type=merge -p '{"spec":{"suspend":true}}'
# ... validate new bundle ...
kubectl patch keystonestack keystone -n monsoon3 --type=merge -p '{"spec":{"suspend":false}}'
```

`suspend` propagates to all OCIRepository and HelmRelease resources kro created for that
instance — one field gates the entire stack.

### If the upgrade gets stuck

```bash
make -f Makefile.scikeystone ocm-fresh-install
```

---

## `ocm/` Folder — File Inventory

| File | Purpose |
|---|---|
| `ocm/deploy-cluster.sh` | First-time deploy script — idempotent, air-gapped |
| `ocm/deploy/keystone-kro-rgd.yaml` | kro ResourceGraphDefinition for `KeystoneStack` |
| `ocm/deploy/infra-kro-rgd.yaml` | kro ResourceGraphDefinition for `InfraStack` |
| `ocm/deploy/keystone-instance.yaml` | `KeystoneStack` CR (applied at Step 8) |
| `ocm/deploy/infra-instance.yaml` | `InfraStack` CR (applied at Step 6) |
| `ocm/deploy/kustomization.yaml` | kustomize overlay — applies RGDs + namespace |
| `ocm/keystone-component.yaml` | OCM component descriptor (used by CI) |
| `ocm/infra-component.yaml` | OCM component descriptor (used by CI) |

Supporting files outside `ocm/`:

| File | Purpose |
|---|---|
| `eso/clusterstore.yaml` | ESO `ClusterSecretStore` → Vault token auth |
| `eso/externalsecrets.yaml` | ESO `ExternalSecret` CRs |
| `crds/` | Stub CRDs: OpenstackSeed, SentryProject, PrometheusRule, PriorityClasses |
| `vault/vault-init.json` | Vault unseal keys + root token — **gitignored, never commit** |

---

## Vault Secrets Structure

All secrets mirror SAP production Vault paths, replacing `<region>` with `test`.
The deploy script auto-generates everything — no manual secret setup needed.

```
secrets/test/keystone/keystone-user/admin
  password          — Keystone admin password (20 chars, alphanumeric)

secrets/test/keystone/mariadb-user/keystone / root / backup / metis
  password          — MariaDB user passwords
  user/username     — MariaDB usernames (for backup and metis)

secrets/test/keystone/keystone-fernet-secrets/default
  0, 1, 2           — Fernet keys (URL-safe base64, = padding kept, 44 chars each)

secrets/test/keystone/keystone-credentials-secrets/default
  0, 1              — Credential encryption keys (same format)

secrets/test/hermes/rabbitmq-user/notifications-keystone
  username          — "keystone-notifications"
  password          — RabbitMQ password

secrets/test/shared/radius-auth/default
  secret            — "dummy-radius-secret"

secrets/test/keystone/db-backup/swift
  auth_url, application_credential_id, application_credential_secret,
  region_name, container_name  — Swift object store for MariaDB backups
```

---

## Troubleshooting

```bash
make -f Makefile.scikeystone status               # kro instances + all components
make -f Makefile.scikeystone ocm-status           # OCM + HelmRelease + kro status
make -f Makefile.scikeystone vault-status         # Vault seal status
make -f Makefile.scikeystone eso-status           # ESO sync status
make -f Makefile.scikeystone flux-watch           # live HelmRelease reconciliation
make -f Makefile.scikeystone flux-restart-controller   # unfreeze stuck helm-controller
make -f Makefile.scikeystone ocm-fresh-install    # clear Helm history + re-apply kro instances
make -f Makefile.scikeystone logs-keystone        # keystone-api logs
make -f Makefile.scikeystone seeder-logs          # openstack-seeder logs
```

| Symptom | Cause | Fix |
|---|---|---|
| `KeystoneStack`/`InfraStack` not Ready | kro dependency chain stalled | `kubectl describe keystonestack keystone -n monsoon3`; check OCM Resource Ready |
| OCM `Resource` not Ready | OCM Component not resolved or Keppel unreachable | `kubectl describe component -n monsoon3`; verify Keppel reachable |
| `OCIRepository ArtifactFailed` | Digest mismatch or missing registry credentials | Verify bundle was transferred; check `keystone-ocm-registry-creds` secret |
| `HelmRelease` stuck past timeout | helm-controller goroutine frozen | `make flux-restart-controller` |
| `HelmRelease` terminal error | Stale Helm history | `make ocm-fresh-install` |
| `ClusterSecretStore InvalidProviderConfig` | `vault-token` secret missing | Re-run vault-token-secret step |
| `ExternalSecret` not syncing | Vault sealed or wrong path | Check `vault status`; verify Vault is unsealed |
| Seeder HTTP 401 | Bootstrap not run | Re-run `deploy-cluster.sh` (idempotent) |
| Seeder HTTP 403 on role update | Immutable bootstrap roles | `make fix-immutable-roles` or re-run `deploy-cluster.sh` |
| MariaDB crash loop | Liveness probe timeout — resource limits too low | `mariadb.resources.limits` must be `cpu: 1`, `memory: 1Gi` |
| `Table 'keystone.project' doesn't exist` | MariaDB ephemeral storage — schema lost on restart | Add PVC; re-run `keystone-manage db_sync` then `keystone-manage bootstrap` |

---

## Lessons Learned

### Infrastructure

| Issue | Root Cause | Fix |
|---|---|---|
| Vault `vault-init` timed out on `condition=Ready` | Vault readiness probe always fails when sealed | Wait for `status.phase=Running` instead |
| ESO `ClusterSecretStore` `InvalidProviderConfig` | `vault-token` secret missing when ESO first validated | Create vault-token secret before applying ClusterSecretStore |
| RabbitMQ `Init:ImagePullBackOff` | Bitnami restricted free DockerHub pulls after Aug 2025 | Use official `rabbitmq:3.13-management` image |
| MariaDB crash loop | Default CPU limit 250m; `mariadb-admin status --timeout=5s` times out under 32 Apache worker connections | `cpu: 1`, `memory: 1Gi` in `mariadb.resources` |

### kro / Helm / Flux

| Issue | Root Cause | Fix |
|---|---|---|
| `cannot marshal integer map key` | `secret-fernet.yaml` renders Fernet indices as bare integers | `$patch: replace` postRenderer clears `keystone-fernet.data`; ESO fills via `creationPolicy: Merge` |
| Seeder HTTP 504 | keystone-api not Ready — MariaDB crash loop backed up Apache queue | Fix MariaDB resource limits first |
| Seeder HTTP 403 "Unable to update immutable role" | `keystone-manage bootstrap` creates immutable roles | System-scoped token + PATCH `immutable: false` before seeder |
| System-scoped PATCH rejected (403) | Unscoped token is not a system token | Use `"scope":{"system":{"all":true}}` in auth request |
| Fernet key `Incorrect padding` | `=` stripped from base64 | Keep `=` padding; valid Fernet key is exactly 44 chars |
| Helm hook Job immutable `spec.template` on retry | ConfigMap hash changed; Kubernetes rejects PATCH on existing Job | Delete hook Jobs before retry |
| `keystone-cron` Pending — Insufficient memory | Default cron request (2Gi) exceeds node memory | Override: `cron.resources.requests.memory: 128Mi` |

### Seeder

| Issue | Root Cause | Fix |
|---|---|---|
| Seeder HTTP 401 (no admin user) | Bootstrap not run | Automated in deploy-cluster.sh Step 9b |
| Seeder loops on retry after success | Old pod didn't see the annotation trigger | Annotate `OpenstackSeed` to force immediate reconciliation |
