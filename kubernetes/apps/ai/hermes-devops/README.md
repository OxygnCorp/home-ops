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
  not available to it by construction, not by prompt.
- **Toolchain**: `flate` (held at 0.8.0), `kustomize`, `kubeconform`, `helm`,
  `helmfile`, `gh`, `yq`, `jq`, `rg` — everything else through MCP.
- **Web**: `devops.oxygn.dev` (webapp), behind Kanidm OIDC.
- **A2A**: `hermes-devops` at `http://hermes-devops.ai.svc.cluster.local:9900`,
  peer identity `litellm-devops`.

Design and rollout: `docs/superpowers/specs/2026-12-03-devclaw-to-hermes-design.md`
and `docs/superpowers/plans/2026-12-03-devclaw-to-hermes.md`.
