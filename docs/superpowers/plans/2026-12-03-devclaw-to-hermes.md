# Devclaw → dedicated `hermes-devops` instance — Implementation Plan (rev. 2)

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Replace `devclaw` with a dedicated `hermes-devops` Hermes instance serving the devops Discord channel (bot puchu), then decommission devclaw. The existing `hermes` (foyer) instance is untouched.

**Architecture:** A new single-profile Hermes gateway in `ai` with its own PVC, LiteLLM key, memini namespace (`devclaw`, unchanged), reduced mise toolchain and A2A card at `http://hermes-devops.ai.svc.cluster.local:9900`. No multiplexing, therefore no memini plugin patch: the namespace comes from the process env as documented.

**Tech Stack:** Flux + app-template `5.3.0`, Hermes v0.23.5, LiteLLM operator, external-secrets/1Password, memini 0.7.42 plugin (pinned tag), mise, flate.

**Spec:** `docs/superpowers/specs/2026-12-03-devclaw-to-hermes-design.md` (rev. 2, 2026-12-07)

## Global Constraints

- Worktree `/home/opencode/projects/home-ops-devclaw-to-hermes`, branch `feat/hermes-devops-profile`. Stage only touched files.
- Hermes image pinned: `docker.io/nousresearch/hermes-agent:v0.23.5@sha256:bc79a80fc9cb97521f4380c5d5b2ad88e2469e50fc1d5027339bbb42cc206854`.
- Do **not** modify the existing `hermes` app (config, secret, values). This plan only adds `hermes-devops`.
- One process per Discord bot token: devclaw is already non-operational; confirm it is scaled to 0 before the instance gets `DISCORD_BOT_TOKEN`.
- `flate` stays `0.8.0` (hold in `.renovate/overrides.json5`).
- `/opt/data/tools/bin` contains only `mise` + nine tools; never shadow image `python3`/`node`.
- One PR per phase; squash merge; no forced Flux reconciles.
- `kubectl`/`flux` are unavailable in this workspace: cluster reads via radar MCP; pod exec/scale/1Password are `[manual]`.

---

### Task 1: Baseline

**Files:** none.

- [ ] **Step 1: Confirm branch and clean tree**

```bash
cd /home/opencode/projects/home-ops-devclaw-to-hermes
git branch --show-current && git status --short
```

- [ ] **Step 2: Baseline validation**

```bash
mise exec -- flate test ks --path ./kubernetes/apps
mise exec -- flate test hr --path ./kubernetes/apps
```

Expected: exit 0. Record the `grep -rln devclaw kubernetes .renovate` list — Task 6 must clear it.

---

### Task 2: LiteLLM key for the instance (PR A)

**Files:**
- Create: `kubernetes/apps/ai/litellm/app/virtualkeys/hermes-devops.yaml`
- Modify: `kubernetes/apps/ai/litellm/app/virtualkeys/kustomization.yaml`

**Interfaces:**
- Produces: Secret `litellm-key-hermes-devops`, 1Password `litellm/LITELLM_API_KEY_HERMES_DEVOPS`.

- [ ] **Step 1: Create the virtual key**

```yaml
---
apiVersion: litellm.home-operations.com/v1alpha1
kind: LiteLLMVirtualKey
metadata:
  name: hermes-devops
spec:
  proxyRef: litellm
  keyAlias: Hermes-devops
  # Dedicated key for the hermes-devops instance (devclaw replacement):
  # team mcp-devops gives it the same DevOps MCP server set devclaw had.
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

- [ ] **Step 2: Register in `virtualkeys/kustomization.yaml`** after `./hermes-foyer.yaml`: `  - ./hermes-devops.yaml`.

- [ ] **Step 3: Validate + PR A**

```bash
mise exec -- flate test ks --path ./kubernetes/apps/ai/litellm
git add kubernetes/apps/ai/litellm/app/virtualkeys/hermes-devops.yaml \
        kubernetes/apps/ai/litellm/app/virtualkeys/kustomization.yaml
