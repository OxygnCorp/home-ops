---
# yaml-language-server: $schema=https://k8s-schemas.home-operations.com/
# Home Operations - AI Assistant Guide

This is a **Home Kubernetes cluster monorepo** managed with GitOps (Flux, Renovate, GitHub Actions).

## Repository Structure

```
home-ops/
├── kubernetes/           # Kubernetes configurations (Flux-managed)
│   ├── apps/            # Application configs (namespaces as subdirectories)
│   │   ├── ai/          # AI apps (mainclaw, litellm, etc.)
│   │   ├── network/     # Networking (cilium, envoy, etc.)
│   │   ├── observability/ # Monitoring (grafana, prometheus, etc.)
│   │   └── ...         # Other namespaces
│   ├── components/      # Reusable kustomize components (each has a README)
│   └── flux/            # Root Flux Kustomization (cluster-apps)
├── talos/               # Talos Linux machine configs (see talos/README.md)
├── bootstrap/           # Cluster bootstrap (helmfile + kustomize, see bootstrap/README.md)
```

## Key Technologies

| Category   | Tool                         | Purpose                           |
| ---------- | ---------------------------- | --------------------------------- |
| GitOps     | Flux                         | Deploys configs from Git to k8s   |
| CI         | Renovate + GitHub Actions    | Dependency updates, automation    |
| Networking | cilium (eBPF)                | CNI, BGP, service mesh            |
| Ingress    | Envoy Gateway                | L7 proxy, ingress controller      |
| DNS        | external-dns                 | Syncs ingress to Cloudflare/UniFi |
| Secrets    | external-secrets + 1Password   | Secret management                 |
| Storage    | Miroir (DRBD)                | Replicated + local block storage (default class `miroir-slow`) |
| Database   | CloudNativePG                | Postgres operator (`components/postgres`) |
| Cache      | DragonflyDB                  | Redis-compatible in-memory cache (`components/dragonfly`) |
| Backups    | kopiur (volsync fork)        | PVC backup/restore via Kopia → NFS (`components/kopiur`) |
| Images     | spegel                       | Local OCI mirror                  |
| AI         | litellm                     | LLM gateway + MCP gateway for AI assistants |

## GitOps Flow

```
Git push → Flux source sync → Kustomization → HelmRelease → k8s resources
```

Flux recursively searches `kubernetes/apps/` for `kustomization.yaml` files. Each app directory must have a `kustomization.yaml` and `ks.yaml` (Flux Kustomization).

## Conventions

- Component READMEs stay with components (e.g., `kubernetes/components/postgres/README.md`)
- Secrets stored in 1Password, referenced via `external-secrets`
- SOPS used for encrypting sensitive values in Git
- Apps use `HelmRelease` via Flux, rarely raw manifests
- Each namespace is a subdirectory under `kubernetes/apps/`

## Renovate Automerge (as of 2026-11-03)

Renovate updates are auto-merged (traceable `renovate/am-*` branches, PRs ready) with these guarantees:

- **Auto-merged without manual review**: trusted rules (home-operations container digests/patches, kube-prometheus-stack, renovate image updates, GH actions) + a broad rule for docker-chart minor/patch/digest updates with 24-hour `minimumReleaseAge` (see `.renovate/autoMerge.json5`).
- **Emergency security patch fast-path**: `minimumReleaseAge` only delays PR creation — it never blocks a manual merge. For a zero-day patch, edit the image directly in Git (pin the digest), merge, and let the Flux webhook reconcile; don't wait on Renovate.
- **Caveat**: `minimumReleaseAgeBehaviour: "timestamp-optional"` (`.renovaterc.json5`) means the age gate only applies where a release timestamp exists — and even Docker Hub digest updates lack one (see the comment in `.renovaterc.json5`). The real supply-chain defenses are the always-manual core exclusions and digest pinning.
- **Branches `renovate/am-*` are AI-gated, not skipped**: `.github/workflows/ai-pr-review.yaml` runs an LLM review whose `AI PR Review (automerge gate)` check blocks automerge on open blocker findings. The gate waits (bounded, ≤ 2700 s) for the first verdict after a PR opens — burst `labeled` events no longer wedge red pre-verdict, and a green is only ever published from a landed clean verdict at the head SHA. **Exception**: digest-only bumps (label `type/digest` + bot authorship) are exempt from AI gating by policy. The decision table lives in the workflow file's header comments — keep prose out of sync with it at your peril:
  - The `skipped` gate branch must never fail-closed while the first review run is still producing its verdict, and never pass before a verdict exists (both wedge automerge differently — red is terminal because branch protection resolves against the LAST run *started* for the head SHA).
  - The ARC runner's `gh` does not support `gh api --slurp` (bit in prod, PR #5424) — stick to the two paginated `--jq` + awk calls in `scan_reviews`.
