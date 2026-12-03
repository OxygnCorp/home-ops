# Devclaw → Hermes `devops` profile Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Serve the DevOps Discord bot (puchu, devclaw channel) from a new `devops` profile on the existing Hermes gateway, with its own LiteLLM key, memory namespaces and reduced toolchain, then fully decommission devclaw.

**Architecture:** The hermes gateway is already multiplexed in practice (`multiplex_profiles: false` is rewritten to `true` by v0.23.5). We declare `true` explicitly, add a third profile directory (`profiles/devops`) with its own `config.yaml`, per-profile `.env` (puchu token, never in the shared pod env), `memini.json` (patched plugin reads it from `hermes_home`), and a reduced mise toolchain on the PVC. A2A exposure reuses the proven `platforms.a2a.extra.agents` mechanism (`/devops`), and LiteLLM registers `hermes-devops` in place of `devclaw-main`.

**Tech Stack:** Flux (HelmRelease via `app-template` chart), Hermes v0.23.5, LiteLLM operator (`LiteLLMVirtualKey`/`PushSecret`/`ExternalSecret`), external-secrets + 1Password, mise, flate.

**Spec:** `docs/superpowers/specs/2026-12-03-devclaw-to-hermes-design.md`

## Global Constraints

- Worktree: `/home/opencode/projects/home-ops-devclaw-to-hermes`, branch `feat/hermes-devops-profile`. Never edit the main checkout. Stage only files you changed (`git add <paths>`, never `-A`/`.`).
- Hermes image is pinned: `docker.io/nousresearch/hermes-agent:v0.23.5@sha256:bc79a80fc9cb97521f4380c5d5b2ad88e2469e50fc1d5027339bbb42cc206854`. Do not bump it in this work.
- One Discord bot credential per profile/gateway. `DISCORD_BOT_TOKEN` must never enter the shared `hermes` Secret or the pod's process env (the `default` profile would claim it → `duplicate_credential`). It lives only in `profiles/devops/.env`.
- `flate` stays at `0.8.0` (0.8.1 breaks CI multi-cluster discovery; hold in `.renovate/overrides.json5`).
- Toolchain path `/opt/data/tools/bin` contains only `mise` + the nine allowlisted tools — it must never shadow the image's `python3`/`node`.
- One PR per phase; squash merge; no `flux reconcile` / `just kube sync` after a merge (the webhook path is the test).
- Live `kubectl` is unavailable in this workspace: cluster reads go through the `radar` MCP tools; pod `exec`, `scale` and 1Password edits are **manual operator steps** (marked `[manual]`).
- Validation gate for every PR: `mise exec -- flate test ks --path ./kubernetes/apps` and `mise exec -- flate test hr --path ./kubernetes/apps`.

---

### Task 1: Baseline and reference inventory

**Files:** none (read-only)

**Interfaces:**
- Produces: a green `flate` baseline and the exact list of `devclaw` references Task 7 must clear.

- [ ] **Step 1: Confirm the worktree and branch**

```bash
cd /home/opencode/projects/home-ops-devclaw-to-hermes
git status --short          # only the spec commit, working tree clean
git branch --show-current   # feat/hermes-devops-profile
```

- [ ] **Step 2: Run the baseline validation**

```bash
mise exec -- flate test ks --path ./kubernetes/apps
mise exec -- flate test hr --path ./kubernetes/apps
```

Expected: both exit 0 on the untouched tree. If they fail, stop — the baseline is red and nothing below can be interpreted.

- [ ] **Step 3: Record the `devclaw` reference inventory**

```bash
grep -rln devclaw kubernetes .renovate .github docs 2>/dev/null | sort
```

Expected (write it down; Task 7 must leave only `docs/superpowers/{plans,specs}/*` historical files):

```
kubernetes/apps/ai/devclaw/** (whole dir)
kubernetes/apps/ai/kustomization.yaml
kubernetes/apps/ai/litellm/app/virtualkeys/devclaw.yaml
kubernetes/apps/ai/litellm/app/virtualkeys/devclaw-main.yaml
kubernetes/apps/ai/litellm/app/virtualkeys/kustomization.yaml
kubernetes/apps/ai/litellm/app/litellmproxy.yaml
kubernetes/apps/ai/litellm/app/externalsecret.yaml
kubernetes/apps/ai/litellm/app/mcp/externalsecrets.yaml
kubernetes/apps/ai/mainclaw/app/resources/openclaw.json
kubernetes/apps/ai/mainclaw/README.md
kubernetes/apps/ai/lens/app/README.md
kubernetes/tests/test-retention-init.sh
kubernetes/tests/test-doctor-fallback.sh
kubernetes/mod.just
.renovate/autoMerge.json5
.renovate/overrides.json5
```

---

### Task 2: Profile-scoped memini plugin (fork patch + pin bump)

**Files:**
- Modify (external repo `eleboucher/memini-hermes`, checkout of `ad5e12b3ade70e0afaa011513aa97920d2b66b46`): `__init__.py`
- Modify: `kubernetes/apps/ai/hermes/app/helmrelease.yaml` (`MEMINI_PLUGIN_REF`)

**Interfaces:**
- Produces: a plugin commit SHA whose `initialize()` honours `<hermes_home>/memini.json` (`namespace`, `home`, `url`); Task 4 pins that SHA and installs `profiles/devops/memini.json`.

- [ ] **Step 1: Clone the plugin at the pinned commit**

```bash
git clone https://github.com/eleboucher/memini-hermes /tmp/opencode/memini-hermes
cd /tmp/opencode/memini-hermes
git checkout ad5e12b3ade70e0afaa011513aa97920d2b66b46
git switch -c feat/hermes-profile-scoped-config
```

- [ ] **Step 2: Add the profile-config helper and make `_api`/`_api_result` home-aware**

After `_home()` (around line 150), add:

```python
def _load_profile_config(hermes_home: Any) -> dict:
    """Per-profile overrides from <hermes_home>/memini.json (see save_config).

    Hermes multiplexes profiles in one process: os.environ belongs to whichever
    profile started the gateway, so env-only resolution leaks one profile's
    namespace/home into every other profile. initialize() passes hermes_home,
    which is the profile's own directory -- read the file written by
    save_config() there and let it win over the process env.
    """
    if not hermes_home:
        return {}
    try:
        data = json.loads((Path(str(hermes_home)) / "memini.json").read_text())
    except (OSError, ValueError):
        return {}
    return data if isinstance(data, dict) else {}
```