git commit -m "feat(ai/litellm): add hermes-devops virtual key"
git push
```

- [ ] **Step 4: Post-merge** — via radar, check Secret `litellm-key-hermes-devops` in `ai` and PushSecret `hermes-devops` = `Synced`. Do not merge Task 3 before the 1Password property exists.

---

### Task 3: New `hermes-devops` app with Discord + OIDC (PR B)

**Files:**
- Create: `kubernetes/apps/ai/hermes-devops/ks.yaml`
- Create: `kubernetes/apps/ai/hermes-devops/app/kustomization.yaml`
- Create: `kubernetes/apps/ai/hermes-devops/app/ocirepository.yaml`
- Create: `kubernetes/apps/ai/hermes-devops/app/configmap.yaml`
- Create: `kubernetes/apps/ai/hermes-devops/app/externalsecret.yaml`
- Create: `kubernetes/apps/ai/hermes-devops/app/helmrelease.yaml`
- Create: `kubernetes/apps/ai/hermes-devops/app/kopiaignore.yaml`
- Create: `kubernetes/apps/ai/hermes-devops/app/mise/config.toml`
- Create: `kubernetes/apps/ai/hermes-devops/README.md`
- Modify: `kubernetes/apps/ai/kustomization.yaml`

**Interfaces:**
- Consumes: `KEY_HERMES_DEVOPS` (Task 2), 1Password `memini`, `hermes`.
- Produces: Deployment/Service `hermes-devops` (http 8642, a2a 9900), PVC `hermes-devops`, A2A card `hermes-devops` at `/`; no Discord yet.

- [ ] **Step 1: `ks.yaml`**

```yaml
---
# yaml-language-server: $schema=https://k8s-schemas.home-operations.com/kustomize.toolkit.fluxcd.io/kustomization_v1.json
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: &app hermes-devops
spec:
  commonMetadata:
    labels:
      app.kubernetes.io/name: *app
  components:
    - ../../../../components/kopiur/backup
    - ../../../../components/oidc-kanidm
  dependsOn:
    - name: kanidm
      namespace: security
    - name: litellm
    - name: memini
    - name: kopiur
      namespace: kopiur-system
    # The dashboard reads the Secret this provisions; without the ordering it
    # starts in CreateContainerConfigError on a fresh sync.
    - name: kanidm-devops-ui-oidc
  interval: 1h
  path: ./kubernetes/apps/ai/hermes-devops/app
  postBuild:
    substitute:
      APP: *app
      APP_NAMESPACE: ai
      DOMAIN: oxygn.dev
      KOPIUR_CAPACITY: 10Gi
      KOPIUR_PUID: "10000"
      OIDC_CALLBACK: /auth/callback
      OIDC_DISPLAY_NAME: Hermes Devops
      SUBDOMAIN: devops
  prune: true
  sourceRef:
    kind: GitRepository
    name: flux-system
    namespace: flux-system
  targetNamespace: ai
  timeout: 15m
  wait: false
---
# Second Kanidm OAuth2 client for the dashboard hostname: a Kanidm client is
# bound to the callback hostname, so the dashboard cannot reuse the webapp's
# client. Copy of the nested Kustomization rendered by components/oidc-kanidm.
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: kanidm-devops-ui-oidc
spec:
  commonMetadata:
    labels:
      app.kubernetes.io/name: hermes-devops-ui
  dependsOn:
    - name: kanidm
      namespace: security
  interval: 1h
  path: ./kubernetes/components/oidc-kanidm/base/kanidm
  postBuild:
    substitute:
      APP: devops-ui
      APP_NAMESPACE: ai
      SUBDOMAIN: devops-ui
      DOMAIN: oxygn.dev
      DISPLAY_NAME: Hermes Devops Dashboard
      CALLBACK: /auth/callback
      ORIGIN: "/"
      SHORT_USERNAME: "false"
      GROUP: users
      SCOPES: '["openid", "profile", "email", "groups"]'
      CLIENT_ID_KEY: client-id
      CLIENT_SECRET_KEY: client-secret
  prune: true
  retryInterval: 2m
  sourceRef:
    kind: GitRepository
    name: flux-system
    namespace: flux-system
  targetNamespace: security
  timeout: 5m
  wait: false
```

The kopiur component creates PVC `hermes-devops` (10Gi, `miroir-slow`) from a `Restore` with `onMissingSnapshot: Continue` → empty volume on first sync.

- [ ] **Step 2: `app/kustomization.yaml`**

```yaml
---
# yaml-language-server: $schema=https://json.schemastore.org/kustomization
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - ./ocirepository.yaml
  - ./helmrelease.yaml
  - ./externalsecret.yaml
  - ./configmap.yaml
  - ./kopiaignore.yaml
