# Demo Script: Air-Gapped Keystone Deployment — OCM + kro + Flux

> **Execution context key**
>
> | Label | Meaning |
> |---|---|
> | `[LOCAL]` | Runs on your laptop/workstation — needs `kubectl`, `ocm`, `jq` |
> | `[CLUSTER]` | Runs against the target k8s cluster via `kubectl` |
> | `[IN-POD]` | Runs inside a pod via `kubectl exec` |

---

## Narrative

> "The keystone charts and all container images are packaged as a signed OCM bundle in Keppel — the on-site OCI registry. We run a single shell script. It bootstraps the platform tools from Keppel (fully air-gapped), generates all credentials in Vault, deploys InfraStack (Vault, ESO, RabbitMQ) and KeystoneStack (Keystone + Seeder) through kro ResourceGraphDefinitions and Flux HelmReleases, runs `keystone-manage bootstrap`, clears the immutable role flags, and waits for `OpenstackSeed seeded successfully`. By the time the script finishes, Keystone is fully operational. Zero manual steps."

---

## Architecture at a Glance

```
Keppel (on-site OCI registry)
  ├── ocm.software/sap/keystone/core         (keystone chart + seeder chart)
  └── ocm.software/sap/keystone/infra/*      (cert-manager, OCM controller,
                                               Flux, kro, Vault, ESO, RabbitMQ)

Target cluster (Gardener shoot)
  │
  ├── Phase 0: deploy-cluster.sh bootstraps platform tools from Keppel
  │     cert-manager → OCM controller → Flux → kro
  │
  ├── Steps 2-5: namespaces, registry secret, stub CRDs, kro RGDs
  │     kubectl apply -k ocm/deploy/
  │     → registers KeystoneStack CRD (kro processes InfraStack RGD)
  │     → registers InfraStack CRD  (kro processes KeystoneStack RGD)
  │
  ├── Step 6: InfraStack CR
  │     kro expands → OCM Repository → OCM Component → OCM Resource
  │     OCM Resource resolves OCI URL → Flux OCIRepository → HelmRelease
  │     vault HelmRelease Ready
  │
  ├── Steps 6b-6e: Vault init + populate + ESO sync
  │     All credentials auto-generated and written to Vault
  │     ESO syncs → keystone-helm-values, seeder-values, rabbitmq-secrets
  │
  ├── Steps 7-9: KeystoneStack CR
  │     kro expands → keystone HelmRelease + openstack-seeder HelmRelease
  │
  └── Steps 9b-9c: Bootstrap + seed
        keystone-manage bootstrap (admin user, Default domain, initial roles)
        Clear immutable role flags (admin, member, reader, service, manager)
        OpenstackSeed seeded successfully ✓
        Patch cloudAdminProjectId with real admin project UUID
```

---

## PART 0 — Pre-Demo Setup (done once before demo)

> These steps build and push the OCM bundles to Keppel. In production this is handled by
> GitHub Actions CI/CD workflows. Skip to PART 1 if bundles are already in Keppel.

### What CI/CD does (GitHub Actions)

1. **`build-push-ocm-bundle.yaml`** — builds two OCM bundles (keystone + infra), pushes to JFrog.
2. **`deploy.yaml`** — transfers both bundles from JFrog → Keppel with `--copy-resources`,
   making charts and images available for air-gapped cluster deploys.

After CI/CD runs, verify the keystone bundle is in Keppel:

**`[LOCAL]`**
```bash
ocm get componentversion \
  --repo oci://keppel.eu-nl-1.cloud.sap/cloud-infrastructure-release-management \
  ocm.software/sap/keystone/core:0.13.3
```

Expected: one row showing the component with `READY=True`.

---

## PART 1 — The Deploy *(THE DEMO MOMENT)*

> **One script. No manual steps. Fully automated.**

### Set required environment variables

**`[LOCAL]`** — Export the required vars before running the script.
```bash
export KUBECONFIG=/path/to/gardener-shoot-kubeconfig.yaml

# On-site Keppel registry (both keystone and infra bundles are here)
export ON_SITE_KEYSTONE_REGISTRY=keppel.eu-nl-1.cloud.sap/cloud-infrastructure-release-management
export ON_SITE_INFRA_REGISTRY=keppel.eu-nl-1.cloud.sap/cloud-infrastructure-release-management

# OpenStack Application Credential for Swift DB backup storage
# Create via SCI Horizon: Identity → Application Credentials (role: swiftoperator)
export DB_BACKUP_CREDENTIAL_ID=<your-app-credential-id>
export DB_BACKUP_CREDENTIAL_SECRET=<your-app-credential-secret>

# Optional — set if Keppel requires authentication (most SAP environments allow anonymous pull)
export KEPPEL_USER=<your-username>
export KEPPEL_TOKEN=<your-keppel-token>
```

### Run the script

**`[LOCAL]`** — Run from the repo root.
```bash
./ocm/deploy-cluster.sh
```

The script runs the following phases automatically:

| Phase | What happens |
|---|---|
| **Phase 0** | cert-manager, OCM controller, Flux, kro bootstrapped from Keppel (air-gapped) |
| **Step 2** | Namespaces: `monsoon3`, `vault`, `external-secrets` |
| **Step 3** | Registry pull secret `keystone-ocm-registry-creds` |
| **Step 4** | Stub CRDs (OpenstackSeed, PrometheusRule, SentryProject) |
| **Step 5** | kro RGDs applied → `InfraStack` and `KeystoneStack` CRDs registered |
| **Step 6** | InfraStack CR applied → Vault HelmRelease deployed |
| **Step 6b** | Vault initialized, unsealed, KV v2 enabled |
| **Step 6c** | All credentials generated and written to Vault |
| **Step 6d-e** | ESO ClusterSecretStore + ExternalSecrets synced |
| **Step 7** | Verify `keystone-helm-values` and `seeder-values` secrets exist |
| **Step 7b** | MariaDB PVC pre-created |
| **Step 8** | KeystoneStack CR applied → keystone + seeder HelmReleases deployed |
| **Step 9** | Wait for keystone and seeder HelmReleases Ready |
| **Step 9b** | `keystone-manage bootstrap` (admin user, Default domain, initial roles) + immutable role fix |
| **Step 9c** | Patch `cloudAdminProjectId` with real admin project UUID |

Expected total time: **~15-20 minutes** on a fresh cluster.

---

## PART 2 — What kro is doing *(show during wait)*

> While the script runs, explain and show what kro is doing behind the scenes.

**`[CLUSTER]`** — Show the kro ResourceGraphDefinitions. These define the full resource graph.
```bash
kubectl get resourcegraphdefinitions
```

Expected: `keystone-stack` and `infra-stack` with `Ready=True`.

**`[CLUSTER]`** — Show the kro instances — single CRs that represent the full deploy intent.
```bash
kubectl get keystonestack,infrastack -n monsoon3
```

**`[CLUSTER]`** — Watch kro expand each CR into OCM + Flux resources.
```bash
# OCM resolves the OCI registry path for each chart
kubectl get repository.delivery.ocm.software,component.delivery.ocm.software,resource.delivery.ocm.software -n monsoon3

# Flux OCIRepositories point directly at chart digests in Keppel
kubectl get ocirepository -n monsoon3

# HelmReleases — one per chart
kubectl get helmrelease -n monsoon3 -w
```

> **Key insight:** The `KeystoneStack` CR has just 7 fields (`onSiteRegistry`, `keystoneImageTag`, etc.).
> kro expands it into 10+ Kubernetes objects. The operator never touches individual CRs.

---

## PART 3 — Verify

**`[CLUSTER]`** — All pods running.
```bash
kubectl get pods -n monsoon3
kubectl get pods -n vault
kubectl get pods -n external-secrets
```

**`[CLUSTER]`** — Seeder succeeded.
```bash
kubectl get events -n monsoon3 \
  --field-selector reason=Synced,involvedObject.name=keystone-seed
```

Expected: `seeded successfully` in the message.

**`[LOCAL]`** — Keystone API responding.
```bash
kubectl port-forward svc/keystone -n monsoon3 5000:5000 &
sleep 2
curl -s http://localhost:5000/v3 | python3 -m json.tool | grep '"status"'
```

Expected: `"status": "stable"`.

**`[CLUSTER]`** — Seeder created the expected resources.
```bash
# Check roles
kubectl exec -n monsoon3 deploy/openstack-seeder -- \
  curl -s http://keystone.monsoon3.svc.cluster.local:5000/v3/roles \
  -H "X-Auth-Token: $(kubectl get secret keystone-helm-values -n monsoon3 \
    -o jsonpath='{.data.values\.yaml}' | base64 -d | awk '/adminPassword/{print $2}' | tr -d '"')"
```

---

## Quick Troubleshooting Reference

| Symptom | Where to look | Fix |
|---|---|---|
| `HelmRelease stuck in Running 'install/upgrade'` past timeout | `kubectl describe helmrelease -n monsoon3` | `make flux-restart-controller`, then `make ocm-fresh-install` |
| `ExternalSecret not syncing` | `kubectl describe externalsecret -n monsoon3` | Vault may be sealed — check `vault status` via `make vault-port-forward` |
| `Seeder gets HTTP 401` | Seeder pod logs | Bootstrap may not have run — re-run `deploy-cluster.sh` (idempotent) |
| `Seeder gets HTTP 403 on role update` | Seeder pod logs | Immutable roles not cleared — `make fix-immutable-roles` |
| `MariaDB crash loop` | `kubectl describe pod keystone-mariadb-* -n monsoon3` | Resource limits too low — check `mariadb.resources` in `keystone-kro-rgd.yaml` |
| `OCIRepository ArtifactFailed` | `kubectl describe ocirepository -n monsoon3` | Registry credentials or digest mismatch — verify bundle was transferred |
| `InfraStack/KeystoneStack not Ready` | `kubectl describe keystonestack keystone -n monsoon3` | kro dependency chain — check `kubectl get resource.delivery.ocm.software -n monsoon3` |
