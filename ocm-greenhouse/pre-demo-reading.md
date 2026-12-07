# Pre-Demo Reading: Keystone on OCM + kro + Flux

> Background for understanding the architecture before the demo.
> You do not need to run any commands here — this is reading material only.

---

## Why this architecture exists

SAP's production Keystone deploys via Concourse pipelines. Those pipelines pull charts from Keppel,
inject secrets from SAP's central Vault, and deploy to clusters with SAP DNS and infrastructure.

This project replaces that with a **portable, air-gapped, declarative** deploy that runs on any
Kubernetes cluster — including personal Gardener shoots and customer on-site environments:

| Concern | SAP production | This project |
|---|---|---|
| Secret storage | SAP central Vault | On-cluster HashiCorp Vault |
| Secret injection | Vault agent / pipeline | ESO → K8s Secret → HelmRelease `valuesFrom` |
| Audit notifications | SAP Hermes (external) | On-cluster RabbitMQ |
| Chart source | `keppel.eu-de-1.cloud.sap/ccloud-helm` (direct pull) | OCM bundle in on-site Keppel |
| Deploy trigger | Concourse pipeline job | `./ocm/deploy-cluster.sh` (single script) |
| Signature verification | None | OCM component provenance |
| Seeding | Concourse runs seeder pipeline | openstack-seeder Helm chart |

---

## Component Overview

### Open Component Model (OCM)

OCM packages Helm charts and container images into versioned, signable **components** stored in
any OCI registry (here: Keppel). Think of it as a software bill of materials with provenance.

Two OCM components are used:

| Component | Contents |
|---|---|
| `ocm.software/sap/keystone/core` | keystone chart `v0.13.3` + openstack-seeder chart `v0.1.0` |
| `ocm.software/sap/keystone/infra/*` | cert-manager, OCM controller, Flux, kro, Vault, ESO, RabbitMQ charts |

The OCM **k8s toolkit** (controller) runs on the cluster and watches for `Repository`, `Component`,
and `Resource` CRs. When a `Resource` is ready, it exposes the resolved OCI registry URL
(registry + repository + digest) as `resource.access.toOCI()` in the status — which Flux then
uses as the `OCIRepository` source.

### kro (ResourceGraphDefinition)

kro (`ResourceGraphDefinition`) expresses a dependency graph of Kubernetes resources as a single
CRD. When you apply a CR of that CRD, kro expands it into all the declared child resources,
injecting CEL-evaluated values between them.

Two `ResourceGraphDefinition` files are in `ocm/deploy/`:

**`infra-kro-rgd.yaml`** — defines `InfraStack`:
```
InfraStack CR
  └── OCM Repository → OCM Component (ocm.software/sap/keystone/infra)
       ├── vault-chart Resource → Flux OCIRepository → vault HelmRelease
       ├── eso-chart Resource   → Flux OCIRepository → eso HelmRelease
       └── rabbitmq-chart Resource → Flux OCIRepository → rabbitmq HelmRelease
```

**`keystone-kro-rgd.yaml`** — defines `KeystoneStack`:
```
KeystoneStack CR
  └── OCM Repository → OCM Component (ocm.software/sap/keystone/core)
       ├── keystone-chart Resource → Flux OCIRepository → keystone HelmRelease
       └── seeder-chart Resource   → Flux OCIRepository → openstack-seeder HelmRelease
```

Each HelmRelease depends on the previous one (defined via `dependsOn`), so Flux deploys them
in order: Vault → ESO → RabbitMQ → Keystone → Seeder.

### Flux

Flux's `helm-controller` watches for `HelmRelease` CRs and performs `helm upgrade --install`.
It reads chart content from an `OCIRepository` (OCI pull) and injects values from K8s Secrets
referenced in `valuesFrom`.

The `KeystoneStack` CR's `suspend: false/true` field propagates to all `OCIRepository` and
`HelmRelease` resources — set it to `true` to gate upgrades until you're ready.