In `_api`, append a parameter `home: str = ""` after `timeout`, and replace the body's resolution:

```python
    if home:
        headers["X-Memini-Home"] = home
```

(replacing `home = _home()` + `if home:`).

In `_api_result`, append `home: str = ""` after `method`, and replace its `home = _home()` / `if home:` the same way.

- [ ] **Step 3: Make `initialize()` read the profile file**

Immediately after `self._secret = _secret()`, insert:

```python
        # Profile-scoped overrides (profile file > process env > handshake).
        self._profile_cfg = _load_profile_config(kwargs.get("hermes_home"))
        if self._profile_cfg.get("url"):
            self._base = str(self._profile_cfg["url"]).rstrip("/")
        if self._profile_cfg.get("secret"):
            self._secret = str(self._profile_cfg["secret"])
        # Presence, not truthiness: `"home": ""` disables the env home leg for
        # this profile; the process env belongs to whichever profile started
        # the gateway.
        self._home = (
            str(self._profile_cfg["home"]) if "home" in self._profile_cfg else _home()
        )
```

Replace:

```python
        ns, source = _resolve_namespace(self._cwd, hs)
        self._namespace = ns or "hermes"
        self._namespace_source = source if ns else "local-default"
```

with:

```python
        ns, source = _resolve_namespace(self._cwd, hs)
        if self._profile_cfg.get("namespace"):
            ns, source = _sanitize_namespace(str(self._profile_cfg["namespace"])), "profile"
        self._namespace = ns or "hermes"
        self._namespace_source = source if ns else "local-default"
```

- [ ] **Step 4: Pass the instance home to the request helpers**

In the two provider methods that call the helpers (around lines 1057 and 1065):

```python
        return _api(self._base, path, body, self._namespace, self._secret, method, home=self._home)
```

```python
        return _api_result(self._base, path, body, self._namespace, self._secret, method, home=self._home)
```

If `self._home` is not yet an attribute in every path, initialise `self._home = ""` next to `self._base` at the top of `initialize()` before the profile-config block.

- [ ] **Step 5: Expose the home leg in the config schema**

In `get_config_schema()`, after the `namespace` entry:

```python
            {
                "key": "home",
                "description": "personal namespace merged read-only into recall",
                "required": False,
                "env_var": "MEMINI_HOME",
            },
```

- [ ] **Step 6: Sanity-check the module still parses and the helper works**

```bash
python3 -m py_compile __init__.py
python3 - <<'PY'
import importlib.util, json, tempfile, pathlib
spec = importlib.util.spec_from_file_location("memini_plugin", "__init__.py")
m = importlib.util.module_from_spec(spec)
try:
    spec.loader.exec_module(m)
except ModuleNotFoundError:
    pass  # hermes' MemoryProvider import is optional outside the gateway
d = pathlib.Path(tempfile.mkdtemp())
(d / "memini.json").write_text(json.dumps({"namespace": "hermes-devops", "home": ""}))
cfg = m._load_profile_config(str(d))
assert cfg["namespace"] == "hermes-devops" and cfg["home"] == "", cfg
assert m._load_profile_config(None) == {}
assert m._load_profile_config("/nonexistent") == {}
print("ok")
PY
```

Expected: `ok`.

- [ ] **Step 7: Commit, push, open the PR, merge**

```bash
git add __init__.py
git commit -m "feat: honour per-profile namespace/home from <hermes_home>/memini.json"
git push -u origin feat/hermes-profile-scoped-config
gh pr create --fill --base main   # or open it through the GitHub MCP if gh is unavailable
```

Merge the PR (squash), then capture the merge commit SHA:

```bash
git switch main && git pull
git log --oneline -1        # this SHA becomes MEMINI_PLUGIN_REF
```

If the fork is not writable, vendor the patched plugin instead:

```bash
mkdir -p kubernetes/apps/ai/hermes/app/plugins/memini
cp /tmp/opencode/memini-hermes/__init__.py /tmp/opencode/memini-hermes/plugin.yaml \
   kubernetes/apps/ai/hermes/app/plugins/memini/
```

Then in `app/kustomization.yaml` add `configMapGenerator` entry `name: hermes-memini-plugin`, `files: [__init__.py=./plugins/memini/__init__.py, plugin.yaml=./plugins/memini/plugin.yaml]`, mount it at `/memini-plugin`, and replace the `wget` block in the init container with `cp /memini-plugin/__init__.py /memini-plugin/plugin.yaml "$PLUGIN_DIR"/` (keep the `.ref` marker for idempotence). Per-profile memory is a P1 gate — do not ship Task 4 without one of the two paths.

---

### Task 3: Hermes `devops` LiteLLM key (PR A)

**Files:**
- Create: `kubernetes/apps/ai/litellm/app/virtualkeys/hermes-devops.yaml`
- Modify: `kubernetes/apps/ai/litellm/app/virtualkeys/kustomization.yaml`

**Interfaces:**
- Produces: Secret `litellm-key-hermes-devops` (key `api-key`), 1Password property `litellm/LITELLM_API_KEY_HERMES_DEVOPS` — Task 4 and Task 6 consume it as `KEY_HERMES_DEVOPS`.

- [ ] **Step 1: Write the virtual key + push secret**

`kubernetes/apps/ai/litellm/app/virtualkeys/hermes-devops.yaml`:

```yaml
---
apiVersion: litellm.home-operations.com/v1alpha1
kind: LiteLLMVirtualKey
metadata:
  name: hermes-devops
spec:
  proxyRef: litellm
  keyAlias: Hermes-devops
  # One key per Hermes profile. The `devops` profile (formerly devclaw/Puchu)
  # gets its own key so provider calls and MCP tool use stay attributable and
  # revocable without touching default/foyer. teamID mcp-devops = the same
  # DevOps MCP server set devclaw had.
  teamID: mcp-devops
  secretName: litellm-key-hermes-devops
  secretKey: api-key
---
# yaml-language-server: $schema=https://k8s-schemas.home-operations.com/external-secrets.io/pushsecret_v1alpha1.json
apiVersion: external-secrets.io/v1alpha1
kind: PushSecret
metadata:
  name: hermes-devops
spec:
  refreshInterval: 1h
  secretStoreRefs:
    - name: onepassword
      kind: ClusterSecretStore
  selector:
    secret:
      name: litellm-key-hermes-devops
  data:
    - match:
        secretKey: api-key
        remoteRef:
          remoteKey: litellm
          property: LITELLM_API_KEY_HERMES_DEVOPS
```