configMapGenerator:
  # Real mise/config.toml so Renovate's mise manager bumps the pins.
  - name: hermes-devops-mise
    files:
      - config.toml=./mise/config.toml
generatorOptions:
  disableNameSuffixHash: true
```

- [ ] **Step 3: `app/ocirepository.yaml`**

```yaml
---
apiVersion: source.toolkit.fluxcd.io/v1
kind: OCIRepository
metadata:
  name: hermes-devops
spec:
  interval: 1h
  layerSelector:
    mediaType: application/vnd.cncf.helm.chart.content.v1.tar+gzip
    operation: copy
  ref:
    tag: 5.3.0
  url: oci://ghcr.io/bjw-s-labs/helm/app-template
```

- [ ] **Step 4: `app/configmap.yaml`** — ConfigMap `hermes-devops-config`, key `config.yaml`:

```yaml
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: hermes-devops-config
data:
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
        api_key: $${LITELLM_API_KEY}
      litellm-anthropic:
        base_url: http://litellm.ai:4000/
        api_mode: anthropic_messages
        api_key: $${LITELLM_API_KEY}
    toolsets:
      - hermes-cli
    terminal:
      backend: local
      cwd: /opt/data/workspace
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
    platform_toolsets:
      cli:
        - hermes-cli
        - a2a
      discord:
        - hermes-cli
        - a2a
    # Webapp served by this gateway process (port 9120), OIDC against the
    # Kanidm client provisioned by components/oidc-kanidm. public_url is used
    # verbatim for the sign-in callback.
    webapp:
      enabled: true
      host: 0.0.0.0
      port: 9120
      public_url: https://devops.oxygn.dev
    mcp_servers:
      litellm:
        url: http://litellm.ai:4000/mcp
        headers:
          Authorization: "Bearer $${LITELLM_API_KEY}"
    a2a_agents:
      mainclaw-main:
        url: http://litellm.ai:4000/a2a/mainclaw-main
        auth: { type: bearer, token: $${LITELLM_API_KEY} }
        timeout: 600
        capabilities: [cluster, gitops, infrastructure]
      mainclaw-nova:
        url: http://litellm.ai:4000/a2a/mainclaw-nova
        auth: { type: bearer, token: $${LITELLM_API_KEY} }
        timeout: 600
        capabilities: [projects, research]
      hermes-foyer:
        url: http://litellm.ai:4000/a2a/hermes-foyer
        auth: { type: bearer, token: $${LITELLM_API_KEY} }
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
```

- [ ] **Step 5: `app/externalsecret.yaml`** (no Discord yet)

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
        LITELLM_API_KEY: "{{ .LITELLM_API_KEY }}"
        MEMINI_API_KEY: "{{ .MEMINI_API_KEY }}"
        GH_TOKEN: "{{ .GH_TOKEN }}"
        # A2A peer identity for LiteLLM: the instance's own key is the token.
        # Needed from P1b because a non-loopback A2A bind requires a token.
        A2A_PEER_TOKENS: "litellm-devops:{{ .LITELLM_API_KEY }}"
  data:
    - secretKey: LITELLM_API_KEY
      remoteRef:
        key: litellm
        property: LITELLM_API_KEY_HERMES_DEVOPS
    - secretKey: MEMINI_API_KEY
      remoteRef:
        key: memini
        property: MEMINI_API_KEY
    - secretKey: GH_TOKEN
      remoteRef:
        key: hermes
        property: GH_TOKEN
    # Discord credentials for this instance (single process -> safe in env).
    - secretKey: DISCORD_BOT_TOKEN
      remoteRef: { key: hermes, property: DISCORD_BOT_TOKEN }
    - secretKey: DISCORD_DEVOPS_CHANNEL_ID
      remoteRef: { key: hermes, property: DISCORD_DEVOPS_CHANNEL_ID }
    - secretKey: DISCORD_ALLOWED_USERS
      remoteRef: { key: hermes, property: DISCORD_MATT_USER_ID }
    - secretKey: DISCORD_ALLOWED_CHANNELS
      remoteRef: { key: hermes, property: DISCORD_DEVOPS_CHANNEL_ID }
    - secretKey: DISCORD_HOME_CHANNEL
      remoteRef: { key: hermes, property: DISCORD_DEVOPS_CHANNEL_ID }
```

