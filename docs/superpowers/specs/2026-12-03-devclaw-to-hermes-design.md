# Devclaw → Hermes `devops` profile — design
**Date:** 2026-12-03
**Status:** Approved design, pending implementation plan
**Namespace:** `ai` · **Hermes:** `docker.io/nousresearch/hermes-agent:v0.23.5` · **Decommissioned:** `devclaw` (OpenClaw)

## Goal

Replace the dedicated `devclaw` gateway (OpenClaw, single Discord devops channel, bot **puchu**) with a third Hermes profile, `devops`, served by the **existing** `hermes` gateway — no new Deployment, no second gateway process. Same bot, same channel, same DevOps remit (cluster/GitOps work through the `mcp-devops` MCP tools, same memini memory continuity via a read-only home leg). Devclaw is then fully decommissioned.

## Decisions (approved 2026-12-03)

- **Interface unchanged**: Discord, existing devops channel, existing bot application **puchu** (`1554384212482723930`). No new channel, no new bot app, no DM surface change.
- **One gateway, three profiles**: the existing hermes controller serves `default` (root), `foyer`, and the new `devops`. `gateway.multiplex_profiles` is set to `true` (the only supported value since v0.23.x; see below).
- **Per-profile isolation is the point**: each profile resolves its own config, provider key, platform credentials, sessions, and memory namespace. No credential is shared between profiles.
- **Full decommission** of devclaw: manifests, LiteLLM keys, A2A registry entry, mainclaw peer, `devclaw.oxygn.dev` / `devclaw-code.oxygn.dev` routes, PVC, kopiur schedule, 1Password item (archived), repo-wide references.
- **Reduced toolchain only**: tools without an MCP equivalent — `flate`, `kustomize`, `kubeconform`, `helm`, `helmfile`, `gh`, `yq`, `jq`, `rg`. No `talosctl`, `cilium-cli`, `hubble`, `flux`, `kubectl`, `op`, `vals`: those are covered by the `mcp-devops` MCP servers (radar/flux/talos/github/grafana).
- **Memory**: the existing `devclaw` namespace is **renamed to `hermes-devops`** in memini, so the devops profile owns the same memories with no migration and **no home leg**. The profile config explicitly disables the inherited `MEMINI_HOME=hermes` (household memories must not leak into DevOps recall).
- **Agent-side OTel dropped**: devclaw pushed traces to Lens through `diagnostics-otel`. Hermes has no documented equivalent; every LLM call is already traced at LiteLLM (Lens), and MCP tool calls are traced server-side. No replacement.
- **Non-goals**: per-profile webapp/dashboard/code-server surfaces (`/p/<profile>/` exists upstream but is not required), migrating devclaw conversation history (Discord threads are ephemeral; durable knowledge is in memini), Brave/browser/file-transfer plugins (Hermes web tools + MCP replace them), Discord multi-guild or multi-channel routing.

## Verified prerequisites

