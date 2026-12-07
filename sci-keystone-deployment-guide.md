# SAP SCI Keystone — Deployment Overview

> Deploying SAP's Keystone on a Gardener shoot cluster
> using HashiCorp Vault + ESO + OCM + kro + Flux
> instead of Concourse CI/CD.

---

## Guides

| Guide | What it covers |
|---|---|
| [ci-guide.md](ci-guide.md) | CI: `build-push-ocm-bundle.yaml` (build + sign → JFrog) + `deploy.yaml` (transfer JFrog → Keppel) |
| [cd-guide.md](cd-guide.md) | CD: `ocm/deploy-cluster.sh` (first-time cluster deploy) + Flux (automatic upgrades) |

---

## Pipeline at a Glance

```
versions.env / ocm/*.yaml changed on main
  │
  ▼
CI — build-push-ocm-bundle.yaml
  Job 1: build-keystone (ARC runner — SAP network needed for Keppel)
    Pull keystone + seeder charts from Keppel → patch → build OCM bundle → push JFrog → sign
  Job 2: build-prerequisites (ubuntu-latest — public registries)
    Pull vault, eso, cert-manager, flux, kro, ocm-controller charts → build OCM bundle → push JFrog → sign
  │
  ▼
CI — deploy.yaml  (triggers after CI build succeeds)
  ARC runner (SAP network needed for Keppel)
  ocm transfer --copy-resources  JFrog → Keppel  (all charts + images copied)
  │
  ▼
CD — Cluster (automatic for upgrades, no manual action needed)
  OCM controller polls Keppel every 10m
  New semver detected → Resource CR digest updated → Flux HelmRelease upgrade
  │
  ▼  (first time on a new cluster only)
CD — ocm/deploy-cluster.sh
  Phase 0: bootstrap cert-manager, OCM controller, Flux, kro from Keppel
  Steps 2-9c: namespaces → InfraStack → Vault → ESO → KeystoneStack → bootstrap → seed
```

---

## Comparison: Concourse (production) vs this setup

| Step | Concourse (production) | This setup |
|---|---|---|
| Secrets storage | SAP central Vault | On-cluster HashiCorp Vault |
| Secret injection | Vault agent / pipeline | ESO → K8s Secret → HelmRelease `valuesFrom` |
| Audit notifications | SAP Hermes | On-cluster RabbitMQ |
| Chart source | `keppel.eu-de-1.cloud.sap/ccloud-helm` (direct pull) | OCM bundle in on-site Keppel (air-gapped) |
| Deploy trigger | Concourse pipeline job | `./ocm/deploy-cluster.sh` |
| Signature verification | None | OCM component provenance (keyless Sigstore) |
| Bootstrap | Concourse pipeline | Automated in `deploy-cluster.sh` Step 9b |
| Immutable role fix | Manual or Concourse | Automated in `deploy-cluster.sh` Step 9b |
| Seeding | Concourse runs seeder pipeline | openstack-seeder Helm chart (kro-managed) |
| Upgrade trigger | Concourse pipeline re-run | OCM detects new version in Keppel → Flux upgrades |
