# Devclaw → dedicated `hermes-devops` instance — design (rev. 2)
**Date:** 2026-12-07 (rev. of 2026-12-03)
**Status:** Approved design, pending implementation plan
**Namespace:** `ai` · **Hermes:** `docker.io/nousresearch/hermes-agent:v0.23.5` · **Decommissioned:** `devclaw`

## Goal

Replace `devclaw` with a **new, dedicated Hermes instance** (`hermes-devops`) that serves the devops Discord channel with the existing bot **puchu** and the same DevOps remit (MCP `mcp-devops` tools, memini memory, reduced toolchain). The existing `hermes` instance (foyer profile) is **not modified**.

## Decisions (revised 2026-12-07)

- **A second instance, not a third profile.** The multiplexed-profile approach required patching the memini plugin to read per-profile env through Hermes' secret scope: memini 0.7.42 still resolves the namespace from `os.environ` once per process, and `MEMINI_AGENT` only decorates *derived* namespaces (env namespaces are verbatim). A dedicated process removes the whole problem class: env is per instance, no patch, no shared-process risk.
- **Existing hermes untouched.** No `multiplex_profiles` change, no config/secret/A2A changes on the foyer instance. Zero regression surface for the household assistant.
- **Same bot, same channel**: puchu (`1554384212482723930`) in the existing devops channel. Single process per token → no `duplicate_credential` risk once devclaw is parked.
- **Memory continuity without migration**: the instance writes to the existing **`devclaw`** memini namespace (`MEMINI_NAMESPACE=devclaw`), so all prior memories stay valid. No rename, no home leg. An optional later rename (`memini namespace move`) is out of scope.
- **Reduced toolchain**: `flate` (held 0.8.0), `kustomize`, `kubeconform`, `helm`, `helmfile`, `gh`, `yq`, `jq`, `rg` — everything else goes through MCP (radar, flux, talos, github, grafana).
- **Webapp + dashboard with Kanidm OIDC**, same shape as the foyer instance: `devops.oxygn.dev` (webapp) and `devops-ui.oxygn.dev` (dashboard), provisioned by `components/oidc-kanidm` plus a nested dashboard client. No code-server.
- **A2A**: root card at `http://hermes-devops.ai.svc.cluster.local:9900`, agent name `hermes-devops`, peer identity `litellm-devops` (token = the profile's LiteLLM key).
- **Content migration before decommission** (rev. 2026-12-08): the PVC holds the agent's real content — `IDENTITY.md`, `SOUL.md`, `USER.md`, `MEMORY.md`, `GOALS.md`, `DREAMS.md`, 12 workspace skills, plans/research/scripts and the heartbeat state. Import it with the official `agent-importers` plugin (`hermes import-agent openclaw`), offline from a copy of `~/.openclaw`, **without secrets**. Skills are imported as-is; refactoring them to the MCP-first toolchain is a later effort.
- **Full devclaw decommission** afterwards (keys, A2A registry, mainclaw peer, routes, PVC, kopiur, 1Password item, references).

## Non-goals

code-server, Discord multi-channel, conversation-history migration (durable knowledge is in memini), Brave/browser plugins, renaming the `devclaw` memini namespace, any change to the foyer instance.

## Architecture

```
Discord #devops ──► hermes-devops gateway (own process, own PVC, own key)
                     ├─ memini: namespace devclaw (unchanged)
                     ├─ MCP: litellm gateway → team mcp-devops
                     ├─ toolchain: /opt/data/tools/bin (9 tools)
                     └─ A2A :9900 (card at /, peer litellm-devops)
                              ▲
                     LiteLLM /a2a/hermes-devops ◄── mainclaw peer
                     (devclaw-main removed)

hermes (existing) ── foyer profile, untouched
```

## Instance internals

### ConfigMap `hermes-devops-config` (key `config.yaml`)

Same tuning as the foyer instance, minus webapp/gateway/platform blocks:

- `model.default: dsv41f`, `provider: litellm`; fallbacks `go-glm-5.3-flash`, `go-qwen3.8-flash`.
- `providers.litellm` + `providers.litellm-anthropic` with `api_key: $${LITELLM_API_KEY}` (the instance's own key).
- `toolsets: [hermes-cli]`; `platform_toolsets: {cli: [hermes-cli, a2a], discord: [hermes-cli, a2a]}`.
- `terminal: {backend: local, cwd: /opt/data/workspace, timeout: 180, persistent_shell: true}`.
- `memory: {provider: memini, auto_migrate: true}`; `compression` as on hermes.
- `agent` limits as on hermes; `streaming.enabled: false`; redaction on.
- `delegation.roles` copied from hermes; `max_iterations: 250`.
- `mcp_servers.litellm` with `Authorization: Bearer $${LITELLM_API_KEY}`.
- `a2a_agents`: mainclaw-main, mainclaw-nova, hermes-foyer via the LiteLLM broker.
- `auxiliary` models as on hermes.

- `webapp`: enabled, `host 0.0.0.0`, port 9120, `public_url https://devops.oxygn.dev`.
- No `gateway.platforms.a2a` (the root A2A platform is enabled by env), no `multiplex_profiles` (single profile).

### OIDC / routes

- `components/oidc-kanidm` provisions the Kanidm client `hermes-devops` (callback `/auth/callback`) and its `kanidm-hermes-devops-oidc` Secret.
- A nested Kustomization `kanidm-devops-ui-oidc` provisions the dashboard client `devops-ui`.
- App env: `HERMES_DASHBOARD_OIDC_ISSUER=https://idm.oxygn.dev/oauth2/openid/hermes-devops` + client id/secret; dashboard container uses `…/devops-ui` and its own Secret.
- Routes: `devops.oxygn.dev → webapp`, `devops-ui.oxygn.dev → dashboard`, parentRef `envoy-internal`.

### Env (from Secret `hermes-devops`)

| Variable | Source |
|---|---|
| `MEMINI_BASE_URL` | static `http://memini.ai:8080` |
| `MEMINI_NAMESPACE` | static `devclaw` |
| `MEMINI_API_KEY` | 1Password `memini` |
| `LITELLM_API_KEY` | 1Password `litellm` / `LITELLM_API_KEY_HERMES_DEVOPS` (pushed by the key CR) |
| `GH_TOKEN` | 1Password `hermes` |
| `DISCORD_BOT_TOKEN` | 1Password `hermes` |
| `DISCORD_ALLOWED_USERS` | `DISCORD_MATT_USER_ID` |
| `DISCORD_ALLOWED_CHANNELS` / `DISCORD_HOME_CHANNEL` / `DISCORD_FREE_RESPONSE_CHANNELS` | `DISCORD_DEVOPS_CHANNEL_ID` |
| `A2A_*` | static (host/port/name/url/peer token) |
| `HERMES_HOME` / `HOME` / `TZ` | static |

No `MEMINI_HOME` (no home leg). Discord values are plain env here — safe because this process serves a single bot.

### Toolchain

Real `mise/config.toml` → ConfigMap `hermes-devops-mise` (Renovate keeps parsing). Init `install-tools` runs in the hermes image: installs mise to `/opt/data/tools/bin`, `mise install`, explicit symlinks for the nine tools, PATH prepend. No shims, no Node.

### Persistence

- PVC `hermes-devops` (10Gi, `miroir-slow`) created by the `kopiur/backup` component (`Restore` with `onMissingSnapshot: Continue` → fresh volume on first sync), backed up hourly.
- `.kopiaignore`: `/mise/`, `/tools/`, `/cache/scratch/`, media caches.

## Content migration (operational, no GitOps)

Source: a copy of the old `~/.openclaw` tree (config, workspace, skills, agent state). The PVC is on k8s-1 while `hermes-devops` is on k8s-0, so the copy crosses nodes.

1. Copy `~/.openclaw` (excluding credential stores: `client/`, workspace `.kube`/`.talos`) into `/opt/data/import` on the new instance.
2. Install the `agent-importers` plugin, then `hermes import-agent openclaw --source /opt/data/import --workspace-target /opt/data/workspace --skill-conflict rename --dry-run`.
3. Review the dry-run (persona files, 12 skills, `archive/cron-config.json`, MCP servers, behaviour), then apply **without** `--migrate-secrets`.
4. Recreate the periodic check with `hermes cron create` from `archive/cron-config.json`; merge `IDENTITY.md` into `SOUL.md`; run `hermes claw cleanup` once validated, and delete `/opt/data/import`.
5. Skills are reference-only for now: they reference `kubectl`, `cilium`, `talosctl`, `kubescape`, `prometheus`, which the reduced toolchain does not ship. The refactor maps them to MCP tools (or reinstalls the needed CLIs) in a later pass.

## File-by-file changes

| Path | Change |
|---|---|
| `kubernetes/apps/ai/hermes-devops/ks.yaml` | new Kustomization: `kopiur/backup` + `oidc-kanidm`, dependsOn kanidm/litellm/memini/kopiur/kanidm-devops-ui-oidc, `KOPIUR_CAPACITY: 10Gi`, `KOPIUR_PUID: "10000"`, OIDC substitutions; plus the nested `kanidm-devops-ui-oidc` Kustomization |
| `…/hermes-devops/app/{kustomization,ocirepository,helmrelease,configmap,externalsecret,kopiaignore}.yaml` | new instance manifests |
| `…/app/mise/config.toml` | nine pinned tools |
| `kubernetes/apps/ai/kustomization.yaml` | add `./hermes-devops/ks.yaml`, remove `./devclaw/ks.yaml` at P4 |
| `litellm/app/virtualkeys/hermes-devops.yaml` (+ kustomization) | new key + PushSecret `LITELLM_API_KEY_HERMES_DEVOPS` |
| `litellm/app/litellmproxy.yaml` | agent `devclaw-main` → `hermes-devops` (`…:9900`), env `A2A_DEVCLAW_MAIN` → `A2A_HERMES_DEVOPS`, drop `devclaw…:18789` from allowed hosts |
| `litellm/app/externalsecret.yaml` | `A2A_HERMES_DEVOPS ← LITELLM_API_KEY_HERMES_DEVOPS` |
| `litellm/app/mcp/externalsecrets.yaml` | `toolhive-github`: `key: devclaw` → `key: hermes` |
| `mainclaw/app/resources/openclaw.json` | peer `devclaw` → `hermes-devops` (`/a2a/hermes-devops`) |
| `mainclaw/README.md`, `litellm/app/README.md`, `lens/app/README.md` | reference updates |
| `devclaw/**`, tests, `mod.just`, Renovate comments | deleted/cleaned at P4 |
| 1Password item `hermes` | already created (Discord + GH fields) |

## Phases

- **P1a (PR A)** — LiteLLM key + PushSecret. Wait for the 1Password property.
- **P1.5 (ops, no PR)** — content migration (copy `~/.openclaw`, `hermes import-agent openclaw`, heartbeat cron). Gate: persona + skills + cron validated on the new instance.
- **P1 (PR B)** — the full instance in one PR: config, memini (`devclaw`), toolchain, A2A, Discord credentials (devclaw is already non-operational; confirm it is scaled to 0 first), webapp + dashboard + OIDC. Validate pod, toolchain, card, Kanidm login, puchu.
- **P2 (PR C)** — A2A switch in LiteLLM + mainclaw peer.
- **P3 (PR D)** — delete devclaw, clean references, repoint toolhive, manual PVC/1Password/NFS cleanup.

Rollback: until P3, devclaw manifests remain in Git (resume + scale back). After P3, `git revert`.

## Validation

- `flate test ks|hr` + `flate diff` vs `origin/main`.
- P1: pod Ready, toolchain versions, `flate version`, A2A card advertises `hermes-devops`; memini writes land in `devclaw`; webapp + dashboard Kanidm login; puchu replies, thread + exec approval, no `duplicate_credential`; foyer instance unaffected.
- P2: `agent_search` finds `hermes-devops`; broker roundtrip; mainclaw → `hermes-devops` delegation; `devclaw-main` gone.
- P3: `grep -r devclaw` clean outside historical docs; kopiur snapshot for the new PVC succeeds.

## Risks

| Risk | Mitigation |
|---|---|
| Two processes poll puchu | Park devclaw before PR C merges; check logs; rollback = resume devclaw. |
| New PVC/backup misconfigured | `Restore` uses `onMissingSnapshot: Continue`; verify first snapshot. |
| Toolchain shadows image runtime | Explicit nine-tool dir, `MISE_DISABLE_TOOLS=node`, no shims, verify `python3`/`node`. |
| `toolhive-github` loses GH_TOKEN | Repoint to item `hermes` before archiving `devclaw`. |
| Second gateway memory use | Single app container, 1Gi request / 2Gi limit; check `top` after P2. |
| Imported skills reference CLIs the instance no longer ships | Import as-is (documented), refactor to MCP tools or reinstall the needed CLIs in a later pass; the heartbeat is recreated first. |
| Premature decommission loses workspace/persona/skills | #6366 stays draft until the import is validated; the PVC and kopiur snapshots are kept until then. |

## Post-implementation notes

_(filled after P4.)_
