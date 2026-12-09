# Upgrade Guide

> This guide covers how to upgrade Keystone and infra components (Vault, ESO, RabbitMQ, etc.)
> in a production air-gapped environment using the OCM + kro + Flux pipeline.

---

## How upgrades work

```
versions.env bump → git push main
  │
  ▼
CI: build-push-ocm-bundle.yaml
  builds new OCM bundle → pushes to JFrog → signs (keyless Sigstore)
  │
  ▼
CI: deploy.yaml  (triggers automatically after build succeeds)
  ocm transfer --copy-resources  JFrog → Keppel
  all charts + container images copied into Keppel
  │
  ▼
Cluster (air-gapped from this point — no internet needed)
  OCM controller polls Keppel every 10 min
  new semver detected → Resource CR digest updated
  Flux OCIRepository sees new digest → HelmRelease upgrade
```

**The suspend gate** controls when Flux actually upgrades:

```bash
suspend: true   → bundle lands in Keppel, OCM detects it, Flux does NOT upgrade
suspend: false  → Flux upgrades immediately when new digest is detected
```

Set `suspend: true` before pushing a version bump. Flip to `false` only after staging validates.

---

## Upgrade types

| Component | Bundle | CI runner | Requires SAP network |
|---|---|---|---|
| Keystone chart | `keystone-bundle.ctf` | ARC runner | Yes (pulls chart from Keppel) |
| Seeder chart | `keystone-bundle.ctf` | ARC runner | Yes |
| Vault | `prerequisites-bundle.ctf` | ubuntu-latest | No |
| ESO | `prerequisites-bundle.ctf` | ubuntu-latest | No |
| RabbitMQ | `prerequisites-bundle.ctf` | ubuntu-latest | No (local chart) |
| cert-manager / Flux / kro / ocm-controller | `prerequisites-bundle.ctf` | ubuntu-latest | No |

---

## Upgrading Keystone

### Step 1 — Check the new chart version

From within SAP network (or via ARC runner):

```bash
helm show chart oci://keppel.eu-nl-1.cloud.sap/ccloud-helm/keystone | grep ^version
```

Review the changelog for:
- New required Helm values
- Schema changes in `keystone-instance.yaml` or `keystone-kro-rgd.yaml`
- MariaDB migration steps (db_sync hooks)
- Removed or renamed CRDs

### Step 2 — Gate production before the bundle lands

Set `suspend: true` **before** pushing the version bump. This ensures the new bundle arrives
in Keppel without immediately upgrading the running cluster:

```bash
kubectl patch keystonestack keystone -n monsoon3 --type=merge \
  -p '{"spec":{"suspend":true}}'
```

### Step 3 — Bump the version

In `versions.env`:

```bash
KEYSTONE_VERSION=0.14.0
KEYSTONE_IMAGE_TAG=<new-image-tag>   # get from SAP release notes
```

If the new chart requires new Helm values, update `ocm/deploy/keystone-instance.yaml`
and/or `ocm/deploy/keystone-kro-rgd.yaml` in the same commit.

Commit and push:

```bash
git add versions.env ocm/deploy/
git commit -m "upgrade: keystone chart 0.13.3 → 0.14.0"
git push origin main
```

### Step 4 — Watch CI

**GitHub Actions → "Build and Push Keystone OCM Bundles"**

`build-keystone` job (ARC runner, ~5 min):
- Pulls `keystone:0.14.0` chart from SAP Keppel
- Patches chart templates (`+` in labels, integer keys)
- Builds OCM bundle → pushes to JFrog → signs

`deploy.yaml` job (ARC runner, ~5-10 min, auto-triggers after build):
- Transfers keystone bundle JFrog → on-site Keppel with `--copy-resources`
- All new container images are copied into Keppel

**At this point:** Keppel has both `0.13.3` and `0.14.0`. Cluster is still on `0.13.3`
because `suspend: true`.

### Step 5 — Validate on staging

If you have a separate staging cluster, flip `suspend: false` there first:

```bash
# Staging
kubectl patch keystonestack keystone -n monsoon3 --type=merge \
  -p '{"spec":{"suspend":false}}'
```

Watch the upgrade:

```bash
# Terminal 1 — OCM detects new version
kubectl get component.delivery.ocm.software keystone-component -n monsoon3 -w
# → message: Applied version 0.14.0

# Terminal 2 — Flux upgrades HelmRelease
kubectl get helmrelease keystone -n monsoon3 -w
# → Helm upgrade succeeded ... keystone@0.14.0+<digest>
```

Verify:

```bash
# Keystone API responding
kubectl port-forward svc/keystone -n monsoon3 5000:5000 &
curl -s http://localhost:5000/v3 | jq '.version.status'
# → "stable"

# Pods healthy
kubectl get pods -n monsoon3

# No seeder errors
kubectl get events -n monsoon3 --field-selector reason=Failed | grep -i seed
```

### Step 6 — Release to production

After staging validates, flip `suspend: false` on production:

```bash
kubectl patch keystonestack keystone -n monsoon3 --type=merge \
  -p '{"spec":{"suspend":false}}'
```

Flux upgrades immediately (no 10-min wait — OCM controller already resolved the new digest
during the suspend window):

```
keystoneOCIRepo → new chart digest from Keppel
keystoneHR      → helm upgrade keystone 0.13.3 → 0.14.0
                   db_sync migration hook runs
                   keystone-api pods roll out (rolling update, ~0 downtime)
seederHR        → helm upgrade openstack-seeder (if SEEDER_VERSION also bumped)
                   OpenstackSeed reconciles → seeded successfully
```

### Step 7 — Verify production

```bash
kubectl get helmrelease keystone openstack-seeder -n monsoon3
# keystone          True  Helm upgrade succeeded ... keystone@0.14.0+<digest>
# openstack-seeder  True  Helm upgrade succeeded ...

kubectl get pods -n monsoon3
# All Running, new image tags visible in kubectl describe

kubectl get events -n monsoon3 --field-selector reason=Synced | tail -5
# Normal  Synced  openstackseeds/keystone-seed  seeded successfully
```

---

## Upgrading infra components (Vault / ESO / RabbitMQ)

These run on `ubuntu-latest` — no ARC runner or SAP network needed.

### Step 1 — Check available versions

```bash
# Vault
helm repo add hashicorp https://helm.releases.hashicorp.com && helm repo update
helm search repo hashicorp/vault --versions | head -5

# ESO
helm repo add external-secrets https://charts.external-secrets.io && helm repo update
helm search repo external-secrets/external-secrets --versions | head -5
```

### Step 2 — Gate production

```bash
kubectl patch infrastack infra -n monsoon3 --type=merge \
  -p '{"spec":{"suspend":true}}'
```

### Step 3 — Bump versions

In `versions.env` — bump only the components that actually changed:

```bash
# Example: Vault patch release
VAULT_VERSION=0.29.0
VAULT_IMAGE_TAG=1.18.0

# INFRA_VERSION must also bump when any sub-component changes
INFRA_VERSION=1.3.0
```

```bash
git add versions.env
git commit -m "upgrade: vault 0.28.1 → 0.29.0"
git push origin main
```

### Step 4 — Watch CI and validate

Same as keystone steps 4-7, but watch `vault-component` and the `vault` HelmRelease
instead of `keystone-component`.

### Step 5 — Release

```bash
kubectl patch infrastack infra -n monsoon3 --type=merge \
  -p '{"spec":{"suspend":false}}'
```

---

## Downgrade

Downgrades are significantly more complex than upgrades due to three layers of protection that
must each be handled deliberately:

1. **OCM semver constraint** — `semver: ">=X.Y.Z"` picks the HIGHEST available version in Keppel.
   Pushing a lower version without removing the higher one has no effect.
2. **OCM downgrade protection** — The OCM controller blocks a component from being lowered:
   `component version cannot be downgraded from X to Y`. Component CRs must be deleted and
   recreated to bypass this.
