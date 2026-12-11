# TLS 1.3 floor + ECDSA P-384 — migration note

Status: **changeset drafted, nothing applied.** Branch `tls/tls13-p384`, one commit per
phase. Every phase is independently revertible with `git revert <sha>`.
Owner: devops. Written 2026-12-11 against `OxygnCorp/home-ops` @ `e88e6e6`.

## 1. What terminates TLS in this cluster

| Terminator | Where | Protocol before | Protocol after | Key before | Key after |
| --- | --- | --- | --- | --- | --- |
| Envoy Gateway `envoy-external` (10.10.98.250:443) | GitOps | TLS 1.2 + 1.3 | **TLS 1.3 only** | RSA 2048 (LE wildcard) | **ECDSA P-384** |
| Envoy Gateway `envoy-internal` (10.10.98.251:443) | GitOps | TLS 1.2 + 1.3 | **TLS 1.3 only** | RSA 2048 (LE wildcard) | **ECDSA P-384** |
| Kanidm `idm.oxygn.dev` :8443 / LDAPS :3636 | GitOps (cert only) | TLS 1.2 + 1.3 | TLS 1.2 + 1.3 (no lever) | ECDSA P-256 | **ECDSA P-384** |
| CNPG Postgres :5432 (6 clusters) | operator-injected, **not in Git** | TLS 1.3 only | unchanged | ECDSA P-256 | unchanged |
| barman-cloud :9090 | chart-generated cert | TLS 1.3 only | unchanged | RSA 2048 (self-signed) | unchanged |
| hubble-peer :443 | Cilium CA | TLS 1.3 only | unchanged | — | unchanged |
| Talos apiserver :6443, kubelet :10250, etcd, apid :50000 | Talos machine config | out of scope | out of scope | — | — |
| 15 admission webhooks | operator CAs | out of scope | out of scope | — | — |
| Cloudflare edge (`*.oxygn.dev`) | Cloudflare | provider-managed | provider-managed | — | — |

Two facts drive the whole change:

1. **Public hostnames stop at Cloudflare.** `cloudflared` is the only downstream client of
   `envoy-external`; it connects to `https://envoy-external:443` with
   `originServerName: external.oxygn.dev`. Hardening that listener only hardens the
   Cloudflare → origin hop. The real blast radius (23 named LAN hostnames) is
   `envoy-internal`.
2. **No internal root CA signs these certs.** Let's Encrypt production (DNS-01 via
   Cloudflare) is the only issuer; it signs ECDSA P-256/P-384 subscriber keys from its
   P-384 ECDSA intermediate. Nothing to re-key on the signing side, and the ACME account
   key (RSA 2048) is independent of the certificate key. The per-cluster CNPG CAs stay
   ECDSA P-256 and are not in this changeset.

## 2. The changeset

| Commit | Files | What |
| --- | --- | --- |
| 1 | `kubernetes/apps/network/certificates/export/certificate.yaml` | `privateKey: {algorithm: ECDSA, size: 384, rotationPolicy: Always}` on `oxygn-dev` (was implicit RSA 2048, `rotationPolicy` default `Never`) |
| 2 | `kubernetes/apps/network/envoy-gateway/app/envoy.yaml` | Split the single `ClientTrafficPolicy/envoy` (`targetSelectors: kind: Gateway`) into `envoy-external` + `envoy-internal`, each `targetRefs`-pinned to its Gateway; add `tls.ecdhCurves: [X25519MLKEM768, X25519, P-256]`. `minVersion` unchanged (1.2) |
| 3 | `kubernetes/apps/network/envoy-gateway/app/envoy.yaml` | `envoy-external`: `minVersion` 1.2 → **1.3** |
| 4 | `kubernetes/apps/network/envoy-gateway/app/envoy.yaml` | `envoy-internal`: `minVersion` 1.2 → **1.3** |
| 5 | `kubernetes/apps/security/kanidm/app/certificate.yaml` | `idm-oxygn-dev`: ECDSA 256 → **384** (`rotationPolicy: Always` kept) |
| 6 | `docs/tls-1.3-p384-migration.md` | This note |

Why the split (commit 2) is not cosmetic: Envoy Gateway attaches at most one
ClientTrafficPolicy per target and resolves overlaps by target specificity
(`sectionName` over Gateway-wide) and then by **oldest creation time**.
`targetRefs` carries no precedence over `targetSelectors`, so a second Gateway-wide
policy would silently lose to the existing one. Two non-overlapping policies, each
naming its Gateway, are the only way to get a per-listener floor — and therefore the
only way to canary this change.

