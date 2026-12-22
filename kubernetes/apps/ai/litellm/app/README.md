# LiteLLM app

This directory holds the LiteLLM proxy (`litellmproxy.yaml`, `LiteLLMProxy`), the
MCP servers proxied by it (`mcp/`), the virtual keys consumed by local agents
(`virtualkeys/` — see [virtualkeys/README.md](virtualkeys/README.md) for the
1Password conventions), and the LiteLLM teams (`teams/`) that scope MCP server
access per consumer.

Two operator CRs drive the cluster (`litellm.home-operations.com/v1alpha1`):

- `LiteLLMTeam` (`teams/`) — registers a team on the proxy and lists the MCP
  servers (`spec.mcpServers`, entries are **aliases**) its members may reach.
- `LiteLLMVirtualKey` (`virtualkeys/`) — generates a virtual key; `spec.teamID`
  binds it to a team. The operator passes the binding on key create/update in
  place (no key rotation, 1Password `KEY_*` fields unchanged).

## Model fallbacks

Chat model groups share one fallback target via
`routerSettings.default_fallbacks` in `litellmproxy.yaml`: `dsv41f`
(DeepSeek V4.1 Flash, vision + prompt caching, 43 300 req/5h on the plan).
Add, drop or reorder a line there to follow upstream model churn, instead of
editing one fallback per model group.

The `fallbacks` key gives non-chat and special groups explicit chains so they
never land on a chat model or loop:

- `qwen3-embedding-0.6b` is local-only with an empty chain: fixed-1024
  consumers (LightRAG pgvector with `EMBEDDING_DIM=1024`, memini) must never
  receive a remote vector width (remote defaults 1536/4096/3072), and
  LightRAG v1.5.8 records the embedding model name in its baseline and
  pgvector table suffix — renaming/aliasing it blocks startup until
  `lightrag-rebuild-vdb` runs. Remote OpenCode Go embeddings
  (`qwen3-embedding-8b`, `text-embedding-3-small`, `gemini-embedding-2`) stay
  directly callable with empty chains; only some remote models accept a
  `dimensions` override (e.g. `text-embedding-3-small`, not
  `qwen3-embedding-8b` / `gemini-embedding-2`). `qwen3-reranker-0.6b`
  also has an empty chain.
- Decision groups (`jev-1.14`, `gemini-decision-1`, `gpt-6-luna-decision`)
  have empty chains; each model is its own group (Matt/Agnes pair). They are
  served through LiteLLM's `openai` decisions provider with `apiBase:
  https://opencode.ai/inference/go/openai/v1` because pinned LiteLLM 1.110.4
  has no `opencode_go` decisions provider; `info.mode: decisions` is required.
  LiteLLM's OpenAI decisions provider supports text/images only (no
  audio/video input).
- `lightrag-llm` is LightRAG's dedicated chat group backed by the same
  `deepseek-v4.1-flash` upstream/pricing/limits as `dsv41f` (Matt/Agnes pair,
  empty chain so it never bounces to the generic group with the same keys).
  LightRAG applies role-specific reasoning on that one group:
  `OPENAI_LLM_REASONING_EFFORT` = `none` (base default aligned with EXTRACT),
  `EXTRACT_OPENAI_LLM_REASONING_EFFORT` / `KEYWORD_OPENAI_LLM_REASONING_EFFORT`
  = `none` (thinking off for indexing) and `QUERY_OPENAI_LLM_REASONING_EFFORT`
  = `high` (thinking on for query). `dsv41f` does not advertise `none` in the
  catalog (only low/high/max), but OpenCode Go accepts `reasoning_effort: none`
  on this upstream (verified live with zero reasoning tokens).
- `dsv41f` has an empty chain because it is the net: an explicit empty list
  wins over `default_fallbacks`, keeping it from falling back to itself
  (LiteLLM has no loop guard).

Failover is not free: `dsv41f` bills $0.15/M input and $0.6/M output
($0.003/M cached input), doubled on weekdays 01:00–04:00 and 06:00–10:00 UTC
(peak hours). A request that lands on `dsv41f` from another group bills at
those rates.