- [ ] **Step 6: `app/mise/config.toml`**

```toml
# Reduced DevOps toolchain: only tools with no equivalent on the litellm
# `mcp-devops` MCP gateway (radar, flux, talos, github, grafana).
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

- [ ] **Step 7: `app/kopiaignore.yaml`**

```yaml
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: hermes-devops-kopiaignore
data:
  .kopiaignore: |
    # rendered from the ConfigMap by the init container at every start
    /config.yaml

    # toolchain + caches, reinstalled/regenerated at start
    /mise/
    /tools/
    /cache/scratch/
    /cache/images/
    /cache/audio/
    /cache/document/
    /cache/video/
    /cache/screenshot/

    # memini plugin: reinstalled from the pinned ref when .ref changes
    /plugins/memini/
```

- [ ] **Step 8: `app/helmrelease.yaml`**

```yaml
---
# yaml-language-server: $schema=https://k8s-schemas.home-operations.com/helm.toolkit.fluxcd.io/helmrelease_v2.json
apiVersion: helm.toolkit.fluxcd.io/v2
kind: HelmRelease
metadata:
  name: hermes-devops
spec:
  chartRef:
    kind: OCIRepository
    name: hermes-devops
  interval: 15m
  values:
    defaultPodOptions:
      securityContext:
        fsGroup: 10000
        fsGroupChangePolicy: OnRootMismatch
        seccompProfile: { type: RuntimeDefault }
    controllers:
      hermes-devops:
        annotations:
          reloader.stakater.com/auto: "true"
        initContainers:
          init:
            image:
              repository: docker.io/library/alpine
              tag: "3.24"
            securityContext:
              runAsUser: 0
            envFrom:
              - secretRef:
                  name: hermes-devops
            command:
              - sh
              - -c
              - |
                set -euo pipefail
                apk add --no-cache gettext >/dev/null
                cp /tmp/config.yaml /opt/data/config.yaml
                envsubst < /opt/data/config.yaml > /opt/data/config.yaml.tmp
                mv /opt/data/config.yaml.tmp /opt/data/config.yaml
                chown 10000:10000 /opt/data/config.yaml
                mkdir -p /opt/data/workspace
                chown 10000:10000 /opt/data/workspace
                cp /kopiaignore/.kopiaignore /opt/data/.kopiaignore
                chown 10000:10000 /opt/data/.kopiaignore
                chmod 0644 /opt/data/.kopiaignore
                # memini plugin, pinned to the v0.7.42 tag of the canonical
                # monorepo (public: raw.githubusercontent reachable). The .ref
                # marker keeps restarts offline; a failure keeps the previous
                # copy deliberately (single-profile process: env namespace is
                # authoritative, no cross-profile leak risk).
                MEMINI_PLUGIN_REF=v0.7.42
                PLUGIN_DIR=/opt/data/plugins/memini
                if [ "$(cat "$PLUGIN_DIR/.ref" 2>/dev/null)" != "$MEMINI_PLUGIN_REF" ]; then
                  BASE="https://raw.githubusercontent.com/eleboucher/memini/$MEMINI_PLUGIN_REF/integrations/hermes/plugin/memini"
                  if wget -qO /tmp/memini-init.py "$BASE/__init__.py" && wget -qO /tmp/memini-plugin.yaml "$BASE/plugin.yaml"; then
                    rm -rf "$PLUGIN_DIR"
                    mkdir -p "$PLUGIN_DIR"
                    mv /tmp/memini-init.py "$PLUGIN_DIR/__init__.py"
                    mv /tmp/memini-plugin.yaml "$PLUGIN_DIR/plugin.yaml"
                    printf '%s' "$MEMINI_PLUGIN_REF" > "$PLUGIN_DIR/.ref"
                    chown -R 10000:10000 "$PLUGIN_DIR"
                  else
                    echo "WARN: memini plugin fetch failed; starting with whatever is present"
                  fi
                fi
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
        containers:
          app:
            image: &image
              repository: docker.io/nousresearch/hermes-agent
              tag: v0.23.5@sha256:bc79a80fc9cb97521f4380c5d5b2ad88e2469e50fc1d5027339bbb42cc206854
            args: ["gateway", "run"]
            env:
              MEMINI_BASE_URL: http://memini.ai:8080
              # Continue on the existing devclaw namespace: no data migration,
              # and no home leg (a dedicated process has one namespace).
              MEMINI_NAMESPACE: devclaw
              HERMES_HOME: /opt/data
              HOME: /opt/data
              TZ: Europe/Paris
              A2A_HOST: 0.0.0.0
              A2A_PORT: "9900"
              A2A_AGENT_NAME: hermes-devops
              A2A_PUBLIC_URL: http://hermes-devops.ai.svc.cluster.local:9900
              A2A_TRUSTED_PEERS: litellm-devops
              # Webapp OIDC (Kanidm client `hermes-devops`, provisioned by the
              # oidc-kanidm component from ks.yaml).
              HERMES_DASHBOARD_OIDC_ISSUER: https://idm.oxygn.dev/oauth2/openid/hermes-devops
              HERMES_DASHBOARD_OIDC_CLIENT_ID:
                valueFrom:
                  secretKeyRef:
                    name: kanidm-hermes-devops-oidc
                    key: client-id
              HERMES_DASHBOARD_OIDC_CLIENT_SECRET:
                valueFrom:
                  secretKeyRef:
                    name: kanidm-hermes-devops-oidc
                    key: client-secret
              DISCORD_REQUIRE_MENTION: "true"
              DISCORD_AUTO_THREAD: "true"
              DISCORD_ALLOW_BOTS: none
              DISCORD_REPLY_TO_MODE: first
              DISCORD_FREE_RESPONSE_CHANNELS:
                valueFrom:
                  secretKeyRef:
                    name: hermes-devops
                    key: DISCORD_DEVOPS_CHANNEL_ID
              # Only mise + the nine tools: cannot shadow image python3/node.
              PATH: /opt/data/tools/bin:/opt/hermes/bin:/opt/hermes/.venv/bin:/opt/data/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
            envFrom:
              - secretRef:
                  name: hermes-devops
            resources:
              requests:
                cpu: 150m
                memory: 1Gi
              limits:
                memory: 2Gi
            ports:
              - containerPort: &port 8642
                name: http
                protocol: TCP
              - containerPort: &a2a_port 9900
                name: a2a
                protocol: TCP
              - containerPort: &webapp_port 9120
                name: webapp
                protocol: TCP
          dashboard:
            image: *image
            env:
              GATEWAY_HEALTH_URL: http://localhost:8642
              HERMES_DASHBOARD_PUBLIC_URL: https://devops-ui.oxygn.dev
              HERMES_DASHBOARD_OIDC_ISSUER: https://idm.oxygn.dev/oauth2/openid/devops-ui
              HERMES_DASHBOARD_OIDC_CLIENT_ID:
                valueFrom:
                  secretKeyRef:
                    name: kanidm-devops-ui-oidc
                    key: client-id
              HERMES_DASHBOARD_OIDC_CLIENT_SECRET:
                valueFrom:
                  secretKeyRef:
                    name: kanidm-devops-ui-oidc
                    key: client-secret
              TZ: Europe/Paris
            envFrom:
              - secretRef:
                  name: hermes-devops
            args:
              - dashboard
              - --host
              - "0.0.0.0"
            resources:
              requests:
                cpu: 150m
                memory: 512Mi
              limits:
                memory: 1Gi
            ports:
              - containerPort: &dashboard_port 9119
                name: http
                protocol: TCP
    service:
      app:
        controller: hermes-devops
        ports:
          http:
            port: *port
          a2a:
            port: *a2a_port
          webapp:
            port: *webapp_port
      dashboard:
        controller: hermes-devops
        ports:
          http:
            port: *dashboard_port
    route:
      app:
        hostnames: ["devops.oxygn.dev"]
        parentRefs:
          - name: envoy-internal
            namespace: network
        rules:
          - backendRefs:
              - identifier: app
                port: webapp
      dashboard:
        hostnames: ["devops-ui.oxygn.dev"]
        parentRefs:
          - name: envoy-internal
            namespace: network
        rules:
          - backendRefs:
              - identifier: dashboard
                port: http
    persistence:
      config:
        existingClaim: hermes-devops
        globalMounts:
          - path: /opt/data
      configmap:
        type: configMap
        name: hermes-devops-config
        defaultMode: 0755
        globalMounts:
          - path: /tmp/config.yaml
            subPath: config.yaml
      kopiaignore:
        type: configMap
        name: hermes-devops-kopiaignore
        globalMounts:
          - path: /kopiaignore
      mise:
        type: configMap
        name: hermes-devops-mise
        defaultMode: 0644
        globalMounts:
          - path: /mise-config
            readOnly: true
