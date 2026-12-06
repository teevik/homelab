# Secret rotation

`secrets.yaml` is the source of truth. A rotation is always: change the value
there, `just deploy`, then make the service that stores its own copy agree.
Changed values re-create their Kubernetes Secrets during the deploy
(`restartUnits` in `modules/nixos/kubernetes.nix`); pods still need a restart
to read them.

Commit and merge `secrets.yaml` right after a rotation. A later deploy from a
checkout with the old file puts the old values back into the cluster while the
databases keep the new ones.

## Who rotates what

| Secrets | How |
| --- | --- |
| Database, Grafana, Paperless, Argo CD, Kodekamp JWT, registry, webhook | Generate new values, `just deploy`, `nix develop -c scripts/rotate-credentials.sh` |
| Provider-issued (Tailscale, Cloudflare, GitHub, Hetzner, mail) | `scripts/rotate-provider-secrets.sh` in the Config repository |
| k3s token, AMP accounts, Argo CD deploy key, Nix cache keys | By hand, below |
| `amp_license_key` | Not rotatable |

Linked values must change together: `argocd_admin_password` with its bcrypt
hash and `admin.passwordMtime` in `modules/nixos/kubernetes.nix`;
`registry_ci_password` with `registry_htpasswd` and
`registry_dockerconfig_json`.

## Steps that need the old value or a staged rollout

**k3s token.** Before deploying the new value:

```sh
ssh homelab sudo k3s etcd-snapshot save --name pre-token-rotate
ssh homelab sudo k3s token rotate --token OLD --new-token NEW
just deploy
ssh homelab sudo systemctl restart k3s
```

Deploying first leaves k3s unable to start. A snapshot can only be restored
with the token that was current when it was taken, so keep the old value
reachable (it stays in Git history).

**AMP accounts.** AMP keeps passwords in its own data. Log in as `admin` with
the old password and call `Core/ChangeUserPassword` for `admin` and
`Core/ResetUserPassword` for `amp-metrics`, then deploy and restart
`amp/amp-exporter`.

**Argo CD deploy key.** Add the new public key as a read-only deploy key on
`teevik/homelab`, deploy, check the repository still connects, then delete the
old deploy key.

**Nix cache keys.** See "Credentials and network policy" in
[private-nix-cache.md](private-nix-cache.md). CI's signing and upload keys
also live in Config's GitHub secrets `NIX_CACHE_SIGNING_KEY` and
`NIX_CACHE_SSH_KEY`.

## Open: finish the 2026-12-06 cache key rotation

The old keys are still accepted so nothing broke mid-rotation. Remove them
once desktop and zenbook have applied a Config that trusts `homelab-cache-2`
and no CI run started before the rotation is still going:

1. Here: delete `cache-old.pub`, `ci-old.pub`, `upload-old.pub`, their uses in
   `modules/nixos/nix-cache.nix`, and `nix_cache_signing_key_old`.
2. In Config: delete the `homelab-cache-1` line from
   `modules/nixos/minimal/trusted-public-keys.txt`.
3. Clear ncps's cache (`/var/lib/ncps`). Its stored narinfos carry only the
   old signature, and CI's publication check rejects them once the old key is
   untrusted.