- [ ] **Step 2: Register it in the virtual keys kustomization**

In `kubernetes/apps/ai/litellm/app/virtualkeys/kustomization.yaml`, insert `  - ./hermes-devops.yaml` after `./hermes-foyer.yaml`.

- [ ] **Step 3: Validate**

```bash
mise exec -- flate test ks --path ./kubernetes/apps/ai/litellm
mise exec -- flate test hr --path ./kubernetes/apps/ai/litellm
```

Expected: exit 0.

- [ ] **Step 4: Commit and open PR A**

```bash
git add kubernetes/apps/ai/litellm/app/virtualkeys/hermes-devops.yaml \
        kubernetes/apps/ai/litellm/app/virtualkeys/kustomization.yaml
git commit -m "feat(ai/litellm): add hermes-devops virtual key"
git push -u origin feat/hermes-devops-profile
```

Open the PR titled `feat(ai/litellm): add hermes-devops virtual key`, body: "New per-profile key for the Hermes `devops` profile (devclaw replacement). Key + PushSecret only; no consumer yet." Merge when green.

- [ ] **Step 5: Confirm the key materialised (post-merge)**

Via radar: `get_resource` Secret `litellm-key-hermes-devops` in `ai` (exists, has data) and PushSecret `hermes-devops` status `Synced`. Expected: both present before Task 4 merges (Task 4's ExternalSecret reads the 1Password property this push creates).

---

### Task 4: Hermes `devops` profile without Discord (PR B)

**Files:**
- Modify: `kubernetes/apps/ai/hermes/app/configmap.yaml`
- Create: `kubernetes/apps/ai/hermes/app/devops-profile.yaml`
- Create: `kubernetes/apps/ai/hermes/app/mise/config.toml`
- Modify: `kubernetes/apps/ai/hermes/app/kustomization.yaml`
- Modify: `kubernetes/apps/ai/hermes/app/helmrelease.yaml`
- Modify: `kubernetes/apps/ai/hermes/app/externalsecret.yaml`
- Modify: `kubernetes/apps/ai/hermes/app/kopiaignore.yaml`
- Modify: `kubernetes/apps/ai/hermes/README.md`

**Interfaces:**
- Consumes: `KEY_HERMES_DEVOPS` (Task 3), `MEMINI_PLUGIN_REF` (Task 2), profile plugin contract `<hermes_home>/memini.json`.
- Produces: profile dir `/opt/data/profiles/devops` (config + memini + SOUL), `/opt/data/tools/bin/{mise,flate,kustomize,kubeconform,helm,helmfile,gh,yq,jq,rg}`, A2A card at `/devops` registered as `hermes-devops`; no Discord adapter yet (Task 5 adds the token).

- [ ] **Step 1: Flip multiplexing and register the A2A agent in the root config**

In `configmap.yaml`, replace `      multiplex_profiles: false` with:

```yaml
      # Multiplexing is the only supported mode (v0.23.x rewrites `false` to
      # `true` and prints a migration notice). Declare it: one gateway process
      # serves default, foyer and devops, each with its own config, provider
      # key, sessions and memory. Per-profile platform credentials live in
      # profiles/<name>/.env -- never in the shared pod env, or the default
      # profile would claim the same bot token.
      multiplex_profiles: true
```

and add after the `foyer` agent block (same indentation, under `agents:`):

```yaml
              devops:
                profile: devops
                path: /devops
                name: hermes-devops
                description: >-
                  DevOps assistant (formerly devclaw/Puchu) for cluster, GitOps
                  and infrastructure tasks.
```

- [ ] **Step 2: Create the devops profile ConfigMap**

`kubernetes/apps/ai/hermes/app/devops-profile.yaml`:

```yaml
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: hermes-devops-profile
data:
  # Same tuning as the root profile, minus everything gateway/webapp-scoped:
  # the host gateway owns the listener, the card registry and the webapp.
  # $${...} survives the Flux postBuild substitution and is expanded by the
  # init container at pod start.
  config.yaml: |
    model:
      default: dsv41f
      provider: litellm
    fallback_providers:
      - provider: litellm
        model: go-glm-5.3-flash
      - provider: litellm
        model: go-qwen3.8-flash
    providers:
      litellm:
        base_url: http://litellm.ai:4000/v1
        api_key: $${LITELLM_API_KEY_DEVOPS}
      litellm-anthropic:
        base_url: http://litellm.ai:4000/
        api_mode: anthropic_messages
        api_key: $${LITELLM_API_KEY_DEVOPS}
    toolsets:
      - hermes-cli
    terminal:
      backend: local
      cwd: /opt/data/workspace-devops
      timeout: 180
      persistent_shell: true
    memory:
      provider: memini
      auto_migrate: true
    compression:
      enabled: true
      threshold: 0.50
      target_ratio: 0.20
      protect_last_n: 20
    agent:
      max_turns: 90
      gateway_timeout: 1800
      restart_drain_timeout: 60
      api_max_retries: 2
      reasoning_effort: medium
    streaming:
      enabled: false
    delegation:
      roles:
        explorer:
          provider: litellm
          model: go-qwen3.8-flash
          max_concurrent_children: 4
        coder-local:
          provider: litellm
          model: go-qwen3.8-max
        agentic-local:
          provider: litellm
          model: go-qwen3.8-flash
          max_concurrent_children: 1
        implementer:
          provider: litellm
          model: go-dsv41f-max
        reviewer:
          provider: litellm-anthropic
          model: dsv41f
        local-reviewer:
          provider: litellm
          model: go-qwen3.8-flash
          max_concurrent_children: 4
        oracle:
          provider: litellm
          model: go-glm-5.3-flash
        vision-local:
          provider: litellm
          model: dsv41f
          max_concurrent_children: 1
      max_iterations: 250
    security:
      redact_secrets: true
    privacy:
      redact_pii: true
    # The `a2a` outbound toolset replaces devclaw's a2a plugin: puchu can still
    # delegate to mainclaw or foyer through the LiteLLM broker.
    platform_toolsets:
      cli:
        - hermes-cli
        - a2a
      discord:
        - hermes-cli
        - a2a
    mcp_servers:
      litellm:
        url: http://litellm.ai:4000/mcp
        headers:
          Authorization: "Bearer $${LITELLM_API_KEY_DEVOPS}"
    a2a_agents:
      mainclaw-main:
        url: http://litellm.ai:4000/a2a/mainclaw-main
        auth:
          type: bearer
          token: $${LITELLM_API_KEY_DEVOPS}
        timeout: 600
        capabilities: [cluster, gitops, infrastructure]
      mainclaw-nova:
        url: http://litellm.ai:4000/a2a/mainclaw-nova
        auth:
          type: bearer
          token: $${LITELLM_API_KEY_DEVOPS}
        timeout: 600
        capabilities: [projects, research]
      hermes-foyer:
        url: http://litellm.ai:4000/a2a/hermes-foyer
        auth:
          type: bearer
          token: $${LITELLM_API_KEY_DEVOPS}
        timeout: 300
        capabilities: [household]
    auxiliary:
      vision:
        provider: litellm
        model: dsv41f
      compression:
        provider: litellm
        model: go-qwen3.8-flash
        timeout: 180
      web_extract:
        provider: litellm
        model: go-qwen3.8-flash
        timeout: 120
      approval:
        provider: litellm
        model: go-qwen3.8-flash
        timeout: 60
      session_search:
        provider: litellm
        model: go-qwen3.8-flash
        timeout: 120
  # Read by the patched memini plugin from kwargs["hermes_home"]. Overrides
  # the process-wide MEMINI_NAMESPACE=hermes-foyer / MEMINI_HOME=hermes for
  # this profile only: writes to hermes-devops (the renamed devclaw namespace)
  # and explicitly disables the inherited household home leg.
  memini.json: |
    {
      "namespace": "hermes-devops",
      "home": ""
    }
  SOUL.md: |
    # Puchu

    You are Puchu, the DevOps assistant for this home Kubernetes cluster:
    Flux GitOps, Talos, LiteLLM/Hermes, storage and networking. Prefer the
    `litellm` MCP tools for cluster access over shelling out.
```

- [ ] **Step 3: Create the toolchain pin file**

`kubernetes/apps/ai/hermes/app/mise/config.toml`:

```toml
# Reduced DevOps toolchain for the Hermes `devops` profile (formerly devclaw).
# Only tools with no equivalent on the litellm `mcp-devops` MCP gateway
# (radar, flux, talos, github, grafana); cluster access goes through MCP.
[tools]
"github:home-operations/flate" = "0.8.0"   # HELD: 0.8.1 breaks CI discovery
"aqua:yannh/kubeconform" = "0.8.0"
"aqua:kubernetes-sigs/kustomize" = "5.6.0"
"aqua:helm/helm" = "4.3.2"
"aqua:helmfile/helmfile" = "1.8.6"
"gh" = "2.106.0"
"yq" = "4.54.3"
"jq" = "1.8.2"
"rg" = "16.0.0"
```

- [ ] **Step 4: Generate both ConfigMaps from the app kustomization**

In `kubernetes/apps/ai/hermes/app/kustomization.yaml`, add `  - ./devops-profile.yaml` to `resources`, and append:

```yaml
configMapGenerator:
  # Real mise/config.toml (not inline YAML) so Renovate's mise manager picks
  # the pins up, like it does the repo-root .mise/config.toml.
  - name: hermes-mise
    files:
      - config.toml=./mise/config.toml
generatorOptions:
  disableNameSuffixHash: true
```

- [ ] **Step 5: Extend the ExternalSecret**

In `externalsecret.yaml`, add to `template.data`:

```yaml
        LITELLM_API_KEY_DEVOPS: "{{ .KEY_HERMES_DEVOPS }}"
```

and change `A2A_PEER_TOKENS` to:

```yaml
        A2A_PEER_TOKENS: "litellm:{{ .KEY_HERMES_DEFAULT }},litellm-foyer:{{ .KEY_HERMES_FOYER }},litellm-devops:{{ .KEY_HERMES_DEVOPS }}"
```

and add to `data`:

```yaml
    - secretKey: KEY_HERMES_DEVOPS
      remoteRef:
        key: litellm
        property: LITELLM_API_KEY_HERMES_DEVOPS
```

- [ ] **Step 6: Wire the profile, the toolchain and the A2A peer into the HelmRelease**

In `helmrelease.yaml`:

a) In the `init` container's script, after the foyer block (before the kopiaignore copy), insert:

