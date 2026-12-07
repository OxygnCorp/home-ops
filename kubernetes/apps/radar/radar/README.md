# Radar

## OIDC / SSO — deferred

Radar has a single authentication mode for both the UI and `/mcp`. Enabling
`auth.mode: oidc` therefore also requires a browser session from the litellm
MCP client, which currently connects server-to-server without one.

Upstream follow-up for independent MCP/headless credentials:

- https://github.com/skyhook-io/radar/issues/733 — per-user API keys for MCP,
  CI and headless clients.

Revisit once that (or an equivalent MCP-specific auth mechanism) is available.
