# hermes-devops

Dedicated Hermes instance that replaces `devclaw`: the DevOps assistant
(formerly Puchu) for this cluster. It serves the existing devops Discord
channel with the same bot, exposes its own A2A card, and keeps the reduced
DevOps toolchain. The household `hermes` instance (foyer profile) is separate
and untouched.

- **Discord**: bot puchu, allowlisted user + channel only (see the `hermes`
  1Password item).
- **Memory**: memini, namespace `devclaw` (continuity with the old agent).
- **MCP**: the litellm gateway with `KEY_FLEET_ORCHESTRATOR` — the default
  profile *is* the orchestrator, so its team is `fleet-orchestrator`:
  `radar_ro` (read-only Radar) and `github_ro` (read-only GitHub). Writes are
  not available *on the MCP surface* by construction, not by prompt: there is
  no `apply_resource`, no `manage_*` and no `merge_pull_request` in what the
  gateway lets it enumerate.
  Two surfaces sit outside that guarantee, deliberately:
  - the `gh` CLI in the toolchain authenticates with the instance's
    `GH_TOKEN` (same 1Password item). The gateway has no say there — if that
    PAT carries repo write, `gh pr merge` still works. Keep it read-only if the
    orchestrator is not supposed to merge.
  - A2A: the profile keeps its `a2a` toolset and the `mainclaw-main` /
    `mainclaw-nova` peers, which advertise `cluster` / `gitops` /
    `infrastructure` capabilities. The orchestrator can therefore *delegate* a
    cluster write to a peer; it never executes one itself. If that delegation
    should not exist, remove the peers from `configmap.yaml` — the team ACL
    cannot express it.
  What it gave up to get here: `flux`, `talos_mcp`, `kubectl`, `grafana_ro`,
  `context7`, `lens`, `konflate` (all on `mcp-devops`). The `devops` profile
  directory still carries `fleet-devops` for diagnosis; the PR-review flow via
  konflate is no longer reachable from the default profile.
- **Toolchain**: `flate` (held at 0.8.0), `kustomize`, `kubeconform`, `helm`,
  `helmfile`, `gh`, `yq`, `jq`, `rg` — everything else through MCP.
- **Scoped renders**: keep `flate test`/`diff` scoped to one app
  (`flate test hr <app> --path ./kubernetes/apps`, ~190 MiB peak). A
  whole-tree render peaks near 2.2 GiB (and a whole-tree `diff` 1.7 GiB,
  measured 2026-12-10) — that fits the 6 GiB limit since #6494, but buys
  nothing: `Flate Validate` CI renders the whole tree on every PR and
  konflate diffs it. Likewise an in-pod `mise install` of the repo
  toolchain (~1.5 GiB peak, 2.9 GiB on disk) is pointless here; the nine
  pinned tools are already symlinked into `PATH` by `install-tools`.
- **Web**: `devops.oxygn.dev` (webapp), behind Kanidm OIDC.
- **A2A**: `hermes-devops` at `http://hermes-devops.ai.svc.cluster.local:9900`,
  peer identity `litellm-devops`.

Design and rollout: `docs/superpowers/specs/2026-12-03-devclaw-to-hermes-design.md`
and `docs/superpowers/plans/2026-12-03-devclaw-to-hermes.md`.
