# Cluster operations

How to work on the riko cluster: the GitOps flow, how to make and verify a
change, and the conventions that must not break.

## The flow

FluxCD reconciles `main` of this repo. There is no imperative path: every
change is a commit, pushed, then applied by Flux.

- `GitRepository flux-system` tracks `branch: main`, polls every 1m.
- Root `Kustomization flux-system` applies `./clusters/riko` (core + apps)
  every 10m, `prune: true`.
- App Kustomizations (`clusters/riko/apps/*.yaml`) each point at `./apps/<name>`.

Flux applies the tip of `main`, not individual commits. Pushing several
commits at once means Flux sees one snapshot, and intermediate states never
happen. To realize a sequence (e.g. per-cluster upgrades), push and reconcile
one commit at a time.

### Making a change

```bash
# edit, then commit (jj)
jj commit -m "area: change"

# advance main and push
jj bookmark set main -r <change-id>
jj git push -b main

# apply immediately instead of waiting for the poll
flux reconcile kustomization <name> --with-source
```

Then verify:

```bash
kubectl get kustomizations -A                 # all True?
kubectl get pods -A | grep -v Running         # nothing stuck?
```

### Adding an app

1. `apps/<name>/` with manifests + `kustomization.yaml`.
2. `clusters/riko/apps/<name>.yaml`: a Flux Kustomization, `path: ./apps/<name>`.
3. Add it to `clusters/riko/apps/kustomization.yaml`.
4. Push.

### Rebuilding the albedo image

Albedo runs a prebuilt `aarch64` image built by Nix. `flake.nix` pins the fork revision in `albedo.url`, and `.github/workflows/albedo-image.yaml` builds `.#packages.aarch64-linux.albedo-image` on an arm runner and pushes it to `ghcr.io/karitham/albedo`. Flux image automation reads the `main-<timestamp>-<sha>` tags, updates the tag in `apps/albedo/kustomization.yaml`, and rolls the deployment.

To move to a new upstream revision, mirror the tip of `okami.mom/albedo`'s `feat/hosted-pairing` onto the fork's `main` with `git push --force-with-lease origin <rev>:refs/heads/main`, then run `nix flake update albedo` here, set `newTag` in `apps/albedo/kustomization.yaml` to `main-<rev7>`, and commit. The fork's `main` is a mirror: no merge commits, and nothing of our own on it. Pointing `albedo.url` at that branch directly would be shorter, but a force-push on her side would strand the locked rev and no machine without it cached could evaluate the flake. The workflow runs on the `flake.lock` change, and also pushes `main-<fork-revision>`, which the deployment uses as the first-rollout alias until a timestamped tag exists. The GHCR package must be public, because Flux and the kubelet read it without a pull secret.

A browser on another device reaches the daemon at `https://albedo.<tailnet>.ts.net`: the gateway listens on loopback, `--tailnet-https` points `tailscale serve` at it, and it gets a certificate for the pod's MagicDNS name. Sign-in is off (`--no-auth`) because the gateway refuses any client outside the tailnet range, so the tailnet is the boundary — the same one `kubectl` over the tailnet already has. If that is too wide, scope it in the tailnet ACL rather than with a shared key: allow only your own devices to reach the `albedo` node on 443. Removing a device from the tailnet is then the revocation. The image also carries upstream's pairing, which reaches the daemon over an iroh relay; it stays off until `albedo pair` makes an invitation, and nothing here uses it, because a browser can only reach a relay and never a direct path.

```
kubectl -n albedo exec -it deploy/albedo -- albedo pair --name phone
```

`albedo pair list` and `albedo pair revoke <id>` manage pairings, and `albedo pair config --url https://albedo.aly.town` makes that site the default for later invitations; the built-in default, `https://app.albedo.sh`, does not resolve today. Pairings and the companion's key live in `$HOME/.albedo` on the home volume, so a restart or a reschedule keeps them. `ALBEDO_IROH_RELAY` picks the relay, and the deployment names n0's European one instead of the US default. The gateway no longer serves the tailnet: it binds loopback with sign-in on, keeps the daemon running and answers a port-forward. The tailscale sidecar stays only so the pod keeps tailnet egress for anything the agents reach there. The image does not include Nix, so sessions cannot run `nix build` or `nix develop`.

#### Configuration inside the image