### HashiCorp Vault + ESO

Vault stores all credentials at paths that mirror SAP production:
```
secrets/test/keystone/keystone-user/admin          → adminPassword
secrets/test/keystone/mariadb-user/keystone        → MariaDB keystone user password
secrets/test/keystone/keystone-fernet-secrets/default → Fernet keys (token encryption)
secrets/test/hermes/rabbitmq-user/notifications-keystone → RabbitMQ credentials
...
```

ESO's `ExternalSecret` CRs pull these values from Vault and materialise them as K8s Secrets.
The keystone HelmRelease reads from `keystone-helm-values` via `valuesFrom`; the seeder reads
from `seeder-values`.

The `keystone-fernet` secret uses `creationPolicy: Merge` because the keystone chart creates it
first (as an empty secret), and ESO adds the fernet keys on top.

---

## deploy-cluster.sh

`ocm/deploy-cluster.sh` is the single entry point for a fresh cluster deploy. It is:

- **Idempotent**: safe to re-run. Each step checks if its work is already done before doing it.
- **Air-gapped**: after the env vars point at Keppel, no external internet is needed.
- **Automated**: no manual steps are required. The script runs bootstrap, unseals Vault, clears
  immutable roles, waits for seeder success, and patches `cloudAdminProjectId`.

### Required environment variables

| Variable | Example | Purpose |
|---|---|---|
| `KUBECONFIG` | `/path/to/kubeconfig.yaml` | Target cluster |
| `ON_SITE_KEYSTONE_REGISTRY` | `keppel.eu-nl-1.cloud.sap/cloud-infrastructure-release-management` | Keppel path holding keystone OCM bundle |
| `ON_SITE_INFRA_REGISTRY` | (same as above, usually) | Keppel path holding infra OCM bundle |
| `DB_BACKUP_CREDENTIAL_ID` | `abc123...` | OpenStack App Credential for Swift DB backup |
| `DB_BACKUP_CREDENTIAL_SECRET` | `...` | Secret for the App Credential above |

Optional: `KEPPEL_USER`, `KEPPEL_TOKEN` for authenticated Keppel pull.

### Script phases

```
Phase 0  Bootstrap platform tools from Keppel (cert-manager, OCM controller, Flux, kro)
Step 1   Verify cluster connectivity
Step 2   Create namespaces (monsoon3, vault, external-secrets)
Step 3   Create registry pull secret (keystone-ocm-registry-creds)
Step 4   Apply stub CRDs (OpenstackSeed, PrometheusRule, SentryProject)
Step 5   Apply kro RGDs → register InfraStack and KeystoneStack CRDs
Step 6   Apply InfraStack CR → wait for Vault HelmRelease Ready
Step 6b  Vault init + unseal + KV v2 enable
Step 6c  Populate Vault with auto-generated credentials
Step 6d  Wait for ESO HelmRelease Ready
Step 6e  Apply ESO ClusterSecretStore + ExternalSecrets → wait for sync
         (creates keystone-helm-values, seeder-values, rabbitmq-secrets)
Step 7   Verify secrets exist
Step 7b  Pre-create MariaDB PVC (autoprovision: false)
Step 8   Apply KeystoneStack CR → wait for keystone + seeder HelmReleases Ready
Step 9   Wait for keystone HelmRelease (auto-retry if Helm hook job is immutable)
Step 9b  keystone-manage bootstrap (admin user, Default domain, initial roles)
         + clear immutable flags on bootstrap-created roles
         + trigger OpenstackSeed reconciliation
         + wait for "seeded successfully"
Step 9c  Query admin project UUID → patch KeystoneStack cloudAdminProjectId
Verify   Print final status of all HelmReleases and pods
```

---

## Key Design Decisions and Gotchas

### Why `keystone-manage bootstrap` is not part of the chart

The keystone Helm chart runs `db_sync` (creates tables) but not `bootstrap` (creates admin user,
Default domain, initial roles). This is intentional in SAP's production setup — bootstrap is a
one-time operation that production runs outside the chart. For fresh clusters we must run it
manually or (as here) automated in the deploy script.

