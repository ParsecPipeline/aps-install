# Installing the Astro Pixel Platform on Kubernetes

One command installs, upgrades and (with a second one) removes the whole platform on any Kubernetes cluster with internet
access: Argo Workflows (the compute engine), the identity provider (Zitadel), Postgres + pg_sphere, an S3 object store, the API
(`apsd`), the web UI, the verbs (plate solve, metadata extraction, reftool) and the per-node astrometry indexes.

```sh
curl -sfL https://raw.githubusercontent.com/parsecpipeline/aps-install/main/install.sh | sh -
```

Options go after `-s --`:

```sh
curl -sfL https://raw.githubusercontent.com/parsecpipeline/aps-install/main/install.sh | sh -s -- \
  --namespace aps --values my-values.yaml --set routes.host=aps.example.org
```

For Google Cloud there are two other installs: the chart on GKE Autopilot ([cloud-gke.md](cloud-gke.md)) and the serverless
profile on Cloud Run, with no cluster ([cloud-serverless.md](cloud-serverless.md), which has a table to choose between the three).

Everything the script does is visible in the script (`sh install.sh --help` lists the flags). It never uses `sudo`, never edits your
kubeconfig, writes only to a temporary directory it removes on exit, and runs `helm upgrade --install` on the chart
`oci://ghcr.io/parsecpipeline/charts/aps` (pinned to the version the script was published with).

## Flags

`install.sh --help` is the authoritative list (every flag has an `APS_*` environment twin). The ones you will use:

| Flag | Meaning |
|---|---|
| `--namespace NS`, `--release NAME` | where and under which name the release lives (default `aps` / `aps`) |
| `--values FILE`, `--set K=V` | Helm values, repeatable, applied in the order given |
| `--chart DIR\|TGZ`, `--chart-url URL`, `--version V` | install a local or downloaded chart instead of the published OCI chart; a downloaded chart must be `https://` (or `http://` with `--plain-http`) and is checked against its `.sha256` sibling |
| `--chart-sha256 HEX` | pin the chart tarball's sha256 (`--chart TGZ` or `--chart-url`); with a pin the `.sha256` sibling is not fetched |
| `--context NAME` | kubectl/helm context (`KUBECONFIG` is honoured) |
| `--url URL` | the address this machine reaches the cluster at (an IP becomes `aps.<ip>.sslip.io` as the public name); overrides Traefik discovery. `--url https://NAME[:PORT]` with no `tls.mode` and no certificate configured means TLS ends in front of the cluster: the installer sets `tls.mode=upstream`, `routes.host=NAME` and says so |
| `--domain NAME`, `--domain-mode MODE` | one public name, everything else derived (below): `subdomains` (default with a domain) or `single-host` |
| `--enrollment MODE` | who may create an account: `first-user` (default), `open`, `closed` or `invite` (`identity.enrollment`; an admin can change it later) |
| `--with-monitoring` | also install the bundled VictoriaMetrics + Grafana (`observability.bundled.enabled`); Grafana is at `grafana.<name>` (subdomains) or `/grafana/`, sign-in through the identity provider, platform administrators only |
| `--no-traefik-changes` | never modify a Traefik you reuse: with one host name (below) the installer stops before installing and prints the exact change instead |
| `--no-identity-values` | do not generate the identity host values (Zitadel external domain, Argo SSO): you supply them (see Names) |
| `--timeout DUR`, `--wait-indexes[=DUR]` | readiness budget; optionally wait for the astrometry indexes on every node |
| `--helm-version V` | pinned helm to download when none >= 3.14 is on `PATH` |
| `--dry-run` | pass `--dry-run` to Helm: nothing is installed |
| `--bootstrap`, `--k3s-version V` | install single-node k3s first on a bare host (next section) |
| `--download-bundle DIR`, `--bundle-digest D`, `--indexes SET` | fetch a release's offline bundle (images, chart, helm, k3s, index files) into DIR as an OCI layout, with only curl and sha256sum; `--indexes wide|5200-lite|full` adds a larger astrometry index set (and, with `--airgap`, seeds it; its manifest digest must be pinned, `--indexes-digest D` for a set the script has no stamped digest for); the offline install itself is `--airgap`, see "Air-gapped and mirrored installs" |
| `--catalog PRESET`, `--catalog-digest D` | the reference catalog (`bright`, `standard`, `deep`; see "Reference catalog"): with `--download-bundle` fetch that pack into DIR, with `--airgap` seed it onto this node; the pack's manifest digest must be pinned (stamped into release scripts, else `--catalog-digest`) |
| `--airgap DIR`, `--registry HOST` | install from a downloaded bundle with no internet (see "Offline install from a bundle"); `--registry` pushes the images to your registry (needs skopeo) instead of importing them into k3s/microk8s |

`uninstall.sh --help` lists `--release`, `--namespace`, `--context`, `--purge-data`, `--purge-crds`, `--purge-indexes`,
`--purge-catalog`,
`--index-image IMG` (the image of the purge pods when the release is already gone) and `--remove-k3s` (see Uninstalling).

## A bare Linux host with no Kubernetes: `--bootstrap`

