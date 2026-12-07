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