`ecdhCurves` is a pin, not a new capability: Envoy 1.40 (the proxy shipped by
`gateway-helm` 1.10.1) already prefers `X25519MLKEM768`, a hybrid of ML-KEM-768 and
X25519. Clients without ML-KEM fall back to X25519/P-256 through normal group
negotiation, so the pin cannot refuse a handshake that succeeds today. The risk it does
carry: an unknown curve name makes Envoy **reject the listener**, which would take every
hostname behind that Gateway down. That is why commit 2 is separate: it changes nothing
observable when it is correct, and it is the first thing to revert if a listener does not
program.

## 3. Order of application (and why)

Apply in commit order. **PKI first, then the edge floor, then Kanidm.**

1. **Certificate first (commit 1).** Key-type changes are invisible to clients that can
   complete a handshake, but they consume the only irreversible resource in this plan:
   Let's Encrypt allows 5 duplicate certificates per exact identifier set per 7 days
   (refill 1/34 h, no exemption). Spend that budget once, up front, before any
   client-admission change. Validate the sequence against `letsencrypt-staging` first —
   two RSA↔P-384 round trips inside a week would freeze the wildcard certificate for
   the rest of it.
   Note the export path: `Certificate/oxygn-dev` → `Secret/oxygn-dev-tls` →
   `PushSecret/oxygn-dev-tls` → 1Password → `ExternalSecret` (`refreshPolicy:
   CreatedOnce`, `creationPolicy: Orphan`, label `controller.cert-manager.io/fao`) →
   adopted back by cert-manager. Issuance is done when `tls.crt` in the Secret carries
   `ecdsa-with-SHA384` / `NIST CURVE: P-384`;
   the push to 1Password settling afterwards is not on the handshake path.
2. **Split + hybrid pin (commit 2).** Behaviour-neutral. It must be visible and Accepted
   before any floor moves, otherwise a listener programming failure and a floor failure
   would be indistinguishable.
   Precondition: the running proxy is Envoy ≥ 1.39.1 (chart 1.10.1 → Envoy 1.40.x).
   `ecdhCurves` with an unknown group name is rejected at listener build time, so assert
   the proxy image (`distroless-v1.40.*`) before merging. On Envoy 1.39.5 the names are
   valid but the hybrid is not the default — the pin then *enables* it, which is the
   intended behaviour anyway.
3. **`envoy-external` floor (commit 3).** The canary listener: one client,
   `cloudflared` (Go ≥ 1.24 ⇒ TLS 1.3). Any public-facing regression here means the
   tunnel, which fails loudly and immediately, not silently for a user.
4. **`envoy-internal` floor (commit 4).** 23 LAN hostnames, the real target. This is the
   only step with a known-incompatible client (see §4). Do it in a maintenance window
   with a human available to hit a LAN-only hostname from a browser, a phone and the
   Home Assistant app.
5. **Kanidm P-384 (commit 5).** Last, and alone. It is independent of the Envoy floor,
   but it is the loudest failure mode: `idm.oxygn.dev` is the SSO front for 12
   in-cluster OIDC clients plus human logins. The workload carries
   `reloader.stakater.com/auto: "true"`, so the re-issued Secret rolls the pod
   automatically — that rollout is the SSO blip to expect (~1 pod, `Recreate`), not a
   manual step.

Do **not** merge all six commits and then debug: commits 3 and 4 are the only ones that
change client admission, and each must be verified before the next lands.

## 4. Exceptions left below TLS 1.3

| Terminator | Exception | Reason | Review |
| --- | --- | --- | --- |
| Kanidm :8443 and :3636 | stays **TLS 1.2 + 1.3** | Kanidm's rustls server has no TLS-version knob in the chart or the manifest (`certificate.yaml` + `helmrelease.yaml`); changing it needs an upstream feature. Compensating control: every OIDC flow in the cluster terminates at Envoy (1.3) and reaches Kanidm over the `BackendTLSPolicy` hop, so the 1.2 acceptance is only reachable by a LAN client connecting to `idm.oxygn.dev:8443`/`:3636` directly. | 2027-03-31 |
| Wall tablet, Home Assistant companion app on Android < 10 | client-level, **not** a listener exception | TLS 1.3 needs Android 10+; the app still supports Android 6+. TLS version is per listener, not per hostname, so exempting the device would mean putting a whole Gateway back at 1.2 (37 internal routes). Mitigation: point the tablet at the public hostname (Cloudflare terminates TLS at the edge and still accepts 1.2, so the device never reaches an Envoy listener), or replace the device. `hass.oxygn.dev` is already public; `hass-code.oxygn.dev` is internal-only. | 2027-03-31 |
| CNPG Postgres :5432, barman-cloud :9090, hubble-peer :443 | already **TLS 1.3 only** | Operator/chart-managed, not declared in Git. No change needed; recorded here so the audit is complete. Gap: the CNPG `ssl_min_protocol_version`/`ssl_max_protocol_version` are injected by the operator, not visible in this repo. | — |
| Talos apiserver, kubelet, etcd, apid; admission webhooks; Cloudflare edge | out of scope | Machine-level or provider-level terminators, not GitOps-managed. | — |