- **Hermes multiplexing is the default and `false` is retired** upstream (v0.23.x): `gateway.multiplex_profiles` defaults to `true`; `false` is rewritten to `true` in place with a boxed notice; `true` bypasses the migration preflight. The current `false` in Git therefore does not make the gateway single-profile — the live process is already multiplexed (this is why the `foyer` profile and its A2A card work today). Setting `true` explicitly is a declaration change, not a topology change.
- **v0.23.5 contains the required code paths** (tag tree verified): `gateway/config.py` multiplex resolution + `GATEWAY_MULTIPLEX_PROFILES` override + port-binding rule (only the default profile binds a port, which is fine — Discord binds nothing); `plugins/platforms/discord/` (adapter, authorization, exec-approval view, slash sync); `plugins/platforms/a2a/adapter.py` with `_load_served_agents(extra)` reading `platforms.a2a.extra.agents` entries `{profile, path, name, description}`, root agent bound to the active profile, and per-profile `A2A_AGENT_NAME`/`A2A_PUBLIC_URL` scoping. The foyer entry at `/foyer` is live and already consumed by LiteLLM, so the `/devops` shape is proven, not speculative.
- **Per-profile secrets are a supported scope**: `profiles/<name>/.env` holds platform credentials; env > `config.yaml` for adapter settings; each turn resolves the routed profile's provider keys, sessions (`agent:<profile>:…`, per-profile `state.db`), skills, SOUL and memory. A second profile carrying a second bot token is the **per-credential** multiplexing mode — no `gateway.profile_routes` needed.
- **Duplicate-credential rule**: two profiles (or two processes) polling the same bot token park the loser as `fatal / duplicate_credential`. Devclaw holds puchu today; it must be stopped **before** the devops profile is given the token (cutover ordering below).
- **Discord platform** (v0.23.5): `DISCORD_BOT_TOKEN`, `DISCORD_ALLOWED_USERS` (comma IDs; requires Server Members intent), `DISCORD_ALLOWED_CHANNELS` (channel allowlist, DMs still allowed), `DISCORD_HOME_CHANNEL`, `DISCORD_REQUIRE_MENTION`, `DISCORD_FREE_RESPONSE_CHANNELS`, `DISCORD_AUTO_THREAD`, `DISCORD_ALLOW_BOTS`, `DISCORD_REPLY_TO_MODE`, `DISCORD_REACTIONS`. Message Content + Server Members intents are already enabled on the puchu application (devclaw works).
- **A2A platform**: `A2A_PEER_TOKENS=name:token` + `A2A_TRUSTED_PEERS` give stable peer identity; inbound card at `/.well-known/agent-card.json`, JSON-RPC at `POST /`. A2A traffic stays cluster-internal (`http://hermes-app.ai.svc.cluster.local:9900`), never through Envoy.
- **Existing wiring to reuse**: hermes ExternalSecret already maps `KEY_HERMES_DEFAULT` / `KEY_HERMES_FOYER` into `LITELLM_API_KEY` / `LITELLM_API_KEY_FOYER` and composes `A2A_PEER_TOKENS`; the init container already envsubst's the root config and rewrites the foyer key (rotation guard); the memini plugin is fetched at a pinned commit.
- **Live PVC** `hermes` in `ai`: `10Gi`, `miroir-slow`, bound (created 2026-10-03 with a kopiur `Restore` dataSource). Same size as devclaw's. No resize planned; toolchain adds ~1–1.5 GB (check free space before P1, contingency below).
- **`toolhive-github` MCP server depends on the devclaw 1Password item**: `kubernetes/apps/ai/litellm/app/mcp/externalsecrets.yaml` extracts `GH_TOKEN` from item `devclaw`. This must be repointed before the item is archived.
- **memini plugin is not multiplex-safe as pinned** (`eleboucher/memini-hermes@ad5e12b3`): `initialize()` ignores Hermes' kwargs, resolves the namespace from `os.environ` (`MEMINI_NAMESPACE` > server handshake > git/cwd) once per process, and reads `MEMINI_HOME` from the environment at call time. A second profile would therefore write into `hermes-foyer`. The plugin already implements `get_config_schema()`/`save_config()` writing `<hermes_home>/memini.json`, but never reads it — a ~30-line patch closes the loop (prerequisite S2).

## Architecture

```
                       ┌─────────────────────────── hermes gateway (multiplex) ───────────────────────────┐
Discord #devops ──────►│ profile devops   .env: puchu token, allowlist │ key LITELLM_API_KEY_DEVOPS   │
  (puchu)              │                  config: profiles/devops/config.yaml                            │
                       │                  memini: write hermes-devops / home devclaw                    │
webapp (unchanged) ───►│ profile foyer    (unchanged)                                                 │
                       │                                                                               │
webapp / A2A ─────────►│ profile default  gateway.platforms.a2a: root card + agents.foyer + agents.devops│
                       └───────────────────────────────────────────────────────────────────────────────┘
                                        ▲                                   ▲
                       /a2a/hermes-devops (broker)                 /a2a/devclaw-main (removed)
                       mainclaw peer "hermes-devops"                devclaw gateway (deleted)
```