### Why bootstrap creates immutable roles

`keystone-manage bootstrap` creates `admin`, `member`, `reader`, `service`, `manager` roles with
`options.immutable: true`. This prevents accidental deletion in production. The openstack-seeder
tries to update role descriptions (`PUT /v3/roles/<id>`) and gets HTTP 403. The fix is to obtain
a **system-scoped** admin token (`scope: {system: {all: true}}`) and PATCH each immutable role
to `{options: {immutable: false}}` before the seeder runs. deploy-cluster.sh does this in Step 9b.

### Why MariaDB needs explicit resource limits

The SAP keystone chart deploys 32 Apache worker threads. When they all connect to MariaDB during
startup, MariaDB's CPU usage spikes. With the chart's default limits (250m CPU / 256Mi memory),
the liveness probe (`mariadb-admin status --timeout=5s`) times out under load, Kubernetes kills
the pod, and a restart loop begins. The fix is explicit limits: `cpu: 1`, `memory: 1Gi`.

### Why `$patch: replace` is in the HelmRelease postRenderer

The keystone chart's `secret-fernet.yaml` renders Fernet key indices as unquoted integers
(`0: <base64>`, `1: <base64>`). Flux's JSON post-renderer serialises the YAML via `yaml.v2 →
json.Marshal`, which cannot handle `map[interface{}]interface{}` with integer keys. The
`$patch: replace` kustomize patch clears `keystone-fernet.data` to `{}` before Flux renders it,
so the integer keys are never marshalled. ESO then fills in the real keys via `creationPolicy: Merge`.

### Why `suspend: false/true` matters

Setting `suspend: true` on the `KeystoneStack` instance propagates to all `OCIRepository` and
`HelmRelease` resources kro creates. This lets you gate an upgrade: transfer the new bundle to
Keppel, then flip `suspend` to release. Setting `suspend: false` (the default) means Flux upgrades
automatically whenever a new digest appears at the resolved OCI URL.

### cloudAdminProjectId

The keystone policy rules reference a `cloud_admin` project UUID. The placeholder `"default"`
is used at deploy time (before the project exists). deploy-cluster.sh Step 9c queries the real
UUID after the seeder creates it and patches the live `KeystoneStack` instance. The `keystone-instance.yaml`
file in git keeps `"default"` as the placeholder — do not commit the real UUID there.

---

## File Map

| File | Purpose |
|---|---|
| `ocm/deploy-cluster.sh` | Main deploy script — the single entry point |
| `ocm/deploy/keystone-kro-rgd.yaml` | kro ResourceGraphDefinition for `KeystoneStack` |
| `ocm/deploy/infra-kro-rgd.yaml` | kro ResourceGraphDefinition for `InfraStack` |
| `ocm/deploy/keystone-instance.yaml` | `KeystoneStack` CR (applied by deploy-cluster.sh Step 8) |
| `ocm/deploy/infra-instance.yaml` | `InfraStack` CR (applied by deploy-cluster.sh Step 6) |
| `ocm/deploy/kustomization.yaml` | kustomize overlay — applies RGDs + namespace |
| `ocm/keystone-component.yaml` | OCM component descriptor for keystone + seeder charts |
| `ocm/infra-component.yaml` | OCM component descriptor for infra charts |
| `eso/clusterstore.yaml` | ESO `ClusterSecretStore` → Vault token auth |
| `eso/externalsecrets.yaml` | ESO `ExternalSecret` CRs (keystone-helm-values, seeder-values, rabbitmq-secrets) |
| `crds/` | Stub CRDs: OpenstackSeed, SentryProject, PrometheusRule, PriorityClasses |
| `vault/vault-init.json` | Vault unseal keys + root token — **gitignored, never commit** |
| `Makefile.scikeystone` | Make targets for manual ops, status, recovery |
