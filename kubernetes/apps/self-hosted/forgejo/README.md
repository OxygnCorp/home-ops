# Forgejo

OIDC is configured as a Forgejo authentication source in the Forgejo database,
not in `app.ini` or Git. The `oidc-kanidm/in-app` component creates the Kanidm
client and the Secret `kanidm-forgejo-oidc`; the source itself must be added
once with the admin CLI.

The Kanidm client has PKCE disabled because Forgejo/Gitea's OIDC client does
not send a `code_challenge`, while Kanidm enforces PKCE by default. The client
remains confidential (`public: false`).

The Kanidm client is restricted to the `admins` group and uses:

- issuer / discovery: `https://idm.oxygn.dev/oauth2/openid/forgejo`
- callback: `https://git.oxygn.dev/user/oauth2/kanidm/callback`
- groups claim: `groups`
- admin group: `admins@idm.oxygn.dev`

After the Secret exists, run:

```bash
CLIENT_ID="$(kubectl -n self-hosted get secret kanidm-forgejo-oidc -o jsonpath='{.data.client-id}' | base64 -d)"
CLIENT_SECRET="$(kubectl -n self-hosted get secret kanidm-forgejo-oidc -o jsonpath='{.data.client-secret}' | base64 -d)"

kubectl -n self-hosted exec deploy/forgejo -- forgejo admin auth add-oauth \
  --name kanidm \
  --provider openidConnect \
  --key "$CLIENT_ID" \
  --secret "$CLIENT_SECRET" \
  --auto-discover-url https://idm.oxygn.dev/oauth2/openid/forgejo/.well-known/openid-configuration \
  --scopes openid \
  --scopes profile \
  --scopes email \
  --scopes groups \
  --group-claim-name groups \
  --admin-group admins@idm.oxygn.dev
```

Verify with `forgejo admin auth list`. The source name `kanidm` is part of the
callback path, so do not rename it without updating the component callback.

Forgejo stores the client secret in its database. If the Secret
`kanidm-forgejo-oidc` is rotated or the Kanidm database is restored, re-run the
`update-oauth` command (or remove and re-add the source) so Forgejo gets the
new secret; otherwise OIDC login fails until it is refreshed.