**Routing**: Discord events are routed by bot credential — puchu belongs to `devops`, so no guild/channel route table is needed. A2A traffic is routed by URL path under the single listener: `/` → `default`, `/foyer` → `foyer`, `/devops` → `devops`. Each A2A response is produced by the routed profile's own agent, memory and MCP credentials.

**Identity**: the devops profile's inbound A2A identity is `hermes-devops`; its outbound provider/MCP credential is the `hermes-devops` LiteLLM virtual key (team `mcp-devops`), which is also the A2A peer token (`litellm-devops`), mirroring the foyer/default pattern.

## Profile internals

### `profiles/devops/config.yaml` (new ConfigMap `hermes-devops-profile`, key `config.yaml`)

Same tuning as the root profile, minus anything webapp/gateway-scoped:

- `model.default: dsv41f` + `provider: litellm`; `fallback_providers: [go-glm-5.3-flash, go-qwen3.8-flash]`.
- `providers.litellm` (`http://litellm.ai:4000/v1`) and `providers.litellm-anthropic` (`anthropic_messages`) with `api_key: $${LITELLM_API_KEY_DEVOPS}`.
- `toolsets: [hermes-cli]`; `platform_toolsets: {cli: [hermes-cli, a2a], discord: [hermes-cli, a2a]}` — `a2a` outbound toolset enabled so puchu can delegate to peers (devclaw had this).
- `terminal: {backend: local, cwd: /opt/data/workspace-devops, timeout: 180, persistent_shell: true}`.
- `memory: {provider: memini, auto_migrate: true}`.
- `compression: {enabled: true, threshold: 0.50, target_ratio: 0.20, protect_last_n: 20}`; `agent: {max_turns: 90, gateway_timeout: 1800, restart_drain_timeout: 60, api_max_retries: 2, reasoning_effort: medium}`; `streaming.enabled: false`; `security.redact_secrets: true`; `privacy.redact_pii: true`.
- `delegation.roles` copied from root (explorer, coder-local, agentic-local, implementer, reviewer, local-reviewer, oracle, vision-local, `max_iterations: 250`).
- `mcp_servers.litellm`: `url: http://litellm.ai:4000/mcp`, `headers: {Authorization: "Bearer $${LITELLM_API_KEY_DEVOPS}"}` → team `mcp-devops` tools (radar, flux, talos, github, grafana, …).
- `a2a_agents` (outbound, via the LiteLLM broker like devclaw): `mainclaw-main`, `mainclaw-nova`, `hermes-foyer` — each `url: http://litellm.ai:4000/a2a/<agent>`, `auth: {type: bearer, token: "$${LITELLM_API_KEY_DEVOPS}"}`, reasonable `timeout`.
- `auxiliary` copied from root (vision, compression, web_extract, approval, session_search).
- **No** `webapp`, **no** `gateway.platforms.a2a`, **no** `gateway.multiplex_profiles` in the profile file: the host gateway owns the listener and the card registry.

### `profiles/devops/.env` (generated by the init container, never in Git)

Written from Secret `hermes-devops` (ExternalSecret on 1Password item `hermes-devops`), mode `0600`, owner `10000`; only written when the mounted secret exists (so P1 can ship without Discord access):

```
DISCORD_BOT_TOKEN=<puchu>
DISCORD_ALLOWED_USERS=<DISCORD_MATT_USER_ID>
DISCORD_ALLOWED_CHANNELS=<DISCORD_DEVOPS_CHANNEL_ID>
DISCORD_HOME_CHANNEL=<DISCORD_DEVOPS_CHANNEL_ID>
DISCORD_FREE_RESPONSE_CHANNELS=<DISCORD_DEVOPS_CHANNEL_ID>
DISCORD_REQUIRE_MENTION=true
DISCORD_AUTO_THREAD=true
DISCORD_ALLOW_BOTS=none
DISCORD_REPLY_TO_MODE=first
```

`GH_TOKEN` is **not** in the profile `.env`: it is a GitHub credential with no adapter semantics, so it goes into the shared `hermes` Secret (process env) where `gh` picks it up regardless of which profile's shell runs it.