- **Always manual** (excluded from automerge by the last-word rule in `.renovate/autoMerge.json5`): network/DNS/gateway (coredns, envoy*, gateway-api, cilium), secrets/identity (1password, external-secrets, cert-manager, kanidm), storage/data (cloudnative-pg, miroir, kopiur, tuppr, rook-ceph), GitOps/k8s/Talos core (flux-*, kubelet/apiserver images, factory.talos.dev, siderolabs/installer) — plus **any `major` bump** (defense-in-depth rule).
- `jdx/mise` toolchain bumps (custom regex manager, `.github/workflows/image-pull.yaml`) auto-merge minor/patch only.
- Manual merges remain squash as the repo convention.

### Unsticking a wedged Renovate automerge PR

If the required gate check is red (or a run died on infra — cancelled conclusions also wedge, and nothing later supersedes them under the latest-started-run resolution):

1. **Preferred**: tick the rebase/retry checkbox in the PR description (`<!-- rebase-check -->`) — Renovate force-pushes, the `synchronize` run does a fresh full review, and the new SHA starts with clean checks; automerge follows (pattern proven on PRs #5419/#5424/#5428).
2. A new PR event (rebase push, close/reopen, `synchronize`) also works; adding the `ai-review` label re-runs the review, but **Renovate strips foreign labels within ~20 s**, so don't rely on it.
3. Manual merge as last resort for routine bumps.


## Common Operations

- **Add app**: Create in `kubernetes/apps/${namespace}/` with kustomization + HelmRelease
- **Update app**: Merge renovate PR or manually edit and push
- **Troubleshoot**: Check `flux get all -n <namespace>`, `kubectl get events --sort-by=.lastTimestamp`
- **Operational scripts**: codified as `just` recipes in `kubernetes/mod.just` (`browse-pvc`, `debug-node`, `prune-pods`, `sync`, `view-secret`, `apply-ks`/`delete-ks`)
- **Validate locally**: Run `flate` (auto-installed via `.mise.toml`) before pushing GitOps changes:

    ```bash
    # Test Kustomizations + HelmReleases for all clusters
    flate test ks --path ./kubernetes/apps

    # Diff against a baseline (e.g., main branch)
    git worktree add --detach /tmp/baseline origin/main
    flate diff ks --path ./kubernetes/apps --path-orig /tmp/baseline/kubernetes/apps
    flate diff hr --path ./kubernetes/apps --path-orig /tmp/baseline/kubernetes/apps
    git worktree remove /tmp/baseline --force
    ```

- **Gateway policy namespace rule**: `ClientTrafficPolicy` and `EnvoyPatchPolicy` that target a `Gateway` must live in the same namespace as that `Gateway`. For `envoy-internal`, put those resources in `kubernetes/apps/network/` with namespace `network`.

## MCP Servers (litellm)

MCP servers are managed by the **litellm operator** in the `ai` namespace, defined as `LiteLLMMCPServer` CRs under `kubernetes/apps/ai/litellm/app/mcp/`. Access control is via two `LiteLLMTeam`s: `mcp-apps` (user-facing: arr, seerr, teslamate, todoist, lightrag, unifi-network, …) and `mcp-devops` (DevOps: flux, github, grafana, konflate, kubernetes, radar, talos, …).

Agents connect to `http://litellm.ai:4000/mcp` with per-agent virtual keys (`litellm-key-*`, team-bound); tool discovery uses the 4 virtual tools (`mcp_tool_search`, `mcp_tool_call`, `agent_search`, `skill_search`) instead of a full catalog. The MCP server directory (`kubernetes/apps/ai/litellm/app/mcp/`) is the source of truth for the current list.

## PR Review Standards

When reviewing Renovate PRs, enforce these criteria:

### HelmRelease Requirements

- All applications MUST use `HelmRelease` via Flux, not raw manifests
- Must include `spec.chart.spec.version` for pinned chart versions outside of `app-template`
- Must include `spec.interval` for reconciliation frequency
- Resource limits (CPU/memory) SHOULD be specified for production workloads, but this is not a hard requirement
- `valuesFrom` should reference ConfigMaps/Secrets, not inline values

### Namespace Convention

- `metadata.namespace` is **never** set inline on `HelmRelease` or `Kustomization` resources — this is intentional, not a violation
- The namespace is injected at build time by kustomize's `namespace:` directive in the per-app `kustomization.yaml` (e.g., `namespace: ai`)
- For Flux `Kustomization` resources, `spec.targetNamespace` is set directly in each app's `ks.yaml`
- Reviewers MUST NOT flag missing `metadata.namespace` on these resources as an issue

### Secret Management Rules

- **NEVER** commit plain-text secrets or credentials in Git
- All secrets MUST use `external-secrets` with 1Password backend
- SOPS encryption required for any sensitive values in Git
- If a PR introduces a new secret, verify it's external-secrets backed

### Image & Digest Policy

- Prefer `@sha256:` digests over version tags for reproducibility (container images only)
- OCI artifacts (e.g., Helm charts pulled via `OCIRepository`) are exempt: pin by tag/version, since they don't support SHA-tag references the same way container images do
- For tag-only updates, verify OCI metadata (revision/source/created)
- If revision changes between digests, ensure it's intentional
- Reject updates from untrusted registries (must be allowlisted)
- Preferred registries: GHCR.io, registry.k8s.io, Docker Hub (fallback)
- Avoid Docker Hub for critical infrastructure components

### Breaking Change Detection

Always `request_changes` if:

- API version changes (e.g., `apiVersion: apps/v1beta1` → `apps/v1`)
- Deprecated field usage introduced
- Major version bumps without justification
- CRD changes or custom resource modifications
- Network policy or security context relaxations

### Required Evidence for Approval

Before approving, verify:

1. Release notes/changelog mention the upgrade
2. GitHub compare shows expected changes
3. Version aligns with what Renovate reported
4. No breaking changes identified in release notes
5. Security advisories don't apply to this version

For Helm chart and container image upgrades, you **must** use tool requests (e.g., `gh_api`) to fetch release notes, changelogs, and upstream metadata from the source repository. Do not rely on the PR description alone — verify against the actual upstream release.

_Flux automatically reconciles changes once the PR is merged._

---

## Cluster Topology

The cluster is a 4-node **Talos Linux** cluster running on Proxmox VE 8, semi-hyper-converged:

- **3 control-plane nodes** (HA etcd): `k8s-0`, `k8s-1`, `k8s-2`
- **Workloads + storage co-located** on the control-plane nodes: Miroir DRBD-replicated block storage only (`miroir-slow` is the default StorageClass, `miroir-slow-local` for local/read-mostly volumes, snapshot class `miroir`). OpenEBS is no longer deployed.
- **1 dedicated GPU worker node**: `k8s-3` — tainted `workload=ai:NoSchedule` and reserved for AI workloads (NVIDIA GPU via `nvidia.com/gpu`). Workloads targeting it must set a matching toleration (and usually a `nodeSelector` on `kubernetes.io/hostname: k8s-3`); see the `nvidia-device-plugin` and the litellm MCP workloads (GPU-adjacent: `litellm-lightrag-mcp`) for the established pattern
- **Separate NFS server** for file storage (not on Talos nodes)
- **Proxmox VM provisioning** with the QEMU guest agent enabled (`siderolabs/qemu-guest-agent` system extension)
- **PCI passthrough** enabled via kernel args: `intel_iommu=on iommu=pt`
- Schematics: see `talos/main/{controlplane,worker}/schematic.yaml` (one per machine role; rendered and POSTed to factory.talos.dev by `just talos schematic-id <node>`)

## Day-2 Operational Recipes

Operational tasks are codified in `just` recipes grouped under three modules:

```bash
# Talos node operations (talos/mod.just)
just talos apply-node <node>      # Apply Talos config to a node
just talos reboot-node <node>     # Powercycle reboot
just talos reset-node <node>      # ⚠️ Wipes STATE/EPHEMERAL — destructive
just talos shutdown-node <node>   # Graceful shutdown
just talos render-config <node>   # Render the machineconfig for inspection
just talos schematic-id <node>    # Print the schematic ID for the node's role
just talos upgrade-node <node>    # Upgrade Talos on a node (uses its schematic image)
just talos upgrade-k8s 1.32.6     # Upgrade Kubernetes to a specific version
just talos download-image <node> v1.14.0 # Download the Talos ISO with the node's schematic

# Kubernetes day-2 operations (kubernetes/mod.just)
just kube sync                    # Force reconcile HR/KS/sources/ExternalSecrets (only if the webhook missed it)
just kube browse-pvc <pvc> <ns>   # Browse a PVC contents
just kube debug-node <node>       # Debug a node
just kube view-secret <s> <ns>    # Decode a Secret

# Bootstrap (bootstrap/mod.just)
just bootstrap cluster            # Full cluster bootstrap (Talos → k8s → kubeconfig → apps)
```

⚠️ All `just` recipes that mutate state (apply, reboot, reset, upgrade) require interactive confirmation. Always verify the target node before confirming.

## Flux Debug Quickref

Quick commands when a Flux resource is not reconciling correctly:

```bash
# Status overview
flux get kustomizations -A              # All Kustomizations with their Ready status
flux get helmreleases -A                # All HelmReleases
flux get sources all -A                 # GitRepositories, HelmRepositories, OCIRepositories

# Detailed inspection
flux get kustomization <name> -n <ns> -o yaml
flux get helmrelease <name> -n <ns> -o yaml

# Live reconcile
flux logs -f --kind=Kustomization --name=<n> -n <ns>
flux logs -f --kind=HelmRelease --name=<n> -n <ns>
flux reconcile kustomization <name> -n <ns>   # Force re-sync
flux reconcile helmrelease <name> -n <ns>     # Force re-sync

# Suspend / resume
flux suspend kustomization <name> -n <ns>    # Stop reconciling
flux resume kustomization <name> -n <ns>     # Resume
```

For deeper cluster-side investigation, see the `flux-debugger` skill in the agent workspace.

**Every push to `main` is webhooked into Flux and reconciles automatically — do not force reconciles (`just kube sync`, `flux reconcile`) after pushing.** Forced reconciles defeat the webhook path, cause duplicate rollouts, and make it impossible to tell whether a change actually deployed on its own. The `just` recipes stay for *diagnosis* (a stuck resource that the webhook did not pick up), never as a reflex after a merge.

## Radar Issues Noise Filter

The `radar` MCP server has **no built-in mechanism to ignore or mute live Issues** (persistent suppression only exists for static audit findings: `radarhq.io/ignore-checks` annotations and the Checks settings). When querying `radar-issues`, exclude the known false positives with the CEL `filter` argument:

```text
filter: 'category != "pdb_blocks_evictions"'
```

**Why**: CloudNativePG clusters created by the `postgres` component get a `<cluster>-primary` PodDisruptionBudget with `minAvailable: 1` (the operator default, `enablePDB: true`). Radar flags it as a `pdb_blocks_evictions` warning ("voluntary evictions blocked"), but this is CNPG working as designed: on a node drain, the operator performs a switchover of the primary ahead of the eviction, then the drain resumes. The affected resources are the `PodDisruptionBudget/<cluster>-primary` objects in every namespace using the `postgres` component.

Do **not** "fix" these warnings with `enablePDB: false` — upstream recommends keeping PDBs enabled for production Postgres clusters; disabling them trades a false-positive warning for a real unprotected primary.

## Component Reference

Reusable Flux components under `kubernetes/components/` are referenced from a `ks.yaml` via the `components:` field:

| Component | Purpose | Used by |
|---|---|---|
| `kopiur` (`kopiur/backup` + `kopiur/secret`) | PVC backup via kopiur (volsync fork): hourly `SnapshotSchedule`, zstd `SnapshotPolicy`, Kopia → NFS `ClusterRepository nas` | Stateful apps (~24 apps) |
| `postgres` | CloudNativePG (`postgresql.cnpg.io/v1`) cluster scaffolding with Barman recovery defaults | Apps that need Postgres |
| `dragonfly` | DragonflyDB (`dragonflydb.io/v1alpha1`) Redis-compatible cache (2 replicas, emulated cluster mode); patches the consuming `HelmRelease` with `dependsOn: dragonfly-operator` | Apps that need a cache |
| `oidc-kanidm` | Per-app OIDC SSO against Kanidm (`components/oidc-kanidm`): Flux Kustomization applying a `kanidm-${APP}-oidc` ConfigMap consumed by the kanidm-provision controller (creates the OAuth2 client + `kanidm-${APP}-oidc` Secret), optional `envoy/` component adds the Envoy Gateway `SecurityPolicy` with pinned token/authorize endpoints. Requires `APP`, `APP_NAMESPACE`, `SUBDOMAIN`, `DOMAIN` substitutions. Replaces the old Authentik-based `components/oidc` | Apps exposing HTTPRoutes behind Envoy |
| `zeroscaler` | Scale-to-zero on idle via HPA (min 0 / max 1) driven by an external Prometheus probe | Low-traffic apps (download, media) |
| `alerts` | Flux `Provider` + `Alert` wiring: Flux error events → Alertmanager (observability) and commit statuses → GitHub | All namespaces with Flux resources |

Example usage in a Kustomization:

```yaml
spec:
  components:
    - ../../../../components/zeroscaler
    - ../../../../components/kopiur/backup
  dependsOn:
    - name: kopiur
      namespace: kopiur-system
```

Each component has its own README under `kubernetes/components/<name>/README.md` documenting its substitution variables (`APP`, `KOPIUR_*`, `POSTGRES_USERNAME`, …).

## Secret Rotation (1Password Connect)

Secrets are sourced from 1Password via the `ClusterSecretStore onepassword` and `ExternalSecret` resources. Refresh cadence:

- **Default `refreshInterval`**: `12h` per `ExternalSecret`
- **Force a refresh of one secret**:

  ```bash
  kubectl annotate externalsecret <name> -n <ns> force-sync=$(date +%s)
  ```

- **Force a refresh of all secrets** (e.g. after rotating the 1Password Connect token):

  ```bash
  kubectl rollout restart deployment -n external-secrets external-secrets
  ```

- **Manual override** (last resort, will not survive reconciliation):

  ```bash
  kubectl create secret generic <name> -n <ns> --from-literal=key=value --dry-run=client -o yaml | kubectl apply -f -
  ```

If a secret has the label `external-secrets.io/managed-by=external-secrets` and the controller sees drift, it will re-sync. See the `external-secrets-troubleshooter` skill for full diagnostics.

## Local Validation with `flate`

`flate` is the local pre-push validation guard. It catches schema errors, broken references, and pinning issues before the change ever reaches Flux.

```bash
# Full cluster validation (~30-60s)
mise exec -- flate test ks --path ./kubernetes/apps
mise exec -- flate test hr --path ./kubernetes/apps

# Single app (faster iteration loop)
mise exec -- flate test hr --path ./kubernetes/apps/<ns>/<app>

# Diff against main before opening a PR
git worktree add --detach /tmp/baseline origin/main
mise exec -- flate diff ks --path ./kubernetes/apps --path-orig /tmp/baseline/kubernetes/apps
mise exec -- flate diff hr --path ./kubernetes/apps --path-orig /tmp/baseline/kubernetes/apps
git worktree remove /tmp/baseline --force
```

PR diffs are reviewed as **rendered Flux diffs** by [konflate](https://github.com/home-operations/konflate) (`https://konflate.oxygn.dev`): it posts a summary comment and a status check on each PR, and exposes an MCP endpoint consumed by the AI agent. Local `flate` remains the pre-push validation guard; `image-pull.yaml` still uses the flate CLI to pre-pull changed images. See the `flate-validator` skill for the full local workflow.

## Known Failure Modes

Diagnostic cheat-sheet for the most common issues encountered in this cluster:

| Symptom | First place to look | Reference |
|---|---|---|
| `ImagePullBackOff` on a pod | Spegel + CoreDNS: `kubectl logs -n kube-system -l k8s-app=spegel` | Spegel mirror must be in sync with upstream registry |
| Cilium BGP session down | `kubectl exec -n kube-system ds/cilium -- cilium status` then `cilium bgp peers` | BGP peering is configured per-node; check `CiliumBGPPeerConfig` |
| `ExternalSecret SecretSyncedError` | 1Password Connect logs: `kubectl logs -n external-secrets -l app=onepassword-connect` | Often a token expiry or item path drift |
| `HelmRelease` not Ready, status `False` | `flux get hr <n> -n <ns> -o yaml` → look at `.status.conditions` | `external-secrets-troubleshooter` skill |
| Flux `Kustomization` not Ready | `flux get ks <n> -n <ns> -o yaml` → `.status.conditions[]` | Often a dependency cycle or missing source |
| Pods stuck in `Pending` | `kubectl describe pod <n>` → check `Events` for `FailedScheduling` | Node pressure, taints, or insufficient resources |
| PVC backup failures (kopiur) | `kubectl get snapshotschedule,snapshot -A` + mover Job logs in the app namespace | `KOPIA_PASSWORD` ExternalSecret drift or NFS mount issue |
| PVC stuck `Pending` / wrong StorageClass | `kubectl get sc,volumesnapshotclass` then `kubectl describe pvc <n> -n <ns>` | Only `miroir-slow` (default, replicated) and `miroir-slow-local` exist — a wrong StorageClass reference (e.g. leftover `openebs-hostpath`) fails |
| `etcd` alarms | `talosctl -n <cp-node> etcd alarm list` | `talosctl etcd alarm disarm` after fix |
| 1Password Connect 401 | 1Password → Settings → Connect Servers → check token expiry | `kubectl get secret -n external-secrets onepassword-connect-token -o jsonpath='{.data.token}' | base64 -d` |

## Post-clone Setup

For a fresh clone of the repository:

```bash
# 1. Install pinned tools (see .mise/config.toml for the exact pinned versions)
mise install

# 2. Create the (initially empty) secrets env file
touch .secrets.env   # ignored by .gitignore

# 3. Validate before doing anything
mise exec -- flate test ks --path ./kubernetes/apps
```

For a one-shot cluster investigation from the AI agent workspace, no extra setup is required: the agent runs in-cluster and can use `kubectl` / `talosctl` / the litellm MCP gateway (virtual tools via `http://litellm.ai:4000/mcp`) out of the box.

## AI Agent Role

The repository's `ai` namespace hosts the **Puchu** AI agent (this assistant). The agent interacts with the cluster via the litellm MCP gateway, through its `litellm-key-*` virtual key bound to the `mcp-devops` LiteLLMTeam:

- `github` — repository operations (PRs, issues, code search, releases)
- `grafana` — dashboards, datasources, alert groups
- `radar` — cluster model: inspection (resources, logs, events, metrics, RBAC) **and** cluster-side mutation (apply/patch/delete, Flux reconcile/suspend/resume)
- `flux` — Flux docs, `get_flux_instance`, `trace_kubernetes_resource` (read-only: Flux write tools are blacklisted and its write ClusterRole was removed — GitOps writes go through Git)
- `talos` — Talos node operations

Plus the user-facing team `mcp-apps` (Home Assistant, *arr stack, Seerr, memory), reachable by user-facing agents.

When delegating tasks to the agent, the **branch + PR workflow** applies: every change is on its own branch, and merges go through PR review.