```

`A2A_PEER_TOKENS` comes from the Secret template above, not from this manifest: the token must not appear in Git.

- [ ] **Step 9: README** — one paragraph: dedicated devclaw replacement, single profile, memini `devclaw` namespace, toolchain, A2A, no webapp; link to the spec.

- [ ] **Step 10: Register the app** — add `  - ./hermes-devops/ks.yaml` to `kubernetes/apps/ai/kustomization.yaml` (alphabetical, after `./hermes/ks.yaml`).

- [ ] **Step 11: Validate + PR B**

```bash
mise exec -- flate test ks --path ./kubernetes/apps/ai/hermes-devops
mise exec -- flate test hr --path ./kubernetes/apps/ai/hermes-devops
git add kubernetes/apps/ai/hermes-devops kubernetes/apps/ai/kustomization.yaml
git commit -m "feat(ai/hermes-devops): dedicated devclaw replacement instance"
git push
```

- [ ] **Step 12: Post-merge checks** — `[mcp]` radar: Deployment `hermes-devops` Ready; logs show the memini plugin loaded, the A2A platform on 9900 and the Discord adapter started (no `duplicate_credential`). `[manual]`: `kubectl -n ai exec deploy/hermes-devops -c app -- sh -lc 'printenv PATH; flate version; gh --version | head -1; python3 --version; node --version; ls /opt/data/plugins/memini'`; open `https://devops.oxygn.dev` and `https://devops-ui.oxygn.dev` (Kanidm login); puchu replies in the devops channel, thread + exec approval.