Rationale for the separate Secret + file (not the shared `hermes` Secret): putting `DISCORD_BOT_TOKEN` in the **process env** would expose it to the `default` profile's resolver and invite the duplicate-credential parking. The profile `.env` is the documented per-profile secret scope.

### `profiles/devops/memini.json` (new ConfigMap `hermes-devops-profile`, key `memini.json`)

```json
{ "namespace": "hermes-devops", "home": "" }
```

Read by the patched plugin from `kwargs["hermes_home"]` (see P0/S2). It overrides the process-wide `MEMINI_NAMESPACE=hermes-foyer` / `MEMINI_HOME=hermes` for this profile only; `foyer` and `default` keep the env defaults (no behavior change). `home` is overridden **by key presence**, not truthiness, so `""` means "no home leg" — the operator renames `devclaw` → `hermes-devops` server-side, which is why the profile needs no read-only leg at all.

### `profiles/devops/SOUL.md` (new ConfigMap `hermes-devops-profile`, key `SOUL.md`)

Devclaw's agent had no bespoke system prompt: only the identity `Puchu` / 🛠️. Seed a two-line SOUL so the migrated agent keeps its name and voice ("You are Puchu, the DevOps assistant for this cluster…"), then leave the rest to Hermes' defaults. The file is installed next to `config.yaml` by the init container.

### Toolchain (init container `install-tools` + ConfigMap `hermes-mise`)