On a single Linux machine (a VM, a home server) with no cluster, one opt-in flag installs a single-node
[k3s](https://k3s.io) first and then the platform, as root:

```sh
curl -sfL https://raw.githubusercontent.com/parsecpipeline/aps-install/main/install.sh | sudo sh -s -- --bootstrap --yes
```

It prints the app URL when it is done (open it and create your account: the first account becomes the owner).

- **Opt-in only.** Without `--bootstrap` the script never installs Kubernetes. With it, a cluster that is already reachable
  (your kubeconfig answers) is left alone: the k3s step is skipped and the script says so. A host that already runs k3s from an
  earlier `--bootstrap` is reused (its kubeconfig is picked up), never reinstalled over.
- **Needs root** for the k3s step (`sudo sh`), with a clear error otherwise, and a Linux host with ports 80 and 443 free (k3s's
  ingress listens there; the script refuses when something else already does).
- **What is installed:** k3s at a pinned version (`--k3s-version`, default `v1.34.13+k3s1`) through its official installer script.
  The script is taken from that release tag of the k3s repository (not from `get.k3s.io`, which always serves the moving
  newest copy and so cannot be checksum-pinned) and verified against a SHA-256 embedded in `install.sh` before it runs; the
  installer then verifies the k3s binary against the release's own checksum file. A different `--k3s-version` needs
  `APS_K3S_INSTALL_SHA256` (the sha256 of that tag's `install.sh`). The script waits for the node to be Ready, for k3s's
  default StorageClass and for Traefik, uses `/etc/rancher/k3s/k3s.yaml` for the rest of the run and installs the chart normally.
- **Ingress: k3s's bundled Traefik is reused.** The installer finds it (CRDs plus a running controller) and installs the chart with
  `traefik.install=false`, so nothing else is deployed. The chart's `IngressRoute`s do not buffer requests or responses, so large
  uploads and the live run stream work through it; `install-smoke` proves the large-body and event-stream behaviour through
  Traefik on every VM run. k3s's Traefik keeps its default entrypoint timeouts: see "Timeouts on a Traefik you reuse".
- **kubectl afterwards:** `export KUBECONFIG=/etc/rancher/k3s/k3s.yaml` as root, or `sudo k3s kubectl ...`.
- **Removing it again:** `uninstall.sh --remove-k3s` (below).

## Prerequisites

| Need | Why | If missing |
|---|---|---|
| `kubectl` with a context for the cluster | the script talks to the API server | install kubectl; `--context NAME` picks a non-default context |
| Kubernetes 1.30 or newer | the bundled Zitadel chart, native sidecars | checked, exit 2 |
| A name for the app and one for the identity provider | OIDC redirects browsers between them (next section) | the script picks `aps.<node address>.sslip.io` when it can; otherwise exit 2 |
| Permission to create CRDs, ClusterRoles and namespaces | Argo installs CRDs; the index fetcher needs a ClusterRole (below); the install creates the release namespace and the chart creates `<ns>-work` and `<ns>-system` | checked, exit 2 with the missing verb; use a cluster-admin context |
| A default StorageClass | Postgres (5 Gi) and the object store (10 Gi) use PVCs | warning; `--set global.storageClass=<name>` or use external services |
| Traefik | the app is published through Traefik `IngressRoute`s | reused when found (k3s and microk8s ship one), otherwise the chart installs it (next section) |
| hostPath volumes allowed in `<ns>-system` and (for the solve pods only, read-only) `<ns>-work` | the index fetcher keeps indexes in `/var/lib/aps/astrometry-index` on each node | the chart creates both namespaces with the right policy ([security.md](security.md)) |
| Free disk on the nodes that will solve | `wide` preset ~0.3 GB; +4.6 GB for 5200-LITE; ~34 GB for everything | the fetcher refuses to fill a disk (`insufficient-disk` in its node annotation) |
| Internet access from the nodes | image pulls from `ghcr.io`, Argo from `quay.io`, indexes from `data.astrometry.net` | see "Air-gapped and mirrored installs" |
| linux/amd64 nodes | the published images are amd64 only | warning |

Helm 3.14+ is used from your `PATH`; otherwise the script downloads the pinned helm for your OS/CPU into a temporary
directory and verifies it against a SHA-256 table embedded in the script (not fetched from the same host).

## What happens

1. Preflight (all read-only; nothing is changed if it fails): context and server shown, API ready, version, permissions,
   StorageClass, node architectures, Pod Security of the namespace, foreign Argo CRDs, an interrupted Helm release, and the
   Traefik decision (found and reused, or installed by the chart; printed).
2. `helm upgrade --install aps <chart> -n aps --wait --timeout 15m --reset-then-reuse-values ...`, after creating the release namespace and labelling it for Pod Security `restricted`.
   No `--atomic`: after an interruption (Ctrl-C, network) you re-run and it resumes with the images already pulled.
3. Waits for `apsd` and the web UI, then polls `/readyz`.
4. Reports the index download progress per node (it never blocks on it unless you pass `--wait-indexes`) and prints the URL,
   the first-user instructions, and the upgrade/uninstall commands.

Exit codes: 0 ok, 2 preflight or usage problem (nothing installed), 3 Helm failed (status and warning events are printed), 4 the
app did not become ready in time, or sign-in cannot work (the identity provider is not served where browsers are sent).

### Names: hosts, ports and TLS

**One setting: `--domain NAME`** (chart values `domain.name`, `domain.mode`) derives every name. In `subdomains` mode (the
default once a domain is given) the app and API are on `NAME`, the identity provider on `id.NAME`, the Argo UI on `argo.NAME`
and the pixels (thumbnails, tiles, downloads, upload parts, all presigned URLs) on `files.NAME`, a **separate origin** from
the app: the browser calls it cross-origin, Traefik answers its CORS for the app origin only, and a hostile file served from it
cannot script the app. Point `NAME`, `id.NAME`, `files.NAME` and `argo.NAME` at the cluster (a wildcard record does it) and, with
a certificate (`tls.mode=certManager`), the Certificate lists them all. In `single-host` mode there is one name and the pixels
are under `/<bucket>/` on it; origin isolation is then limited (pixels share the app's origin). `--domain-mode subdomains`
without `--domain` applies to the default `aps.<address>.sslip.io` name and adds `files.<name>` only (sslip.io resolves any
prefix). Without either flag nothing changes: `routes.host` as below, single-host. An external object store is its own origin
in both modes. The finer-grained settings follow.

The app and the identity provider need **two public names that the browser resolves**, for example `aps.example.org` (the app,
`routes.host`) and `id.aps.example.org` (the bundled Zitadel, `identity.host`, default `id.<routes.host>`): the identity
provider builds every URL it hands out from the name it is called by, and the OIDC redirect URI and the cookies belong to the app's
name. Give them with `--set routes.host=aps.example.org` (add `--set routes.port=8080` when the public port is not 80/443, and
`--set tls.mode=...` for TLS). When you give none, `install.sh` uses `aps.<address>.sslip.io` (public wildcard DNS) from the
address it can find (the k3s host, the Traefik load balancer, or the only node); an `--url http://10.0.0.5` becomes that too. An
upgrade keeps the host the release already has.

The Zitadel and Argo subcharts take the identity host, the issuer and the Argo redirect URL as plain values a parent chart cannot
template, so the installer writes them for you (`aps_identity_values` in `install.sh`). With plain Helm run
`deploy/helm/identity-values.sh --host aps.example.org [--port 8080] [--tls|--tls-upstream] [--argo path|host=NAME|off]` and pass the output with
`-f`; `templates/validate.yaml` fails the render, naming the script, when they disagree with `routes.host`. `--no-identity-values`
makes the installer skip generating them (you supply them). The chart's default host `aps.localtest.me` resolves to `127.0.0.1`:
enough for a local kind cluster reached on localhost.

**One host name only.** Where you can have only one name, serve the identity provider on the same host at another port:
`--set identity.host=aps.example.org:8443` (instead of the default sub-host `id.<routes.host>`). Zitadel's external port becomes
that port, the issuer is `<scheme>://aps.example.org:8443`, and Traefik needs an entrypoint on it (named `identity`;
`traefik.entryPoints.identity` renames it). This is automatic:

- The Traefik this chart installs gets the entrypoint (`traefikController.ports.identity`, written by the installer / `identity-values.sh --id-host aps.example.org:8443`).
- A Traefik you **reuse** is inspected before anything is installed. If it already has the entrypoint nothing changes. Otherwise the
  installer adds it, announces it in its output, and waits for the rollout, by the supported mechanism of how that Traefik was installed:
  - **Installed by the official Traefik Helm chart** (microk8s's ingress addon is one): `helm upgrade <its release> traefik --repo https://traefik.github.io/charts --version <its current chart version> --reuse-values`
    with `ports.identity.port` (+ `hostPort` when its `web` port uses a hostPort, else `exposedPort` and `expose`), and for a
    DaemonSet/Deployment on hostPorts `updateStrategy.rollingUpdate.maxSurge=0, maxUnavailable=1` (the default surge pod cannot bind the
    ports the old pod holds). It never uses `--wait` (a LoadBalancer Service without an address, as on microk8s, would never be ready). Nothing is added to your Helm
    repositories; `APS_TRAEFIK_CHART_REPO` points at a mirror.
  - **k3s's bundled Traefik**: a `HelmChartConfig` named `traefik` in `kube-system`. An existing one is merged (the `identity` block goes under its
    `ports:`; other keys and fields stay); if its `ports:` is written inline (`ports: {...}`) the installer stops and tells you instead.
    The same config switches off that Traefik's version check and anonymous usage stats (`global.checkNewVersion` / `global.sendAnonymousUsage` false; your own values for them stay, `--no-traefik-changes` leaves them as they are), and a k3s the installer bootstraps gets it before k3s first starts, so the first Traefik pod never phones home.
    That pre-seed happens only when the installer bootstraps k3s itself (`--bootstrap`, including the offline bundle); `--no-traefik-changes` does not stop it, since it only covers a Traefik you already had, and a custom k3s `data-dir` in `/etc/rancher/k3s/config.yaml` is not supported for it (the file goes to `/var/lib/rancher/k3s/server/manifests/`). The file carries a header comment marking it as the installer's, and later changes are merged into it rather than applied with `kubectl`, so a k3s restart keeps them.
  - **Anything else**: the installer stops before installing (exit 2) with the exact change: the argument `--entryPoints.identity.address=:<port>/tcp` and the port to publish.
  - `--no-traefik-changes` turns the first two into that same error.
- The public port must be reachable by browsers; on a host behind a TLS proxy see the next paragraph. Ports below 1024 use container port `10000 + port`.

After the install the installer checks that sign-in can work: the entrypoint exists, and the identity provider's discovery document
(`/.well-known/openid-configuration`) answers through Traefik with the identity Host header. If not, it prints the diagnosis and exits 4 instead of
announcing success.

**TLS.** Passkeys (WebAuthn) and `Secure` cookies need HTTPS: without `tls.mode` the session cookie is not `Secure` and browsers
refuse passkey enrolment (TOTP works). The no-TLS path is meant for home labs; with `tls.mode=certManager` the Certificate covers
the app, identity and Argo hosts, and Zitadel is told it is served over HTTPS (`ExternalSecure`).

**TLS terminated in front of the cluster** (a tunnel, a TLS-terminating reverse proxy, a cloud load balancer): `--set tls.mode=upstream`. Every public URL
(OIDC redirect URI, `Secure` cookies, the issuer, the Argo redirect URL) is `https://<routes.host>[:<routes.port>]`, but Traefik
keeps serving plain HTTP on its `web` entrypoint with no certificate and no redirect: the proxy in front owns both (a redirect at
Traefik would loop, since Traefik only sees HTTP). Point the proxy at Traefik's HTTP port and have it pass the `Host` header
unchanged; `routes.host` is required. With one host name (`--set identity.host=aps.example.org:8443`) the proxy must also forward
that public HTTPS port to Traefik's `identity` entrypoint (the plain-HTTP port the `identity` entrypoint listens on). Inside the
cluster nothing needs the public certificate: apsd and the bootstrap Job reach Zitadel's Service over plain HTTP with the public
`Host` and `X-Forwarded-Proto: https`, and the Argo pod's forwarder terminates TLS itself with a throwaway certificate (Argo skips
verifying it, `sso.insecureSkipVerify`). The installer's identity values follow `--set tls.mode=upstream` (with plain Helm pass
`--tls-upstream` to `identity-values.sh`).

The installer cannot configure the proxy / tunnel, but it tells you exactly what to map. At the end it prints, with the real addresses
of this cluster's Traefik (a hostPort on the node, a NodePort, or the Service's load balancer):