---

### Task 4: Migrate devclaw content (operational, no PR)

**Files:** none in Git. Runs on the `hermes-devops` pod and its PVC.

**Interfaces:**
- Consumes: the devclaw PVC (k8s-1), the `hermes-devops` pod (k8s-0), 1Password item `hermes`.
- Produces: persona/skills/notes in `/opt/data` on the new instance, the heartbeat recreated as a Hermes cron.

Preconditions: `devclaw` Deployment stays at 0 replicas; **#6366 stays draft**; `hermes-devops` is Ready.

- [ ] **Step 1: `[manual]` Archive the old home from k8s-1**

Helper pod (read-only, pinned to the node holding the PVC):

```yaml
apiVersion: v1
kind: Pod
metadata: { name: devclaw-archive, namespace: ai }
spec:
  restartPolicy: Never
  nodeSelector: { kubernetes.io/hostname: k8s-1 }
  containers:
    - name: archive
      image: docker.io/library/busybox:1.37
      command: ["sleep", "3600"]
      volumeMounts: [{ name: data, mountPath: /data, readOnly: true }]
  volumes:
    - name: data
      persistentVolumeClaim: { claimName: devclaw }
```

```bash
kubectl -n ai exec devclaw-archive -- tar czf - -C /data \
  --exclude='.openclaw/client' \
  --exclude='.openclaw/workspace/.kube' \
  --exclude='.openclaw/workspace/.talos' \
  .openclaw > devclaw-home.tgz
```

`client/` is the OpenClaw credential store and `.kube`/`.talos` hold cluster credentials: they are not content and must not land on the new PVC.

- [ ] **Step 2: Copy it into the new instance**

```bash
POD=$(kubectl -n ai get pod -l app.kubernetes.io/name=hermes-devops -o jsonpath='{.items[0].metadata.name}')
kubectl -n ai cp devclaw-home.tgz "$POD":/tmp/devclaw-home.tgz
kubectl -n ai exec "$POD" -c app -- sh -c 'mkdir -p /opt/data/import && tar xzf /tmp/devclaw-home.tgz -C /opt/data/import --strip-components=1 && chown -R 10000:10000 /opt/data/import && rm /tmp/devclaw-home.tgz'
kubectl -n ai delete pod devclaw-archive
```