- Real file `kubernetes/apps/ai/hermes/app/mise/config.toml` generated into ConfigMap `hermes-mise` by `configMapGenerator` (Renovate's mise manager keeps working, same as devclaw; `disableNameSuffixHash: true`).
- Pins: `flate = "0.8.0"` (held — 0.8.1 discovery regression, hold in `.renovate/overrides.json5`), `kustomize = "5.6.0"`, `kubeconform = "0.8.0"`, `helm = "4.3.2"`, `helmfile = "1.8.6"`, `gh = "2.106.0"`, `yq = "4.54.3"`, `jq = "1.8.2"`, `rg = "16.0.0"`.
- Init runs in the **hermes image** (glibc, same interpreter family as the app): installs mise to `/opt/data/tools/bin/mise` (curl if present, `python3 -c urllib` fallback), `MISE_DATA_DIR=/opt/data/mise`, `MISE_GLOBAL_CONFIG_FILE=/etc/mise/config.toml`, `MISE_DISABLE_TOOLS=node`, then `mise install` and **explicit symlinks** `for t in flate kustomize kubeconform helm helmfile gh yq jq rg; do ln -sf "$(mise which $t)" /opt/data/tools/bin/$t; done` (deterministic; no shim-directory dependency).
- App container `PATH: /opt/data/tools/bin:${PATH}` — the directory contains only the nine allowlisted names plus `mise`, so it cannot shadow the image's `python3`/`node` (the 2026-11-23 / #5980 failure mode).
- Skips cleanly when `MISE_GLOBAL_CONFIG_FILE` is absent or `mise install` fails (warn and continue), mirroring the devclaw guard; never runs `mise prune` against the volume.

### A2A exposure

Root config (`hermes-config`) gains, next to `foyer`:

```yaml
          agents:
            foyer:
              profile: foyer
              path: /foyer
              name: hermes-foyer
              description: …
            devops:
              profile: devops
              path: /devops
              name: hermes-devops
              description: >-
                DevOps assistant (formerly devclaw/Puchu) for cluster, GitOps
                and infrastructure tasks.
```

`A2A_TRUSTED_PEERS` += `litellm-devops`; `A2A_PEER_TOKENS` += `litellm-devops:<KEY_HERMES_DEVOPS>` (the peer token is the profile's own LiteLLM key, as for the other two profiles).

## File-by-file changes

### hermes

| File | Change |
|---|---|
| `app/configmap.yaml` | `gateway.multiplex_profiles: true`; add `agents.devops` under `platforms.a2a.extra`; update the stale "false" comment. |
| `app/devops-profile.yaml` (new) | ConfigMap `hermes-devops-profile` with `config.yaml` (above, `$${LITELLM_API_KEY_DEVOPS}` placeholders), `memini.json`, `SOUL.md`. |
| `app/mise/config.toml` (new) + `app/kustomization.yaml` | Tool pins + `configMapGenerator` (`hermes-mise`, `hermes-devops-profile`), `generatorOptions.disableNameSuffixHash: true`. |
| `app/helmrelease.yaml` | `init` container: create `/opt/data/profiles/devops`, envsubst `config.yaml` (restricted to `${LITELLM_API_KEY_DEVOPS}`), install `memini.json`, write `.env` when `/devops-secret` is mounted, chown 10000. New `install-tools` init container (hermes image, toolchain). Volumes `hermes-devops-profile` (→ `/tmp/devops-profile`), `hermes-mise` (→ `/etc/mise/config.toml`), `hermes-devops` Secret (→ `/devops-secret`). App env: `A2A_TRUSTED_PEERS` += `litellm-devops`, `PATH` prepend. Resources: keep requests, raise app memory limit to 3Gi (toolchain + third profile headroom) and note the P95 basis. |
| `app/externalsecret.yaml` | `LITELLM_API_KEY_DEVOPS: "{{ .KEY_HERMES_DEVOPS }}"`, `A2A_PEER_TOKENS` += `,litellm-devops:{{ .KEY_HERMES_DEVOPS }}`; data entry `KEY_HERMES_DEVOPS ← litellm/LITELLM_API_KEY_HERMES_DEVOPS`. |
| `app/externalsecret-devops.yaml` (new) | ExternalSecret `hermes-devops` → Secret `hermes-devops`: `DISCORD_BOT_TOKEN`, `DISCORD_ALLOWED_USERS` (from `DISCORD_MATT_USER_ID`), `DISCORD_ALLOWED_CHANNELS` + `DISCORD_HOME_CHANNEL` (from `DISCORD_DEVOPS_CHANNEL_ID`), from 1Password item `hermes`. |
| `app/kopiaignore.yaml` | Add `/mise/`, `/tools/`, `/profiles/devops/.env`. |
| `README.md` | Document the three profiles, the devops profile (Discord bot puchu, memory namespaces, toolchain, MCP team), and the multiplex rules (one credential per profile; never put bot tokens in the shared Secret). |

### litellm

| File | Change |
|---|---|
| `app/virtualkeys/hermes-devops.yaml` (new) | `LiteLLMVirtualKey hermes-devops` (`keyAlias Hermes-devops`, `teamID mcp-devops`, `secretName litellm-key-hermes-devops`) + `PushSecret` → item `litellm`, property `LITELLM_API_KEY_HERMES_DEVOPS`. |
| `app/virtualkeys/devclaw.yaml`, `devclaw-main.yaml` | Delete (and remove from `virtualkeys/kustomization.yaml`). |
| `app/litellmproxy.yaml` | `agents`: remove `devclaw-main`, add `hermes-devops` (`url: http://hermes-app.ai.svc.cluster.local:9900/devops`, `api_key: os.environ/A2A_HERMES_DEVOPS`). `environment`: replace `A2A_DEVCLAW_MAIN` with `A2A_HERMES_DEVOPS`. `user_url_allowed_hosts`: drop `devclaw.ai.svc.cluster.local:18789`. |
| `app/externalsecret.yaml` | Replace `A2A_DEVCLAW_MAIN` mapping with `A2A_HERMES_DEVOPS: "{{ .LITELLM_API_KEY_HERMES_DEVOPS }}"`. |
| `app/mcp/externalsecrets.yaml` | `toolhive-github`: `key: devclaw` → `key: hermes` (same `GH_TOKEN`). **Do this before archiving the devclaw item.** |
| `app/virtualkeys/README.md`, `app/README.md` | Update key list, agent registry, team `mcp-devops` note. |

### mainclaw

- `app/resources/openclaw.json`: replace peer `"devclaw"` (`/a2a/devclaw-main`) with `"hermes-devops"` (`/a2a/hermes-devops`, `outboundToken: $${LITELLM_API_KEY}`).
- `README.md`: drop the "DevOps twin lives in ../devclaw" note; point at the hermes devops profile.

### devclaw (P4)

- Delete `kubernetes/apps/ai/devclaw/` entirely; remove `./devclaw/ks.yaml` from `kubernetes/apps/ai/kustomization.yaml`.
- `kubernetes/tests/test-retention-init.sh`, `kubernetes/tests/test-doctor-fallback.sh`, `kubernetes/mod.just`: drop devclaw from the loops/docs, keep mainclaw.
- `.renovate/overrides.json5` / `autoMerge.json5` comments: replace the devclaw mise path with `kubernetes/apps/ai/hermes/app/mise/config.toml` (the `flate` ceiling itself is global and stays).
- `kubernetes/apps/ai/lens/app/README.md`: OpenClaw agents are now mainclaw only.
- Manual: delete PVC `devclaw` (created by kopiur `Restore`, not by the manifests, so prune will not remove it); remove `/volume1/Agents/devclaw` from the NFS repository after the retention window; archive 1Password item `devclaw`; optionally delete `KEY_DEVCLAW` / `KEY_DEVCLAW_MAIN` from item `litellm`.

### 1Password (manual, not GitOps)

New item **`hermes`** (already created by the operator; values copied from `devclaw`):
`DISCORD_BOT_TOKEN`, `DISCORD_GUILD_ID`, `DISCORD_DEVOPS_CHANNEL_ID`, `DISCORD_MATT_USER_ID`, `GH_TOKEN`. No `OPENCLAW_GATEWAY_TOKEN` (Hermes inbound A2A authenticates with the LiteLLM key), no `BRAVE_API_KEY`.

Field names are kept identical to the devclaw item so the ExternalSecret template reads naturally and the migration is a copy, not a re-key.

## Phases

### P0 — spikes (throwaway, no merge)

- **S1** — Confirm `hermes --version`, `hermes profiles list`, and `hermes gateway status` inside the running pod on v0.23.5; confirm the startup notice about `multiplex_profiles` (proves `false` is being rewritten, i.e. already multiplexed).
- **S2** — Patch `eleboucher/memini-hermes`: `initialize()` loads `<kwargs["hermes_home"]>/memini.json` and lets `{namespace, home, url}` override the env/handshake resolution; `_api`/`_api_result` take `home` from the instance instead of `_home()`; `get_config_schema()` gains the `home` key. Pin the new SHA in the init container. Fallback if the fork cannot move promptly: vendor the patched `__init__.py`/`plugin.yaml` into the repo as a ConfigMap (the plugin already ships pinned, so divergence is no worse).
- **S3** — Toolchain: run the install snippet by hand in the pod under `/opt/data/.spike-tools`, then `flate test hr --path ./kubernetes/apps/ai/hermes` and `gh --version`; confirm `python3`/`node` still resolve to the image's binaries; `rm -rf` the spike dir.
- **S4** — A2A: after P1, `curl -s localhost:9900/devops/.well-known/agent-card.json` from inside the pod; verify the card advertises `hermes-devops` and the cluster URL, not a bind address.

### P1 — hermes `devops` profile without Discord (PR 1: litellm key, PR 2: hermes)

1. **PR 1** — add `hermes-devops` virtual key + PushSecret. Merge, wait for `LITELLM_API_KEY_HERMES_DEVOPS` to appear in the `litellm` 1Password item (`PushSecret` status `Synced`).
2. **PR 2** — hermes: multiplex `true`, devops ConfigMap, mise/toolchain, init wiring, ExternalSecret additions, kopiaignore, README; memini plugin SHA bump.
3. Validate: hermes pod Ready; `default` and `foyer` unchanged (webapp + A2A roundtrip); devops card reachable at `/devops`; `flate`, `gh`, `yq` run from `/opt/data/workspace-devops`; memini writes land in the renamed `hermes-devops` namespace and pre-migration devclaw memories are still recalled; no `hermes` (household) memories in devops recall; no Discord adapter for devops yet (no token).
4. Rollback: revert PR 2; the key from PR 1 is inert.

### P2 — Discord cutover (PR 3)

1. Manual: 1Password item `hermes` exists; wait for ExternalSecret `hermes-devops` to sync.
2. Live: `flux suspend ks devclaw` (or scale the deployment to 0) **before** merging — devclaw must stop polling puchu first.
3. **PR 3** — hermes: ExternalSecret `hermes-devops`, secret volume, init `.env` generation, kopiaignore `/profiles/devops/.env`.
4. Validate: puchu answers in the devops channel as the `devops` profile (`hermes gateway status`, logs show the devops adapter, no `duplicate_credential`); exec approval roundtrip; thread creation; `default`/`foyer` Discord adapters unaffected; no puchu token in the pod's process env as seen by the default profile.
5. Rollback: scale devclaw back to 1 (Kustomization still in Git), revert PR 3 or delete `profiles/devops/.env`; Hermes parks the devops adapter.

### P3 — A2A switch (PR 4)

- litellm registry `devclaw-main` → `hermes-devops`, env/mapping, allowed-hosts cleanup; mainclaw peer rename; README updates.
- Validate: `POST /a2a/hermes-devops` through LiteLLM with an `mcp-devops` key returns a devops-profile answer; mainclaw → `hermes-devops` delegation works; `agent_search` finds `hermes-devops`; `devclaw-main` is gone from `/v1/agents`.
- Rollback: revert PR 4 (devclaw is parked at 0 replicas, restartable).

### P4 — decommission (PR 5 + manual)

- Delete the app, keys, tests/just entries, references; repoint `toolhive-github` first.
- Validate: `grep -rn devclaw` returns only historical docs; `flate test ks/hr` green; no orphaned `LiteLLM` key/agent; hermes kopiur snapshots still run; `devclaw` PVC removed; 1Password item archived; toolhive GitHub MCP still authenticates.

## Validation summary

- `mise exec -- flate test ks --path ./kubernetes/apps` and `flate test hr --path ./kubernetes/apps`.
- `flate diff ks|hr` against an `origin/main` baseline worktree — expect additive hermes/devops changes plus the litellm/mainclaw/devclaw deltas exactly as above.
- Cluster checks per phase (A2A card, Discord roundtrip, exec approval, memory namespace, toolchain, no duplicate credential, `agent_search`, kopiur snapshot).

## Risks and mitigations

| Risk | Mitigation |
|---|---|
| Puchu polled by both devclaw and hermes → `duplicate_credential`, dropped messages | Ordering: park devclaw before PR 3 merges; check `gateway status`/logs at cutover; rollback = un-park devclaw. |
| memini patch not merged upstream in time | Vendor the patched plugin as a ConfigMap; memory isolation is a P1 gate, not a P2 afterthought. |
| `MEMINI_NAMESPACE` process env leaks into the devops profile | Patch precedence + `memini.json` per profile; validation queries the server for the `hermes-devops` namespace. |
| Toolchain shadows the image runtime (Node incident #5980) | Explicit nine-tool symlink dir, `MISE_DISABLE_TOOLS=node`, no shim dir on `PATH`, S3 check that `python3`/`node` are untouched. |
| PVC at 10Gi too tight | Check `df` before P1; free space by pruning old caches; contingency = expand the PVC (miroir-slow) or drop `helmfile` (not needed for `flate`). |
| `toolhive-github` loses its token when the devclaw item is archived | Repoint to `hermes` in the same PR that precedes archiving; validate the MCP server after. |
| Third profile increases memory pressure | Requests unchanged; limit 3Gi with a post-deploy `kubectl top` check; delegation runs in-process. |
| Reloader restarts on every secret sync | Accepted (already the case); `refreshInterval: 1h` and no forced syncs. |

## Post-implementation notes

_(filled after P4: actual timings, any drift from this design, follow-ups.)_