```
https://aps.example.org:443    ->  http://<node address>:80     (Traefik's `web` entrypoint)
https://aps.example.org:8444   ->  http://<node address>:8444   (Traefik's `identity` entrypoint; only with identity.host=NAME:8444)
```

(with the default sub-host, `https://id.aps.example.org:443` goes to the same `web` entrypoint as the app), plus a Caddy line as an
example. It first tries `https://<identity host>/.well-known/openid-configuration` from the installing machine: if that answers, the
mapping works and it says so; if not, the mapping is printed as a **REQUIRED** step, the install still ends with exit 0 and a warning
(it cannot test your edge from inside), and a failure that is not just the missing mapping exits 4. A TLS proxy running on the same host cannot
listen on a port that Traefik holds as a hostPort (the identity port, e.g. 8444): use a tunnel or another host for it.
`tls.mode` is also read from `-f` values files (plain `key: value` lines, as `routes.host`, `routes.port` and `identity.host`).

### Identity (who you are)

apsd stores no passwords. It is an OpenID Connect client (authorization code + PKCE) of one identity provider:

- **bundled** (default, `identity.mode=bundled`): Zitadel (chart 10.5.0, Zitadel v4.19) with its database and role on the release's
  Postgres, served at `identity.host`, its login UI memory-limited. Everything is configured without a click: a **bootstrap Job**
  creates the project `aps`, the role `platform-admin`, the OIDC clients `aps-apsd` (code + PKCE, JWT access tokens) and `aps-argo`,
  the action that flattens roles into a `groups` claim, and apsd's least-privilege service account (it may only grant/revoke
  roles of that project); it writes the client credentials into Secrets (`<release>-oidc-apsd`, `aps-oidc-argo`,
  `<release>-zitadel-svc`) and then **disables the install's one-time instance-admin credential and deletes its Secrets**. Later
  upgrades converge the project-level parts with the service account. Zitadel's console admin is the human
  `admin@aps.<identity host>`; its generated password is in the Secret `aps-zitadel` (`admin-username`, `admin-password`;
  back that Secret up together with the database, it also holds Zitadel's masterkey). The console is at `<identity URL>/ui/console`.
- **external** (`-f deploy/helm/aps/profiles/identity-external.yaml`, which sets `identity.mode=external` and `idp.enabled=false`):
  any OIDC issuer (Google, Entra ID, Okta, Keycloak, ...). Set `identity.external.issuer`, `identity.external.clientId` and
  `identity.external.clientSecret.existingSecret` (a Secret you create, key `client-secret`), and register the client with the
  redirect URI `<public URL>/auth/callback` (code flow with PKCE, refresh tokens). apsd verifies **JWT access tokens** against the
  issuer's JWKS (or, with `identity.external.sessionToken=id`, builds browser sessions on the ID token, for providers whose access
  tokens are opaque) and needs `aud` to contain the client id (or an entry of `identity.external.audiences`). Roles come from the
  claim `identity.claims.roles` (default `groups`; an array of strings or an object keyed by role); the role
  `identity.claims.adminRole` (default `platform-admin`) makes a platform administrator. In this mode apsd never grants roles.
  List the client ids of any other client that signs people in at the same provider (`identity.external.interactiveClients`): their
  user tokens never create an account (accounts are created at apsd's own login under the admission policy).
  **Google**: set `identity.external.ownerEmail` to your own address (required). Google sends no roles, so the account with that
  verified address is the platform administrator, and nobody else gets an account before it has signed in. The rest follows from the
  issuer: ID-token sessions, `access_type=offline&prompt=consent`, and no `offline_access` scope. Use a Gmail or Google Workspace
  address: for others Google's "verified" can be out of date. Google sends no user name either: set
  `identity.claims.username=email` or `name` (other users see it in the share dialog). Programs use personal access tokens: Google's
  own access tokens are not accepted as Bearer tokens.

**Machine clients.** A Bearer JWT creates a machine account on first use only when its `client_id` (or `azp`) is listed in
`identity.machineClients` (both modes; for a Zitadel machine user, its user name). A token from any other client works only for a
person who already has an account, and never creates one: a person the admission policy turned away cannot get in through another
client of the same provider. The list is empty by default; programs can always use personal access tokens instead.

**The first user.** `identity.enrollment` is `first-user` by default: the first person to sign in becomes the owner (the bundled
mode grants them `platform-admin`; external mode relies on your claim), after that apsd refuses accounts it has not seen (HTTP 403 at
the callback). `open` lets every user the provider authenticates in; `invite` admits a new account only with an invite link from an administrator;
`closed` admits nobody new and also switches the bundled Zitadel's self-registration off. The value only seeds the mode on the first
start: an administrator changes it later with `PUT /v1/admin/enrollment` (audited), and the stored mode wins. In every mode the
very first human to sign in becomes the administrator (trust on first use), so sign in yourself before you share the address. The
claim is recorded once: deleting that account later does not hand the role to the next person who signs in. Programs use **personal access tokens** (account page, or
`POST /v1/me/tokens`; scopes `read`, `write`, `process`) as `Authorization: Bearer aps_pat_...`, or an IdP client-credentials JWT.

**Sessions and keys.** The browser holds one sealed cookie (`aps_session`: AES-GCM, HttpOnly, SameSite=Lax; named `__Host-aps_session` on https, so
a sibling subdomain cannot plant one that shadows it) with a short-lived
access token that apsd verifies locally; the refresh token stays server-side. Sign-out and "sign out everywhere" end the sessions;
a disabled user is cut off on every replica within about a second, others within one access-token lifetime (`identity.accessTokenSeconds`, 300). The
sealing keys are in the chart Secret (`cookie-key`, `cookie-key-previous`): to rotate, upgrade once with
`--set identity.rotateCookieKeys=true` (existing sessions keep working), then drop the flag.

**Opt-in provisioner.** `--set identity.provisioner.enabled=true` also creates a machine user that can create users (Secret
`<release>-idp-provisioner`, key `pat`; ORG_OWNER plus the instance role IAM_LOGIN_CLIENT, which Zitadel requires for the Session API; it can only be created by the FIRST install, since the install's instance-admin credential is locked down after it): the install smoke uses it (`deploy/dev/values-smoke.yaml` sets it); leave it off otherwise, it is a standing credential.

**Login providers (bundled mode).** People can sign in with an account they already have. Under `identity.providers` enable
`google` or `github`, or list generic `oidc` issuers and `saml` providers. A provider never carries a secret value: it names a
Kubernetes Secret you create first, for example
`kubectl -n aps create secret generic google-oidc --from-literal=client-secret=...`, then
`--set identity.providers.google.enabled=true --set identity.providers.google.clientId=ID --set identity.providers.google.clientSecret.existingSecret=google-oidc`.
A SAML entry names a Secret holding `metadata.xml` (or a `metadataUrl`). At the provider register the redirect URI
`<identity public URL>/idps/callback`. The bootstrap Job reads the mounted Secret (never logging it) and manages the providers it
created by name in the organisation's login policy, so a provider dropped from the values is removed on the next upgrade and one
added in the console is left alone. `identity.providers.linkByEmail` (default off) links a sign-in to the existing account with the
same email; turn it on only for providers whose emails you trust. The sign-in page takes the platform's name and colours from
`brand.yaml`. Enrollment still applies: a new person arriving through a provider is admitted or refused by the mode below. With
`identity.mode=external` add providers at your own issuer instead. The bootstrap needs two service-account memberships,
`ORG_USER_MANAGER` (disable and enable users) and `ORG_SETTINGS_MANAGER` (login policy and branding); a cluster bootstrapped by an
earlier release gets them on the next bootstrap re-run (upgrade), or add them once in the Zitadel console.

**Administration.** Platform administrators get an **Administration** page (`/admin`) with four tabs: users (status, last sign-in,
frames, albums and storage; disable, enable, sign out everywhere, delete the account and its data), enrollment (the sign-up mode),
invites and the audit log. It is the face of the `/v1/admin` API (browser sessions of an administrator only: personal access tokens, identity-provider tokens and links
are refused), and every change and every read is written to the audit log; an administrator cannot disable or delete themselves,
and machine and service accounts are listed but cannot be changed (409). **Invites** are single-use links (`/invite/<token>`,
shown once at creation, stored hashed) that admit one new account in `invite` mode; an invite made for an email only works for a
sign-in with that verified email, and expires or is revoked from the same tab. Deleting an account removes its frames, objects,
albums and shares and its identity-provider user; clean-up that cannot finish at once is queued and retried.

### Sharing (albums)

People can group their frames into **albums** and share an album with named users (viewer or editor), with everyone who is signed in,
or through a read-only link (`/s/<token>`, no account needed, one album only). Viewers see an album's frames but never run verbs on or
change frames they do not own; every thumbnail, tile and metadata read goes through one access check, and an object you may not view
answers 404. The relationships live in an OpenFGA embedded in apsd (schema `openfga` of the release's Postgres, created and migrated
at startup, nothing to install or configure); albums, their frames, members, links and an audit trail are ordinary tables. Optional
knobs on apsd (no chart value is needed): `APS_AUTHZ_LIST_TIMEOUT` (default `10s`, must stay under 30 s: a slower authorization lookup
fails the request instead of returning a partial list) and `APS_AUTHZ_RECONCILE_INTERVAL` (default `10m`: how often the stored
relationships are re-derived from the album tables, which also repairs a wiped `openfga` schema). Revoking a share takes effect at
once on the replica that handled it and within about a second on the others; a revoked link stops working within about a second everywhere.

**Public albums.** An album's owner (or an editor) can also publish it: anyone with the address `/a/<slug>` can then view it without an
account, with a link preview (Open Graph and Twitter metadata) for chat and social sites. Anonymous viewers get previews and zoomable
tiles only; the original files (whose headers can carry the observing site and notes) are a separate per-album switch, off by default, that only the album's owner can turn on (an editor can publish the previews and turn originals off).
Publicity is per album: a frame in a public album is not readable through any other route or album. A private, missing and
un-published address are the same 404; un-publishing takes effect at once and the address stays dead (publishing again makes a new
one). Both changes are in the audit log. The anonymous endpoints are rate limited per client address (30 requests/s, burst 300),
per apsd replica; with `routes.enabled` the path `/a/` is routed to apsd with the rest of the sharing paths. An anonymous visitor
never causes a render: a frame whose preview has not been made yet answers 202 until a signed-in viewer opens it.

An album can also show **datasets** (light curves, stacks): the dataset's owner adds it, everyone who can see the album reads it
(points the owner hid stay hidden), and a published album serves its points anonymously under the same rate limit. Nothing is copied:
the album row only grants read access, so the dataset keeps updating and removing it from the album hides it again.

### Target name lookup (optional, off by default)

The Targets page matches a name against the user's own targets and the OBJECT headers of their frames, which needs nothing outside
the cluster. It can also ask the CDS Sesame name resolver (SIMBAD, NED, VizieR) for names it does not know. That sends the typed name
to the resolver, so it is off unless you turn it on: set `APS_NAME_RESOLVER_URL` on apsd to the resolver's base address (for CDS,
`https://cds.unistra.fr/cgi-bin/nph-sesame/-ox`, its XML answer) with `api.extraEnv`, and allow the API to reach it with `networkPolicy.api.extraEgress`
(port 443 to the resolver's addresses). Without it the page says the name lookup is off; coordinates always work.

## Re-running, upgrading, rolling back

Re-running the install command is the upgrade and is idempotent: the generated Secret (Postgres password, object-store keys), the
Postgres and object-store volumes and the node-local indexes are kept, pods that did not change are not restarted (this is proven by
the install smoke: a second run leaves the Secret, the Postgres pod and the data untouched). `--reset-then-reuse-values` keeps the
`--set`/`-f` overrides you gave earlier and applies new chart defaults.

```sh
helm -n aps history aps
helm -n aps rollback aps <revision>       # restores the previous manifests; apsd schema changes are additive
```

The upgrade that gives apsd and the orchestrator their own database role moves the ownership of every table on its first start;
[db-roles.md](db-roles.md) has the plan: what to back up, the order of events, how to check each step and how to roll back.

This upgrade also adds four indexes (on `sources`, `frame_calibrations` and `frames`). apsd builds them in the background after it
starts, with `CREATE INDEX CONCURRENTLY`, so writes are not blocked and start-up does not wait for them; on a large install they appear
some minutes after the upgrade (one replica builds at a time, and an interrupted build is dropped and redone on the next start).

A release stuck in `pending-install/upgrade` (an earlier run was killed mid-way) makes the script stop before changing anything and
print the recovery: `helm rollback aps -n aps` when an earlier revision exists, otherwise `helm uninstall aps -n aps` (volumes and
the Secret stay).

## Uninstalling

```sh
curl -sfL https://raw.githubusercontent.com/parsecpipeline/aps-install/main/uninstall.sh | sh -s -- --yes
```

By default this removes the release (including a Traefik it installed) and its WorkflowTemplates and **keeps your data**: the
Postgres and object-store volumes, the Secret `aps-secrets`, the Argo CRDs and the node indexes. The Traefik CRDs stay too (Helm never
removes CRDs); installing again sees CRDs without a controller and installs Traefik again. Installing again finds them. Without a terminal to ask on the script
refuses unless you pass `--yes` (or `APS_ASSUME_YES=1`).

| Flag | Also removes |
|---|---|
| `--purge-data` (`--purge`) | the volumes (every frame, user, run) **and** the Secret, always together |
| `--purge-crds` | the `*.argoproj.io` CRDs (this deletes every Argo Workflow on the cluster) |
| `--purge-indexes` | the index files on every node and the node label/annotation (a short pod per node) |
| `--purge-catalog` | the node-local reference catalog (`referenceCatalog.hostPath`, every set and the `current` link) and its `aps/catalog-set` label and `aps/catalog-progress` annotation on every node that holds it (a short pod per node) |
| `--remove-k3s` | the single-node k3s that `install.sh --bootstrap` installed, **last**, by running its `k3s-uninstall.sh` (root; opt-in). This deletes the whole cluster and everything stored in it whatever the other flags say; the node-local index directory `/var/lib/aps` lives outside k3s, so add `--purge-indexes` to remove it too |

On a bootstrapped host: `curl -sfL .../uninstall.sh | sudo sh -s -- --remove-k3s --purge-indexes --yes`.

## Configuration

Every knob is a value with a comment in `deploy/helm/aps/values.yaml` (`helm show values oci://ghcr.io/parsecpipeline/charts/aps`).
Pass overrides with `--set key=value` and/or `--values file.yaml` (repeatable; they are applied in the order given).

| Value | Default | Meaning |
|---|---|---|
| `global.imageRegistry`, `global.imageTag` | `ghcr.io/parsecpipeline`, chart appVersion | where the `aps-*` images come from |
| `global.imageDigests` | `{}` | optional `aps-<name>: sha256:...` per image: the image is then pulled by digest, so a re-tag in the registry cannot change what runs. A release publish writes `dist/image-digests.yaml` with every pushed digest, ready for `-f`. |
| `global.storageClass` | cluster default | StorageClass of the Postgres and object-store PVCs |
| `traefik.install` | unset (auto) | `true` installs Traefik with the release, `false` reuses the cluster's; `install.sh` decides when unset |
| `routes.enabled`, `routes.host`, `routes.port` | on, `aps.localtest.me` | the IngressRoutes; `routes.host` is required (see Names), `routes.port` when the public port is not 80/443 |
| `uploads.*`, `reads.*` | 64g per file, 8Mi parts | the direct-to-store upload limit model and presigned read URLs: [docs/scale.md](scale.md) |
| `routes.api/auth/web/identity.middlewares` | none | extra Traefik Middleware references per route (rate limits for `/auth` and the login, forward-auth) |
| `tls.mode` | `none` | `none`, `certManager` (needs `routes.host`, `tls.certManager.issuerRef.name`), `secret` (`tls.secretName`) or `upstream` (TLS ends in front of Traefik; needs `routes.host`) |
| `web.exampleAlbum` | empty | the address of a public album (16 characters, a-z and 2-7) that the front page offers as "Open an example night"; empty shows no link |
| `plateSolve.enabled` | `true` | per-node indexes + solving; `false` = no DaemonSet, no solve |
| `plateSolve.preset` | `wide` | `telescope` (narrow, 4107-4114) / `wide` (4107-4119, ~0.3 GB) / `custom` (`plateSolve.indexFiles`) |
| `plateSolve.indexes.hostPath` | `/var/lib/aps/astrometry-index` | node-local path |
| `plateSolve.indexes.nodeSelector/tolerations` | none | which nodes hold indexes and serve solves (tainted nodes are skipped unless tolerated) |
| `identity.mode` | `bundled` | `bundled` (Zitadel) or `external` (your OIDC provider; see Identity) |
| `identity.host` | `id.<routes.host>` | the bundled identity provider's host name, or `name:port` for the same host on another port |
| `identity.enrollment` | `first-user` | `first-user`, `open`, `closed`, `invite` (seeds the mode; editable at runtime by an admin) |
| `identity.accessTokenSeconds`, `identity.sessionTTL` | `300`, `720h` | access-token lifetime (revocation latency) and browser session lifetime |
| `identity.provisioner.enabled` | `false` | the opt-in user-provisioning machine user |
| `idp.*` | | the Zitadel subchart (resources, replicas); the host keys under `idp.zitadel.configmapConfig` come from `identity-values.sh` |
| `api.autoSolve`, `api.autoExtractMeta`, `api.autoRender` | `true` | process every upload automatically (built-in triggers each owner gets, pausable on the Triggers page; a setting turned on later applies from the owner's next upload, without backfill; an upload made with `process=false` is never processed); `autoRender` renders its Library thumbnail (and the thumbnail of every stack/calibrate product). Tile pyramids are rendered on a frame's first view whatever this says |
| `photometry.auto` | `true` | calibrate every frame that gets a supported (TAN / TAN-SIP) WCS with the photometry verb, once per frame (an upload after our own solve, or on its embedded WCS when `autoSolve` is off; a stack or calibrate product on its own WCS; the built-in `photometry` and `product-photometry` triggers); `false` leaves it to runs you start yourself; also off when `referenceCatalog.enabled` is `false` |
| `db.mode`, `objectStore.mode` | `incluster` | `external` for your own Postgres (needs pg_sphere) / S3 |
| `secrets.existingSecret` | generated | bring your own credentials Secret |

More astrometry indexes (5200-LITE, ~4.6 GB, for fields of roughly 6 to 22 arcminutes) are opt-in; save as `index-5200lite.yaml` and add
`--values index-5200lite.yaml`:

```yaml
plateSolve:
  series:
    - base: https://portal.nersc.gov/project/cosmo/temp/dstn/index-5200/LITE
      prefix: index-52
      scales: [3, 4, 5, 6]
      tiles: 48
      approxGiB: 5
```

Changing the selection later changes the index set id: each node downloads only the missing files, keeps the old ones, and relabels
itself when complete. Solve runs wait (Pending) on nodes that are not labelled yet.

### Traefik, TLS and uploads

The app is published with Traefik `IngressRoute`s (`traefik.io/v1alpha1`) on every cluster; no other ingress controller is supported.
`/v1` (and `/healthz`, `/readyz`) and `/auth` go straight to `apsd`, everything else to the web UI (static files only; it no longer
proxies the API). Each route carries a headers `Middleware` (`X-Content-Type-Options: nosniff`, `Referrer-Policy`,
`X-Frame-Options` and CSP `frame-ancestors`, plus HSTS when TLS is on) followed by your own `routes.<api|auth|web>.middlewares`
(a list of `{name, namespace?}` references to Middlewares you create: rate limits, forward-auth, ...).

**Which Traefik.** The chart can install the official Traefik chart (pinned, a subchart) or reuse one:

| `traefik.install` | Meaning |
|---|---|
| unset (auto) | `install.sh` decides before calling Helm: a Traefik that is running with its CRDs (`ingressroutes.traefik.io`) is reused, otherwise the chart installs one. It prints which. A re-run keeps a Traefik this release installed. |
| `true` | the release installs Traefik (a LoadBalancer Service; on kind and bare metal see below) |
| `false` | reuse the cluster's Traefik; its CRDs must exist |

Force it with `--set traefik.install=true|false` (this wins over the detection). Helm cannot look at the cluster when it decides
which subcharts to render, which is why the installer resolves `auto`; a plain `helm install` with the key unset installs Traefik and
refuses to render when another Traefik controller is already running ("set traefik.install=false"). k3s and microk8s ship Traefik,
so they reuse it; kind, EKS, GKE and bare clusters get the chart's. Entrypoint names default to `web`/`websecure`
(`traefik.entryPoints.http/https` if your Traefik names them differently). The chart-installed Traefik serves IngressRoutes only
(its Kubernetes Ingress provider is off) and its IngressClass is not the cluster default; tune it under `traefikController.*`
(the values of the Traefik chart). Its Service is a `LoadBalancer`: on a cluster without a load balancer set
`--set traefikController.service.spec.type=NodePort`, or on kind use `deploy/dev/values-kind.yaml` (hostPorts 80/443 on the control plane).

**TLS** (`tls.mode`):

| Mode | What it does |
|---|---|
| `none` (default) | plain HTTP; fine for a home lab |
| `secret` | `--set tls.mode=secret --set tls.secretName=my-cert`: serve with an existing `kubernetes.io/tls` Secret |
| `upstream` | `--set tls.mode=upstream --set routes.host=aps.example.org`: TLS is terminated in front of Traefik (see Names above); https public URLs, plain-HTTP routes, no certificate, no redirect |
| `certManager` | `--set tls.mode=certManager --set routes.host=aps.example.org --set tls.certManager.issuerRef.name=letsencrypt` (kind `ClusterIssuer` by default, or `tls.certManager.issuerRef.kind=Issuer`): the chart creates a cert-manager `Certificate` for `routes.host` (and the Argo UI host) in the Secret `<release>-tls`. cert-manager must be installed; the render fails with a message when its CRDs are missing |

With `secret` or `certManager` the routes move to the `websecure` entrypoint, the plain-HTTP entrypoint redirects every request to HTTPS (permanent;
`tls.redirectPort` when the public HTTPS port is not 443) and HSTS is sent (`routes.security.hstsSeconds`, 0 omits it).

**Uploads and timeouts.** Files do not pass through `apsd`: the browser uploads parts straight to the object store on presigned URLs, which
Traefik routes to the store by the pixel bucket's path (`<release>-store`). The limit model, part sizes and timeouts are in
[docs/scale.md](scale.md). The chart renders no Traefik buffering middleware (it would spool whole responses and break event
streams), and a `ServersTransport` gives the apsd connection long timeouts (`traefik.timeouts`).

**Timeouts on a Traefik you reuse.** Traefik's entrypoint read timeout (60s by default) caps how long one request may take to arrive,
which one upload part over a slow link can exceed (see `uploads.partSize` in docs/scale.md), and the write timeout cuts event streams. Raise them on that Traefik. On
k3s, `/var/lib/rancher/k3s/server/manifests/traefik-config.yaml`:

```yaml
apiVersion: helm.cattle.io/v1
kind: HelmChartConfig
metadata: {name: traefik, namespace: kube-system}
spec:
  valuesContent: |-
    ports:
      web:       {transport: {respondingTimeouts: {readTimeout: 0s, writeTimeout: 0s, idleTimeout: 180s}}}
      websecure: {transport: {respondingTimeouts: {readTimeout: 0s, writeTimeout: 0s, idleTimeout: 180s}}}
```

With Traefik 3.7 or newer you can instead lift them for the API route only:
`--set traefik.respondingTimeouts.readTimeout=0s --set traefik.respondingTimeouts.writeTimeout=0s`.

### The Argo UI (platform administrators only)

`install.sh` publishes it by default under `<app host>/argo/` behind **SSO**: people sign in with the identity provider and only
holders of the `platform-admin` role get in (everyone else: 403, there is deliberately no fallback ServiceAccount). Argo evaluates
roles at sign-in only, so its session is short (`sso.sessionExpiry: 1h`). `argo-server` runs `--auth-mode=sso,client`: `client`
stays for apsd's own ServiceAccount token. Behind the scenes the Argo pod maps the identity host to `127.0.0.1` and runs a small
TCP forwarder sidecar (`apsd forward`) to the identity Service (to Traefik with `secret`/`certManager`, so the public certificate answers; with `upstream` it terminates TLS itself), so there is
no DNS or hairpin assumption. Turn it off with `--set argoUI.enabled=false`, or give it a host of its own with `--set
argoUI.host=argo.example.org` (`baseHref` stays `/`; with `tls.mode=certManager` the Certificate covers that name as well). The
chart checks that `argo-workflows.server.baseHref` matches (`argoUI.path` in path mode, `/` in host mode), refuses the `server`
auth mode, and refuses an Argo UI that is not behind SSO. Restrict it further with Middlewares (`argoUI.middlewares`, for example
an IP allow-list) if the address is public.

### External Postgres and object store

```yaml
db:
  mode: external
  external: {url: "postgres://aps:...@db.example.org:5432/aps?sslmode=require"}   # or existingSecret/urlKey
objectStore:
  mode: external
  external: {endpoint: s3.example.org:443, pathStyle: false}
secrets:
  existingSecret: my-aps-credentials     # s3-access-key, s3-secret-key
```

The database needs the `pg_sphere` extension and a direct or session-mode connection (the orchestrator's leader election is an advisory lock).
Connect the app as a plain role, not a superuser, and give the chart a superuser connection in `db.external.admin.url` (or
`db.external.admin.existingSecret`): a `db-setup` init container then creates `pg_sphere`, grants the app's role what it needs and
gives the audit log and usage ledger to a role the app cannot act as (docs/db-roles.md).

### Secrets and GitOps

The chart generates `aps-secrets` on the first install and reuses it on every upgrade (`lookup`), and keeps it on uninstall. Renderers
that never talk to a cluster (Argo CD / Flux `helm template` mode) cannot see it and would regenerate it on every sync, which would
lock apsd out of its own database: set `secrets.existingSecret` for GitOps (keys `db-password`, `db-app-password`, `s3-access-key`, `s3-secret-key`,
`cookie-key`, `cookie-key-previous`; `cookie-key` is the base64 of 32 random bytes). The bundled Zitadel's Secret `aps-zitadel` (masterkey,
config, admin password) is generated and kept the same way and the bootstrap Job writes the OIDC client Secrets; with GitOps
`helm template` mode these also need a stable source.

### Where the index files come from

By default the fetcher downloads the 4100-series index files from `https://data.astrometry.net` and checks each against the
sha256 the chart ships in `plateSolve.indexSource.sha256`; a file whose bytes do not match is refused and retried on the next
pass. Extra series from `plateSolve.series` (the 5200-LITE profile, for instance) are checked by size only unless you list their
digests there too. An `internalMirror` serves the same files, so the shipped digests still apply.

On a cluster whose nodes come and go (a cloud node autoscaler, GKE Autopilot), set `referenceData.mode=volume`: the indexes and the
catalog then come from one shared read-only volume, filled once by the `refdata-populate` Job with the same verification, instead of
a copy per node (no DaemonSets, hostPaths or node labels). See [cloud.md](cloud.md).

### What the node-label permission is

The index fetcher runs one pod per node and labels its own node (`aps/index-set=<id>`) when its index files are complete; solve
pods are only scheduled onto labelled nodes. For that its ServiceAccount holds a ClusterRole with exactly `nodes: get, patch`.
Kubernetes RBAC cannot restrict a patch to the pod's own node or to one label; a ValidatingAdmissionPolicy that does is the documented
follow-up (see the header of `templates/index-daemonset.yaml`). If you cannot accept this, set `plateSolve.enabled=false`, pre-seed the
indexes and the label yourself with `plateSolve.indexSource.mode=preSeeded`, or read them from a shared volume with
`referenceData.mode=volume` ([cloud.md](cloud.md)), which needs no node permission at all.

The reference catalog fetcher (`referenceCatalog.enabled`, `templates/catalog-daemonset.yaml`) works the same way with its own
ServiceAccount, the same `nodes: get, patch` ClusterRole and its own admission policy under the same `plateSolve.indexes.nodePolicy`
switch: it may change only its own node, the `aps/catalog-set` label and the `aps/catalog-progress` annotation. It pulls the catalog
OCI artifact with `wget` (48 tile bundles plus `manifest.json`), unpacks each bundle with a checked `tar` and verifies every tile against its sha256 in `manifest.json` before labelling the node.

## Reference catalog

Photometry compares your sources with a reference catalog of Gaia DR3 stars (with synthetic B V R I and SDSS g r i magnitudes), delivered as a
node-local, digest-verified copy. Three presets, chosen with `referenceCatalog.preset` (default `standard`):

| Preset | Stars down to | Size |
|---|---|---|
| `bright` | G <= 13 | TODO: measured at first build |
| `standard` (default) | G <= 15 | 36.9 million stars, 2.6 GB |
| `deep` | G <= 17 | 157.7 million stars, 11 GB |

**Licence and attribution.** The catalog redistributes Gaia DR3 data, including Gaia DR3 synthetic photometry (GSPC), under
[CC BY-SA 3.0 IGO](https://creativecommons.org/licenses/by-sa/3.0/igo/): credit and share-alike apply to the pack and to anything derived from it.
Every pack's `manifest.json` carries `licence` and `attribution`, and the OCI artifact has the annotations `org.opencontainers.image.licenses` and
`io.aps.catalog.attribution`. The credit text: "This work has made use of data from the European Space Agency (ESA) mission Gaia
(https://www.cosmos.esa.int/gaia), processed by the Gaia Data Processing and Analysis Consortium (DPAC,
https://www.cosmos.esa.int/web/gaia/dpac/consortium). Funding for the DPAC has been provided by national institutions, in particular the
institutions participating in the Gaia Multilateral Agreement." Keep it when you publish results or share the pack.

**Online.** Nothing to do: the catalog DaemonSet (`templates/catalog-daemonset.yaml`) pulls `ghcr.io/parsecpipeline/aps-catalog:<preset>`, verifies
every file, switches `/var/lib/aps/refcat/current` to it and labels the node `aps/catalog-set=<id>`. A node without that label has no catalog.
A release's `install.sh` pins the pack: unless you set `referenceCatalog.digest` (in a `-f` file or with `--set`), it passes the digest stamped
for the effective preset, so every node pulls exactly the pack that release names. Without a stamped digest (a development copy, or a bare
`helm install`) the digest stays empty and follows whatever the preset tag points to.

The catalog is published with the first release that ships packs. Until then the fetcher finds no artifact: nodes show the annotation
`aps/catalog-progress=catalog-not-published` and photometry reports "no reference catalog installed". Frames that recorded that stay uncalibrated
until photometry is run again on them: select them in the Library and run Photometry (one run per frame).

**Offline.** The pack is a separate artifact (format in `deploy/airgap/FORMAT.md`), downloaded next to the bundle, digest-verified and resumable:

```sh
sh install.sh --download-bundle ./aps-bundle --catalog standard           # connected machine; run it again to resume
sudo sh install.sh --airgap ./aps-bundle --catalog standard --domain aps.example.org --yes
```

Every `--airgap` install sets `referenceCatalog.source=preSeeded` (unless you set it), with or without `--catalog`: the catalog fetcher then
never contacts a registry (its NetworkPolicy allows only DNS and the API server) and only verifies, activates and labels a set already on the
node, re-checking with backoff (annotation `aps/catalog-progress=preseeded-missing...` while nothing is there), so a set copied in later is picked up
without a restart. With no digest pinned it uses the set `<hostPath>/current` points at.

`--airgap ... --catalog PRESET` checks the pack against its pinned digest, writes it into the node's catalog directory
(`referenceCatalog.hostPath`) in the layout the DaemonSet keeps, and sets `referenceCatalog.preset` and `referenceCatalog.digest`. The DaemonSet
then finds the set intact on disk, activates it and labels the node without any network access. A pack the script has no stamped digest for is refused
unless you pass `--catalog-digest sha256:...` (the digest `deploy/airgap/publish-catalog.sh` printed). An `--airgap` install without `--catalog`
warns that no catalog is seeded (photometry reports "no reference catalog installed" until one is). On a multi-node cluster seed each node (or let the nodes pull from a registry you mirror the artifact to).

**Disabled.** With `referenceCatalog.enabled=false` nothing is fetched or seeded and nothing is queued automatically; a photometry run started by hand reports "no reference catalog installed".

## Plans and quotas

By default every account is on the built-in `unlimited` plan and nothing is refused. To cap accounts, define plans in values
(`metering.plans`, a list of `{name, entitlements: [...]}`; the format and the feature names are commented in `values.yaml`) and set
`metering.defaultPlan`; the install fails when the default names no plan. Administrators assign plans on the Admin page. What is
measured and how a quota behaves: [metering.md](metering.md).

**Prices.** `metering.rates` (default `{}`, unrated) is a rate card: a `currency`, quoted decimal `prices` per feature and an
optional `platformFeeMonthly`. With it each account sees what its usage costs, a forecast for the month, and can set a monthly
spend limit; without it no money is shown anywhere. The format is commented in `values.yaml`; how costs are computed is in
[metering.md](metering.md#prices-costs-and-spend-limits).

## Monitoring

Metrics, JSON logs and request ids are always on; nothing scrapes them by default. `--with-monitoring` adds a bundled
VictoriaMetrics and Grafana (platform administrators sign in through the identity provider; the installer prints the URL). With an
external identity provider also pass `observability.bundled.grafana.oidc.*`. A cluster that already runs Prometheus uses
`metrics.serviceMonitor` instead. Details, traces and reading a request id: [observability.md](observability.md).

## Troubleshooting

| Symptom | What to do |
|---|---|
| Solve runs sit in `Pending` | no node is labelled with the index set yet. `kubectl get nodes -L aps/index-set` shows the label, `kubectl describe node <n>` the annotation `aps/index-progress` (`3/13` files, `fetch-failed: ...`, `insufficient-disk: ...`). Fetcher logs: `kubectl -n aps logs ds/aps-index-fetcher`. |
| Pods `Pending` with `unbound immediate PersistentVolumeClaims` | no default StorageClass: `--set global.storageClass=<name>` and re-run (delete the Pending PVCs first if they exist). |
| `ImagePullBackOff` on `ghcr.io/...` | the nodes cannot reach `ghcr.io` (proxy/firewall) or a package is private: pull-secrets via `--set 'global.imagePullSecrets[0].name=<secret>'`, or see the registry section. |
| `helm` reports `pending-install` / `pending-upgrade` | an earlier run was killed. `helm rollback aps -n aps` (earlier revision exists) or `helm uninstall aps -n aps`, then re-run. Nothing was deleted. |
| Install stops with "Argo Workflows CRDs already exist" | another Argo is on the cluster. This chart ships Argo v4 CRDs; installing overwrites them. Re-run with `--adopt-argo-crds` only if that is acceptable. |
| A node keeps an image under two names after switching registries | the kubelet image record gotcha: on that node `crictl rmi <both names>` (or `microk8s ctr images rm`) and let it pull again. Do not mix a registry-qualified and an imported tag of the same image on one node. |
| Uploads fail with 413 | the file is over `uploads.maxFileSize` (default 64g), or a proxy in front of Traefik caps request bodies below the part size (`uploads.partSize`). |
| Uploads or event streams are cut after 60 s | the entrypoint timeouts of a Traefik you reuse: see "Timeouts on a Traefik you reuse". |
| The install stops with "Traefik ... has no entrypoint \"identity\" on port ..." | `--no-traefik-changes` was given, or that Traefik is not Helm-installed / k3s's: make the change it prints (argument + published port), then re-run. See One host name only. |
| Sign-in redirects to `https://<host>:<port>` and nothing answers | the identity port is not mapped: with `tls.mode=upstream` your TLS proxy / tunnel must forward that public port to Traefik's `identity` entrypoint (the installer prints the exact mapping); otherwise the port is not open on the node (firewall). |
| `helm` fails with "a Traefik controller is already running" | a plain `helm install` found another Traefik: add `--set traefik.install=false` (or use `install.sh`, which decides). |
| The install finished but the printed URL does not open | the script checked apsd through a port-forward and warned that the Traefik address does not answer from the installing machine: check DNS/firewall and that Traefik has an address (`kubectl get svc -A -l app.kubernetes.io/name=traefik`), or use the `port-forward` command it prints. |
| The page redirects to the identity provider and the browser cannot resolve `id.<host>` | both names must resolve for the browser: DNS, `/etc/hosts`, or the `sslip.io` default. `*.localhost` and `*.localtest.me` resolve to loopback. |
| Sign-in fails with "sign-ups are closed" | `identity.enrollment=first-user` and someone already signed in: an administrator sets the mode to `open` or `invite` (`PUT /v1/admin/enrollment`), or sign in with the first account. |
| the API, orchestrator or argo-server `Pending`/`CreateContainerConfigError` right after install | they wait for the Secrets the bootstrap Job writes: `kubectl -n aps get job -l app.kubernetes.io/component=identity-bootstrap`, `kubectl -n aps logs job -l app.kubernetes.io/component=identity-bootstrap`, `kubectl -n aps get pods -l app.kubernetes.io/name=zitadel`. |
| `helm` fails: `idp.zitadel.configmapConfig.ExternalDomain is ... but the identity host is ...` | the host values disagree: regenerate them with `deploy/helm/identity-values.sh` (or let `install.sh` do it). |
| `helm upgrade` fails on Zitadel's `init`/`setup` Job ("field is immutable") | delete the two finished Jobs first (`kubectl -n aps delete job aps-zitadel-init aps-zitadel-setup`); `install.sh` does this for you. |
| `install.sh` hangs waiting for the Traefik Service | a `LoadBalancer` Service on a cluster without a load balancer never gets an address: `--set traefikController.service.spec.type=NodePort` (and re-run), or install a load balancer. |
| Postgres (`aps-postgres-0`) never becomes ready, its log shows it stuck in recovery, or `pg_ctl` fails with "Permission denied"; the install never finishes (Ubuntu 26.04, k3s) | see "AppArmor: signals blocked inside containers (Ubuntu 26.04)" below. |

### AppArmor: signals blocked inside containers (Ubuntu 26.04)

Symptom: on Ubuntu 26.04 with k3s the install never becomes ready. Postgres's entrypoint cannot stop its temporary server
(`pg_ctl` stop: "Permission denied"), so postgres stays in recovery mode and every pod that depends on it waits. `dmesg` shows

    apparmor="DENIED" operation="signal" profile="cri-containerd.apparmor.d" ... peer="cri-containerd.apparmor.d//&unconfined"

Cause: that kernel sets `kernel.apparmor_restrict_unprivileged_unconfined=1`, which turns runc's profile switch into a stack, so container
processes carry the label `cri-containerd.apparmor.d//&unconfined`. The default profile that containerd generates only lets
`cri-containerd.apparmor.d` signal and ptrace itself, so processes inside one container cannot signal each other. containerd fixed it
(containerd#14487, in 2.3.8 and 2.4.3), but no k3s release ships that yet (k3s#15079; k3s v1.34.13+k3s1 has containerd 2.3.7).

What `install.sh` does: it never changes host security policy, which is the operator's call. On a host where AppArmor is enabled,
`apparmor_parser` is present, that sysctl is `1`, and `/etc/apparmor.d/cri-containerd.apparmor.d` is missing or lacks the fixed rule
(`//&unconfined`), it stops with exit code 2 before installing or using k3s (with `--bootstrap`, with `--airgap`, and on an existing
k3s host), and prints these two options. A cluster that is not k3s on this host (no k3s kubeconfig, no `k3s` binary) is not checked.

Option 1, keep the hardening (as root): install containerd's fixed default profile. containerd generates its profile only when none of that
name is loaded, so this one is used; `apparmor.service` loads it again at every boot.

```sh
sudo tee /etc/apparmor.d/cri-containerd.apparmor.d >/dev/null <<'EOF'
# containerd's default profile with the stacking fix (containerd#14487), rendered from containerd v2.3.8 contrib/apparmor/template.go
# (AppArmor 3+, abi 3.0, daemon profile unconfined); remove once k3s ships containerd >= 2.3.8 (k3s#15079).
abi <abi/3.0>,

#include <tunables/global>

profile cri-containerd.apparmor.d flags=(attach_disconnected,mediate_deleted) {
  #include <abstractions/base>

  network,
  # Disallow AF_ALG (Linux kernel crypto API); see https://copy.fail/
  deny network alg,
  # Disallow AF_VSOCK to prevent host/guest communication.
  deny network vsock,
  capability,
  file,
  umount,
  # Host (privileged) processes may send signals to container processes.
  signal (receive) peer=unconfined,
  # runc may send signals to container processes.
  signal (receive) peer=runc,
  # crun may send signals to container processes.
  signal (receive) peer=crun,
  # Manager may send signals to container processes.
  signal (receive) peer=unconfined,
  # Container processes may send signals amongst themselves.
  signal (send,receive) peer=cri-containerd.apparmor.d,
  # With kernel.apparmor_restrict_unprivileged_unconfined=1, an unprivileged
  # profile change is converted to stacking, producing "cri-containerd.apparmor.d//&unconfined".
  # Allow signals to peers with this stacked label as well.
  signal (send,receive) peer=cri-containerd.apparmor.d//&unconfined,

  deny @{PROC}/* w,   # deny write for all files directly in /proc (not in a subdir)
  # deny write to files not in /proc/<number>/** or /proc/sys/**
  deny @{PROC}/{[^1-9/],[^1-9/][^0-9/],[^1-9s/][^0-9y/][^0-9s/],[^1-9/][^0-9/][^0-9/][^0-9/]*}/** w,
  deny @{PROC}/sys/[^k]** w,  # deny /proc/sys except /proc/sys/k* (effectively /proc/sys/kernel)
  deny @{PROC}/sys/kernel/{?,??,[^s][^h][^m]**} w,  # deny everything except shm* in /proc/sys/kernel/
  deny @{PROC}/sysrq-trigger rwklx,
  deny @{PROC}/kcore rwklx,

  deny mount,

  deny /sys/[^f]*/** wklx,
  deny /sys/f[^s]*/** wklx,
  deny /sys/fs/[^c]*/** wklx,
  deny /sys/fs/c[^g]*/** wklx,
  deny /sys/fs/cg[^r]*/** wklx,
  deny /sys/firmware/** rwklx,
  deny /sys/devices/virtual/powercap/** rwklx,
  deny /sys/kernel/security/** rwklx,

  # allow processes within the container to trace each other,
  # provided all other LSM and yama setting allow it.
  ptrace (trace,tracedby,read,readby) peer=cri-containerd.apparmor.d,
  # Same stacked-label peer as the signal rule above.
  ptrace (trace,tracedby,read,readby) peer=cri-containerd.apparmor.d//&unconfined,
}
EOF
sudo apparmor_parser -r /etc/apparmor.d/cri-containerd.apparmor.d
```

Then restart the affected pods (`kubectl -n aps rollout restart deploy,statefulset`), because running containers keep the old profile until
they are recreated, and re-run the installer. k3s itself need not be restarted. The same text is containerd v2.3.8
`contrib/apparmor/template.go` rendered for AppArmor 3+.

Option 2: `sudo sysctl -w kernel.apparmor_restrict_unprivileged_unconfined=0` (persist it in `/etc/sysctl.d/`). That also fixes it, but it
weakens the host's hardening for every program, not only containers, so option 1 is preferred.

Already handled it differently (for example a custom runc profile)? Re-run with `APS_SKIP_APPARMOR_CHECK=1` to skip the check.

Remove the profile once the k3s you run bundles containerd 2.3.8 or newer: delete the file and `sudo apparmor_parser -R` it.

## Existing index directories

* `plateSolve.indexes.hostPath` may point at a directory that already holds the index files (for example one you filled by
  hand): the fetcher then verifies each file against the mirror and downloads nothing for complete ones. The directory
  must be owned by root (`chown root:root`, mode 755): the fetcher runs as root without `CAP_DAC_OVERRIDE` and otherwise cannot
  write its `.set-<id>` marker (it logs `cannot write` and retries). Marking a very large set complete takes a while on a
  slow disk because every file is checked.

## Air-gapped and mirrored installs

Everything is a parameter. Mirror the ten images (`apsd web pg-sphere solve extract-meta stack calibrate render reftool index-fetcher`, named
`aps-<name>:<version>`), `rustfs/rustfs:1.0.4` and the Argo images
(`quay.io/argoproj/workflow-controller`, `argocli`, `argoexec`, `argo-workflows-crdinstaller` at the Argo version of the chart) into
your registry, then:

```sh
sh install.sh --chart ./aps-<version>.tgz \
  --set global.imageRegistry=registry.example.org/aps \
  --set objectStore.incluster.image.repository=registry.example.org/mirror/rustfs \
  --set argo-workflows.images.tag=<argo version> ...   # plus the subchart image repositories
```

Download the chart tarball and its `.sha256` from the release, or `helm pull oci://ghcr.io/parsecpipeline/charts/aps --version <v>`, and
pass it with `--chart` (local file) or host both files yourself and use `--chart-url https://mirror/aps-<v>.tgz` (the `.sha256` sibling is
required and verified, or pin it with `--chart-sha256 <hex from the release>`; the pin is the stronger check because the sibling
comes from the same server as the chart). For the index files set `plateSolve.indexSource.baseURL=https://mirror.example.org` (an internal mirror with the
same `4100/` layout), or `plateSolve.indexSource.mode=preSeeded` after copying the files onto the nodes yourself. An OCI registry or a
chart server without TLS needs `--plain-http`.

### Offline install from a bundle

On a connected machine: `sh install.sh --download-bundle ./aps-bundle` (curl and sha256sum only; format in `deploy/airgap/FORMAT.md`). Copy
`./aps-bundle` and the same `install.sh` to the target host, then:

```sh
sudo sh install.sh --airgap ./aps-bundle --bootstrap --domain aps.example.org --yes    # bare host: k3s from the bundle
sh install.sh --airgap ./aps-bundle --domain aps.example.org                           # existing k3s or microk8s on this host
```

The installer verifies the bundle (root digest stamped into this `install.sh`, then every blob; a corrupt or partial download is refused),
loads every image into the node's containerd under its original name, uses the bundled Helm and chart, copies the `wide` astrometry index
preset into the node's index directory (the index fetcher then only verifies; `plateSolve.indexSource.mode=preSeeded` is set for you) and
pulls nothing (`global.imagePullPolicy=IfNotPresent`). `--bootstrap` installs the k3s version this installer pins from the bundled binary
and image tarball, each checked against a checksum pinned in the script. There is no sslip.io name offline: give `--domain`, `--url` or
`--set routes.host`. Images and indexes are loaded on the host that runs the installer only; on a multi-node cluster repeat it per node or
use `--registry HOST` (skopeo pushes each image to `HOST/<repository>`, original registry host dropped; point the nodes' containerd
registry mirrors at it).

#### Larger index sets (`--indexes`)

The bundle carries the `wide` preset only. The wider sets are separate artifacts (`<owner>/aps-indexes:wide|5200-lite|full`, ~4.6 GB and ~34 GB for the
last two; format in `deploy/airgap/FORMAT.md`), fetched per file, digest-verified and resumable, into the same directory as the bundle:

```sh
sh install.sh --download-bundle ./aps-bundle --indexes 5200-lite        # connected machine; run it again to resume
sudo sh install.sh --airgap ./aps-bundle --indexes 5200-lite --domain aps.example.org --yes
```

`--airgap ... --indexes SET` copies that set (not the bundled wide files) into the node's index directory and applies the chart's profile for it
(`profiles/index-5200lite.yaml`, `profiles/index-full.yaml`), so the chart provisions exactly the files that were seeded. Other selections
(`plateSolve.preset=telescope`, a custom list) must still be copied onto the nodes by hand.

A set's manifest is never trusted by its tag. Each release's `install.sh` carries the manifest digests of the sets published with it
(`# @index-set-digests`), the manifest is fetched by that digest and refused unless its bytes hash to it, every file is then checked against the
digest the manifest lists, and `--airgap` checks the carried manifest against the same digest again before it seeds anything. A set the script has
no digest for (a development copy, a set published after the release) is refused unless you pin it yourself with `--indexes-digest sha256:...`
(the digest `deploy/airgap/publish-indexes.sh` printed). There is no flag or environment variable that skips a verification.

#### What is verified, and what is not

- The bundle: its root digest is stamped into the release's `install.sh`; every blob must hash to its name. Download and install both check it.
- The index sets and the reference catalog packs: as above, through the stamped (or given) manifest digest.
- k3s: the binary and image tarball against the checksums pinned in the script.
- Not verified: the `install.sh` you start with (fetch it over TLS from the release you trust, or check its published checksum), and the host's own
  OS. The downloader speaks TLS to the registry with certificate verification always on; nothing is stored in `~/.docker` or any credential file.

#### Hosts reached by IP address

With `--url http://<ip>` there is no host name for the identity provider or Argo. On such a host the Argo UI (which needs its own name for
single sign-on) is switched off and the installer says why; use `--domain` (with your own DNS or `/etc/hosts` entries) to have it. Nothing offline is
rewritten to an sslip.io name.

#### Time and addresses

An air-gapped host still needs a correct clock and an address. The offline smoke's egress block lets the host's own DHCP (udp 67) and NTP
(udp 123, NTS key exchange tcp 4460) traffic through, because a site runs its own servers for those; pods cannot use that exemption. Point
the host at your site's DHCP and NTP servers (or set a static address and run chrony against a local source); a clock that drifts breaks TLS
and token expiry inside the cluster.

The first step is the only one that needs a network. A typical end-to-end run, and what you can check afterwards:

```sh
# 1. connected machine: download (the digest is stamped into the release's install.sh; --bundle-digest overrides it)
sh install.sh --download-bundle ./aps-bundle
tar cf aps-offline.tar aps-bundle install.sh                    # 2. carry it (disk, transfer appliance) to the target
tar xf aps-offline.tar && sudo sh install.sh --airgap ./aps-bundle --bootstrap --url http://<node-ip> --domain-mode single-host --yes   # 3.
```

What is verified: every release CI run installs this way on a disposable VM with all outbound traffic blocked (`offline-smoke`:
`deploy/smoke/vm/offline-smoke.sh`). The VM keeps only loopback, the cluster's own pod and service ranges, its management interface and the CI
server. The bundle is built from that commit's images in a throwaway local registry, downloaded while the network is still up, then the network is
cut, the host is reset to bare, `install.sh --airgap --bootstrap` installs k3s and the platform, and the whole acceptance smoke runs (register, upload,
plate solve against the bundled `wide` index preset, metadata, search, stack, calibrate, render, re-run, uninstall and reinstall, purge). The job fails
when the kernel firewall counted even one dropped packet, and prints the destinations it logged. To check your own host the same way, block
egress, install, and read the firewall counter: `deploy/smoke/vm/egress-block.sh on --allow-if <your-management-interface>` ... `report` ... `off`
(it removes itself after a timeout, 120 minutes by default).