3. **Helm Job immutability** — The keystone migration Job (`helm.sh/hook: post-upgrade`) persists
   after the previous deployment. When Helm tries to apply the new lower version's Job, the
   `spec.template` patch fails with "field is immutable". Must be deleted before the downgrade.

### Step 1 — Build the lower version bundles

Lower the versions in `versions.env` (and bump `INFRA_VERSION` for infra sub-component changes):

```bash
KEYSTONE_VERSION=0.13.2
VAULT_VERSION=0.28.0
ESO_VERSION=0.10.6
INFRA_VERSION=1.2.4   # must increment even when going lower on sub-components
```

Also update the semver constraints in the instance files so kro regenerates the right Component CRs:

```yaml
# ocm/deploy/keystone-instance.yaml
keystoneChartVersion: "0.13.2"

# ocm/deploy/infra-instance.yaml
vaultChartVersion: "0.28.0"
esoChartVersion: "0.10.6"
```

Commit and push — CI builds and transfers the lower version bundles to JFrog and Keppel.

### Step 2 — Remove the higher versions from Keppel (downgrade only)

This step has no equivalent in a normal upgrade — when upgrading, old lower versions in Keppel
are harmless because OCM always picks the highest match. For a downgrade the opposite is the
problem: OCM still picks the higher version even after the lower one lands, so the higher one
must be removed first.

The OCM controller always picks the highest semver matching the constraint. Even after the lower
version lands in Keppel, OCM will stay on the higher version as long as it exists there.

Delete the higher component descriptor tags from Keppel via the Keppel UI or API:

```
keppel.eu-nl-1.cloud.sap → component-descriptors/ocm.software/sap/keystone       → delete 0.13.3
keppel.eu-nl-1.cloud.sap → component-descriptors/ocm.software/sap/keystone/core  → delete 0.13.3
```

For infra, the top-level `ocm.software/sap/keystone/infra` version went UP (1.2.3 → 1.2.4), so
OCM picks the new one automatically — no deletion needed. Only delete sub-component tags
(`vault`, `eso`) if their standalone tags exist and cause conflicts.

### Step 3 — Bypass OCM downgrade protection

The OCM controller has a built-in guard: it will not lower a Component CR that already has a
higher resolved version. The error looks like:

```
terminal error: component version cannot be downgraded from version 0.13.3 to version 0.13.2
```

**You must delete the Resource CRs first** (they hold finalizers on the Component CRs), then
delete the Component CRs. kro will regenerate all of them fresh with no prior version state.

```bash
# 1. Delete Resource CRs to release Component CR finalizers
kubectl delete resource.delivery.ocm.software \
  keystone-chart-resource seeder-chart-resource \
  vault-chart-resource eso-chart-resource rabbitmq-chart-resource \
  -n monsoon3

# Wait for all Resource CRs to be gone
kubectl get resource.delivery.ocm.software -n monsoon3

# 2. Delete Component CRs (safe now that Resource CRs are gone)
kubectl delete component.delivery.ocm.software \
  keystone-component vault-component eso-component rabbitmq-component \
  -n monsoon3

# 3. Confirm kro regenerated everything (~30-60s)
kubectl get resource.delivery.ocm.software -n monsoon3
kubectl get component.delivery.ocm.software -n monsoon3
```

If a Component CR gets stuck in `Terminating` after step 2, a Resource CR is still referencing
it. Identify which one and delete it:

```bash
kubectl describe component.delivery.ocm.software <stuck-component> -n monsoon3 | grep "resources are still referencing"
kubectl delete resource.delivery.ocm.software <blocking-resource-name> -n monsoon3
```

### Step 4 — Delete the keystone migration Job

The keystone chart has a `helm.sh/hook: post-install, post-upgrade` migration Job. Because it
lacks `helm.sh/hook-delete-policy: before-hook-creation`, Helm patches the existing Job instead
of recreating it — which fails with "field is immutable" on `spec.template`.

Before Flux retries the downgrade, delete the Job:

```bash
# List migration jobs (name contains image tag)
kubectl get job -n monsoon3 | grep migration

# Delete the existing one
kubectl delete job <keystone-job-migration-...> -n monsoon3
```