The MCP servers and the agent skills come from the `dotfiles` flake input, not from this repository: `dotfiles.packages.<system>.albedo-config` is the `/etc/albedo` tree (`extensions.json`, `skills/`), and `dotfiles.packages.<system>.albedo-seed` is the script that installs it. Both are in the image's `contents`. Editing the servers or a skill therefore means editing `modules/agents` in the dotfiles, pushing it, and running `nix flake lock --update-input dotfiles` here; the workflow rebuilds on the lock change. A fork revision bump alone does not pick one up.

The home volume is mounted at `/root`, which hides the image's `/root`, so the `config` init container runs `albedo-seed` on every pod start. It merges the flake's servers into `$HOME/.albedo/extensions.json` (nix wins per field, servers deleted in the flake are dropped, everything albedo wrote itself survives), links each skill into `$HOME/.agents/skills`, and writes `exa.apiKey` into `$HOME/.albedo/creds.json` when `EXA_API_KEY` is in the secret. Running it by hand in a container shows the same merge with `--dry-run`.

Two secrets in `albedo-providers` are optional: `EXA_API_KEY` (copied into `creds.json` by the init container) and `GITHUB_TOKEN` (the github MCP server's bearer token). Without them Exa has no key and the github server fails to connect; every other server and feature works.

### Adding a core component

Core lives under `clusters/riko/core/` and is applied by the root sync, so
it is listed in `clusters/riko/core/kustomization.yaml`. Components that are
their own Helm release follow the `cert-manager` shape (inline
HelmRepository + HelmRelease). Components that need a health gate (a CRD
other Kustomizations depend on) follow the `cnpg` / `barman-plugin` shape: a
nested Flux Kustomization with `wait: true`.

## Conventions

- Secrets are SOPS+age. Rules in `.sops.yaml`; Flux decrypts with the
  `sops-age` Secret in `flux-system`. Only credential values belong in a
  Secret. Do not encrypt non-secrets; an R2 endpoint host is plaintext.
- `${TSNET}` substitution is scoped, not global. The root patch applies it
  only to the ingress apps, because a blanket `postBuild.substitute` runs
  envsubst over every Kustomization and breaks on upstream `${...}` text. If
  a new app needs `${TSNET}`, add its name to the regex in
  `clusters/riko/kustomization.yaml`.
- Retention is owned in one place. Backup retention lives in the `ObjectStore`
  CR only. Do not add an R2 lifecycle rule; two retainers fight and the
  shorter one silently wins.
- `imageName` is explicit on every CNPG `Cluster`. Do not rely on the operator
  default, which changes between CNPG versions.
- Private images pull through a sops-encrypted `dockerconfigjson`. GHCR packages
  owned by the account default to private; give the namespace an `imagePullSecrets`
  entry and a `secretRef` on its `ImageRepository`, and write the secret with
  `scripts/ghcr-pull-secret.sh` from a token that has `read:packages`. Do not park
  a token in a plaintext manifest.
- Versions are pinned. Helm charts and operator releases are pinned; `*` is
  reserved for the few apps with Flux image automation.

## Cluster facts

- Single node `k1`, k3s on Ubuntu 26.04 (Oracle ARM64), SQLite datastore.
- k3s upgrades: official `get.k3s.io` installer with `INSTALL_K3S_VERSION`
  pinned; back up `state.db` + `server/token` first.
- OS release upgrades: LTS to LTS, one hop per session, cluster verified
  between hops. See [os-upgrades.md](os-upgrades.md).
- Postgres: CNPG, all clusters on PostgreSQL 18. See
  [backup-topology.md](backup-topology.md) and
  [postgres-upgrades.md](postgres-upgrades.md).

## Version management

- Flux upgrades across a minor require `flux migrate`. Flux 2.9 removed the
  `image/v1beta2` and `notification/v1beta2` CRDs; the CRD update is rejected
  until stale `status.storedVersions` are cleared. Migrate the manifests
  (`flux migrate -f .`) and the cluster (`flux migrate`) before bumping the
  toolkit. Because Flux is self-managing, a rejected CRD wedges the controller
  reconciling its own manifests.
- Dry-run against the live cluster before a self-managing bump.
  `kubectl apply --dry-run=server` on the changed manifests catches CRD
  validation that reading release notes does not.
- `imageName` and `serverName` move together on a PG major upgrade (see
  [postgres-upgrades.md](postgres-upgrades.md)).

## Gateway

Public traffic enters through one `Gateway` named `public` in the `gateway`
namespace. It owns nothing but the entrypoint: an HTTP listener and the
`allowedListeners` list of namespaces that may attach to it. Everything per host
lives with the host.

Adding a public host is three files in the app: an `ListenerSet` naming its
hostname, its `certificateRefs` Secret, and the `public` Gateway as parent; an
`HTTPRoute` whose parent is that ListenerSet; and one `components:` line in the
app's `kustomization.yaml` that stamps the issuer and key policy onto it.
cert-manager's ListenerSet shim turns each listener into a Certificate **in the
app's own namespace**, so TLS never leaves the app.

Things that will bite:

- **Listener ports are Traefik's entrypoint ports, not the published ones.** The
  container runs as uid 65532 with every capability dropped, so it binds 8000 and
  8443; the Service publishes 80 and 443. Traefik rejects a listener whose port
  matches no entrypoint and reports `No valid listener`.
- **The certificate shim is behind two switches.** `featureGates` must include
  `ListenerSets` *and* the controller config needs `gatewayAPI.enableListenerSet:
  true`. The gate alone leaves the controller "skipped", silently.
- **Changing the controller config does not roll the pod.** Restart
  `deploy/cert-manager-cert-manager` after touching `config`, or the new setting
  never loads.
- **A listener whose Secret does not exist yet is invalid**, and it is
  cert-manager that creates that Secret — so a new hostname sits unprogrammed for
  the minutes an ACME issuance takes. Listeners flip to programmed on their own.
- **Traefik keeps every listener certificate in one global store** and picks by
  SNI across all of them, not per listener. `allowedListeners.namespaces.from:
  All` therefore means any namespace that can create a ListenerSet can serve any
  hostname on this entrypoint. Use `from: Selector` with a namespace label if
  that matters.

The Traefik CRD provider is off: the `traefik-crds` chart lives on a different
version line (1.x, from the traefik-40 era), nothing here uses `IngressRoute` or
`Middleware`, and a provider with no CRDs to watch retries forever and re-renders
its configuration, which is enough churn to 404 a request mid-reload. Install
that chart and flip `providers.kubernetesCRD.enabled` when a Middleware is needed.

Traefik itself is a Flux HelmRelease on chart 43 (`traefik` 3.8), because the
chart bundled with k3s stops at 3.7 and knows nothing about ListenerSets. The
k3s addon is off through `disable: [traefik]` in
`/etc/rancher/k3s/config.yaml` on the node; the release reproduces what the addon
did — unprivileged 8000/8443, the 600s read timeout, a LoadBalancer Service that
lands on the node IP.

## Certificates

Public certificates come from Let's Encrypt through the `letsencrypt`
ClusterIssuer, using the `shortlived` profile: 160-hour lifetimes, no Common
Name, no Subject Key ID, no revocation pointer, and a one-hour window to solve a
challenge. Renewal timing comes from ARI (`ACMEUseARI` feature gate on the
controller), so the CA picks the window instead of cert-manager guessing 2/3 of
the lifetime.

Leaf keys are ECDSA P-384 with a fresh key on every renewal. cert-manager has no
cluster-wide default for the key algorithm, so the annotations live on the one
object that owns every public listener: the `public` Gateway in the `gateway`
namespace. cert-manager's gateway-shim turns each listener's `certificateRefs`
into a Certificate, so a new host is one listener plus an HTTPRoute, and its
certificate inherits the same issuer and key policy through one component line.

Certificates for those listeners live in the app's namespace, next to the
ListenerSet that asked for them, because the shim writes the Secret beside the
object that declares the listener.

Six-day certificates are only safe while renewals keep succeeding, so the
`riko-certificates` alert group fires on an overdue renewal, a `Ready=False`
Certificate, and one expiring inside a day.

DNS01 is chosen for reliability, not for security: it is the weaker of the two
here, because the Cloudflare token can rewrite whole zones, while HTTP01 only
proves the path that already serves the traffic. It wins because a 160-hour
certificate renews roughly weekly, and DNS01 keeps issuance working while Traefik
is mid-migration or port 80 is unreachable. The token is used for this and
nothing else, so keep it to what DNS01 needs: `Zone:DNS:Edit` on `karitham.dev`
(and `0xf.fr` only while something lives there), with no account-wide
`Zone:Read`. Switching a zone back to HTTP01 is one solver entry, but note
cert-manager does not fall back between solvers: the first one whose selector
matches wins.

## Support matrix

The cluster runs k3s 1.37, which is ahead of the tested Kubernetes range of
every controller: Flux 2.9 supports 1.34 to 1.36, cert-manager 1.21 supports
1.33 to 1.36, CNPG 1.30 supports 1.34 to 1.36. Treat further k8s bumps with care.