```sh
                # devops profile (devclaw replacement). config/memini/SOUL come
                # from Git and are reinstalled on every start, like the root
                # config; only .env and state persist on the PVC.
                mkdir -p /opt/data/profiles/devops /opt/data/workspace-devops
                cp /devops-profile/config.yaml /opt/data/profiles/devops/config.yaml
                envsubst '$${LITELLM_API_KEY_DEVOPS}' \
                  < /opt/data/profiles/devops/config.yaml \
                  > /opt/data/profiles/devops/config.yaml.tmp
                mv /opt/data/profiles/devops/config.yaml.tmp /opt/data/profiles/devops/config.yaml
                cp /devops-profile/memini.json /opt/data/profiles/devops/memini.json
                cp /devops-profile/SOUL.md /opt/data/profiles/devops/SOUL.md
                chown -R 10000:10000 /opt/data/profiles/devops /opt/data/workspace-devops
```

b) Change the memini pin at the existing `MEMINI_PLUGIN_REF=` line to the merge SHA from Task 2.

c) Change the app container's `A2A_TRUSTED_PEERS` to `litellm,litellm-foyer,litellm-devops`, and add below it:

```yaml
              # Toolchain dir holds only mise + the nine allowlisted tools, so
              # it cannot shadow the image's python3/node (2026-11-23 failure).
              PATH: /opt/data/tools/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
```

d) Raise the app memory limit:

```yaml
              limits:
                memory: 3Gi
```

(keep `requests: 150m/1Gi`).

e) After the existing `init:` container, add the toolchain installer:

```yaml
          install-tools:
            image:
              repository: docker.io/nousresearch/hermes-agent
              tag: v0.23.5@sha256:bc79a80fc9cb97521f4380c5d5b2ad88e2469e50fc1d5027339bbb42cc206854
            securityContext:
              runAsUser: 10000
              runAsGroup: 10000
            env:
              MISE_DATA_DIR: /opt/data/mise
              MISE_GLOBAL_CONFIG_FILE: /mise-config/config.toml
              MISE_DISABLE_TOOLS: node
              MISE_YES: "1"
            command:
              - sh
              - -c
              - |
                set -eu
                BIN=/opt/data/tools/bin
                mkdir -p "$BIN"
                if [ ! -x "$BIN/mise" ]; then
                  if command -v curl >/dev/null 2>&1; then
                    curl -fsSL https://mise.run | MISE_INSTALL_PATH="$BIN/mise" sh
                  else
                    python3 -c 'import sys,urllib.request; sys.stdout.buffer.write(urllib.request.urlopen("https://mise.run").read())' \
                      | MISE_INSTALL_PATH="$BIN/mise" sh
                  fi
                fi
                if [ ! -f "$MISE_GLOBAL_CONFIG_FILE" ]; then
                  echo "WARN: mise config missing; starting without toolchain"
                  exit 0
                fi
                "$BIN/mise" install || { echo "WARN: mise install failed; starting without toolchain"; exit 0; }
                for t in flate kustomize kubeconform helm helmfile gh yq jq rg; do
                  p=$("$BIN/mise" which "$t" 2>/dev/null | tail -n 1)
                  if [ -n "$p" ] && [ -x "$p" ]; then
                    ln -sf "$p" "$BIN/$t"
                  else
                    echo "WARN: $t not installed"
                  fi
                done
```

f) Add the three persistence entries under `persistence:`:

```yaml
    devops-profile:
      type: configMap
      name: hermes-devops-profile
      defaultMode: 0644
      globalMounts:
        - path: /devops-profile
          readOnly: true
    mise:
      type: configMap
      name: hermes-mise
      defaultMode: 0644
      globalMounts:
        - path: /mise-config
          readOnly: true
```

(`mise` at `/mise-config/config.toml` avoids a subPath mount into `/etc`.)

- [ ] **Step 7: Extend the kopia ignore list**

In `kopiaignore.yaml`, add:

```
/mise/
/tools/
/profiles/devops/.env
```

- [ ] **Step 8: Document the profile in the README**

In `kubernetes/apps/ai/hermes/README.md`, add a "Profiles" section stating: one multiplexed gateway serves `default` (root card, webapp), `foyer` (`/foyer`), `devops` (`/devops`, Discord puchu); per-profile keys (`LITELLM_API_KEY`, `_FOYER`, `_DEVOPS`); per-profile secrets live in `profiles/<name>/.env` and must never be added to the shared Secret; memory namespaces (`hermes-foyer`+`hermes`, `hermes-devops`+`devclaw`); reduced toolchain list and why (MCP coverage).

- [ ] **Step 9: Confirm the image's PATH before hardcoding it**

`[manual]` `kubectl exec -n ai deploy/hermes -c app -- printenv PATH`

Expected: `/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin`. If it differs, use the observed value after `/opt/data/tools/bin:` in Step 6c.

- [ ] **Step 10: Validate**

```bash
mise exec -- flate test ks --path ./kubernetes/apps/ai/hermes
mise exec -- flate test hr --path ./kubernetes/apps/ai/hermes
git diff --stat
```

Expected: exit 0; the ConfigMap generator adds `hermes-mise` and `hermes-devops-profile` is rendered.

- [ ] **Step 11: Commit and open PR B**

```bash
git add kubernetes/apps/ai/hermes/app/configmap.yaml \
        kubernetes/apps/ai/hermes/app/devops-profile.yaml \
        kubernetes/apps/ai/hermes/app/mise/config.toml \
        kubernetes/apps/ai/hermes/app/kustomization.yaml \
        kubernetes/apps/ai/hermes/app/helmrelease.yaml \
        kubernetes/apps/ai/hermes/app/externalsecret.yaml \
        kubernetes/apps/ai/hermes/app/kopiaignore.yaml \
        kubernetes/apps/ai/hermes/README.md
git commit -m "feat(ai/hermes): add devops profile (devclaw replacement)"
git push
```

PR body: profile shape, memory scoping, toolchain, A2A `/devops`, no Discord yet. Merge when green.

- [ ] **Step 12: Post-merge verification (`[mcp]` unless marked)**

1. `radar-get_resource` Deployment `hermes` in `ai`: Ready, new ReplicaSet.
2. `radar-get_workload_logs` (Deployment `hermes`, container `app`, since `15m`): startup lines show three profiles served and `devops` registered; no `duplicate_credential`; no traceback from the memini plugin.
3. `radar-get_workload_logs` (container `install-tools`): `mise install` completed (or the WARN path) — record which.
4. `[manual]` `kubectl exec -n ai deploy/hermes -c app -- sh -lc 'printenv PATH; python3 --version; node --version; ls -l /opt/data/tools/bin; flate version; gh --version | head -1; ls /opt/data/profiles/devops'`
   Expected: the nine symlinks + mise; image python/node versions unchanged; config/memini/SOUL present; no `.env` yet.
5. `[manual]` `kubectl exec -n ai deploy/hermes -c app -- sh -lc 'printenv PATH; df -h /opt/data; flate version; kustomize version; helm version --short'` — the profile has no repo checkout, so rendering is validated in CI; the pod check is that each tool resolves and the PVC has room for the mise store.
6. Non-regression: webapp `https://hermes.oxygn.dev` loads; `tools.litellm.agent_search("household")` still ranks `hermes-foyer` (it must answer, not just be listed).
7. Memory: ask the devops profile through A2A once Task 6 is merged; until then check the plugin logs for `initialize` with namespace `hermes-devops` (no `hermes-foyer`).

---

### Task 5: Discord cutover (PR C)

**Files:**
- Create: `kubernetes/apps/ai/hermes/app/externalsecret-devops.yaml`
- Modify: `kubernetes/apps/ai/hermes/app/kustomization.yaml`
- Modify: `kubernetes/apps/ai/hermes/app/helmrelease.yaml`
- Modify: `kubernetes/apps/ai/hermes/app/externalsecret.yaml` (GH_TOKEN on the shared Secret)
- Modify: `kubernetes/apps/ai/hermes/app/kopiaignore.yaml` (already lists `.env` from Task 4)
- Modify: `kubernetes/apps/ai/hermes/README.md` (cutover note)