- [ ] **Step 3: Install the importer and dry-run**

```bash
kubectl -n ai exec "$POD" -c app -- hermes plugins search import      # confirm the plugin id
kubectl -n ai exec "$POD" -c app -- hermes plugins install agent-importers
kubectl -n ai exec "$POD" -c app -- hermes import-agent openclaw \
  --source /opt/data/import \
  --workspace-target /opt/data/workspace \
  --skill-conflict rename \
  --dry-run
```

- [ ] **Step 4: Review the dry-run**

Must list: `AGENTS.md` → `/opt/data/workspace`, `SOUL.md`/`MEMORY.md`/`USER.md`, the 12 skills from `workspace/skills/`, MCP servers, and `archive/cron-config.json` for the heartbeat. If no cron job is extracted, inspect the copied agent state for the job and note its schedule/prompt.

- [ ] **Step 5: Apply, without secrets**

```bash
kubectl -n ai exec "$POD" -c app -- hermes import-agent openclaw \
  --source /opt/data/import \
  --workspace-target /opt/data/workspace \
  --skill-conflict rename --yes
```

Never pass `--migrate-secrets`: credentials live in 1Password/GitOps.

- [ ] **Step 6: Recreate the heartbeat and merge the identity**

Use the schedule/prompt from `archive/cron-config.json`:

```bash
kubectl -n ai exec "$POD" -c app -- hermes cron list
kubectl -n ai exec "$POD" -c app -- hermes cron create --help   # then create with the imported cadence/prompt
```

Merge `archive/workspace/IDENTITY.md` (if present) into the instance `SOUL.md`, then run one heartbeat manually and check its output.

- [ ] **Step 7: Clean up and verify**

```bash
kubectl -n ai exec "$POD" -c app -- hermes claw cleanup
kubectl -n ai exec "$POD" -c app -- rm -rf /opt/data/import
```

Verify: SOUL/AGENTS present, `~/.hermes/skills/openclaw-imports/` has 12 skills, cron listed, no credential files on the PVC (`find /opt/data -maxdepth 3 -name 'credentials.sqlite*'` empty). Imported skills reference `kubectl`/`cilium`/`talosctl`/`kubescape`/`prometheus` (absent by design) — they stay reference-only until the refactor.

---

### Task 5: A2A switch (PR C)

**Files:**
- Modify: `kubernetes/apps/ai/litellm/app/litellmproxy.yaml`
- Modify: `kubernetes/apps/ai/litellm/app/externalsecret.yaml`
- Modify: `kubernetes/apps/ai/litellm/app/README.md`
- Modify: `kubernetes/apps/ai/mainclaw/app/resources/openclaw.json`
- Modify: `kubernetes/apps/ai/mainclaw/README.md`

- [ ] **Step 1: `litellmproxy.yaml`** — drop `devclaw.ai.svc.cluster.local:18789` from `user_url_allowed_hosts`; replace the `devclaw-main` agent with:

```yaml
      - agent_name: hermes-devops
        agent_card_params:
          name: Hermes Devops
          description: >-
            DevOps assistant (formerly devclaw/Puchu) for cluster, GitOps and
            infrastructure tasks.
          url: http://hermes-devops.ai.svc.cluster.local:9900
          protocolVersion: "1.0"
        litellm_params:
          api_key: os.environ/A2A_HERMES_DEVOPS
```

and `environment`: `A2A_DEVCLAW_MAIN` → `A2A_HERMES_DEVOPS`.

- [ ] **Step 2: `litellm/app/externalsecret.yaml`** — replace the `A2A_DEVCLAW_MAIN` mapping with `A2A_HERMES_DEVOPS: "{{ .LITELLM_API_KEY_HERMES_DEVOPS }}"`.

- [ ] **Step 3: `mainclaw/app/resources/openclaw.json`** — replace the `"devclaw"` peer with:

```json
        "hermes-devops": {
          "token": "$${OPENCLAW_GATEWAY_TOKEN}",
          "url": "http://litellm.ai:4000/a2a/hermes-devops",
          "outboundToken": "$${LITELLM_API_KEY}"
        }
```

- [ ] **Step 4: READMEs** — litellm agent list, mainclaw twin reference (`a2a:hermes-devops`).