OpenCode Go retired the free `hy4-flash-free` (400 "isn't included in OpenCode
Go"; distinct from the newer paid `hy4-flash`) and deprecated `beam-free` in
favour of `beam-contributor` (400 "deprecated"). Keeping either in the chain
turned every failover into an exhausted chain and paged
`LiteLLMFallbackChainExhausted`. Free training-false models kept in the
catalog are added as opt-in groups, not fallback targets:
`subq-savant-1.4-free` (beta, region-limited, requests retained/reviewed for
misuse) and `muse-ember-1.1-free` (region-limited, 30-day retention).
`beam-contributor` and `iceman-contributor-free` are deliberately excluded
because the catalog marks `training: true` for them. Newly listed paid models
(`hy4-flash`, `glm-5.4`, `minimax-m4`, Muse Spark contributors) are not added
by this cleanup.

## Admin UI SSO (Kanidm)

The Admin UI signs in through Kanidm via LiteLLM's generic OIDC provider. The
OAuth2 client is provisioned by `components/oidc-kanidm/in-app` (see
`kubernetes/apps/ai/litellm/ks.yaml`): the component adds a nested Flux
Kustomization `kanidm-litellm-oidc` (created in `ai`, `targetNamespace:
security`) that applies the `kanidm-litellm-oidc` ConfigMap in `security`;
`kanidm-provision` creates the Kanidm client `litellm` with redirect
`https://litellm.oxygn.dev/sso/callback`, and writes the Secret
`kanidm-litellm-oidc` (`client-id` / `client-secret`) in `ai`.
`litellmproxy.yaml` consumes that Secret through the `GENERIC_*` env vars.
The client uses the component's default scope map (`users` group), so the
admin must be a member of Kanidm `users`, like the other OIDC apps
(`just kanidm members users`).

### First login / admin

A new SSO user starts as `internal_user_viewer`. `PROXY_ADMIN_ID` is fetched by
the separate `litellm-admin` ExternalSecret from the `PROXY_ADMIN_ID` field of
the 1Password item `litellm` (the main `litellm` ExternalSecret uses the
default `Replace` template and only projects the keys it lists). Add the field
with the Kanidm account UUID (`sub`), then force-sync that secret:

```bash
kubectl annotate externalsecret litellm-admin -n ai force-sync=$(date +%s)
```

`ai/litellm-secret-sync` replaces the pods at the next 15-minute tick (a stakater reloader
annotation cannot: litellm-operator reverts the patched pod template — see
[Secret rotation](#secret-rotation)); the env reference is `optional: true`, so
a missing field does not block startup. Until the field exists,
`externalsecret litellm-admin` reports `SecretSyncedError`; that is expected
and the proxy still starts. The next SSO login promotes that user to
`proxy_admin` (LiteLLM applies `PROXY_ADMIN_ID` after creating the user and
before issuing the UI token). If the UUID is unknown, sign in once (view-only),
copy the ID from the UI, then add the field and sign in again. It can also be
read from Kanidm with `just kanidm cli person get <user>`.

Do **not** put a group name here: `PROXY_ADMIN_ID` is matched against
`GENERIC_USER_ID_ATTRIBUTE=sub`, i.e. the UUID. For multiple admins, switch to
group mapping (`GENERIC_USER_ROLE_ATTRIBUTE=groups`, a Kanidm group named
after a LiteLLM role, and `groups_name` in both `OIDC_SCOPES` in `ks.yaml` and
`GENERIC_SCOPE`) instead of adding one UUID per person.

### Free-tier / license conditions

SSO works without a license for **up to 5 users**, but the exact rule is easy
to misread:

- the limit is checked when a **new SSO user row is inserted**; existing SSO
  users keep signing in;
- the count is **every row in `LiteLLM_UserTable`** (minus SCIM-deactivated
  users), not just SSO users. Users created via `/user/new` or the UI count;
  virtual keys do **not** create user rows;
- the 6th new SSO user gets a `403` whose detail is
  `SSO for more than 5 users requires a LiteLLM Enterprise license. Existing users can still sign in.`
  (the SSO error page may wrap that detail);
- a valid `LITELLM_LICENSE` lifts the free cap. The main `litellm`
  ExternalSecret uses a `Replace` template and only projects the keys listed
  in `target.template.data`; if you have a license, fetch it with a separate
  ExternalSecret (preferred for optional fields) or add
  `LITELLM_LICENSE: "{{ .LITELLM_LICENSE }}"` to that template. A template
  entry for a missing field fails rendering (`missingkey=error`) and stalls
  the whole main sync, so only do that once the field exists.

Check the current count before relying on a free seat:

```bash
MASTER=$(kubectl -n ai get secret litellm-secret \
  -o jsonpath='{.data.LITELLM_MASTER_KEY}' | base64 -d)
kubectl -n ai run litellm-users --rm -i --restart=Never \
  --image=curlimages/curl -- \
  curl -s 'http://litellm.ai.svc.cluster.local:4000/user/list?page=1&page_size=100' \
  -H "Authorization: Bearer $MASTER" \
  | jq '{total: (.total // (.users | length))}'
```

### Break-glass and logout

The UI normal path is SSO: `AUTO_REDIRECT_UI_LOGIN_TO_SSO=true` sends `/ui`
to Kanidm, and `general_settings.disable_env_credential_login: true` rejects
`UI_USERNAME`/`UI_PASSWORD` and the master key on the UI login. The master key
still works as an API bearer token; `/fallback/login` is the UI break-glass.

**Chosen policy for this cluster (2026-11-22): no permanent database
break-glass user.** `matt@oxygn.dev` is the SSO admin; the normal UI path is
SSO. This keeps a free seat and avoids a second static admin credential, at the
cost of relying on API/GitOps access during an SSO outage:

- **Master key API**: create a temporary `proxy_admin` database user with a
  password, then use `/fallback/login`. The master key still works as an API
  bearer token even with `disable_env_credential_login` enabled.
- **Git revert**: remove **both** `disable_env_credential_login` and
  `AUTO_REDIRECT_UI_LOGIN_TO_SSO`, then reconcile. With auto-redirect still on,
  the SPA login form is not shown and only `/fallback/login` (database users)
  remains.

Keep the master key available in 1Password (outside the cluster) and test the
API path periodically (`GET /user/list` with the master key). If you later want
a permanent break-glass, create a `proxy_admin` database user with its own
password (use an email that no SSO account uses), test `/fallback/login`, and
store the credentials in 1Password. It consumes one of the five free seats.
With the master key:

```bash
MASTER=$(kubectl -n ai get secret litellm-secret \
  -o jsonpath='{.data.LITELLM_MASTER_KEY}' | base64 -d)

curl -s -X POST https://litellm.oxygn.dev/user/new \
  -H "Authorization: Bearer $MASTER" -H "Content-Type: application/json" \
  -d '{"user_id":"breakglass-admin","user_email":"breakglass-litellm@oxygn.dev","user_role":"proxy_admin","auto_create_key":false}'

curl -s -X POST https://litellm.oxygn.dev/user/update \
  -H "Authorization: Bearer $MASTER" -H "Content-Type: application/json" \
  -d '{"user_id":"breakglass-admin","password":"<strong-password>"}'
```

For that optional break-glass, the password policy is 12+ characters with
upper, lower, digit and special characters, and it must pass LiteLLM's
HaveIBeenPwned check (a strong password found in a breach gets a 400 from
`/user/update`). The inline password is for brevity; prefer reading it from
1Password into a variable to keep it out of shell history. From v1.104.0 an
admin-set password must be changed at first sign-in: open `/fallback/login` in
a private window, set the final password and save it in 1Password. Do not set
`disable_password_login_when_sso_enabled`: it blocks the break-glass user too.
If you get locked out, the master key still works on the API: if the break-glass
row does not exist yet, `POST /user/new` then `/user/update` (a password update
alone cannot create it); if the row exists, `/user/update` is enough. Or remove
both settings from Git as above.

The old env login (`UI_USERNAME`/`UI_PASSWORD` or the master key) created a
`LiteLLM_UserTable` row and counted as a seat. If it was used before this
change, that row remains; it is no longer a login path.

LiteLLM logout clears only the LiteLLM session. Kanidm has no RP-initiated
logout, so the Kanidm session survives; use `https://idm.oxygn.dev/ui/logout`
for a global logout. Setting `PROXY_LOGOUT_URL` to that URL makes the LiteLLM
logout button end the Kanidm session too (it affects every Kanidm app).

### Notes

- `GENERIC_CLIENT_USE_PKCE=true` is mandatory: Kanidm enforces PKCE even for
  confidential clients. With two LiteLLM replicas the verifier is stored in
  Redis (`redis_usage_cache`); `PKCE_STRICT_CACHE_MISS=true` makes a cache
  miss fail fast with a 401 instead of trying the exchange without
  `code_verifier`, which Kanidm would reject with `invalid_grant`.
- `PROXY_BASE_URL` must be exactly `https://litellm.oxygn.dev` (no trailing
  slash) to match the Kanidm redirect URI.
- `GENERIC_USER_DISPLAY_NAME_ATTRIBUTE=name` is required: Kanidm returns the
  display name in `name`; LiteLLM's default is `sub` (the UUID).
- The Kanidm person needs a `mail` attribute for the `email` claim; without
  it LiteLLM creates the user with a null email (email-based invites then do
  not work).
- Do not set `GENERIC_CLIENT_STATE`: with PKCE a fixed state breaks concurrent
  logins.
- The `kanidm-litellm-oidc` Secret appears asynchronously after the ConfigMap;
  pods may briefly be in `CreateContainerConfigError` until the provision
  controller writes it (kubelet retries; `ai/litellm-secret-sync` also
  replaces the pods on a Secret change).
- The main `litellm` ExternalSecret uses the default `Replace` template merge
  policy: only the keys listed in `target.template.data` are written to
  `litellm-secret`. Optional values need their own ExternalSecret (as
  `litellm-admin` does for `PROXY_ADMIN_ID`) or an explicit template entry. Do
  not switch it to `mergePolicy: Merge`: that would also project every `KEY_*`
  virtual key into the proxy pod and make the pod restart on each key push.
- Removing the component/env disables SSO; the Kanidm client and the
  `kanidm-litellm-oidc` Secret may need manual cleanup.

## Secret rotation

`Secret/litellm-secret` and the `kanidm-litellm-oidc` Secret are mounted as
`env`/`envFrom`, and Kubernetes never refreshes an env value in a running pod.
A 1Password rotation therefore leaves both pods on the old token — silently:
the A2A `hermes-devops` route answers 401 while the peer gateway, restarted
`~27 s` later by the reloader, already holds the new one (incidents 2026-12-09
and 2026-12-10, Kanban `t_2b719378` / `t_8129c4e0`).

The stakater reloader cannot fix this for `Deployment/litellm`: litellm-operator
owns the resource and re-applies the pod template from the `LiteLLMProxy` CR
every ~30 s, so the reloader patch (a ReplicaSet bump) is reverted about a
second later and that ReplicaSet is scaled back to 0 before a single pod exists.
`reloader.stakater.com/auto` was therefore removed from the CR — it only ever
produced a `0/0` ReplicaSet per rotation.

The replacement mechanism is the separate app `ai/litellm-secret-sync`
(`kubernetes/apps/ai/litellm-secret-sync`, a CronJob every 15 min):

- it hashes the `data` of every Secret/ConfigMap the `Deployment` template
  references (`env.valueFrom`, `envFrom`, `volumes`, `projected`) and compares it
  to the `litellm-secret-sync-state` ConfigMap;
- on a change it deletes the pods **one at a time**, waiting for as many
  replicas as before to be Ready again (never `0/2`);
- the new fingerprint is only recorded once every replacement is Ready, so a
  failed run is retried on the next tick instead of being forgotten. First run
  (empty state) only records the current fingerprint — no restart.

Operationally: after a rotation, no action is needed — the pods are replaced by
the next scheduled run (at most 15 min later, plus the rolling time of one pod
at a time). To trigger it immediately, run the Job once:

```bash
kubectl -n ai create job --from=cronjob/litellm-secret-sync litellm-secret-sync-manual
```

Do **not** delete `litellm-secret-sync-state` first: an empty state is treated as
a first run, so the script records the *current* (already rotated) fingerprint
and replaces no pod — the pods keep the old value and no automatic correction is
left.

If the pods are still on the old value afterwards, check the Job logs
(`kubectl -n ai logs job/litellm-secret-sync-manual`) for the `fingerprint=`
line and the `Role` bindings.

## MCP

The MCP gateway is multiplexed by teams, mirroring the old toolhive groups:

| Team (alias) | Virtual keys | MCP servers (`spec.mcpServers`) |
| --- | --- | --- |
| `mcp-apps` | `mainclaw` | `arr`, `seerr_mcp`, `teslamate`, `todoist_mcp`, `lightrag_mcp` (see note below) |
| `mcp-devops` | `hermes-devops`, `opencode`, `hermes` | `context7`, `flux`, `github`, `grafana`, `konflate`, `kubectl`, `radar`, `talos_mcp`, `unifi_network` |
| `fleet-orchestrator` | `fleet-orchestrator` | `radar_ro`, `github_ro` |
| `fleet-devops` | `fleet-devops` | `context7`, `flux`, `github_write`, `grafana_ro`, `konflate`, `kubectl`, `lens`, `radar`, `radar_ro`, `talos_mcp`, `unifi_network` |
| `fleet-trends` | `fleet-trends` | `github_ro` |
| `fleet-cyber` | `fleet-cyber` | `radar_ro`, `grafana_ro` |
| `fleet-meta` | `fleet-meta` | none (`mcpServers: []`) |

Notes:

- **`ha_mcp` removed** (2026-11-26) together with the home-assistant stack it
  fronts (`kubernetes/apps/automation/home-assistant`, ks include commented
  out — HA held no data or config yet). Nothing of either runs in the cluster
  and their PVCs are gone; the manifests are kept verbatim, so restoring is
  four uncomments: `- ./home-assistant/ks.yaml` in
  `kubernetes/apps/automation/kustomization.yaml`, the `litellm-ha-mcp` CR in
  `mcp/workloads.yaml`, the `toolhive-home-assistant` ExternalSecret in
  `mcp/externalsecrets.yaml`, and `- ha_mcp` in `teams/mcp-apps.yaml` (with a
  fresh HA token in 1Password).
- **`kubectl` (exec-only, restored)**: the read-only kubectl MCP was
  removed in 2026-11 (#5969) because radar already covers its eight read
  tools. It returns for the one capability radar cannot provide: `pods/exec`,
  hence `kubectl cp` and `kubectl port-forward`. The server keeps its default
  read tools, but its RBAC is a **namespaced Role in `ai`**
  (`mcp/kubernetes-mcp-rbac.yaml`) granting only pods get/list/watch,
  pods/log get, and pods/exec + pods/portforward create — no Secrets, no
  ConfigMaps, no workload mutations. Reading remains radar's job.
- **Security**: `exec` in `ai` can read any `ai` pod's environment, so
  `kubectl` is the most privileged MCP server in the team. It stays
  cluster-internal (no HTTPRoute) and reachable only through the gateway's
  virtual keys.
- **`flux` is read-only**: this cluster is GitOps, so cluster writes go through
  Git; cluster-side mutation is radar (`manage_gitops`, `apply_resource`,
  `patch_resource`). The flux MCP keeps its unique read value (Flux docs,
  `get_flux_instance`, `trace_kubernetes_resource`) and hides its write tools
  via `spec.params.disallowed_tools`; the write ClusterRole is gone
  (`mcp/flux-mcp-rbac.yaml`). `diff_kubernetes_manifest` is blocked too: its
  server-side dry-run needs real create/patch grants.
- **Read RBAC** is `ClusterRole/litellm-mcp-readonly`
  (`mcp/mcp-readonly-rbac.yaml`), bound to the flux MCP service account. It must
  not use `aggregationRule` — the control plane overwrites `rules` on aggregate
  ClusterRoles, which silently reduced the previous role to `aggregate-to-view`.
- **Underscore aliases** (`ha_mcp`, `seerr_mcp`, `todoist_mcp`, `lightrag_mcp`,
  `talos_mcp`, `unifi_network`): litellm proxy ≥1.75 `validate_mcp_server_name`
  rejects `-` in server names, so hyphenated aliases became underscores.
- **`models: []` on the teams**: the operator otherwise sends `models: null` to
  `POST /team/new`, which litellm rejects with 422 `list_type`.
- **No teamID** on `pr-review`, `memini`, `lightrag`, `repo-wiki`
  keys: none of them consume MCP tools today (ruling 2026-10-03). They keep
  unrestricted model access only. Onboarding one later = add `spec.teamID` to
  its `virtualkeys/*.yaml` and let the operator update the remote key in place.

### Fleet profiles (least privilege)

The five Hermes profiles (`orchestrator`, `devops`, `trends`, `cyber`, `meta`)
each get their own team and key, so role separation stops being a prompt-only
promise. The legacy `hermes` / `hermes-devops` / `opencode` keys keep the whole
`mcp-devops` set untouched until the migration completes — nothing here rotates
or revokes them.

**Server surfaces.** Three new `LiteLLMMCPServer` CRs, all additive:

| alias | what it is | how writes are stopped |
| --- | --- | --- |
| `radar_ro` | the *same* Radar Deployment, at `/mcp-readonly` (native read-only endpoint, 29 tools) | the write tools do not exist in that endpoint: no `apply_resource`, `delete_resource`, `patch_resource`, `manage_*` |
| `github_ro` | a second `github-mcp-server` pod with `--read-only` | every write tool removed by the binary itself |
| `github_write` | a second `github-mcp-server` pod with `--exclude-tools=merge_pull_request` | `merge_pull_request` absent from the catalogue; `create_branch`/`create_pull_request` stay |
| `grafana_ro` | the existing `grafana-mcp` SSE endpoint, filtered by `spec.params.disallowed_tools` | 30 mutating tools blacklisted, including the generic `grafana_api_request` escape hatch and every write tool of the *default-disabled* categories (`agento11y_manage_*`, `*_notebook`), so a future category change cannot silently open a write path |

Why no `radar-ro` Deployment + read-only ServiceAccount: the measured Radar pod
is ~1.33 GiB RSS, and a second copy buys an identity-level boundary
(`403` from RBAC) where the endpoint split already gives an exposure-level one
(the tool is simply not addressable). The trade-off is documented at the CR
(`mcp/remote.yaml`): the Radar *process* keeps its write RBAC, so this is a
surface guarantee, not a compromised-process guarantee; `diagnose` (creates
probe pods) and `get_helm_release` (`include: values` renders release values)
are blacklisted on top of the endpoint. Re-check `/mcp-readonly` `tools/list`
on every Radar upgrade — 29 tools on 1.23.1, and nothing enforces that at build
time. `fleet-devops` keeps both `radar` and `radar_ro`, so its catalogue lists
the ~27 read tools twice (once per prefix): context cost on every devops call,
not privilege, and it lets routine reads use the narrower surface.

**`mcp_tool_call` is not a bypass.** The generic relay resolves the server that
owns the requested tool, then enforces the caller's allowlist:
`_execute_mcp_tool` raises `403 "User not allowed to call this tool."` when the
owning server is outside it (litellm v1.110.4,
`proxy/mcp_server/operations.py`), and `mcp_tool_search` ranks through the same
ACL-filtered catalogue. A `fleet-trends` key cannot reach Radar through the
relay; the negative test below is the proof.

**GitHub merge is structurally impossible** from every fleet key:
`merge_pull_request` is absent from `github_write`, and `github_ro` has no write
tool at all. That is a guarantee about the *gateway* surface only: the
`hermes-devops` toolchain also ships a `gh` CLI authenticated with its own
`GH_TOKEN`, which the gateway never sees (see that app's README). There is no gateway-side per-tool allowlist in the operator CRDs
(`LiteLLMTeam.spec.mcpServers` is server-granular, `LiteLLMVirtualKey` only
exposes `mcpToolsets` and no toolset CRD is installed), which is exactly why the
split is done with two server instances instead.

Residual risk: both GitHub instances authenticate with the same write-capable
PAT (the shared `toolhive-github` Secret), so `github_ro`'s guarantee is the
binary's tool filter, not the credential — a compromised pod could still use
that token. A truly read-only surface needs a second, read-only GitHub token in
1Password; not done here to avoid a second credential to rotate.

**`fleet-meta` gets zero tools.** The team's `mcpServers` is explicitly empty,
so `get_mcp_server_access` returns `server_ids=()` with `scope="unscoped"`
(an empty key *and* team set means "no lower-level restriction", not "no
servers"). The server list is then `set(())` unioned with the **open channels**:
`allow_all_keys` servers and the caller's own BYOM submissions. Zero servers
therefore hold only as long as both stay empty — no `LiteLLMMCPServer` may set
`allow_all_keys`, and this key must never submit a BYOM server. The other path
that would widen the scope is `admin_view_unscoped` (admin role, no team, no
explicit key scope): never give this key an admin role or a `userID`. For an
absolute opt-out (not expressible through the operator CRDs), LiteLLM has a
special `object_permission.mcp_servers: ["no-mcp-servers"]` value that returns
`[]` before any union; set it by API only if the belt is worth the drift.

**Secrets.** Each key is pushed to 1Password item `litellm` (vault `home-ops`,
category *API Credential*) under `KEY_FLEET_ORCHESTRATOR`, `KEY_FLEET_DEVOPS`,
`KEY_FLEET_TRENDS`, `KEY_FLEET_CYBER`, `KEY_FLEET_META`, via the `PushSecret`
next to each `LiteLLMVirtualKey` (≤1h after reconcile). Consumers read the
in-cluster Secret `litellm-key-fleet-<profile>` (`api-key`). No key value is
ever committed: `virtualkeys/README.md` applies unchanged.

**Where the profiles pick the keys up.** The five profiles run as extra
directories under `/opt/data/profiles/<name>/` on the `hermes-devops` PVC, i.e.
their `config.yaml` is *not* in Git. They previously all carried the instance's
own key; each now has its own. The instance's `ExternalSecret`
(`ai/hermes-devops/app/externalsecret.yaml`) maps every `KEY_FLEET_*` field to
`LITELLM_API_KEY_<PROFILE>`, and its init container rewrites the `api_key:` of
each profile config from that env var at every pod start, expanding only that
one variable so other `$VAR` references in a user-edited profile are left alone.

`LITELLM_API_KEY` (the default profile, i.e. `/opt/data/config.yaml`) is the
orchestrator: it presents `KEY_FLEET_ORCHESTRATOR` and therefore the
`fleet-orchestrator` team (`radar_ro`, `github_ro`). The instance that was
already in service used to run on the long-lived `hermes-devops` key and its
`mcp-devops` team — that key stays in 1Password and in `virtualkeys/`, but
nothing binds the instance to it any more, so the default profile has no
`radar` read-write surface and no `github-merge_pull_request`: the merge
guarantee below now covers it as it covers the five fleet keys. Only the
profile directories carry a fleet key besides that one — `devops` gets
`KEY_FLEET_DEVOPS` via the `LITELLM_API_KEY_DEVOPS` alias, and an `orchestrator`
directory, if it still exists, resolves to the same key as the default profile
(harmless, same identity).
A2A follows the default profile: `A2A_PEER_TOKENS` here and `A2A_HERMES_DEVOPS`
in `ai/litellm/app/externalsecret.yaml` both present that same key.

The script uses the bare `$VAR` form everywhere: Flux expands braced references
at `postBuild` time and replaces unknown names with an empty string, which would
quietly turn the loop into a no-op (verified against `fluxcd/pkg/envsubst`; the
memini block in the same script relies on the same rule).

**Two credentials per profile, not one.** A profile config authenticates twice:
its `api_key:` for inference, and the `Authorization: Bearer …` header of its
`mcp_servers` block for every MCP call. Only the first was per profile at
first; the MCP header inherited the instance-wide `LITELLM_API_KEY`, so the
whole fleet reached the gateway as **one** identity and the team split enforced
nothing (found in production: the `trends` profile could call
`radar-apply_resource` and `github-merge_pull_request`). The init loop now
rewrites both lines from the same `LITELLM_API_KEY_<PROFILE>` variable. The
header is located *structurally* — the `Authorization:` child of
`mcp_servers.litellm.headers` — and never by its value: after one run the PVC
holds the expanded profile key, so a value-based match would stop recognising
its own state and a rotation in 1Password would never reach the MCP identity
while the `api_key:` line kept moving. Position also protects a profile that
declares a second MCP server with its own token: that header sits under another
child of `mcp_servers` and is left alone, and is reported as
`kept N Authorization line(s) outside mcp_servers.litellm`. Keys are matched
with optional quotes and trailing comments, and each step is anchored to the
direct child indentation, because these files are hand-edited on the PVC; a
`mcp_servers` or `litellm:` in an unusual form (flow mapping, anchor) is
reported rather than guessed at. Only a single-line `Bearer` value is
rewritten: a multi-line plain scalar or a block scalar keeps its token and logs
`gateway Authorization not in a single-line Bearer form` — replacing the first
line of those would silently break the token. A profile with no gateway header
at all logs `no mcp_servers.litellm.headers.Authorization line, MCP identity
unchanged`, and one where the block exists but the header does not logs
`mcp_servers.litellm found but no usable headers.Authorization line`. Either
line means the profile is still shared, not scoped.

**Team lists only bind if no server is open to all keys.** litellm builds the
allowlist as `team servers ∪ every server flagged allow_all_keys`
(`mcp_server_manager.py`, `operator_open_server_ids`), with no scope check on
the second part: a single `allow_all_keys: true` row re-opens every profile to
that server. `radar`, `github` and `grafana` — the three legacy surfaces the
pre-fleet keys still use, and the only ones a hand edit could have opened — pin
`params.allow_all_keys: false` so an edit through the UI or the API cannot flip
them back open. That pin is defence in depth on those three rows, not a
directory-wide invariant (the fleet-only servers rely on their team lists, and
nothing in Git pins them), and it cannot cover a row created outside this
directory, so after any manual server
creation `GET /mcp/servers` (or `/key/info` on a `fleet-meta` key) must still
show zero servers for a team that lists none. Only that audit catches an
out-of-band row; a pin cannot.

A missing profile config, or an env var that never reached the pod, leaves that
profile on its previous (still valid) key and the pod starts. That guard is
*not* a substitute for the field existing in 1Password: the `ExternalSecret`
declares its keys under `data[]`, which is all-or-nothing — one missing
`KEY_FLEET_*` property makes the whole sync fail (`SecretSyncedError`), freezing
the entire Secret (Discord, `GH_TOKEN`, memini…) at its last version, and on a
fresh bootstrap the Secret is never created, so the pod dies on
`CreateContainerConfigError` before any init container runs. After editing the
1Password item, check `kubectl get externalsecret hermes-devops -n ai` reports
`SecretSynced`. The pod then picks the new key up on its own: the controller
carries `reloader.stakater.com/auto: "true"`, so a Secret update rolls it
without a manual restart. Consequences worth remembering: a new
profile needs a `KEY_FLEET_*` field **and** a matching `LITELLM_API_KEY_<NAME>`
line to be wired; the profile's provider block must point at the same LiteLLM
gateway; and `A2A_HERMES_DEVOPS` in this app's `externalsecret.yaml` must keep
tracking the **default profile's** key (`KEY_FLEET_ORCHESTRATOR`), never
another fleet key — that is the identity the instance presents to its A2A peers
(`A2A_PEER_TOKENS` on the `hermes-devops` side). `devops` is special only by its
`LITELLM_API_KEY_DEVOPS` alias into the same loop.

**Negative tests (run after merge, from a machine with cluster access).** Each
block uses one key; `$MASTER_KEY` is the `LITELLM_MASTER_KEY` 1Password field.

```bash
# helpers
key() { kubectl get secret litellm-key-fleet-$1 -n ai -o jsonpath='{.data.api-key}' | base64 -d; }
mcp() { curl -s http://litellm.ai.svc.cluster.local:4000/mcp \
  -H "x-litellm-api-key: Bearer $1" -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' -d "$2"; }

# 1. trends: no cluster tools, and the relay cannot reach them either
T=$(key trends)
mcp "$T" '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"mcp_tool_search","arguments":{"query":"cluster overview kubernetes"}}}'
#   -> no radar-* result
mcp "$T" '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"mcp_tool_call","arguments":{"tool_name":"radar-get_cluster_overview","arguments":{}}}}'
#   -> 403 "User not allowed to call this tool." (`mcp_tool_call` reads
#      `arguments.tool_name`, not `arguments.name`)

# 2. orchestrator: radar_ro has no apply_resource at all
O=$(key orchestrator)
mcp "$O" '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"mcp_tool_search","arguments":{"query":"apply resource server side apply"}}}'
#   -> no radar_ro-apply_resource
mcp "$O" '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"mcp_tool_call","arguments":{"tool_name":"radar_ro-apply_resource","arguments":{}}}}'
#   -> tool not found on radar_ro (unknown tool), never a cluster write

# 3. devops: branch/PR yes, merge no
D=$(key devops)
mcp "$D" '{"jsonrpc":"2.0","id":5,"method":"tools/list","params":{}}'   # 4 tool-search virtual tools, or the caller-visible catalogue if tool search is off
mcp "$D" '{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"mcp_tool_search","arguments":{"query":"merge pull request"}}}'
#   -> no github_write-merge_pull_request

# 4. meta: zero MCP servers
M=$(key meta)
curl -s http://litellm.ai.svc.cluster.local:4000/v1/models -H "Authorization: Bearer $M" >/dev/null # model access still works
mcp "$M" '{"jsonrpc":"2.0","id":7,"method":"tools/list","params":{}}'   # -> empty / 403, no server

# 5. A2A after an identity switch (e.g. the default profile moving to the
#    orchestrator key): the instance and the broker must present the same key.
#    Wait for BOTH pods to roll before reading a 401 as a regression —
#    `A2A_PEER_TOKENS` and `A2A_HERMES_DEVOPS` live in two different
#    Kustomizations, so a reload window where one side is still on the old key
#    is expected, not broken.
O=$(key orchestrator)
curl -s -o /dev/null -w '%{http_code}\n' \
  http://litellm.ai.svc.cluster.local:4000/a2a/hermes-devops -H "Authorization: Bearer $O"
#   -> anything but 401 once both rolled
```

### Tool search default (`litellmproxy.yaml`)

`litellmSettings.default_key_generate_params.object_permission.mcp_tool_search_enabled: true`
makes every **new** key default to tool search: `tools/list` returns only the
four virtual tools (`mcp_tool_search`, `mcp_tool_call`, `agent_search`,
`skill_search`) and the LLM discovers real tools by keyword token-overlap — no
embedding model required. `/key/generate` requests that set the field
explicitly keep their value; nothing else in key generation changes.

### One-time patch for EXISTING keys

The tool-search default only reaches `/key/generate`, so the four keys that
existed before this change (`Mainclaw`, `Devclaw`, `Opencode`, `Hermes-main`) must be
patched once. It is one-time because the value is persisted on the key's
`object_permission` in the litellm database: from then on the *stored* state
wins and the generate-time default is irrelevant for those keys — they never
fall back to the un-searched full catalog again.

The team binding itself (`teamID`) does **not** need this patch: the operator
applies it via `/key/update` in place when it reconciles the changed CR.

Patch procedure (pod curl + master key; run from a machine with cluster access):

```bash
cd kubernetes/apps/ai/litellm/app
for k in mainclaw hermes-devops opencode hermes; do
  KEY=$(kubectl get secret litellm-key-$k -n ai -o jsonpath='{.data.api-key}' | base64 -d)
  kubectl run litellm-key-update-$k --rm -i --restart=Never \
    --image=curlimages/curl -n ai -- \
    curl -s -X POST http://litellm.ai.svc.cluster.local:4000/key/update \
      -H "Authorization: Bearer $MASTER_KEY" \
      -H "Content-Type: application/json" \
      -d '{"key":"'"$KEY"'","object_permission":{"mcp_tool_search_enabled":true}}'
done
```

`$MASTER_KEY` is `LITELLM_MASTER_KEY` from the 1Password `litellm` item (also
mirrored into the `litellm-secret` Secret). The `key` field takes the raw
`sk-` token, read from the per-key Secret the operator generates
(`litellm-key-<name>.data.api-key`) — no alias name-matching involved. One key
per call: `UpdateKeyRequest` (litellm v1.104.0) exposes only `key: str` /
`key_alias`, there is no `keys` array — an unknown `keys` field is dropped by
Pydantic and the validator then rejects the body with 422.

Verify:

```bash
curl -s http://litellm.oxygn.dev/key/info?key=$KEY \
  -H "Authorization: Bearer $MASTER_KEY" |
  jq .info.object_permission.mcp_tool_search_enabled   # -> true
```

Then behavior-wise: `x-litellm-api-key: Bearer <KEY>` over `/mcp-rest/tools/list`
should return exactly the four virtual tools, and `mcp_tool_search` (e.g.
`{"query":"kubernetes logs"}`) must not surface tools outside the team's server
list.

**Re-applying on drift**: tool search can be switched off again from the Admin
UI (Keys → edit → object permission) or by another admin API call. If
`/key/info` shows `mcp_tool_search_enabled: false` on one of the four keys,
re-run the patch above — it is idempotent. Keys (re)generated from Git after
this change are already covered by the generate-time default.

### Tool exclusion (todoist `get-overview`)

The `litellm-todoist-mcp` CR (alias `todoist_mcp`,
`mcp/workload-wrapped.yaml`) sets
`spec.params.disallowed_tools: [get-overview]`, a server-level blacklist that
applies to **every** caller (docs: MCP Permission Management). It reproduces the
toolhive `VirtualMCPServer` aggregation exclusion
(`kubernetes/apps/ai/toolhive/config/virtualmcpserver.yaml`). A blacklist — not
an allowlist — so tools the upstream adds stay visible without a config bump.

### `agent_search` / `skill_search` and the A2A registry

Tool search's keyword ranking needs no embedding model — for `mcp_tool_search`
(token-overlap). The gateway's two other virtual tools — `agent_search` (A2A
registry) and `skill_search` (skill registry) — rank by embeddings and need
`litellmSettings.agent_search_embedding_model` / `skill_search_embedding_model`.
Both are pinned to `qwen3-embedding-0.6b`, the same local TEI model as
`mcp_semantic_tool_filter`, so the two tools answer on every key with tool
search enabled.

`extraConfig.agents[]` registers the **orchestrators only**, all named
`<gateway>-<agent>` so an agent is identifiable across gateways:

| Agent | Gateway | Endpoint |
|---|---|---|
| `hermes-default` | Hermes | `http://hermes-app.ai.svc.cluster.local:9900` |
| `hermes-foyer` | Hermes | `http://hermes-app.ai.svc.cluster.local:9900/foyer` |
| `mainclaw-main`, `mainclaw-nova` | Mainclaw | `http://mainclaw.ai.svc.cluster.local:18789` (card advertises `/a2a/v1`) |
| `hermes-devops` | Hermes (devops instance) | `http://hermes-devops.ai.svc.cluster.local:9900` |

Hermes names its Services `hermes-app` (foyer/default) and `hermes-devops`;
the OpenClaw chart produces `mainclaw` with no `-app` suffix. A wrong host makes card discovery fail at
invocation, not at registration.

The mainclaw specialists (`family`, `coach`, `finance`, `shopping`, `media`,
`lycos`, `legal`, `elina`, `elliot`) are deliberately **not** registered.
`mainclaw-main` and `mainclaw-nova` already hold the internal agent-to-agent
ACL that lets them delegate to those specialists, so exposing each one would
multiply A2A plumbing without adding reach. Expose a specialist directly only
when a specific cross-gateway caller needs it; that is an explicit
peer/binding plus registry entry. This keeps the A2A surface stable while the
agent organisation is still moving.

Invoke an agent with `POST /a2a/<agent_name>` (JSON-RPC `message/send`) and
`x-litellm-api-key: Bearer <KEY>`. `agent_card_params.url` is the base
LiteLLM probes for the remote agent card on every invocation
(`<url>/.well-known/agent-card.json`); the card's advertised interface URL is
then used for JSON-RPC. For OpenClaw the base is the gateway origin — the card
lives at `/.well-known/agent-card.json` and advertises `/a2a/v1`. Appending
`/a2a/v1` to `url` makes card discovery 404 on each call. Hermes serves the
default card at `/` and the foyer card under `/foyer`. Registration itself is
a pure config load; a wrong or unreachable URL fails the invocation, it does
not remove the agent from `/v1/agents`. The Hermes chart names the Service
`hermes-app`, not `hermes`.

Hermes exposes two served agents from one gateway: the default profile at
`/` and the foyer profile at `/foyer` (configured under
`gateway.platforms.a2a.extra.agents`). Each OpenClaw gateway exposes only its
orchestrators; the peer token selects the route, not the card skill. Each
peer token is that agent's existing LiteLLM virtual key, reused as the shared
A2A credential: `LITELLM_API_KEY_MAINCLAW_MAIN`,
`LITELLM_API_KEY_MAINCLAW_NOVA`, `LITELLM_API_KEY_DEVCLAW_MAIN`; Hermes uses
its per-profile keys (`LITELLM_API_KEY` and `LITELLM_API_KEY_FOYER`). There is
no separate A2A token set to create or rotate.

Operational notes:

- **Token plumbing:** no new 1Password fields. The LiteLLM ExternalSecret
  maps the five existing virtual-key fields (`KEY_MAINCLAW_MAIN`,
  `KEY_MAINCLAW_NOVA`, `KEY_DEVCLAW_MAIN`,
  `LITELLM_API_KEY_HERMES_DEFAULT`, `LITELLM_API_KEY_HERMES_FOYER`) into the
  `A2A_*` env names consumed by `extraConfig.agents`. Hermes derives
  `A2A_PEER_TOKENS` from its own per-instance keys; OpenClaw inbound peers read
  the per-agent envs already injected for model traffic. OpenClaw outbound
  peers reach Hermes (`hermes`, `hermes-foyer`, `hermes-devops`) and the
  other OpenClaw orchestrator (`mainclaw-nova` from mainclaw). Each outbound entry still needs a `token` field by schema,
  but it is an inert inbound stub taken from an existing pod env; only
  `outboundToken` (the gateway-wide `LITELLM_API_KEY`) is sent to LiteLLM.
  A missing key still
  leaves the consumer in sync-error; OpenClaw keeps its previous Secret,
  Hermes falls back to binding A2A on 127.0.0.1, and LiteLLM sends an empty
  token upstream (401).
- **Availability:** registration is a config load, so the agents are listed
  in `/v1/agents` even when a gateway is down. The remote card is resolved at
  invocation time; a wrong URL or an unavailable gateway fails that call with
  an A2A discovery error. No LitellM restart is needed after the gateways
  come up — only after changing this file.
- **Gateway attribution:** the OpenClaw gateways intentionally have no
  `gateway.trustedProxies` entry for the pod CIDR. When the whole `10.42.0.0/16`
  range was trusted, LiteLLM's direct card fetch arrived without
  `X-Forwarded-For` and was rejected as an unattributable proxy with HTTP 403
  `proxy_attribution_required`. Gateway token auth still covers Envoy and
  in-cluster callers; forwarded client IPs are ignored for rate limiting. If a
  proxy is added later, trust only its source and make it overwrite
  `X-Forwarded-For`.
- **Changing the exposed set:** adding a specialist inside an existing
  gateway needs no A2A change; only the internal ACL changes. Exposing an
  agent directly means adding one peer/binding in its gateway, one
  `exposeAgents` entry, one virtual key, and one `extraConfig.agents` entry.
  Removing an agent is the reverse; leave its virtual key in place if it
  still needs per-agent spend tracking.
- **Rotation:** a 1Password rotation never reaches a running pod: Kubernetes
  does not refresh `env`/`envFrom` values. `ai/litellm-secret-sync` deletes the
  `litellm` pods one at a time at the next 15-minute tick (see
  [Secret rotation](#secret-rotation)); `hermes` and `hermes-devops` are not
  operator-owned and keep a stakater reloader annotation. Expect a transient
  401 window while the rollouts complete.
- **Permissions & discovery:** invocation and discovery read grants
  differently. With no grant at all, direct invocation (`POST /a2a/<agent>`)
  is unrestricted, but `/v1/agents` and `agent_search` return nothing —
  discovery only lists agents explicitly granted to the key or team. Once a
  key lists any agent in `object_permission.agents`, that list becomes a
  whitelist for direct invocation too. Grant through the master API
  (`POST /key/update` with
  `{"key": "<key>", "object_permission": {"agents": ["<agent_id>"]}}`);
  `<agent_id>` comes from `GET /v1/agents` with the master key, which
  bypasses the listing restriction. The update merges into the existing
  `object_permission` row (the MCP fields and `mcp_tool_search_enabled`
  stayed intact here), but re-check after any later permission change. This
  is not GitOps: `LiteLLMVirtualKey` and `LiteLLMTeam` have no
  `object_permission` field yet (nor for `agent_access_groups`), so repeat
  the grant if the key is re-created or overwritten by the operator.
  If team grants appear later, key and team lists intersect (most
  restrictive wins); `general_settings.agent_access_default_deny: true`
  flips the no-grant default to deny. The existing Opencode grant still
  points at the old `hermes` agent id; after this rename, re-grant the new
  `hermes-default` id (and any mainclaw orchestrator) if discovery through
  that key is needed.
- **UI discovery (SSRF allowlist):** the UI/API agent-card fetch goes
  through LiteLLM's SSRF guard, which blocks private ClusterIPs. The
  configured agents still load from Git and invoke, but UI discovery fails
  with a blocked `10.43.x.x` address. `user_url_allowed_hosts` is read from
  `general_settings`, not `litellm_settings` (the UI error text is
  misleading). This app allows `hermes-app.ai.svc.cluster.local:9900`,
  `hermes-devops.ai.svc.cluster.local:9900`, and
  `mainclaw.ai.svc.cluster.local:18789`; allowlisted hosts skip only the
  private-network check, while DNS resolution and rewriting to the resolved
  IP still apply. The allowlist is global across the proxy: it covers every
  `validate_url` call site (image/file URLs, client-supplied
  `api_base`/`base_url`, guardrail HTTP primitives, A2A push notifications),
  not just card discovery — keep entries `host:port` and minimal. Its
  location is also version-sensitive: the pinned 1.110.x image reads
  `general_settings`, while current upstream docs say `litellm_settings`, so
  re-check both on a major bump. Extend the list for any new internal agent.
- **Chat bridge:** `POST /v1/chat/completions` with `model: a2a/<agent>`
  returns an empty `content` against Hermes. Hermes' A2A task parts omit the
  `kind: "text"` discriminator (e.g. `{"text": "pong"}`) and LiteLLM's
  extractor ignores untyped parts. The JSON-RPC endpoint is unaffected and
  returns the text in `result.task.status.message.parts` and
  `result.task.artifacts[0].parts`; use `POST /a2a/<agent>` for delegation
  until either side fixes the serialization. The chat path can also bypass
  `object_permission.agents` scope checks (upstream issue #38996, still
  open), so treat the grant as discovery hygiene, not a security boundary.

### AuthZ probes

Verification of per-key scoping (apps-only vs devops-only lists, cross-team
search isolation, 403 on out-of-scope calls) is done post-merge by the
controller, once the teams + keys are deployed live — not from this repo's
workflows.