**Interfaces:**
- Consumes: 1Password item `hermes-devops` (manual), profile dir from Task 4.
- Produces: `profiles/devops/.env` on the PVC, devops Discord adapter polling puchu, `GH_TOKEN` in the pod env for `gh`.

- [ ] **Step 1: `[manual]` Create the 1Password item**

Confirm the 1Password item **`hermes`** (already created by the operator) contains these fields, copied from item `devclaw`:

| Field | Value |
|---|---|
| `DISCORD_BOT_TOKEN` | puchu bot token (same as devclaw) |
| `DISCORD_GUILD_ID` | devclaw guild id |
| `DISCORD_DEVOPS_CHANNEL_ID` | the devops channel id |
| `DISCORD_MATT_USER_ID` | Matt's Discord user id |
| `GH_TOKEN` | same GitHub token devclaw used (also consumed by `toolhive-github`) |

Do not copy `OPENCLAW_GATEWAY_TOKEN` or `BRAVE_API_KEY`.

- [ ] **Step 2: Create the profile credential ExternalSecret**

`kubernetes/apps/ai/hermes/app/externalsecret-devops.yaml`:

```yaml
---
# yaml-language-server: $schema=https://k8s-schemas.home-operations.com/external-secrets.io/externalsecret_v1.json
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: hermes-devops
spec:
  refreshInterval: 1h
  secretStoreRef:
    kind: ClusterSecretStore
    name: onepassword
  target:
    name: hermes-devops
    template:
      engineVersion: v2
      data:
        # Discord credentials for the `devops` profile only. They are mounted
        # as files and written into profiles/devops/.env by the init
        # container: putting them in the shared pod env would let the default
        # profile claim the same bot token (duplicate_credential parking).
        DISCORD_BOT_TOKEN: "{{ .DISCORD_BOT_TOKEN }}"
        DISCORD_ALLOWED_USERS: "{{ .DISCORD_MATT_USER_ID }}"
        DISCORD_ALLOWED_CHANNELS: "{{ .DISCORD_DEVOPS_CHANNEL_ID }}"
        DISCORD_HOME_CHANNEL: "{{ .DISCORD_DEVOPS_CHANNEL_ID }}"
  dataFrom:
    - extract:
        key: hermes
```

Register it: add `  - ./externalsecret-devops.yaml` to `resources` in `kustomization.yaml`.

- [ ] **Step 3: Add `GH_TOKEN` to the shared Secret**

In `externalsecret.yaml`, add to `template.data`:

```yaml
        # GitHub CLI auth for the devops toolchain (gh). Not a platform
        # credential: safe in the shared env, unlike DISCORD_*.
        GH_TOKEN: "{{ .GH_TOKEN_DEVOPS }}"
```

and to `data`:

```yaml
    - secretKey: GH_TOKEN_DEVOPS
      remoteRef:
        key: hermes
        property: GH_TOKEN
```

- [ ] **Step 4: Mount the secret and write the profile `.env`**

In `helmrelease.yaml`:

a) Add to `persistence:`:

```yaml
    devops-secret:
      type: secret
      name: hermes-devops
      defaultMode: 0400
      globalMounts:
        - path: /devops-secret
          readOnly: true
```

b) In the `init` container script, right after the devops profile copy block from Task 4, insert:

```sh
                # Per-profile platform credentials. Written only when the
                # Secret is mounted, so the profile existed Discord-less in P1.
                if [ -f /devops-secret/DISCORD_BOT_TOKEN ]; then
                  {
                    printf 'DISCORD_BOT_TOKEN=%s\n' "$(cat /devops-secret/DISCORD_BOT_TOKEN)"
                    printf 'DISCORD_ALLOWED_USERS=%s\n' "$(cat /devops-secret/DISCORD_ALLOWED_USERS)"
                    printf 'DISCORD_ALLOWED_CHANNELS=%s\n' "$(cat /devops-secret/DISCORD_ALLOWED_CHANNELS)"
                    printf 'DISCORD_HOME_CHANNEL=%s\n' "$(cat /devops-secret/DISCORD_HOME_CHANNEL)"
                    printf 'DISCORD_FREE_RESPONSE_CHANNELS=%s\n' "$(cat /devops-secret/DISCORD_HOME_CHANNEL)"
                    printf 'DISCORD_REQUIRE_MENTION=true\n'
                    printf 'DISCORD_AUTO_THREAD=true\n'
                    printf 'DISCORD_ALLOW_BOTS=none\n'
                    printf 'DISCORD_REPLY_TO_MODE=first\n'
                  } > /opt/data/profiles/devops/.env
                  chown 10000:10000 /opt/data/profiles/devops/.env
                  chmod 0600 /opt/data/profiles/devops/.env
                fi
```

- [ ] **Step 5: Park devclaw before merging (`[manual]`)**

```bash
flux suspend kustomization devclaw -n ai
kubectl scale deployment devclaw -n ai --replicas=0
kubectl get pods -n ai -l app.kubernetes.io/name=devclaw   # no Running pod
```

Reason: only one process may poll the puchu token. Do not merge PR C before this.

- [ ] **Step 6: Validate and open PR C**

```bash
mise exec -- flate test ks --path ./kubernetes/apps/ai/hermes
mise exec -- flate test hr --path ./kubernetes/apps/ai/hermes
git add kubernetes/apps/ai/hermes/app/externalsecret-devops.yaml \
        kubernetes/apps/ai/hermes/app/kustomization.yaml \
        kubernetes/apps/ai/hermes/app/helmrelease.yaml \
        kubernetes/apps/ai/hermes/app/externalsecret.yaml
git commit -m "feat(ai/hermes): serve puchu from the devops profile"
git push
```

Open PR C, body includes the "devclaw parked first" ordering. **Merge only after Step 5 is done.**

- [ ] **Step 7: Post-merge verification**

1. `radar-get_workload_logs` (container `init`): `.env` written; `[manual]` `kubectl exec … ls -l /opt/data/profiles/devops/.env` → mode `-rw-------`.
2. `radar-get_workload_logs` (container `app`): Discord adapter started for `devops`; **no** `duplicate_credential`, no `parked` for devops.
3. Discord: send a message in the devops channel → puchu replies as the devops profile; check a thread is created; trigger a tool call that needs exec approval and approve it in Discord.
4. `printenv DISCORD_BOT_TOKEN` inside the app container returns nothing (the token is only in `.env`).
5. `default`/`foyer` surfaces unaffected (webapp + `/foyer` A2A).
6. `[manual]` `kubectl exec … gh auth status` → authenticated (GH_TOKEN from the shared secret).