### Step 5 — Reset Flux if retries are exhausted

If the downgrade attempt fails multiple times before you delete the Job, Flux exhausts its
remediation retries (`Retries: 3`) and stops trying. The HelmRelease enters `Stalled` state:

```
Message: Failed to upgrade after 4 attempt(s)
Reason:  RetriesExceeded
```

The annotation `reconcile.fluxcd.io/requestedAt` forces a reconciliation but does NOT reset the
failure counter. Use the Flux CLI to reset:

```bash
flux reconcile helmrelease keystone -n monsoon3 --reset
```

Flux will then attempt the upgrade again. As long as the migration Job was deleted first
(Step 4), the upgrade will succeed.

### Verify downgrade complete

```bash
kubectl get helmrelease -n monsoon3
# All True, versions matching the lower targets

helm list -n monsoon3
# Confirms the actual running Helm chart versions
```

---

## Rollback

### Option A — Helm rollback (fastest, in-place)

Suspend to stop Flux from re-reconciling back to the new version:

```bash
kubectl patch keystonestack keystone -n monsoon3 --type=merge \
  -p '{"spec":{"suspend":true}}'
```

Roll back via Helm history:

```bash
helm history keystone -n monsoon3        # find the previous revision number
helm rollback keystone <revision> -n monsoon3
```

### Option B — Declarative rollback (clean, recommended)

Revert the version bump in git:

```bash
git revert HEAD
git push origin main
```

Then pin the version constraint so the OCM controller does not re-select the bad version.
Edit `ocm/deploy/keystone-instance.yaml` to add an upper bound before pushing:

```yaml
# keystone-kro-rgd.yaml — Component CR semver field
semver: ">=0.13.3, <0.14.0"
```

After CI pushes the old bundle back to Keppel, flip `suspend: false`:

```bash
kubectl patch keystonestack keystone -n monsoon3 --type=merge \
  -p '{"spec":{"suspend":false}}'
```

Flux rolls back to `0.13.3`.

---

## Why this is safe for air-gapped

By the time `suspend: false` is set on the production cluster, **every artifact is already
inside Keppel**:

- Helm chart `.tgz` at exact digest
- All container images at exact digests

Flux pulls exclusively from the cluster's internal OCIRepository, which resolves to Keppel.
No internet access is required during the upgrade itself. The cluster is fully isolated from
the moment `deploy.yaml` completes.

The `--copy-resources` flag on `ocm transfer` is what makes this possible — it copies
the actual OCI blobs (not just references) from JFrog into Keppel at transfer time.

---

## Quick reference

```bash
# Gate production before bundle lands
kubectl patch keystonestack keystone -n monsoon3 --type=merge -p '{"spec":{"suspend":true}}'
kubectl patch infrastack infra -n monsoon3 --type=merge -p '{"spec":{"suspend":true}}'

# Release after staging validates
kubectl patch keystonestack keystone -n monsoon3 --type=merge -p '{"spec":{"suspend":false}}'
kubectl patch infrastack infra -n monsoon3 --type=merge -p '{"spec":{"suspend":false}}'

# Watch upgrade
kubectl get component.delivery.ocm.software -n monsoon3 -w
kubectl get helmrelease -n monsoon3 -w

# Check what version is running
kubectl get component.delivery.ocm.software -n monsoon3
kubectl get helmrelease -n monsoon3

# Force immediate OCM poll (skip 10-min wait)
kubectl annotate repository.delivery.ocm.software keystone-repository -n monsoon3 \
  reconcile.fluxcd.io/requestedAt=$(date -u +%Y-%m-%dT%H:%M:%SZ) --overwrite
kubectl annotate repository.delivery.ocm.software infra-repository -n monsoon3 \
  reconcile.fluxcd.io/requestedAt=$(date -u +%Y-%m-%dT%H:%M:%SZ) --overwrite

# Troubleshoot stuck upgrade
make -f Makefile.scikeystone flux-restart-controller
make -f Makefile.scikeystone ocm-fresh-install
```