No manifest in this repository declares `minVersion: "1.2"` after commit 4.

## 5. Impact on reconnections

- **Envoy floor + curves**: Envoy Gateway pushes the new listener TLS context over xDS;
  the proxy does not restart. Established connections finish on the old context, new
  connections negotiate 1.3. No retry storm, no dropped in-flight request. Clients that
  cannot speak 1.3 fail at their *next* handshake, not mid-stream.
- **Wildcard re-issuance**: `Secret/oxygn-dev-tls` is updated in place; Envoy hot-reloads
  certs from the secret (no listener drop). Old and new cert are both LE-valid, so
  clients never see an untrusted chain.
- **Kanidm P-384**: the reloader rolls the kanidm pod. OIDC sessions survive (tokens are
  in cookies/DB, not in the pod), but in-flight authorization code exchanges during the
  restart can fail; expect at most one retry. That is why it is the last step.
- **Rollback cost**: commits 2–4 revert instantly (xDS push, no restart). Commits 1 and 5
  cost one LE issuance each on revert — the reason for the staging run and for not
  bouncing the key type twice in a week.

## 6. Verification (read-only, run after each phase)

```bash
# 1. served certificate is P-384 (edge, then internal route)
openssl s_client -connect hass-code.oxygn.dev:443 -servername hass-code.oxygn.dev </dev/null 2>/dev/null \
  | openssl x509 -noout -text | grep -E 'Public-Key|NIST CURVE|Signature Algorithm'

# 2. TLS 1.2 is refused, TLS 1.3 accepted (expect 000 then 200)
curl -sS -o /dev/null -w '%{http_code}\n' --tls-max 1.2 https://hass-code.oxygn.dev
curl -sS -o /dev/null -w '%{http_code}\n' --tls-max 1.3 https://hass-code.oxygn.dev

# 3. hybrid key exchange is negotiated
openssl s_client -connect 10.10.98.251:443 -servername hass-code.oxygn.dev \
  -groups X25519MLKEM768 </dev/null 2>/dev/null | grep 'Negotiated TLS1.3 group'
# expect: Negotiated TLS1.3 group: X25519MLKEM768 ; classical fallback still works:
openssl s_client -connect 10.10.98.251:443 -servername hass-code.oxygn.dev \
  -groups X25519 </dev/null 2>/dev/null | grep 'Peer Temp Key'

# 4. policy attachment (both must be Accepted=True, no Overridden)
kubectl get clienttrafficpolicy -n network \
  -o jsonpath='{range .items[*]}{.metadata.name}: {.status.conditions[?(@.type=="Accepted")].status} {.status.conditions[?(@.type=="Accepted")].message}{"\n"}{end}'

# 5. listener counters already scraped by PodMonitor/envoy-proxy
#    ssl.versions.TLSv1_2 must stop moving after the floor; ssl.curves.X25519MLKEM768 must grow
#    (the proxy pod is replicas: 1 / strategy Recreate, so counters reset on every
#    proxy rollout - read them over a window with no restart, or add %DOWNSTREAM_TLS_VERSION%
#    to the access log if a longer baseline is needed)

# 6. CERTIFICATE observations on the Secret itself (works without any external client)
kubectl get secret oxygn-dev-tls -n network -o jsonpath='{.data.tls\.crt}' | base64 -d \
  | openssl x509 -noout -text | grep -E 'Public-Key|Signature Algorithm'
```

## 7. Open items (not in this changeset)

- **postgres TLS settings are not in Git**: the CNPG operator injects
  `ssl_min_protocol_version=TLSv1.3`; nothing in this repo declares it, so it can drift
  on an operator upgrade without a diff. Worth pinning in the `postgres` component.
- **`http3: {}` is enabled in the policy but `alpnProtocols` has no `h3`** and no
  `Alt-Svc` is served, so QUIC is advertised in config and unreachable in practice.
  Either add `h3` to ALPN or drop the field.
- **cloudflared is not post-quantum**: `TUNNEL_POST_QUANTUM` is commented out in the
  tunnel config; the origin hop can negotiate X25519MLKEM768, the client hop cannot.
- **measure before trusting**: the proxy counter window is short (single Recreate pod),
  so "no TLS 1.2 client on this listener" is asserted from the client inventory, not
  from a long Prometheus baseline.