- [ ] **Step 8: Rollback procedure (document in the PR)**

```bash
flux resume kustomization devclaw -n ai
kubectl scale deployment devclaw -n ai --replicas=1
```

Then revert PR C (or delete `/opt/data/profiles/devops/.env` and restart hermes) so the devops adapter parks. No data loss: devclaw's PVC was never removed.

---

### Task 6: A2A switch (PR D)

**Files:**
- Modify: `kubernetes/apps/ai/litellm/app/litellmproxy.yaml`
- Modify: `kubernetes/apps/ai/litellm/app/externalsecret.yaml`
- Modify: `kubernetes/apps/ai/litellm/app/README.md`
- Modify: `kubernetes/apps/ai/mainclaw/app/resources/openclaw.json`
- Modify: `kubernetes/apps/ai/mainclaw/README.md`

**Interfaces:**
- Consumes: `/devops` card (Task 4), `KEY_HERMES_DEVOPS` (Task 3).
- Produces: LiteLLM agent `hermes-devops`; mainclaw peer `hermes-devops`; `devclaw-main` removed from the registry.

- [ ] **Step 1: `litellmproxy.yaml`**

a) In `user_url_allowed_hosts`, delete `      - devclaw.ai.svc.cluster.local:18789`.

b) Replace the `devclaw-main` agent entry with:

```yaml
      - agent_name: hermes-devops
        agent_card_params:
          name: Hermes Devops
          description: >-
            DevOps assistant (formerly devclaw/Puchu) for cluster, GitOps and
            infrastructure tasks.
          url: http://hermes-app.ai.svc.cluster.local:9900/devops
          protocolVersion: "1.0"
        litellm_params:
          # Hermes trusts the profile's own LiteLLM key as its peer token.
          api_key: os.environ/A2A_HERMES_DEVOPS
```

c) In `environment:`, replace `      - A2A_DEVCLAW_MAIN` with `      - A2A_HERMES_DEVOPS`.

- [ ] **Step 2: `litellm/app/externalsecret.yaml`**

Replace the `A2A_DEVCLAW_MAIN` mapping with:

```yaml
        A2A_HERMES_DEVOPS: "{{ .LITELLM_API_KEY_HERMES_DEVOPS }}"
```

- [ ] **Step 3: `mainclaw/app/resources/openclaw.json`**

Replace the `"devclaw"` peer object with:

```json
        "hermes-devops": {
          "token": "$${OPENCLAW_GATEWAY_TOKEN}",
          "url": "http://litellm.ai:4000/a2a/hermes-devops",
          "outboundToken": "$${LITELLM_API_KEY}"
        }
```

- [ ] **Step 4: READMEs**

- `litellm/app/README.md`: agent registry lists `hermes-devops` at `:9900/devops`; remove `devclaw-main`; note the key loop no longer includes devclaw.
- `mainclaw/README.md`: line 6 drops the "DevOps twin lives in ../devclaw" sentence (point at the hermes `devops` profile); lines 114–116 use `a2a:hermes-devops` (`/a2a/hermes-devops`).

- [ ] **Step 5: Validate and open PR D**

```bash
mise exec -- flate test ks --path ./kubernetes/apps/ai/litellm
mise exec -- flate test hr --path ./kubernetes/apps/ai/litellm
mise exec -- flate test ks --path ./kubernetes/apps/ai/mainclaw
mise exec -- flate test hr --path ./kubernetes/apps/ai/mainclaw
git add kubernetes/apps/ai/litellm/app/litellmproxy.yaml \
        kubernetes/apps/ai/litellm/app/externalsecret.yaml \
        kubernetes/apps/ai/litellm/app/README.md \
        kubernetes/apps/ai/mainclaw/app/resources/openclaw.json \
        kubernetes/apps/ai/mainclaw/README.md
git commit -m "feat(ai): registry and mainclaw peer switch to hermes-devops"
git push
```

- [ ] **Step 6: Post-merge verification**

1. `tools.litellm.agent_search("DevOps cluster GitOps assistant")` → `hermes-devops` ranked (and `hermes-foyer`/`hermes-default` unaffected).
2. `[manual]` A2A roundtrip through the broker: send a trivial `message/send` to `http://litellm.ai:4000/a2a/hermes-devops` with an `mcp-devops` key (Job or `kubectl run` curl) → answer comes from the devops profile (model in Lens trace, `hermes-devops` card).
3. `devclaw-main` absent from `/v1/agents`.
4. `[manual]` From Discord, ask puchu to delegate to `a2a:hermes-foyer` → reply arrives (outbound A2A toolset works).
5. mainclaw: `[manual]` ask mainclaw to call `a2a:hermes-devops` → reply arrives.

---

### Task 7: Decommission devclaw (PR E + manual cleanup)

**Files:**
- Delete: `kubernetes/apps/ai/devclaw/` (whole directory)
- Modify: `kubernetes/apps/ai/kustomization.yaml`
- Delete: `kubernetes/apps/ai/litellm/app/virtualkeys/devclaw.yaml`, `devclaw-main.yaml`
- Modify: `kubernetes/apps/ai/litellm/app/virtualkeys/kustomization.yaml`
- Modify: `kubernetes/apps/ai/litellm/app/mcp/externalsecrets.yaml`
- Modify: `kubernetes/tests/test-retention-init.sh`, `kubernetes/tests/test-doctor-fallback.sh`, `kubernetes/mod.just`
- Modify: `kubernetes/apps/ai/lens/app/README.md`
- Modify: `.renovate/autoMerge.json5`, `.renovate/overrides.json5`
- Modify: `kubernetes/apps/ai/hermes/README.md` (decommission note)

**Interfaces:**
- Consumes: Tasks 4–6 verified (devops serves Discord and A2A; mainclaw talks to it).
- Produces: no live devclaw reference outside historical docs.

- [ ] **Step 1: Repoint the GitHub MCP token before anything is archived**

In `kubernetes/apps/ai/litellm/app/mcp/externalsecrets.yaml`, in the `toolhive-github` ExternalSecret, change `      key: devclaw` to `      key: hermes`.

