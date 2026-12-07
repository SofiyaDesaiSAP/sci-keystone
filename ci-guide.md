# CI Guide: Building and Delivering Keystone OCM Bundles

> CI covers two GitHub Actions workflows that together build, sign, and deliver OCM bundles
> all the way into the on-site Keppel registry — ready for the cluster to consume.
>
> | Workflow | What it does |
> |---|---|
> | `build-push-ocm-bundle.yaml` | Build, sign, push bundles → JFrog Artifactory |
> | `deploy.yaml` | Transfer signed bundles JFrog → Keppel (on-site registry) |

---

## Full CI Pipeline

```
versions.env / ocm/*.yaml changed on main
  │
  ▼
build-push-ocm-bundle.yaml
  ├── Job: build-keystone  (ARC runner — needs SAP internal network for Keppel)
  │     Pull keystone + seeder charts from Keppel (keppel.eu-nl-1.cloud.sap)
  │     Patch charts  (+  in K8s labels, integer map keys)
  │     ocm add componentversions → keystone-bundle.ctf
  │     ocm transfer ctf  → JFrog (sci-ocm-bundles.common.repositories.cloud.sap)
  │     ocm sign --keyless (cosign OIDC / Sigstore)
  │
  └── Job: build-prerequisites  (ubuntu-latest — public registries only)
        Pull vault, eso, cert-manager, flux, kro, ocm-controller charts
        Package local rabbitmq chart
        ocm add componentversions → prerequisites-bundle.ctf
        ocm transfer ctf  → JFrog
        ocm sign --keyless
  │
  ▼  (triggers automatically on success)
deploy.yaml
  └── Job: transfer  (ARC runner — needs SAP internal network for Keppel)
        ocm transfer componentversion --copy-resources  JFrog → Keppel
        (keystone bundle + infra bundle, all images copied)
        Verify components visible in Keppel
```

After `deploy.yaml` completes, the bundles are in Keppel. The OCM controller on the cluster
picks up the new version automatically — no further CI action needed.

---

## ARC Runner (required once per cluster)

Both `build-keystone` and `deploy` jobs need to reach `keppel.eu-nl-1.cloud.sap`, which is
only resolvable within SAP's internal network. GitHub's `ubuntu-latest` runners cannot reach it.

**Solution:** a self-hosted Actions runner (label: `sci-keystone-runner`) deployed as a pod
inside the Gardener shoot cluster.

```bash
export GITHUB_TOKEN=<fine-grained-PAT>  # requires: Actions → Read and Write
make -f Makefile.scikeystone arc-runner-install
make -f Makefile.scikeystone arc-runner-status
```

The `build-prerequisites` job runs on `ubuntu-latest` (all charts are on public registries).

---

## GitHub Secrets and Variables

Configure at: **Settings → Secrets and Variables → Actions**

| Name | Type | Used by | Value |
|---|---|---|---|
| `ARTIFACTORY_USER` | Secret | both workflows | JFrog username |
| `ARTIFACTORY_TOKEN` | Secret | both workflows | JFrog API token (push + pull) |
| `KEPPEL_USER` | Secret | `deploy.yaml` | Keppel username |
| `KEPPEL_TOKEN` | Secret | `deploy.yaml` | Keppel token |
| `ON_SITE_REGISTRY` | Variable | `deploy.yaml` | `keppel.eu-nl-1.cloud.sap/cloud-infrastructure-release-management` |

---

## Version Management — `versions.env`

All versions live in `versions.env`. Both workflows source it at job start:

```bash
grep -v '^#' versions.env | grep -v '^$' >> $GITHUB_ENV
```

Key variables:

| Variable | Purpose |
|---|---|
| `KEYSTONE_VERSION` | Chart version pulled from Keppel; also the OCM component version |
| `SEEDER_VERSION` | openstack-seeder chart version |
| `INFRA_VERSION` | OCM component version for the infra/prerequisites bundle |
| `VAULT_VERSION`, `ESO_VERSION`, etc. | Individual infra chart versions |
| `KEYSTONE_IMAGE_TAG`, `MARIADB_IMAGE_TAG`, etc. | Container image tags embedded in OCM bundle |
| `OCM_VERSION` | OCM CLI version installed in every job |

**To upgrade:** bump the relevant version(s) in `versions.env`, commit, push to `main`.
CI triggers automatically on the `versions.env` path filter.

---

## Workflow 1: `build-push-ocm-bundle.yaml`

### Triggers

- Push to `main` when any of these paths change:
  ```
  ocm/keystone-component.yaml
  ocm/infra-component.yaml
  ocm/deploy/keystone-kro-rgd.yaml
  ocm/deploy/infra-kro-rgd.yaml
  versions.env
  Makefile.scikeystone
  ```
- Manual: `workflow_dispatch`

### Job 1: `build-keystone` (ARC runner)

Builds the keystone application bundle:

1. Pull `keystone-${KEYSTONE_VERSION}.tgz` from `keppel.eu-nl-1.cloud.sap/ccloud-helm`
2. **Patch the chart** (see [Chart Patching](#chart-patching))
3. Pull `openstack-seeder-${SEEDER_VERSION}.tgz` from Keppel; patch it too
4. Push both `.tgz` files to JFrog OCI at `/charts/`
5. `ocm add componentversions` using `ocm/keystone-component.yaml` → `keystone-bundle.ctf`
6. `ocm transfer ctf --copy-resources keystone-bundle.ctf → JFrog`
7. `ocm sign --keyless` (keyless Sigstore, OIDC-based, no private key)
8. Verify: `ocm get componentversion` from JFrog

### Job 2: `build-prerequisites` (ubuntu-latest)

Builds the platform/infra bundle:

1. Pull charts from public registries: vault (hashicorp), eso (external-secrets.io),
   cert-manager (jetstack), flux (ghcr.io/fluxcd-community), kro (registry.k8s.io), ocm-controller (ghcr.io)
2. Package local `rabbitmq/chart/` with `helm package`
3. Push all `.tgz` files to JFrog OCI at `/charts/`
4. `ocm add componentversions` using `ocm/infra-component.yaml` → `prerequisites-bundle.ctf`
5. `ocm transfer ctf --copy-resources prerequisites-bundle.ctf → JFrog`
6. `ocm sign --keyless`
7. Verify: `ocm get componentversion` from JFrog

---

## Workflow 2: `deploy.yaml`

### Triggers

- Automatically after `build-push-ocm-bundle.yaml` completes successfully on `main`
- Manual: `workflow_dispatch`

### What it does (ARC runner)

Transfers both bundles from JFrog → Keppel with `--copy-resources`,
meaning all OCI artifacts (chart tarballs + container images) are copied into Keppel —
not just references. This is what makes cluster deployments fully air-gapped.

```bash
# Keystone bundle
ocm transfer componentversion --copy-resources \
  oci://${CENTRAL_REGISTRY}//ocm.software/sap/keystone:${KEYSTONE_VERSION} \
  oci://${ON_SITE_REGISTRY}

# Infra bundle (recursive — copies all component references)
ocm transfer componentversion --recursive --copy-resources \
  oci://${CENTRAL_REGISTRY}//ocm.software/sap/keystone/infra:${INFRA_VERSION} \
  oci://${ON_SITE_REGISTRY}
```

After transfer, verifies both components are visible in Keppel.

---

## OCM Component Descriptors

### `ocm/keystone-component.yaml`

Defines `ocm.software/sap/keystone/core` with:
- `keystone-chart` — patched keystone Helm chart `.tgz`
- `seeder-chart` — patched openstack-seeder Helm chart `.tgz`
- All container images as `ociArtifact` resources

The parent `ocm.software/sap/keystone` references `core` as a component reference,
allowing recursive resolution with `--recursive`.

### `ocm/infra-component.yaml`

Defines `ocm.software/sap/keystone/infra` with:
- Platform tools: `cert-manager-chart`, `flux-chart`, `kro-chart`, `ocm-controller-chart`
- Application tools: `vault-chart`, `eso-chart`, `rabbitmq-chart`
- All container images for the above

---

## Chart Patching

The keystone chart from Keppel has two issues that must be fixed before it can run with Flux.
Both are fixed by a `perl -pi -e` pass over chart templates in CI:

### 1. `+` in Kubernetes label values

Flux appends a `+<digest>` suffix to the chart version (e.g. `0.13.3+f7345bba`).
Kubernetes label values cannot contain `+`.

```perl
# Replace {{ .Chart.Version }} with piped version
's/\{\{[ ]*\.Chart\.Version[ ]*\}\}/{{ .Chart.Version | replace "+" "_" }}/g'
```

### 2. Integer map keys in `secret-fernet.yaml`

The chart renders Fernet key indices as bare integer keys (`0: <base64>`, `1: <base64>`).
Go's `yaml.v2 → json.Marshal` pipeline in Flux's post-renderer cannot handle integer keys,
causing a `cannot marshal integer map key` error at HelmRelease reconciliation time.

```perl
# Quote the integer key in secret-credential-keys.yaml
's/\{\{ \$key \}\}:/"{{ \$key }}":/g'
```

The companion fix on the cluster side is a `$patch: replace` kustomize postRenderer in the
HelmRelease that clears `keystone-fernet.data` before Flux renders it. ESO fills the keys
back in via `creationPolicy: Merge`.

---

## Signing — Keyless Sigstore

Both components are signed in JFrog using keyless Sigstore:

```bash
ocm sign componentversions \
  --keyless \
  --signature keystone-release \
  --algorithm sigstore-v2 \
  --repo oci://${CENTRAL_REGISTRY} \
  ocm.software/sap/keystone:${KEYSTONE_VERSION}
```

No private key to manage. The signature is an OIDC attestation tied to the GitHub Actions
workflow run. Requires `permissions: id-token: write` on the job.

---

## Verifying After CI

```bash
export CENTRAL_REGISTRY=sci-ocm-bundles.common.repositories.cloud.sap
export ON_SITE_REGISTRY=keppel.eu-nl-1.cloud.sap/cloud-infrastructure-release-management

# Verify in JFrog (after build-push-ocm-bundle.yaml)
ocm get componentversion --repo oci://${CENTRAL_REGISTRY} ocm.software/sap/keystone:${KEYSTONE_VERSION}
ocm get componentversion --repo oci://${CENTRAL_REGISTRY} ocm.software/sap/keystone/infra:${INFRA_VERSION}

# Verify in Keppel (after deploy.yaml)
ocm get componentversion --repo oci://${ON_SITE_REGISTRY} ocm.software/sap/keystone:${KEYSTONE_VERSION}
ocm get componentversion --repo oci://${ON_SITE_REGISTRY} ocm.software/sap/keystone/infra:${INFRA_VERSION}
```

---

## Lessons Learned

| Issue | Root Cause | Fix |
|---|---|---|
| `normalization algorithm "jsonNormalisation/v4alpha1" is unknown` | OCM controller supports only v1/v2/v3 | Sign with `--algorithm sigstore-v2` |
| OCM controller cached old chart for same version | Controller caches by version string | Bump `KEYSTONE_VERSION` whenever chart content changes |
| `helm push` to JFrog fails | JFrog OCI path format requires `/charts/` prefix | Use `oci://${CENTRAL_REGISTRY}/charts/` |
| Fernet key `Incorrect padding` on cluster | `=` stripped from base64 key | Keep `=` padding in `_fernet_key()`; valid Fernet key is exactly 44 chars |