- [ ] **Step 5: Validate + PR C**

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
git commit -m "feat(ai): A2A registry and mainclaw peer switch to hermes-devops"
git push
```

- [ ] **Step 6: Post-merge checks** — `tools.litellm.agent_search("DevOps cluster GitOps")` ranks `hermes-devops`; `[manual]` broker roundtrip `POST http://litellm.ai:4000/a2a/hermes-devops`; mainclaw → `a2a:hermes-devops`; `devclaw-main` gone from `/v1/agents`.

---

### Task 6: Decommission devclaw (PR D + manual)

**Files:** delete `kubernetes/apps/ai/devclaw/`; modify `kubernetes/apps/ai/kustomization.yaml`, `litellm/app/virtualkeys/{devclaw,devclaw-main}.yaml` + kustomization, `litellm/app/mcp/externalsecrets.yaml`, `kubernetes/tests/test-retention-init.sh`, `kubernetes/tests/test-doctor-fallback.sh`, `kubernetes/mod.just`, `lens/app/README.md`, `.renovate/*.json5`.

- [ ] **Step 1: Repoint `toolhive-github` first** — in `litellm/app/mcp/externalsecrets.yaml`, `key: devclaw` → `key: hermes`.

- [ ] **Step 2: Remove the app and keys**

```bash
git rm -r kubernetes/apps/ai/devclaw
git rm kubernetes/apps/ai/litellm/app/virtualkeys/devclaw.yaml \
       kubernetes/apps/ai/litellm/app/virtualkeys/devclaw-main.yaml
```

Remove `./devclaw/ks.yaml` from `ai/kustomization.yaml`; remove both entries from `virtualkeys/kustomization.yaml`.

- [ ] **Step 3: Clean tests/recipes/docs** — `for app in devclaw mainclaw` → `mainclaw` in both scripts and delete the devclaw-only fixtures; update the two `[doc(...)]` strings; lens README openclaw list; `.renovate` comments (per-app mise path → `kubernetes/apps/ai/hermes-devops/app/mise/config.toml`).

```bash
grep -rn devclaw kubernetes/tests kubernetes/mod.just .renovate   # must be empty
just kube test-init && just kube test-fallback
```

- [ ] **Step 4: Validate + PR D**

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
        .renovate/autoMerge.json5 .renovate/overrides.json5
git commit -m "chore(ai): decommission devclaw"
git push
```

- [ ] **Step 5: `[manual]` cleanup** — `kubectl delete pvc devclaw -n ai`; archive 1Password item `devclaw` (after toolhive uses `hermes`); optionally delete `KEY_DEVCLAW`/`KEY_DEVCLAW_MAIN` from item `litellm`; remove `/volume1/Agents/devclaw` after the retention window.

- [ ] **Step 6: Final sweep** — `grep -rn devclaw kubernetes .renovate .github` returns nothing.

---

### Task 7: Final verification

- [ ] **Step 1: Full validation + diff**

```bash
mise exec -- flate test ks --path ./kubernetes/apps
mise exec -- flate test hr --path ./kubernetes/apps
git worktree add --detach /tmp/opencode/baseline origin/main
mise exec -- flate diff ks --path ./kubernetes/apps --path-orig /tmp/opencode/baseline/kubernetes/apps
mise exec -- flate diff hr --path ./kubernetes/apps --path-orig /tmp/opencode/baseline/kubernetes/apps
git worktree remove /tmp/opencode/baseline --force
```

- [ ] **Step 2: Acceptance** — puchu answers (threads, approvals); `hermes-devops` card + broker + mainclaw; memini writes visible under `devclaw`; `flate`/`gh`/`yq` run in the workspace; `python3`/`node` unchanged; kopiur snapshot for `hermes-devops` completes; foyer instance untouched.

- [ ] **Step 3: Notes** — append actual timings/deviations to the spec and commit.

---

## Manual steps checklist

- [ ] Confirm 1Password item `hermes` fields (Task 3).
- [ ] Confirm devclaw is scaled to 0 before PR B merges.
- [ ] Pod-exec checks (PATH, toolchain, A2A config).
- [ ] Broker A2A roundtrip + mainclaw delegation.
- [ ] Delete PVC `devclaw`, archive the item, NFS cleanup after retention.