(Without this, archiving the devclaw item breaks the GitHub MCP server used by every `mcp-devops` agent.)

- [ ] **Step 2: Delete the app and its keys**

```bash
git rm -r kubernetes/apps/ai/devclaw
git rm kubernetes/apps/ai/litellm/app/virtualkeys/devclaw.yaml \
       kubernetes/apps/ai/litellm/app/virtualkeys/devclaw-main.yaml
```

Remove `  - ./devclaw/ks.yaml` from `kubernetes/apps/ai/kustomization.yaml`, and `./devclaw.yaml` / `./devclaw-main.yaml` from `virtualkeys/kustomization.yaml`.

- [ ] **Step 3: Clean the tests and recipes**

In `kubernetes/tests/test-retention-init.sh` and `kubernetes/tests/test-doctor-fallback.sh`: change the app loop `for app in devclaw mainclaw; do` to `for app in mainclaw; do`, and delete the devclaw-only fixture blocks (the JSONL→sqlite import section in `test-retention-init.sh`, and every devclaw fixture referenced from the loops). In `kubernetes/mod.just`, change the two `[doc(...)]` strings to "(mainclaw)".

```bash
grep -n devclaw kubernetes/tests/*.sh kubernetes/mod.just   # must print nothing
just kube test-init
just kube test-fallback
```

Expected: both test recipes pass.

- [ ] **Step 4: Update docs and Renovate comments**

- `kubernetes/apps/ai/lens/app/README.md`: replace the openclaw agent list `devclaw`/`mainclaw` with `mainclaw` only (and the `diagnostics.otel.serviceName` sentence).
- `.renovate/autoMerge.json5` line ~79: drop the `kubernetes/apps/ai/devclaw` parenthetical (per-app mise configs now live at `kubernetes/apps/ai/hermes`).
- `.renovate/overrides.json5` lines ~43–45: the flate hold comment lists "the devclaw app mise config" → replace with `kubernetes/apps/ai/hermes/app/mise/config.toml`. Keep `allowedVersions: "<= 0.8.0"`.
- `kubernetes/apps/ai/hermes/README.md`: note devclaw was folded into the `devops` profile (date), and that the `devclaw` memini namespace is retained read-only as the profile's home leg.

- [ ] **Step 5: Validate and open PR E**

```bash
mise exec -- flate test ks --path ./kubernetes/apps
mise exec -- flate test hr --path ./kubernetes/apps
git add kubernetes/apps/ai/kustomization.yaml \
        kubernetes/apps/ai/litellm/app/virtualkeys/kustomization.yaml \
        kubernetes/apps/ai/litellm/app/mcp/externalsecrets.yaml \
        kubernetes/tests/test-retention-init.sh \
        kubernetes/tests/test-doctor-fallback.sh \
        kubernetes/mod.just \
        kubernetes/apps/ai/lens/app/README.md \
        kubernetes/apps/ai/hermes/README.md \
        .renovate/autoMerge.json5 .renovate/overrides.json5
git commit -m "chore(ai): decommission devclaw"
git push
```

- [ ] **Step 6: `[manual]` Post-merge cleanup**

```bash
# Flux pruned the Kustomization + kopiur schedules; the PVC is not managed by
# the manifests, delete it explicitly once no pod references it.
kubectl delete pvc devclaw -n ai
# 1Password: archive item `devclaw` (after toolhive-github uses `hermes`),
# and optionally delete KEY_DEVCLAW / KEY_DEVCLAW_MAIN from item `litellm`.
# NFS: the kopiur repository data lives at /volume1/Agents/devclaw — keep it
# through the retention window, then remove it by hand.
```

- [ ] **Step 7: Final reference sweep**

```bash
grep -rn devclaw kubernetes .renovate .github 2>/dev/null
```

Expected: no output. (`docs/superpowers/**` historical files and this plan/spec may still mention devclaw — that is fine and expected.)

---

### Task 8: Final verification and notes

**Files:**
- Modify: `docs/superpowers/specs/2026-12-03-devclaw-to-hermes-design.md` ("Post-implementation notes")

- [ ] **Step 1: Full validation**

```bash
mise exec -- flate test ks --path ./kubernetes/apps
mise exec -- flate test hr --path ./kubernetes/apps
git worktree add --detach /tmp/opencode/baseline origin/main
mise exec -- flate diff ks --path ./kubernetes/apps --path-orig /tmp/opencode/baseline/kubernetes/apps
mise exec -- flate diff hr --path ./kubernetes/apps --path-orig /tmp/opencode/baseline/kubernetes/apps
git worktree remove /tmp/opencode/baseline --force
```

Expected: tests exit 0; the diff contains exactly the hermes/litellm/mainclaw changes and the devclaw deletions.

- [ ] **Step 2: Cluster acceptance**

1. Discord: puchu answers, threads, exec approval.
2. A2A: `hermes-devops` card + broker call + mainclaw peer.
3. Memory: a fact stored by puchu appears under `hermes-devops` (the renamed namespace); a pre-migration devclaw memory is recalled; no `hermes` household memory leaks into devops recall.
4. Toolchain: `flate`, `gh`, `yq`, `rg` run in the profile workspace; `python3`/`node` unchanged.
5. kopiur: the next `hermes` Snapshot completes and excludes `/mise/`, `/tools/`, `profiles/devops/.env`.
6. No `duplicate_credential` and no puchu adapter outside `devops`.

- [ ] **Step 3: Record the post-implementation notes and commit**

Append to the spec: actual phase timings, deviations (e.g. memini fork vs vendored), the app memory limit after observation, and any follow-ups (e.g. dropping the unused PVC headroom). Then:

```bash
git add docs/superpowers/specs/2026-12-03-devclaw-to-hermes-design.md
git commit -m "docs(specs): devclaw to hermes post-implementation notes"
```

---

## Manual steps checklist (for the operator)

- [ ] Confirm 1Password item `hermes` fields (Task 5; item created).
- [ ] Park devclaw (suspend + scale 0) before PR C merges.
- [ ] Pod `exec` validations (PATH, toolchain, `.env` mode, `gh auth`).
- [ ] A2A roundtrip through `http://litellm.ai:4000/a2a/hermes-devops`.
- [ ] Delete PVC `devclaw` after PR E; archive item `devclaw`; NFS cleanup after retention.
