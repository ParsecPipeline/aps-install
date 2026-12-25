#!/bin/sh
# Astro Pixel Platform installer / upgrader: a thin, safe wrapper around the `aps` Helm chart.
#
#   curl -sfL https://raw.githubusercontent.com/parsecpipeline/aps-install/main/install.sh | sh -
#   curl -sfL <url>/install.sh | sh -s -- --values my-values.yaml --set routes.host=aps.example.org
#
# Re-running it is the upgrade: `helm upgrade --install` keeps the generated Secret, the Postgres/object-store
# volumes and the node-local astrometry indexes. POSIX sh. Never uses sudo, never edits your kubeconfig, never
# writes outside a mktemp directory (removed on exit).
#
# Bare Linux host with no Kubernetes? The opt-in `--bootstrap` flag installs single-node k3s first (run as root):
#   curl -sfL <url>/install.sh | sudo sh -s -- --bootstrap --yes
# Without the flag this script never installs Kubernetes.
#
# Exit codes: 0 ok | 2 preflight / usage | 3 helm failed (or the change to a reused Traefik failed) | 4 timed out waiting for
# the app, or sign-in cannot work (the identity provider is not served).

# Defaults rewritten at publish time by deploy/ci/package-chart.sh (aps_stamp_defaults); the committed values are the
# "latest published chart" defaults.
DEFAULT_CHART_URL="oci://ghcr.io/parsecpipeline/charts/aps" # @chart-url
DEFAULT_VERSION="0.22.1" # @version
BRAND_NAME="Astro Pixel Platform" # @brand-name (generated from brand.yaml by deploy/helm/sync-brand.sh; this script is published alone)

# --bootstrap (opt-in): single-node k3s. The pinned version, and the sha256 of the official installer script AT THAT
# TAG, live here on purpose (a checksum fetched from the host that serves the script proves nothing). The script is
# taken from the k3s repository tag, not from get.k3s.io, because get.k3s.io serves the moving master copy and can
# never match a pinned checksum; it is the same script, and it verifies the k3s binary against the release's own
# checksum file. Another version needs APS_K3S_INSTALL_SHA256 (the sha256 of that tag's install.sh).
PINNED_K3S_VERSION="v1.34.13+k3s1"
K3S_INSTALL_SHA256_PINNED="40b487f0d8ef4f5d1bf422e7bb6228cc7789c40ecc66c5ab067d396bbee9816e"
# The same release's binary and airgap image tarball (linux/amd64), from its sha256sum-amd64.txt; the offline bundle ships them
# (deploy/airgap/publish-bundle.sh verifies both against these before publishing; --airgap --bootstrap uses them).
K3S_BINARY_SHA256_PINNED="b9a7c47aab81db66d0253378ddea0d06f8a6dca4dace7a26db3f00fa2f0e3717"
K3S_AIRGAP_SHA256_PINNED="c10a9f07c357cfc41488f29c15872621ac8664c9864b3d1148a10155c9a1c2ff"

usage() {
  cat <<'USAGE'
Usage: install.sh [flags]

  --namespace, -n NS     target namespace (default aps; env APS_NAMESPACE)
  --release NAME         Helm release name (default aps; env APS_RELEASE)
  --values, -f FILE      Helm values file, repeatable (env APS_VALUES, space-separated)
  --set K=V              Helm --set, repeatable
  --chart DIR|TGZ        install a local chart directory or packaged chart (env APS_CHART)
  --chart-url URL        https://...tgz (a .sha256 sibling is required and verified) or oci://... (env APS_CHART_URL);
                         http:// is refused unless --plain-http is given
  --chart-sha256 HEX     expected sha256 of the chart tgz (--chart TGZ or --chart-url https://...tgz); when given, the
                         .sha256 sibling is not needed (env APS_CHART_SHA256)
  --version V            chart version (OCI references; env APS_VERSION)
  --helm-version V       pinned helm to download when none >= 3.14 is on PATH (default v3.19.0; env APS_HELM_VERSION)
  --context NAME         kubectl/helm context (env APS_CONTEXT; KUBECONFIG is honoured)
  --timeout DUR          helm --wait / readiness budget (default 15m; env APS_TIMEOUT)
  --wait-indexes[=DUR]   also wait (default 30m) for every eligible node to hold the astrometry indexes (with
                         referenceData.mode=volume: for the refdata-populate Job to fill the shared volume);
                         without it the install only reports index progress and never blocks on it
  --domain NAME          the public name; every other name is derived from it (sets routes.host and domain.name)
  --domain-mode MODE     subdomains (default with --domain): app on NAME, id.NAME, files.NAME (pixels, a separate origin), argo.NAME;
                         single-host: one name, pixels under /<bucket>/ on it (limited origin isolation). Without --domain, the
                         mode applies to the default (or routes.host) name: subdomains adds files.<name> only
  --enrollment MODE      who may create an account: first-user (default), open, closed or invite (identity.enrollment)
  --url URL              the address users will open, overriding Traefik discovery (env APS_URL)
  --plain-http           the chart source speaks plain HTTP: an OCI registry, or an http:// --chart-url (a local/lab
                         server; env APS_PLAIN_HTTP=1)
  --download-bundle DIR  on a connected machine (needs only curl and sha256sum): download this release's offline bundle (images,
                         chart, Helm, k3s files; format in deploy/airgap/FORMAT.md) into DIR as an OCI image layout, every byte
                         verified against the bundle digest stamped into this script. --version V picks another release and then
                         needs --bundle-digest sha256:... (also required for unstamped development copies; env APS_BUNDLE_DIGEST)
  --indexes SET          with --download-bundle: also fetch the astrometry index set (wide | 5200-lite | full; the aps-indexes artifact,
                         deploy/airgap/FORMAT.md) into DIR/indexes/SET, digest-verified and resumable (env APS_INDEXES_REPO). With --airgap:
                         seed this node's index directory from that set instead of the bundled wide files, and apply the set's chart profile
  --indexes-digest D     the manifest digest (sha256:...) the index set must have: required for a set this script has no stamped digest
                         for (development copies, unreleased sets); env APS_INDEXES_DIGEST. Never a way to skip verification
  --catalog PRESET       with --download-bundle: also fetch the reference catalog (bright | standard | deep; the aps-catalog artifact,
                         deploy/airgap/FORMAT.md) into DIR/catalog/PRESET, digest-verified and resumable (env APS_CATALOG_REPO). With --airgap:
                         seed this node's catalog directory (referenceCatalog.hostPath) from it and pin referenceCatalog.digest, so the
                         catalog DaemonSet needs no network
  --catalog-digest D     the manifest digest (sha256:...) the catalog pack must have: required for a pack this script has no stamped digest
                         for (development copies, unreleased packs); env APS_CATALOG_DIGEST. Never a way to skip verification
  --airgap DIR           install with no internet from a bundle written by --download-bundle: verifies the bundle (digest stamped into
                         this script, every blob), loads the images into k3s or microk8s on this host (or --registry), uses the bundled
                         Helm and chart, seeds the wide astrometry indexes (plateSolve.indexSource.mode=preSeeded) and never pulls an
                         image. Needs --domain, --url or --set routes.host (there is no sslip.io offline); --bootstrap installs k3s
                         from the bundle. Only this node is loaded/seeded: repeat on other nodes or use --registry
  --registry HOST        with --airgap: push the images (skopeo) to HOST/<name> instead of importing them; the cluster must then pull the
                         original names from it (containerd registry mirror)
  --bootstrap            bare Linux host with no reachable Kubernetes: first install single-node k3s (pinned version,
                         checksum-verified installer, its bundled Traefik is the ingress), wait for the node, use
                         /etc/rancher/k3s/k3s.yaml, then install normally. Needs root (curl ... | sudo sh -s -- --bootstrap).
                         A reachable cluster is left alone. Opt-in: without it Kubernetes is never installed (env APS_BOOTSTRAP=1)
  --k3s-version V        k3s release for --bootstrap (default pinned v1.34.13+k3s1; another version needs
                         APS_K3S_INSTALL_SHA256 = sha256 of that tag's install.sh; env APS_K3S_VERSION)
  --with-monitoring      also install VictoriaMetrics and Grafana (metrics, dashboards); sign in to Grafana with the same account
                         (platform administrators only). Sets observability.bundled.enabled=true
  --yes, -y              do not ask for confirmation (env APS_ASSUME_YES=1)
  --dry-run              pass --dry-run to helm (nothing is installed)
  --no-identity-values   do not generate the identity host values (routes.host, identity.host, the Zitadel external domain and the
                         Argo SSO settings): you pass them yourself (deploy/helm/identity-values.sh writes them; see docs/install.md)
  --no-traefik-changes   never modify a Traefik you reuse: when identity.host has its own port (one host name) and that Traefik lacks
                         the `identity` entrypoint, stop before installing and print the exact change instead (env APS_NO_TRAEFIK_CHANGES=1)
  --adopt-argo-crds      proceed although Argo Workflows CRDs already exist on the cluster (they will be
                         overwritten with this chart's Argo version)
  --help, -h             this text

Names: the app needs a public host name (the identity provider redirects browsers back to it) and the bundled identity
provider its own, next to it (id.<host>). Give one with --set routes.host=aps.example.org (and --set routes.port=8080 /
tls.mode=... when they apply); without one this script uses aps.<node address>.sslip.io (public wildcard DNS) when it can find
the address. Upgrades keep the host the release already has.

Traefik: the app is published through Traefik (IngressRoutes). Before installing, this script looks for a running Traefik
(its CRDs plus a controller): found -> it is reused (traefik.install=false), none -> the chart installs one (true). The
decision is printed. Force it with --set traefik.install=true|false. With one host name (--set identity.host=HOST:PORT) a
reused Traefik needs an entrypoint named identity on that port: this script adds it (a Helm-installed Traefik is upgraded with
`helm upgrade --reuse-values`; k3s's bundled one gets a HelmChartConfig) and says so; --no-traefik-changes turns that into an error
with the exact instruction. --url https://NAME with no tls.mode and no in-cluster certificate means tls.mode=upstream (TLS ends in
front of the cluster); the port mapping the TLS proxy or tunnel then needs is printed at the end.

Exit codes: 0 ok, 2 preflight or usage, 3 helm failed, 4 timed out waiting for the app or sign-in cannot work.
USAGE
}

# ---------------------------------------------------------------- small helpers
say() { printf '%s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die() { # die CODE MSG...
  _c="$1"; shift
  printf '%s: %s\n' "${PROG:-install.sh}" "$*" >&2
  exit "$_c"
}

# sq STRING: single-quote STRING for safe re-use with eval.
sq() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }

# Seconds from 90s | 15m | 2h | 45 (bare = seconds).
dur_secs() {
  case "$1" in
    *[!0-9smh]*|"") return 1 ;;
    *s) _n="${1%s}"; _m=1 ;;
    *m) _n="${1%m}"; _m=60 ;;
    *h) _n="${1%h}"; _m=3600 ;;
    *) _n="$1"; _m=1 ;;
  esac
  case "$_n" in ""|*[!0-9]*) return 1 ;; esac
  echo $((_n * _m))
}

TMP=""
PF_PID=""
cleanup() {
  [ -z "$PF_PID" ] || kill "$PF_PID" 2>/dev/null
  [ -z "$TMP" ] || rm -rf "$TMP"
}

# ---------------------------------------------------------------- argument parsing
NS="${APS_NAMESPACE:-aps}"
REL="${APS_RELEASE:-aps}"
CHART="${APS_CHART:-}"
CHART_URL="${APS_CHART_URL:-}"
CHART_SHA256="${APS_CHART_SHA256:-}"
VERSION="${APS_VERSION:-$DEFAULT_VERSION}"
HELM_VERSION="${APS_HELM_VERSION:-}"   # default: PINNED_HELM_VERSION (see ensure_helm)
CTX="${APS_CONTEXT:-}"
TIMEOUT="${APS_TIMEOUT:-15m}"
URL_OVERRIDE="${APS_URL:-}"
ASSUME_YES="${APS_ASSUME_YES:-}"
WAIT_INDEXES=0
DRY_RUN=""
ADOPT_CRDS=""
NO_IDENTITY_VALUES=""
NO_TRAEFIK_CHANGES="${APS_NO_TRAEFIK_CHANGES:-}"
TRAEFIK_CHART_REPO="${APS_TRAEFIK_CHART_REPO:-https://traefik.github.io/charts}"   # the official Traefik chart repository (mirrors: set this)
PROBE_WAIT="${APS_PROBE_WAIT:-30}"                                                  # seconds the sign-in probes keep trying
TRAEFIK_REUSED=""; TRAEFIK_CTL=""; TLS_INFERRED=""; SEC_VALUES=""
PLAIN_HTTP="${APS_PLAIN_HTTP:-}"
BOOTSTRAP="${APS_BOOTSTRAP:-}"
K3S_VERSION="${APS_K3S_VERSION:-}"
K3S_KUBECONFIG="${APS_K3S_KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"   # APS_K3S_KUBECONFIG is a test seam
BOOT_WAIT="${APS_BOOTSTRAP_WAIT:-300}"                                # seconds per bootstrap wait (test seam)
BOOTSTRAPPED=""                                                       # k3s-installed | k3s-existing
DOMAIN=""; DOMAIN_MODE=""; ENROLLMENT=""; WITH_MONITORING=""
HELM_USER=""   # user -f/--set flags, shell-quoted, in the order given
HELM_BASE_URL="${APS_HELM_BASE_URL:-https://get.helm.sh}"
TTY_DEV="${APS_TTY:-/dev/tty}"   # APS_TTY is a test seam
POLL="${APS_POLL_INTERVAL:-2}"
UNINSTALL_URL="https://raw.githubusercontent.com/parsecpipeline/aps-install/main/uninstall.sh"

add_user() { HELM_USER="$HELM_USER $(sq "$1")"; }

parse_args() {
  for _f in ${APS_VALUES:-}; do add_user "-f"; add_user "$_f"; done
  while [ $# -gt 0 ]; do
    case "$1" in
      --namespace|-n) [ $# -ge 2 ] || die 2 "$1 needs a value"; NS="$2"; shift 2 ;;
      --release) [ $# -ge 2 ] || die 2 "--release needs a value"; REL="$2"; shift 2 ;;
      --values|-f) [ $# -ge 2 ] || die 2 "$1 needs a value"; add_user "-f"; add_user "$2"; shift 2 ;;
      --set) [ $# -ge 2 ] || die 2 "--set needs a value"; add_user "--set"; add_user "$2"; shift 2 ;;
      --chart) [ $# -ge 2 ] || die 2 "--chart needs a value"; CHART="$2"; shift 2 ;;
      --chart-url) [ $# -ge 2 ] || die 2 "--chart-url needs a value"; CHART_URL="$2"; shift 2 ;;
      --chart-sha256) [ $# -ge 2 ] || die 2 "--chart-sha256 needs a value"; CHART_SHA256="$2"; shift 2 ;;
      --version) [ $# -ge 2 ] || die 2 "--version needs a value"; VERSION="$2"; shift 2 ;;
      --helm-version) [ $# -ge 2 ] || die 2 "--helm-version needs a value"; HELM_VERSION="$2"; shift 2 ;;
      --context) [ $# -ge 2 ] || die 2 "--context needs a value"; CTX="$2"; shift 2 ;;
      --timeout) [ $# -ge 2 ] || die 2 "--timeout needs a value"; TIMEOUT="$2"; shift 2 ;;
      --url) [ $# -ge 2 ] || die 2 "--url needs a value"; URL_OVERRIDE="$2"; shift 2 ;;
      --wait-indexes) WAIT_INDEXES=1800; shift ;;
      --wait-indexes=*) WAIT_INDEXES="$(dur_secs "${1#*=}")" || die 2 "bad --wait-indexes duration: ${1#*=}"; shift ;;
      --domain) [ $# -ge 2 ] || die 2 "--domain needs a value"; DOMAIN="$2"; shift 2 ;;
      --domain-mode) [ $# -ge 2 ] || die 2 "--domain-mode needs a value"; DOMAIN_MODE="$2"; shift 2 ;;
      --with-monitoring) WITH_MONITORING=1; shift ;;
      --enrollment) [ $# -ge 2 ] || die 2 "--enrollment needs a value"; ENROLLMENT="$2"; shift 2 ;;
      --yes|-y) ASSUME_YES=1; shift ;;
      --dry-run) DRY_RUN=1; shift ;;
      --no-identity-values) NO_IDENTITY_VALUES=1; shift ;;
      --no-traefik-changes) NO_TRAEFIK_CHANGES=1; shift ;;
      --adopt-argo-crds) ADOPT_CRDS=1; shift ;;
      --plain-http) PLAIN_HTTP=1; shift ;;
      --download-bundle) [ $# -ge 2 ] || die 2 "--download-bundle needs a directory"; DOWNLOAD_BUNDLE="$2"; shift 2 ;;
      --bundle-digest) [ $# -ge 2 ] || die 2 "--bundle-digest needs a value"; BUNDLE_DIGEST="$2"; BUNDLE_DIGEST_GIVEN=1; shift 2 ;;
      --indexes-digest) [ $# -ge 2 ] || die 2 "--indexes-digest needs a value"; INDEXES_DIGEST="$2"; shift 2 ;;
      --indexes) [ $# -ge 2 ] || die 2 "--indexes needs a set name"; INDEXES_SET="$2"; valid_index_set "$INDEXES_SET" || die 2 "--indexes: unknown set '$INDEXES_SET' (wide | 5200-lite | full)"; shift 2 ;;
      --catalog-digest) [ $# -ge 2 ] || die 2 "--catalog-digest needs a value"; CATALOG_DIGEST="$2"; shift 2 ;;
      --catalog) [ $# -ge 2 ] || die 2 "--catalog needs a preset name"; CATALOG_PRESET="$2"; valid_catalog_preset "$CATALOG_PRESET" || die 2 "--catalog: unknown preset '$CATALOG_PRESET' (bright | standard | deep)"; shift 2 ;;
      --airgap) [ $# -ge 2 ] || die 2 "--airgap needs the bundle directory"; AIRGAP="$2"; shift 2 ;;
      --registry) [ $# -ge 2 ] || die 2 "--registry needs a host[:port]"; REG_HOST="$2"; shift 2 ;;
      --bootstrap) BOOTSTRAP=1; shift ;;
      --k3s-version) [ $# -ge 2 ] || die 2 "--k3s-version needs a value"; K3S_VERSION="$2"; shift 2 ;;
      --help|-h) usage; exit 0 ;;
      *) usage >&2; die 2 "unknown argument: $1" ;;
    esac
  done
  case "$DOMAIN_MODE" in ""|subdomains|single-host) ;; *) die 2 "--domain-mode must be subdomains or single-host, got: $DOMAIN_MODE" ;; esac
  case "$ENROLLMENT" in ""|first-user|open|closed|invite) ;; *) die 2 "--enrollment must be first-user, open, closed or invite, got: $ENROLLMENT" ;; esac
  case "$DOMAIN" in *[!A-Za-z0-9.-]*) die 2 "--domain must be a plain host name (letters, digits, dots, dashes), got: $DOMAIN" ;; esac
  if [ -n "$DOMAIN" ]; then
    _rh="$(set_value routes.host)"
    { [ -z "$_rh" ] || [ "$_rh" = "$DOMAIN" ]; } || die 2 "--domain $DOMAIN and --set routes.host=$_rh disagree: use one of them"
    [ -n "$_rh" ] || { add_user "--set"; add_user "routes.host=$DOMAIN"; }
    add_user "--set"; add_user "domain.name=$DOMAIN"
  fi
  [ -z "$DOMAIN_MODE" ] || { add_user "--set"; add_user "domain.mode=$DOMAIN_MODE"; }
  [ -z "$ENROLLMENT" ] || { add_user "--set"; add_user "identity.enrollment=$ENROLLMENT"; }
  [ -z "$WITH_MONITORING" ] || { add_user "--set"; add_user "observability.bundled.enabled=true"; }
  [ -z "$AIRGAP" ] || [ -z "$DOWNLOAD_BUNDLE" ] || die 2 "--airgap installs from a bundle and --download-bundle fetches one: run them on different machines"
  [ -n "$AIRGAP" ] || [ -z "$REG_HOST" ] || die 2 "--registry only applies to --airgap"
  TIMEOUT_S="$(dur_secs "$TIMEOUT")" || die 2 "bad --timeout duration: $TIMEOUT (use 90s, 15m, 1h)"
  if [ -n "$BOOTSTRAP" ] && [ -n "$CTX" ]; then
    die 2 "--bootstrap installs a new local k3s cluster and cannot be combined with --context (that names an existing cluster)"
  fi
}

# ---------------------------------------------------------------- kubectl / helm wrappers
# stdin is detached: when piped from curl, stdin IS this script and no child may read it.
kc() { kubectl ${CTX:+--context "$CTX"} "$@" </dev/null; }
hm() { "$HELM" ${CTX:+--kube-context "$CTX"} "$@" </dev/null; }

# ---------------------------------------------------------------- helm bootstrap
# >>> shared:helm-bootstrap (byte-identical in install.sh and uninstall.sh; a test enforces it)
# Pinned helm (used only when no helm >= 3.14 is on PATH). The sha256 values are from get.helm.sh and live HERE on
# purpose: a checksum fetched from the same host as the binary proves nothing.
PINNED_HELM_VERSION="v3.19.0"
HELM_SHA256_linux_amd64="a7f81ce08007091b86d8bd696eb4d86b8d0f2e1b9f6c714be62f82f96a594496"
HELM_SHA256_linux_arm64="440cf7add0aee27ebc93fada965523c1dc2e0ab340d4348da2215737fc0d76ad"
HELM_SHA256_darwin_amd64="09a108c0abda42e45af172be65c49125354bf7cd178dbe10435e94540e49c7b9"
HELM_SHA256_darwin_arm64="31513e1193da4eb4ae042eb5f98ef9aca7890cfa136f4707c8d4f70e2115bef6"

mk_tmp() {
  [ -n "$TMP" ] || TMP="$(mktemp -d "${TMPDIR:-/tmp}/aps-install.XXXXXX")" || die 2 "cannot create a temporary directory"
}

helm_ok() { # helm_ok BIN: v3 >= 3.14
  _v="$("$1" version --template '{{.Version}}' 2>/dev/null </dev/null)" || return 1
  _v="${_v#v}"
  _maj="${_v%%.*}"; _rest="${_v#*.}"; _min="${_rest%%.*}"
  case "$_maj$_min" in ""|*[!0-9]*) return 1 ;; esac
  [ "$_maj" -eq 3 ] && [ "$_min" -ge 14 ]
}

fetch() { # fetch URL OUTFILE
  if command -v curl >/dev/null 2>&1; then curl -fsSL -o "$2" "$1" </dev/null
  elif command -v wget >/dev/null 2>&1; then wget -q -O "$2" "$1" </dev/null
  else die 2 "neither curl nor wget is available to download $1"; fi
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1
  elif command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" | cut -d' ' -f1
  elif command -v openssl >/dev/null 2>&1; then openssl dgst -sha256 "$1" | sed 's/.*= *//'
  else die 2 "no sha256 tool (sha256sum, shasum or openssl) available to verify downloads"; fi
}

ensure_helm() {
  HELM_VERSION="${HELM_VERSION:-$PINNED_HELM_VERSION}"
  HELM=""
  if command -v helm >/dev/null 2>&1 && helm_ok helm; then HELM="$(command -v helm)"; return 0; fi
  _os="$(uname -s | tr 'A-Z' 'a-z')"
  case "$_os" in linux|darwin) ;; *) die 2 "unsupported OS \"$_os\" for the helm download; install helm >= 3.14 yourself" ;; esac
  _arch="$(uname -m)"
  case "$_arch" in x86_64|amd64) _arch=amd64 ;; aarch64|arm64) _arch=arm64 ;; *) die 2 "unsupported CPU \"$_arch\" for the helm download; install helm >= 3.14 yourself" ;; esac
  _want="${APS_HELM_SHA256:-}"
  if [ -z "$_want" ]; then
    [ "$HELM_VERSION" = "$PINNED_HELM_VERSION" ] \
      || die 2 "no embedded checksum for helm $HELM_VERSION (only $PINNED_HELM_VERSION); install helm yourself or set APS_HELM_SHA256 to the tarball's sha256"
    eval "_want=\$HELM_SHA256_${_os}_${_arch}"
  fi
  mk_tmp
  _tgz="$TMP/helm.tgz"
  say "helm >= 3.14 not found: downloading helm $HELM_VERSION ($_os/$_arch) to a temporary directory"
  fetch "$HELM_BASE_URL/helm-$HELM_VERSION-$_os-$_arch.tar.gz" "$_tgz" || die 2 "download of helm $HELM_VERSION failed"
  [ "$(sha256_of "$_tgz")" = "$_want" ] || die 2 "checksum mismatch for the downloaded helm tarball; refusing to run it"
  mkdir -p "$TMP/helm-bin" && tar -xzf "$_tgz" -C "$TMP/helm-bin" || die 2 "cannot unpack the helm tarball"
  HELM="$TMP/helm-bin/$_os-$_arch/helm"
  [ -x "$HELM" ] || die 2 "the helm tarball did not contain $_os-$_arch/helm"
}
# <<< shared:helm-bootstrap

# ---------------------------------------------------------------- --bootstrap: single-node k3s (opt-in)
cluster_reachable() { command -v kubectl >/dev/null 2>&1 && kc get --raw /readyz >/dev/null 2>&1; }

# Point this run at k3s's kubeconfig (a root-only file; the installer is expected to run as root for --bootstrap).
use_k3s_kubeconfig() {
  KUBECONFIG="$K3S_KUBECONFIG"; export KUBECONFIG
  case ":$PATH:" in *:/usr/local/bin:*) ;; *) PATH="$PATH:/usr/local/bin"; export PATH ;; esac
}

# k3s's bundled kubectl finds k3s's kubeconfig on its own, a separately installed or downloaded helm does not: with no
# KUBECONFIG, no ~/.kube/config and no --context, a readable k3s kubeconfig is the cluster both of them must use.
k3s_kubeconfig_implied() { [ -z "${KUBECONFIG:-}" ] && [ -z "$CTX" ] && [ ! -f "$HOME/.kube/config" ] && [ -r "$K3S_KUBECONFIG" ]; }
adopt_k3s_kubeconfig() { if k3s_kubeconfig_implied; then use_k3s_kubeconfig; fi; }

# poll_until SECONDS CMD...: run CMD every $POLL seconds until it succeeds (0) or SECONDS elapsed (1).
poll_until() {
  _pu_end=$(( $(date +%s) + $1 )); shift
  while :; do
    "$@" && return 0
    [ "$(date +%s)" -lt "$_pu_end" ] || return 1
    sleep "$POLL"
  done
}
have_nodes() { [ -n "$(kc get nodes -o name 2>/dev/null)" ]; }
have_traefik() { [ -n "$(kc -n kube-system get deploy traefik -o name 2>/dev/null)" ]; }
have_traefik_crd() { kc get crd ingressroutes.traefik.io -o name >/dev/null 2>&1; }
have_default_sc() { case "$(kc get storageclass -o 'jsonpath={range .items[*]}{.metadata.name}{"|"}{.metadata.annotations.storageclass\.kubernetes\.io/is-default-class}{"\n"}{end}' 2>/dev/null)" in *"|true"*) return 0 ;; *) return 1 ;; esac; }

# Something already listening on 80/443 would leave k3s's bundled Traefik (host ports 80/443) Pending.
check_ports_free() {
  command -v ss >/dev/null 2>&1 || return 0
  _busy="$(ss -ltn 2>/dev/null </dev/null | awk '{print $4}' | grep -E '[:.](80|443)$' | sort -u | tr '\n' ' ')"
  [ -z "$_busy" ] || die 2 "ports 80/443 are already in use on this host (listening: $_busy). k3s's Traefik ingress needs them. Stop whatever listens there (a web server, another cluster's ingress) and re-run --bootstrap."
}

# ---------------------------------------------------------------- AppArmor stacking check (k3s#15079)
# On kernels with kernel.apparmor_restrict_unprivileged_unconfined=1 (Ubuntu 26.04) runc's profile switch is a stack, so
# container processes carry the label "cri-containerd.apparmor.d//&unconfined". The default profile containerd generates
# (containerd < 2.3.8, so every k3s release so far) does not let them signal each other: postgres's entrypoint cannot stop
# its temporary server and the install never becomes ready. Host security policy is the operator's call, so the installer
# only detects this and stops with the way out (docs/install.md, "AppArmor").
AA_NAME="cri-containerd.apparmor.d"
AA_DIR="${APS_APPARMOR_DIR:-/etc/apparmor.d}"                       # test seams: APS_APPARMOR_DIR, _SYSCTL, _SYS, _PARSER
AA_SYSCTL="${APS_APPARMOR_SYSCTL:-/proc/sys/kernel/apparmor_restrict_unprivileged_unconfined}"
AA_SYS="${APS_APPARMOR_SYS:-/sys/kernel/security/apparmor}"
AA_PARSER="${APS_APPARMOR_PARSER:-apparmor_parser}"

# True on a Linux host with AppArmor enabled, apparmor_parser available and the restrict-unconfined sysctl on.
apparmor_stacking_affected() {
  [ "$(uname -s)" = Linux ] || return 1
  [ -d "$AA_SYS" ] || return 1
  command -v "$AA_PARSER" >/dev/null 2>&1 || return 1
  [ "$(cat "$AA_SYSCTL" 2>/dev/null </dev/null)" = 1 ]
}

# True when $AA_DIR/cri-containerd.apparmor.d carries the fixed rule (the stacked-label peer).
apparmor_fixed_profile_present() {
  grep -qF '//&unconfined' "$AA_DIR/$AA_NAME" 2>/dev/null
}

# Stop (exit 2) on an affected host without the fixed profile; APS_SKIP_APPARMOR_CHECK=1 skips it.
apparmor_stacking_check() {
  [ -z "${APS_SKIP_APPARMOR_CHECK:-}" ] || return 0
  apparmor_stacking_affected || return 0
  ! apparmor_fixed_profile_present || return 0
  die 2 "AppArmor: this kernel stacks container profiles (kernel.apparmor_restrict_unprivileged_unconfined=1, Ubuntu 26.04), and k3s's containerd (< 2.3.8) then blocks signals between processes of one container. Postgres never becomes ready and the install would hang.
This installer does not change host security policy. Pick one, then re-run:
  1. Install containerd's fixed default profile as $AA_DIR/$AA_NAME and load it with 'apparmor_parser -r' (the file and the commands are in docs/install.md, \"AppArmor\"). Keeps the hardening.
  2. Or set kernel.apparmor_restrict_unprivileged_unconfined=0. This weakens the host's hardening for every program.
Already handled it another way (for example a custom runc profile)? Re-run with APS_SKIP_APPARMOR_CHECK=1.
Background: https://github.com/k3s-io/k3s/issues/15079"
}

# Same check, only when this host is k3s-like (an existing cluster elsewhere has its own runtime and is none of our business).
apparmor_stacking_check_k3s_like() {
  [ -r "$K3S_KUBECONFIG" ] || command -v k3s >/dev/null 2>&1 || return 0
  apparmor_stacking_check
}

# k3s starts its bundled Traefik the moment it starts, with Traefik's defaults (version check and anonymous usage stats
# on, both phone home). Drop a HelmChartConfig into k3s's auto-deploy directory BEFORE k3s starts so the first pod already
# has them off. An existing file there is the user's: left alone.
K3S_TC_MARK="# managed-by: aps-install (the installer rewrites this file when it merges settings into k3s's bundled Traefik)"
k3s_preseed_traefik() {
  _md="${APS_K3S_MANIFESTS_DIR:-/var/lib/rancher/k3s/server/manifests}"
  [ ! -e "$_md/traefik-config.yaml" ] || return 0
  (umask 077; mkdir -p "$_md") || die 2 "cannot create $_md"
  (umask 077; printf '%s\napiVersion: helm.cattle.io/v1\nkind: HelmChartConfig\nmetadata:\n  name: traefik\n  namespace: kube-system\nspec:\n  valuesContent: |-\n    global:\n      checkNewVersion: false\n      sendAnonymousUsage: false\n' "$K3S_TC_MARK" > "$_md/traefik-config.yaml") \
    || die 2 "cannot write $_md/traefik-config.yaml"
  say "k3s's bundled Traefik: version check and anonymous usage stats are switched off ($_md/traefik-config.yaml)"
}

install_k3s() {
  _v="${K3S_VERSION:-$PINNED_K3S_VERSION}"
  _want="${APS_K3S_INSTALL_SHA256:-}"
  if [ -n "$AIRGAP" ]; then airgap_install_k3s; return 0; fi
  if [ -z "$_want" ]; then
    [ "$_v" = "$PINNED_K3S_VERSION" ] \
      || die 2 "no embedded checksum for the k3s $_v installer (only $PINNED_K3S_VERSION); set APS_K3S_INSTALL_SHA256 to the sha256 of that tag's install.sh"
    _want="$K3S_INSTALL_SHA256_PINNED"
  fi
  _url="${APS_K3S_INSTALL_URL:-https://raw.githubusercontent.com/k3s-io/k3s/$(printf '%s' "$_v" | sed 's/+/%2B/g')/install.sh}"
  mk_tmp
  say "Installing single-node k3s $_v (official installer script, sha256-verified)"
  fetch "$_url" "$TMP/k3s-install.sh" || die 2 "download of the k3s installer from $_url failed"
  [ "$(sha256_of "$TMP/k3s-install.sh")" = "$_want" ] \
    || die 2 "checksum mismatch for the downloaded k3s installer; refusing to run it"
  # The Traefik that k3s bundles is the ingress (see docs/install.md); nothing else is changed from the defaults.
  k3s_preseed_traefik
  INSTALL_K3S_VERSION="$_v" sh "$TMP/k3s-install.sh" </dev/null \
    || die 2 "the k3s installer failed (see its output above). Nothing else was installed; fix the cause and re-run, or remove a half-installed k3s with k3s-uninstall.sh"
}

bootstrap() {
  # An installed k3s that only its own kubectl can see takes the existing-k3s path below (helm needs its kubeconfig).
  if ! k3s_kubeconfig_implied && cluster_reachable; then
    say "--bootstrap: a Kubernetes cluster is already reachable (context $(kubectl config current-context 2>/dev/null </dev/null || echo '?')); not installing k3s"
    apparmor_stacking_check_k3s_like
    return 0
  fi
  # A k3s that is already installed (an earlier --bootstrap): use its kubeconfig, never reinstall over it.
  if [ -r "$K3S_KUBECONFIG" ] || command -v k3s >/dev/null 2>&1; then
    use_k3s_kubeconfig
    apparmor_stacking_check
    say "--bootstrap: k3s is already installed on this host; waiting for its API (not reinstalling)"
    poll_until "$BOOT_WAIT" cluster_reachable \
      || die 2 "k3s is installed but its API did not answer within ${BOOT_WAIT}s (kubeconfig $K3S_KUBECONFIG). Start it (systemctl start k3s) or look at: journalctl -u k3s. --bootstrap does not reinstall over an existing k3s."
    BOOTSTRAPPED=k3s-existing
  else
    [ "$(uname -s)" = Linux ] || die 2 "--bootstrap installs k3s and only supports Linux hosts (this is $(uname -s)). Use any existing Kubernetes cluster instead."
    [ "${APS_TEST_UID:-$(id -u)}" = 0 ] || die 2 "--bootstrap installs k3s system-wide and needs root. Re-run as root, for example: curl -sfL <url>/install.sh | sudo sh -s -- --bootstrap [flags]"
    apparmor_stacking_check
    check_ports_free
    _arch="$(uname -m)"
    case "$_arch" in x86_64|amd64) ;; *) warn "this host is $_arch: the published images are linux/amd64 only, pods will not start here." ;; esac
    if [ -z "$ASSUME_YES" ] && ( : <"$TTY_DEV" ) 2>/dev/null; then
      printf 'No Kubernetes cluster is reachable. Install single-node k3s %s on this host? [y/N] ' "${K3S_VERSION:-$PINNED_K3S_VERSION}" >&2
      _ans=""
      read -r _ans <"$TTY_DEV" || _ans=""
      case "$_ans" in y|Y|yes|YES) ;; *) die 2 "aborted by the user" ;; esac
    fi
    install_k3s
    use_k3s_kubeconfig
    BOOTSTRAPPED=k3s-installed
  fi
  command -v kubectl >/dev/null 2>&1 || die 2 "k3s is installed but no kubectl was found on PATH (expected /usr/local/bin/kubectl)"
  say "Waiting for the k3s node to become Ready (up to ${BOOT_WAIT}s)"
  poll_until "$BOOT_WAIT" have_nodes || die 2 "no Kubernetes node registered within ${BOOT_WAIT}s. Look at: journalctl -u k3s"
  kc wait --for=condition=Ready node --all --timeout="${BOOT_WAIT}s" >/dev/null 2>&1 \
    || die 2 "the k3s node did not become Ready within ${BOOT_WAIT}s. Look at: kubectl get nodes; journalctl -u k3s"
  # Traefik and the default StorageClass are deployed by k3s asynchronously; the chart needs both. A miss is not fatal
  # (the install still works, with a warning from the preflight) but waiting here saves a confusing first-run delay.
  poll_until "$BOOT_WAIT" have_default_sc || warn "k3s has no default StorageClass yet; volumes may stay Pending"
  if poll_until "$BOOT_WAIT" have_traefik; then
    kc -n kube-system rollout status deploy/traefik --timeout="${BOOT_WAIT}s" >/dev/null 2>&1 \
      || warn "k3s's Traefik ingress is not ready yet; the UI may take a minute longer to answer"
  fi
  poll_until "$BOOT_WAIT" have_traefik_crd || warn "k3s has not registered Traefik's CRDs yet"
  say "k3s is ready (kubeconfig $K3S_KUBECONFIG)"
}

# The host's primary address, for the final URL when no Traefik address was found (bootstrap only).
host_ip() {
  _hip="${APS_HOST_IP:-}"   # explicit override (also the test seam)
  if [ -z "$_hip" ] && command -v hostname >/dev/null 2>&1; then _hip="$(hostname -I 2>/dev/null </dev/null | awk '{print $1}')"; fi
  if [ -z "$_hip" ] && command -v ip >/dev/null 2>&1; then
    _hip="$(ip -4 route get 1.1.1.1 2>/dev/null </dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n 1)"
  fi
  printf '%s' "$_hip"
}

# ---------------------------------------------------------------- preflight
confirm() {
  [ -z "$ASSUME_YES" ] || return 0
  # No usable terminal (CI, `curl | sh` from a script, setsid): the user asked for this, proceed.
  if ! ( : <"$TTY_DEV" ) 2>/dev/null; then return 0; fi
  printf 'Install/upgrade release "%s" in namespace "%s" on context "%s"%s? [y/N] ' "$REL" "$NS" "$CUR_CTX" "${SERVER:+ ($SERVER)}" >&2
  _ans=""
  read -r _ans <"$TTY_DEV" || _ans=""
  case "$_ans" in y|Y|yes|YES) return 0 ;; *) die 2 "aborted by the user" ;; esac
}

preflight() {
  adopt_k3s_kubeconfig
  command -v kubectl >/dev/null 2>&1 || die 2 "kubectl was not found on PATH. Install kubectl (https://kubernetes.io/docs/tasks/tools/) and point it at your cluster."

  CUR_CTX="${CTX:-$(kubectl config current-context 2>/dev/null </dev/null)}"
  [ -n "$CUR_CTX" ] || die 2 "no current kubectl context. Select one (kubectl config use-context NAME) or pass --context."
  SERVER="$(kc config view --minify -o 'jsonpath={.clusters[0].cluster.server}' 2>/dev/null)"
  say "Cluster: context $CUR_CTX${SERVER:+ ($SERVER)}"

  if ! _out="$(kc get --raw /readyz 2>&1)"; then
    die 2 "the Kubernetes API of context \"$CUR_CTX\" is not reachable or not ready (kubectl get --raw /readyz failed: $_out)"
  fi

  confirm

  _ver="$(kc get --raw /version 2>/dev/null)"
  _minor="$(printf '%s' "$_ver" | sed -n 's/.*"minor": *"\([0-9]*\).*/\1/p' | head -n 1)"
  _major="$(printf '%s' "$_ver" | sed -n 's/.*"major": *"\([0-9]*\).*/\1/p' | head -n 1)"
  if [ -n "$_minor" ] && [ "${_major:-1}" = 1 ] && [ "$_minor" -lt 30 ]; then
    die 2 "Kubernetes 1.$_minor is too old: this chart needs 1.30 or newer (the bundled Zitadel, native sidecars)"
  fi

  # Permissions: cluster-scoped objects are installed (CRDs, ClusterRoles); a namespace only when it does not exist.
  for _res in customresourcedefinitions clusterroles; do
    [ "$(kc auth can-i create "$_res" 2>/dev/null)" = yes ] \
      || die 2 "your credentials may not create $_res (kubectl auth can-i create $_res: no). Argo Workflows installs CRDs and ClusterRoles; ask a cluster administrator or use a cluster-admin context."
  done
  # The chart creates the work and system namespaces itself and this script creates and labels the release namespace.
  [ "$(kc auth can-i create namespaces 2>/dev/null)" = yes ] \
    || die 2 "your credentials may not create namespaces (kubectl auth can-i create namespaces: no). The release namespace $NS, ${NS}-work and ${NS}-system are created for this install; create $NS first and ask an administrator for the other two, or use a cluster-admin context."

  # Storage: Postgres and the object store need PVCs.
  _sc="$(kc get storageclass -o 'jsonpath={range .items[*]}{.metadata.name}{"|"}{.metadata.annotations.storageclass\.kubernetes\.io/is-default-class}{"\n"}{end}' 2>/dev/null)"
  case "$HELM_USER" in *global.storageClass=?*) ;; *)
    case "$_sc" in
      *"|true"*) ;;
      "") warn "no StorageClass exists on this cluster: the Postgres and object-store volumes will stay Pending. Install a storage provisioner, or use external services (see docs/install.md)." ;;
      *) warn "no DEFAULT StorageClass: volumes will stay Pending unless you pass --set global.storageClass=<one of: $(printf '%s' "$_sc" | sed 's/|.*//' | tr '\n' ' ')>" ;;
    esac ;;
  esac

  # Architectures: images are published for linux/amd64.
  _arch="$(kc get nodes -o 'jsonpath={.items[*].status.nodeInfo.architecture}' 2>/dev/null)"
  for _a in $_arch; do
    [ "$_a" = amd64 ] || { warn "node architecture \"$_a\" found: the published images are linux/amd64 only; pods on those nodes will not start."; break; }
  done

  # Foreign Argo Workflows CRDs: a different Argo under a foreign controller is how clusters break. install.sh marks
  # the CRDs it installed with the Helm ownership annotations (after a successful install), so a re-run or a
  # reinstall after uninstall.sh (CRDs are kept) is recognised as ours.
  if _owner="$(kc get crd workflows.argoproj.io -o 'jsonpath={.metadata.annotations.meta\.helm\.sh/release-name}|{.metadata.annotations.meta\.helm\.sh/release-namespace}' 2>/dev/null)"; then
    if [ "$_owner" != "$REL|$NS" ] && [ -z "$ADOPT_CRDS" ]; then
      die 2 "Argo Workflows CRDs (workflows.argoproj.io) already exist and were not installed by release \"$REL\" in namespace \"$NS\". Installing would overwrite them with this chart's Argo version and may break another Argo on this cluster. Re-run with --adopt-argo-crds if that is what you want."
    fi
  fi
}

# ---------------------------------------------------------------- namespaces, Pod Security, network policy selectors
# The release namespace is created and labelled HERE, before Helm (Helm cannot label the namespace it installs into): Pod
# Security `restricted` enforced at the project's minimum Kubernetes version (a later cluster upgrade cannot suddenly reject
# our pods). security.podSecurity.app (--set or a values file) picks another level (kind's hostPort Traefik needs `privileged`).
# An existing stricter enforce level is never weakened. The work and system namespaces are the chart's (templates/namespaces.yaml).
psa_rank() { case "$1" in restricted) echo 2 ;; baseline) echo 1 ;; *) echo 0 ;; esac; }

# psa_file_value FILE KEY: security.podSecurity.KEY from a values file (block style only; use --set for flow style)
psa_file_value() {
  awk -v key="$2" '
    /^security:/ { s = 1; p = 0; next }
    /^[^ #]/ { s = 0; p = 0 }
    s && /^  podSecurity:/ { p = 1; next }
    s && /^  [^ #]/ { p = 0 }
    s && p && $1 == key ":" { v = $0; sub(/^[^:]*: */, "", v); sub(/[ \t]+#.*$/, "", v); gsub(/^["\047]|["\047]$/, "", v); print v; exit }' "$1" 2>/dev/null
}

# psa_value KEY DEFAULT: what the user passed for security.podSecurity.KEY (--set wins, then the last -f file), else DEFAULT
psa_value() {
  _pv="$(set_value "security.podSecurity.$1")"
  if [ -z "$_pv" ]; then
    for _pf in $(printf '%s' "$HELM_USER" | tr ' ' '\n' | sed -n "/^'-f'\$/{n;s/^'\(.*\)'\$/\1/p;}"); do
      _pfv="$(psa_file_value "$_pf" "$1")"
      [ -z "$_pfv" ] || _pv="$_pfv"
    done
  fi
  printf '%s' "${_pv:-$2}"
}

ensure_namespace() {
  [ -z "$DRY_RUN" ] || return 0   # a dry run changes nothing
  _want="$(psa_value app restricted)"
  case "$_want" in privileged|baseline|restricted) ;; *) die 2 "security.podSecurity.app must be privileged, baseline or restricted, got \"$_want\"" ;; esac
  _pver="$(psa_value appVersion v1.30)"
  if ! kc get namespace "$NS" >/dev/null 2>&1; then
    kc create namespace "$NS" >/dev/null || die 2 "cannot create namespace $NS"
  fi
  _cur="$(kc get namespace "$NS" -o 'jsonpath={.metadata.labels.pod-security\.kubernetes\.io/enforce}' 2>/dev/null)"
  _eff="$_want"
  if [ "$(psa_rank "$_cur")" -gt "$(psa_rank "$_want")" ]; then
    _eff="$_cur"; say "Namespace $NS already enforces Pod Security \"$_cur\": keeping it"
  fi
  kc label namespace "$NS" "pod-security.kubernetes.io/enforce=$_eff" "pod-security.kubernetes.io/enforce-version=$_pver" \
    pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted --overwrite >/dev/null \
    || die 2 "cannot label namespace $NS with its Pod Security level"
  say "Namespace $NS: Pod Security enforce=$_eff (version $_pver)"
  [ "$_eff" != privileged ] || warn "namespace $NS does not enforce Pod Security (security.podSecurity.app=privileged): fine for a local kind cluster whose Traefik needs hostPorts, not for anything else."
}

# security_values: a generated values file (before the user's -f files) with the facts only this script knows: Argo's flags take
# the work namespace as a literal (the chart cannot template a subchart's args), and a reused Traefik's pods are allowed through the
# NetworkPolicies by its real namespace and label, and the API server's addresses (the chart reads them with `lookup`, which a
# client-side `helm --dry-run` cannot do, and fails the render rather than open the API ports to everyone).
security_values() {
  SEC_VALUES=""
  _work="$(user_value namespaces work)"; [ -n "$_work" ] || _work="$NS-work"
  mk_tmp
  SEC_VALUES="$TMP/security.yaml"
  {
    printf 'argo-workflows:\n  controller:\n    extraArgs: ["--managed-namespace", "%s", "--qps", "100", "--burst", "200"]\n  server:\n    extraArgs: ["--managed-namespace", "%s"]\n' "$_work" "$_work"
    # A selector the user wrote is theirs: a merged map would AND both, so none is generated then.
    _usel=""
    printf '%s' "$HELM_USER" | grep -q 'networkPolicy.ingressController' && _usel=1
    for _uf in $(printf '%s' "$HELM_USER" | tr ' ' '\n' | sed -n "/^'-f'\$/{n;s/^'\(.*\)'\$/\1/p;}"); do
      grep -qs 'ingressController:' "$_uf" && _usel=1
    done
    _api=""; _cidrs=""
    printf '%s' "$HELM_USER" | grep -q 'networkPolicy.apiServer' && _api=1
    for _uf in $(printf '%s' "$HELM_USER" | tr ' ' '\n' | sed -n "/^'-f'\$/{n;s/^'\(.*\)'\$/\1/p;}"); do
      grep -qs 'apiServer:' "$_uf" && _api=1
    done
    if [ -z "$_api" ]; then
      _ips="$(kc -n default get endpoints kubernetes -o 'jsonpath={.subsets[*].addresses[*].ip}' 2>/dev/null)" || _ips=""
      for _ip in $_ips; do
        case "$_ip" in *:*) _cidrs="$_cidrs${_cidrs:+, }\"$_ip/128\"" ;; *) _cidrs="$_cidrs${_cidrs:+, }\"$_ip/32\"" ;; esac
      done
    fi
    _ic=""
    if [ -n "$TRAEFIK_REUSED" ] && [ -n "$TRAEFIK_CTL" ] && [ -z "$_usel" ]; then _ic=1; fi
    if [ -n "${_cidrs:-}" ] || [ -n "$_ic" ]; then printf 'networkPolicy:\n'; fi   # one key: a duplicate would shadow the first
    [ -z "${_cidrs:-}" ] || printf '  apiServer:\n    cidrs: [%s]\n' "$_cidrs"
    if [ -n "$_ic" ]; then
      printf '  ingressController:\n    namespaceSelector: {kubernetes.io/metadata.name: %s}\n    podSelector: {app.kubernetes.io/name: traefik}\n' "${TRAEFIK_CTL%%/*}"
    fi
  } > "$SEC_VALUES"
}

# ---------------------------------------------------------------- Traefik
# The app is published through Traefik IngressRoutes. A Traefik that is already running (CRDs + a controller) is reused;
# otherwise the chart installs one. Helm cannot make that decision (a subchart condition cannot `lookup`), so it is made
# here and handed to the chart as a generated values file that comes BEFORE the user's -f files (their values win), unless
# the user passed --set traefik.install=... (which wins over everything).
traefik_controllers() { # "namespace/name" of every Traefik Deployment/DaemonSet on the cluster
  kc get deploy,ds -A -l app.kubernetes.io/name=traefik -o 'jsonpath={range .items[*]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}' 2>/dev/null
}

resolve_traefik() {
  TRAEFIK_VALUES=""
  case "$HELM_USER" in
    *traefik.install=*)
      say "Traefik: traefik.install was given on the command line; using it as is"
      if [ "$(user_value traefik install)" = false ]; then TRAEFIK_REUSED=1; TRAEFIK_CTL="$(traefik_controllers | head -n 1)"; fi
      return 0 ;;
  esac
  _ctl="$(traefik_controllers)"
  _first="$(printf '%s\n' "$_ctl" | head -n 1)"
  if printf '%s\n' "$_ctl" | grep -qxF "$NS/$REL-traefik"; then
    _ti=true
    say "Traefik: $NS/$REL-traefik belongs to this release; keeping it (traefik.install=true)"
  elif [ -n "$_first" ] && have_traefik_crd; then
    _ti=false; TRAEFIK_REUSED=1; TRAEFIK_CTL="$_first"
    say "Traefik: found $_first with its CRDs; reusing it (traefik.install=false), nothing will be installed"
  elif [ -n "$_first" ]; then
    _ti=true
    warn "Traefik runs here ($_first) but its CRDs (ingressroutes.traefik.io) are missing (is the kubernetesCRD provider disabled?). Installing the chart's own Traefik, which brings the CRDs; set --set traefik.install=false to use yours once the CRDs exist."
  else
    _ti=true
    if have_traefik_crd; then say "Traefik: its CRDs exist but no controller is running; the chart installs one (traefik.install=true)"
    else say "Traefik: none found; the chart installs Traefik (traefik.install=true)"; fi
  fi
  mk_tmp
  TRAEFIK_VALUES="$TMP/traefik-install.yaml"
  printf 'traefik:\n  install: %s\n' "$_ti" > "$TRAEFIK_VALUES"
}

# ---------------------------------------------------------------- identity values
# The Zitadel and Argo subcharts take the identity host, the issuer and the Argo redirect URL as plain values that a
# parent chart cannot template, so they repeat routes.host. This function writes them from ONE host (templates/validate.yaml
# fails the render when they disagree). deploy/helm/identity-values.sh runs this same function for Helm users.
# BEGIN identity-values
# aps_identity_values HOST ID_HOST PORT TLS ARGO TARGET RELEASE -> values YAML on stdout.
#   ID_HOST: "" = id.HOST; NAME:PORT serves the identity provider on another port (of HOST itself, or another name). PORT: public port when not 80/443 ("" = default). TLS: 1 = https at Traefik, upstream = https in front of Traefik (Traefik sees plain HTTP), 0 = http. ARGO: path | host=NAME | off.
#   TARGET: with TLS, where the Argo pod's identity forwarder connects so the public certificate answers (default RELEASE-traefik:443).
aps_identity_values() {
  _iv_host="$1"; _iv_idhost="${2:-id.$1}"; _iv_port="$3"; _iv_tls="${4:-0}"; _iv_argo="${5:-path}"; _iv_target="$6"; _iv_rel="${7:-aps}"
  _iv_scheme=http; _iv_def=80; _iv_secure=false
  if [ "$_iv_tls" = 1 ] || [ "$_iv_tls" = upstream ]; then _iv_scheme=https; _iv_def=443; _iv_secure=true; fi
  _iv_pub="${_iv_port:-$_iv_def}"
  _iv_suffix=""; [ -z "$_iv_port" ] || _iv_suffix=":$_iv_port"
  # the identity provider's own port (NAME:PORT) replaces the app's for it
  _iv_idsuffix="$_iv_suffix"; _iv_idpub="$_iv_pub"; _iv_idname="$_iv_idhost"; _iv_own=""
  case "$_iv_idhost" in *:*) _iv_own="${_iv_idhost##*:}"; _iv_idname="${_iv_idhost%:*}"; _iv_idsuffix=":$_iv_own"; _iv_idpub="$_iv_own" ;; esac
  [ -n "$_iv_target" ] || _iv_target="$_iv_rel-traefik:443"
  printf '# generated by aps_identity_values for %s\n' "$_iv_host"
  printf 'routes:\n  host: "%s"\n' "$_iv_host"
  [ -z "$_iv_port" ] || printf '  port: "%s"\n' "$_iv_port"
  printf 'identity:\n  host: "%s"\n' "$_iv_idhost"
  printf 'idp:\n  zitadel:\n    configmapConfig:\n      ExternalDomain: "%s"\n      ExternalPort: %s\n      ExternalSecure: %s\n' "$_iv_idname" "$_iv_idpub" "$_iv_secure"
  if [ -n "$_iv_own" ]; then
    # the Traefik this chart installs gets an entrypoint on that port (a reused Traefik needs one added: docs/install.md)
    _iv_cport="$_iv_own"; [ "$_iv_own" -ge 1024 ] || _iv_cport=$((10000 + _iv_own))
    printf 'traefikController:\n  ports:\n    identity:\n      port: %s\n      exposedPort: %s\n      protocol: TCP\n      expose: {default: true}\n' "$_iv_cport" "$_iv_own"
  fi
  [ "$_iv_argo" != off ] || return 0
  case "$_iv_argo" in
    path)
      _iv_abase="$_iv_scheme://$_iv_host$_iv_suffix/argo"; _iv_bh="/argo/"
      printf 'argoUI:\n  enabled: true\n  path: /argo/\n' ;;
    host=*)
      _iv_ah="${_iv_argo#host=}"; _iv_abase="$_iv_scheme://$_iv_ah$_iv_suffix"; _iv_bh="/"
      printf 'argoUI:\n  enabled: true\n  host: "%s"\n' "$_iv_ah" ;;
    *) echo "aps_identity_values: ARGO must be path, host=NAME or off" >&2; return 2 ;;
  esac
  # The forwarder listens on the public port of the identity host (127.0.0.1 inside the Argo pod) and forwards to the Zitadel
  # Service, or with TLS to Traefik so that the public certificate answers. A port below 1024 needs the unprivileged-port sysctl.
  # With TLS upstream the cluster holds no certificate: the forwarder terminates TLS itself (self-signed, loopback only) and
  # Argo skips verifying it; the hop to Zitadel is plain HTTP.
  _iv_ftls=""; _iv_skip=""
  if [ "$_iv_tls" = 1 ]; then _iv_fwd="$_iv_target"; else _iv_fwd="$_iv_rel-zitadel:8080"; fi
  if [ "$_iv_tls" = upstream ]; then _iv_ftls='"--tls", '; _iv_skip="      insecureSkipVerify: true\n"; fi
  printf 'argo-workflows:\n  server:\n    baseHref: %s\n    authModes: [sso, client]\n' "$_iv_bh"
  printf '    sso:\n      enabled: true\n      issuer: "%s://%s%s"\n      redirectUrl: "%s/oauth2/callback"\n%b' "$_iv_scheme" "$_iv_idname" "$_iv_idsuffix" "$_iv_abase" "$_iv_skip"
  printf '    # The identity host names Zitadel; inside this pod it must reach it whatever DNS says: map it to localhost and run a\n'
  printf '    # TCP forwarder sidecar (a native sidecar: an init container that keeps running) from the apsd image, which renders\n'
  printf '    # through tpl from global values.\n'
  printf '    hostAliases:\n      - ip: 127.0.0.1\n        hostnames: ["%s"]\n' "$_iv_idname"
  if [ "$_iv_idpub" -lt 1024 ]; then
    printf '    podSecurityContext:\n      sysctls:\n        - {name: net.ipv4.ip_unprivileged_port_start, value: "0"}\n'
  fi
  # Before anything else: hold the pod until the identity bootstrap Job has written the OIDC client Secret (argo-server exits
  # on a missing SSO Secret and the kubelet's restart backoff would leave Argo down for minutes after install).
  printf '    extraInitContainers:\n      - name: wait-oidc-secret\n'
  printf "        image: '{{ include \"aps.globalApsdImage\" . }}'\n"
  printf "        imagePullPolicy: '{{ .Values.global.imagePullPolicy }}'\n"
  printf '        command: ["/app/apsd", "wait-secret", "aps-oidc-argo"]\n'
  printf '        securityContext: {runAsNonRoot: true, runAsUser: 1000, allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}\n'
  printf '        resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 64Mi}}\n'
  printf '      - name: identity-forward\n'
  printf "        image: '{{ include \"aps.globalApsdImage\" . }}'\n"
  printf "        imagePullPolicy: '{{ .Values.global.imagePullPolicy }}'\n"
  printf '        restartPolicy: Always\n        command: ["/app/apsd", "forward", %s":%s", "%s"]\n' "$_iv_ftls" "$_iv_idpub" "$_iv_fwd"
  printf '        securityContext: {runAsNonRoot: true, runAsUser: 1000, allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}\n'
  printf '        resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 64Mi}}\n'
  # Last: hold the pod until Zitadel answers ready, so an upgrade that restarts Zitadel does not make argo-server fail its OIDC
  # discovery and exit (a restart the smoke counts).
  printf '      - name: wait-issuer\n'
  printf "        image: '{{ include \"aps.globalApsdImage\" . }}'\n"
  printf "        imagePullPolicy: '{{ .Values.global.imagePullPolicy }}'\n"
  printf '        command: ["/app/apsd", "wait-http", "http://%s-zitadel:8080/debug/ready"]\n' "$_iv_rel"
  printf '        securityContext: {runAsNonRoot: true, runAsUser: 1000, allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}\n'
  printf '        resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {memory: 64Mi}}\n'
}
# END identity-values

# ---------------------------------------------------------------- identity host
# set_value KEY: the value of `--set KEY=...` the user passed ("" if none; the last one wins).
set_value() {
  printf '%s' "$HELM_USER" | tr ' ' '\n' | sed -n "s/^'$1=\(.*\)'\$/\1/p" | tail -n 1
}

# file_value TOP KEY FILE: TOP.KEY from a values file (two-level keys, plain `key: value` lines; "" if absent). The installer
# deliberately does not run a YAML parser: flow style, anchors and deeper nesting are not read (pass those with --set).
file_value() {
  awk -v top="$1" -v key="$2" '
    /^[^ #]/ { in_top = ($0 == top ":"); next }
    in_top && $1 == key ":" { v = $0; sub(/^[^:]*: */, "", v); sub(/[ \t]+#.*$/, "", v); gsub(/^["\047]|["\047]$/, "", v); print v; exit }' "$3" 2>/dev/null
}

# user_value TOP KEY: what the user passed for TOP.KEY: --set wins (as in Helm), else the last -f file that has it.
user_value() {
  _uv="$(set_value "$1.$2")"
  if [ -z "$_uv" ]; then
    for _uf in $(printf '%s' "$HELM_USER" | tr ' ' '\n' | sed -n "/^'-f'\$/{n;s/^'\(.*\)'\$/\1/p;}"); do
      _fv="$(file_value "$1" "$2" "$_uf")"
      [ -z "$_fv" ] || _uv="$_fv"
    done
  fi
  printf '%s' "$_uv"
}

# release_value TOP KEY: TOP.KEY from the installed release's user-supplied values ("" if none).
release_value() {
  hm get values "$REL" -n "$NS" -o yaml 2>/dev/null | awk -v top="$1" -v key="$2" '
    /^[^ #]/ { in_top = ($0 == top ":"); next }
    in_top && $1 == key ":" { sub(/^[^:]*: */, ""); gsub(/^"|"$/, ""); print; exit }'
}

# default_host: aps.<address>.sslip.io from the address this cluster is reached at, or fail (empty output).
default_host() {
  _dip=""
  [ -z "$BOOTSTRAPPED" ] || _dip="$(host_ip)"
  [ -n "$_dip" ] || _dip="$(kc get svc -A -l app.kubernetes.io/name=traefik -o 'jsonpath={range .items[*]}{.status.loadBalancer.ingress[0].ip}{"\n"}{end}' 2>/dev/null | grep . | head -n 1)"
  if [ -z "$_dip" ]; then
    _ips="$(kc get nodes -o 'jsonpath={range .items[*]}{.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}' 2>/dev/null | grep .)"
    [ "$(printf '%s\n' "$_ips" | grep -c .)" = 1 ] && _dip="$_ips"
  fi
  [ -z "$_dip" ] || printf 'aps.%s.sslip.io' "$_dip"
}

# cert_config_given: the user configured a certificate for the cluster's own Traefik (tls.secretName / tls.certManager.*).
cert_config_given() {
  case "$HELM_USER" in *tls.secretName=?*|*tls.certManager.*=?*) return 0 ;; esac
  for _cf in $(printf '%s' "$HELM_USER" | tr ' ' '\n' | sed -n "/^'-f'\$/{n;s/^'\(.*\)'\$/\1/p;}"); do
    grep -Eq '^[[:space:]]+(secretName|issuerRef):[[:space:]]*[^[:space:]]' "$_cf" 2>/dev/null && return 0
  done
  return 1
}

# The identity host values (see aps_identity_values): generated into a file placed before the user's -f, so what the user sets wins.
resolve_identity() {
  ID_VALUES=""; ID_PORT=""; PUBLIC_HOST=""
  if [ -n "$NO_IDENTITY_VALUES" ]; then say "Identity: --no-identity-values; the identity host values are yours"; return 0; fi
  case "$HELM_USER" in *ExternalDomain=*|*identity.mode=external*) say "Identity: given on the command line; using it as is"; return 0 ;; esac
  _h="$(user_value routes host)"; _p="$(user_value routes port)"; _tm="$(user_value tls mode)"
  if [ -n "$URL_OVERRIDE" ]; then
    _u="${URL_OVERRIDE#*://}"; _u="${_u%%/*}"
    _uh="${_u%%:*}"; _up=""; case "$_u" in *:*) _up="${_u##*:}" ;; esac
    case "$URL_OVERRIDE" in
      https://*)
        if [ -z "$_tm" ]; then
          # https with no certificate configured in the cluster: the TLS ends in front of Traefik (a proxy, a tunnel, a load
          # balancer). A name is required (an address cannot be a certificate's host); an existing release keeps its own mode.
          _isip=""; case "$_uh" in *[!0-9.]*|"") ;; *) _isip=1 ;; esac
          if [ -z "$_isip" ] && { [ -z "$_h" ] || [ "$_h" = "$_uh" ]; } && ! cert_config_given && [ -z "$(release_value tls mode)" ]; then
            _tm=upstream; TLS_INFERRED=upstream; [ -n "$_h" ] || _h="$_uh"; [ -n "$_p" ] || _p="$_up"
            add_user "--set"; add_user "tls.mode=upstream"
            say "TLS: --url is https://$_uh$([ -z "$_up" ] || printf ':%s' "$_up") and no certificate is configured in the cluster: assuming TLS ends in front of Traefik (tls.mode=upstream, routes.host=$_uh). For a certificate in the cluster pass --set tls.mode=certManager|secret."
          else
            # an existing release keeps its own mode (a re-run with the same --url must not flip upstream to secret)
            _tm="$(release_value tls mode)"; [ -n "$_tm" ] || _tm=secret
          fi
        fi ;;
    esac
    if [ -z "$_h" ]; then
      # --url http://host[:port] says it all; an IP address cannot carry the identity provider's own name, so it becomes
      # aps.<ip>.sslip.io (the URL is still where this machine reaches the cluster)
      _h="$_uh"; [ -z "$_up" ] || _p="$_up"
      # Offline (--airgap) there is no sslip.io: the IP stays the host and the identity provider takes its own port on it (one host).
      case "$_h" in *[!0-9.]*|"") ;; *.*.*.*)
        if [ -n "$AIRGAP" ]; then
          _iphost=1
          [ -n "$(user_value identity host)" ] || { add_user "--set"; add_user "identity.host=$_h:8444"; }
        else _h="aps.$_h.sslip.io"; fi ;; esac
    fi
  fi
  if [ -z "$_h" ] && [ -n "$(release_value identity host)" ]; then
    ID_PORT="$(release_value routes port)"
    PUBLIC_HOST="$(release_value routes host)"
    say "Identity: keeping the host of release \"$REL\" ($(release_value routes host))"
    return 0
  fi
  if [ -z "$_h" ]; then
    _h="$(default_host)"
    [ -n "$_h" ] || die 2 "cannot tell which host name to serve the app and its identity provider on. Pass --set routes.host=aps.example.org (a name that resolves to this cluster's Traefik for your browser) and, when it is not on port 80/443, --set routes.port=8080. See docs/install.md (Names)."
    say "Identity: no routes.host given; using $_h (public wildcard DNS for this node's address). The identity provider will be id.$_h. Use --set routes.host=... for your own name."
  fi
  PUBLIC_HOST="$_h"
  _tls=0; case "$_tm" in ""|none) ;; upstream) _tls=upstream ;; *) _tls=1 ;; esac
  _argo=path
  case "$HELM_USER" in *argoUI.enabled=false*) _argo=off ;; esac
  _ah="$(user_value argoUI host)"; [ -z "$_ah" ] || _argo="host=$_ah"
  # An IP address as the host: argo-server reaches the identity provider by mapping the public NAME to its in-pod forwarder
  # (hostAliases), which cannot redirect an IP. So the Argo UI (its SSO) is off on an IP host; workflows are unaffected (the
  # orchestrator uses its ServiceAccount token). A host name brings it back.
  if [ "${_iphost:-0}" = 1 ] && [ "$_argo" = path ]; then
    _argo=off
    warn "the Argo UI is off: its sign-in needs a host name, not an IP address ($_h). Processing is unaffected. Use --url http://NAME (a name that resolves to this node) to have it."
  fi
  # a domain.name with domain.mode subdomains (its default) puts the Argo UI on argo.<name>, as the chart expects; without a
  # domain.name (--domain-mode alone on the default sslip.io host) the Argo UI stays on its path
  _dm="$(user_value domain mode)"; _dn="$(user_value domain name)"
  [ -z "$_dn" ] || [ "$_dm" = single-host ] || [ "$_argo" != path ] || _argo="host=argo.$_h"
  _target=""
  if [ "$_tls" = 1 ] && [ "${_ti:-$(set_value traefik.install)}" != true ]; then
    _ts="$(kc get svc -A -l app.kubernetes.io/name=traefik -o 'jsonpath={range .items[*]}{.metadata.name}.{.metadata.namespace}.svc{"\n"}{end}' 2>/dev/null | head -n 1)"
    [ -z "$_ts" ] || _target="$_ts:443"
  fi
  mk_tmp
  ID_VALUES="$TMP/identity-hosts.yaml"
  ID_PORT="$_p"
  aps_identity_values "$_h" "$(user_value identity host)" "$_p" "$_tls" "$_argo" "$_target" "$REL" > "$ID_VALUES" || die 2 "could not generate the identity values"
}

# An interrupted release (pending-install/upgrade/rollback) cannot be upgraded; never auto-delete release Secrets.
check_release_state() {
  if _st="$(hm status "$REL" -n "$NS" -o json 2>/dev/null)"; then
    _state="$(printf '%s' "$_st" | grep -o '"status": *"[a-z-]*"' | head -n 1 | sed 's/.*: *"\(.*\)"/\1/')"
    case "$_state" in
      pending-*)
        die 2 "release \"$REL\" is stuck in state $_state (an earlier run was interrupted). Recover with one of: 'helm rollback $REL -n $NS' (when an earlier revision exists) or 'helm uninstall $REL -n $NS' (your data volumes and Secret are kept), then re-run this installer. Nothing was changed." ;;
    esac
  fi
}

# ---------------------------------------------------------------- the identity provider's own port on a reused Traefik
# With one host name (identity.host=NAME:PORT) the browser is sent to NAME:PORT for sign-in, so Traefik needs an entrypoint on
# that port (named traefik.entryPoints.identity, default "identity"). The Traefik this chart installs gets one; a Traefik that is
# reused gets it HERE, before anything is installed, by the supported mechanism of how it was installed:
#   k3s's bundled Traefik   -> a HelmChartConfig in kube-system (merged into the user's, never replaced)
#   any Helm-installed one  -> helm upgrade <its release> --reuse-values (microk8s's ingress addon is one)
#   anything else           -> stop with the exact change to make (exit 2), as does --no-traefik-changes.

# facts about the names, from what the user passed, the generated values and the existing release
identity_facts() {
  IDENTITY_CHECK=""; IDNAME=""; ID_OWNPORT=""; ID_CPORT=""; FACT_HOST=""
  WEB_EP="$(set_value traefik.entryPoints.http)"; WEB_EP="${WEB_EP:-web}"
  ID_EP="$(set_value traefik.entryPoints.identity)"; ID_EP="${ID_EP:-identity}"
  TLS_MODE="$(user_value tls mode)"; [ -n "$TLS_MODE" ] || TLS_MODE="$TLS_INFERRED"; [ -n "$TLS_MODE" ] || TLS_MODE="$(release_value tls mode)"
  [ "$(user_value identity mode)" != external ] || return 0
  case "$HELM_USER" in *idp.enabled=false*) return 0 ;; esac
  FACT_HOST="${PUBLIC_HOST:-$(user_value routes host)}"
  [ -n "$FACT_HOST" ] || FACT_HOST="$(release_value routes host)"
  _ih="$(user_value identity host)"
  [ -n "$_ih" ] || [ -z "$ID_VALUES" ] || _ih="$(file_value identity host "$ID_VALUES")"
  [ -n "$_ih" ] || _ih="$(release_value identity host)"
  [ -n "$_ih" ] || { [ -z "$FACT_HOST" ] || _ih="id.$FACT_HOST"; }
  [ -n "$_ih" ] || return 0
  case "$_ih" in *:*) ID_OWNPORT="${_ih##*:}"; IDNAME="${_ih%:*}" ;; *) IDNAME="$_ih" ;; esac
  case "$ID_OWNPORT" in *[!0-9]*) ID_OWNPORT="" ;; esac
  ID_CPORT="$ID_OWNPORT"
  { [ -z "$ID_OWNPORT" ] || [ "$ID_OWNPORT" -ge 1024 ]; } || ID_CPORT=$((10000 + ID_OWNPORT))
  IDENTITY_CHECK=1
}

# pick_service: of the Services described on stdin ("S|name|type|lbip" then "P|port name|port|targetPort|nodePort" lines) keep
# the first that is not a ClusterIP one (else the first).
pick_service() {
  awk -F'|' '
    $1 == "S" { n++; blk[n] = $0; t[n] = $3; next }
    $1 == "P" && n { blk[n] = blk[n] "\n" $0 }
    END { pick = 0; for (i = 1; i <= n; i++) if (t[i] != "ClusterIP" && !pick) pick = i; if (!pick && n) pick = 1; if (pick) print blk[pick] }'
}

# tf_reload: re-read the controller's arguments (TF_ARGS), published ports (TF_PORTS) and Service (TF_SVC).
tf_reload() {
  TF_ARGS="$(kc -n "$TF_NS" get "$TF_RES" -o 'jsonpath={range .spec.template.spec.containers[0].args[*]}{@}{"\n"}{end}' 2>/dev/null)"
  TF_PORTS="$(kc -n "$TF_NS" get "$TF_RES" -o 'jsonpath={range .spec.template.spec.containers[0].ports[*]}{.name}|{.containerPort}|{.hostPort}{"\n"}{end}' 2>/dev/null)"
  TF_SVC="$(kc -n "$TF_NS" get svc -l app.kubernetes.io/name=traefik -o 'jsonpath={range .items[*]}S|{.metadata.name}|{.spec.type}|{.status.loadBalancer.ingress[0].ip}{"\n"}{range .spec.ports[*]}P|{.name}|{.port}|{.targetPort}|{.nodePort}{"\n"}{end}{end}' 2>/dev/null | pick_service)"
}

# tf_load NS NAME: TF_KIND TF_REL TF_RELNS TF_CHART (Helm ownership and chart of the controller) + tf_reload; 1 when not found.
tf_load() {
  TF_NS="$1"; TF_NAME="$2"; TF_KIND=""; TF_REL=""; TF_RELNS=""; TF_CHART=""; TF_ARGS=""; TF_PORTS=""; TF_SVC=""; TF_RES=""
  _rows="$(kc get deploy,ds -A -l app.kubernetes.io/name=traefik -o 'jsonpath={range .items[*]}{.metadata.namespace}|{.metadata.name}|{.kind}|{.metadata.annotations.meta\.helm\.sh/release-name}|{.metadata.annotations.meta\.helm\.sh/release-namespace}|{.metadata.labels.helm\.sh/chart}{"\n"}{end}' 2>/dev/null | grep -F "$1|$2|" | head -n 1)"
  [ -n "$_rows" ] || return 1
  IFS='|' read -r _tx _ty TF_KIND TF_REL TF_RELNS TF_CHART <<EOF
$_rows
EOF
  TF_RES="$(printf '%s' "$TF_KIND" | tr 'A-Z' 'a-z')/$TF_NAME"
  tf_reload
}

# tf_locate: load the Traefik that serves this release (the reused one, else the chart's own).
tf_locate() {
  if [ "$TRAEFIK_REUSED" = 1 ]; then _lc="$TRAEFIK_CTL"; else _lc="$NS/$REL-traefik"; fi
  [ -n "$_lc" ] || return 1
  tf_load "${_lc%%/*}" "${_lc#*/}"
}

# tf_cport NAME: the container port of entrypoint NAME ("" when it does not exist), from --entryPoints.NAME.address=[host]:PORT[/proto]
tf_cport() {
  printf '%s\n' "$TF_ARGS" | awk -v n="$1" '
    BEGIN { p = tolower("--entryPoints." n ".address=") }
    index(tolower($0), p) == 1 { a = substr($0, length(p) + 1); sub(/^[^:]*:/, "", a); sub(/[^0-9].*$/, "", a); print a; exit }'
}
# tf_hostport NAME: the hostPort published for the container port named NAME (or numbered like the entrypoint), if any
tf_hostport() {
  _hc="$(tf_cport "$1")"
  printf '%s\n' "$TF_PORTS" | awk -F'|' -v n="$1" -v c="$_hc" '($1 == n || (c != "" && $2 == c)) && $3 != "" && $3 != 0 { print $3; exit }'
}
# tf_svcport NAME: "port|nodePort" of the Service port that leads to entrypoint NAME ("" when none)
tf_svcport() {
  _sc="$(tf_cport "$1")"
  printf '%s\n' "$TF_SVC" | awk -F'|' -v n="$1" -v c="$_sc" '$1 == "P" && ($2 == n || $4 == n || (c != "" && $4 == c)) { print $3 "|" $5; exit }'
}

node_addr() {
  _na="$(kc get nodes -o 'jsonpath={range .items[*]}{.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}' 2>/dev/null | grep .)"
  if [ "$(printf '%s\n' "$_na" | grep -c .)" = 1 ]; then printf '%s' "$_na"; else printf '<node-address>'; fi
}

# tf_ep_target NAME: sets EP_URL (where a proxy reaches entrypoint NAME: plain HTTP) and EP_NOTE.
tf_ep_target() {
  EP_URL=""; EP_NOTE=""
  _ec="$(tf_cport "$1")"
  if [ -z "$_ec" ]; then EP_NOTE="Traefik's \"$1\" entrypoint (its address could not be determined)"; return 0; fi
  _eh="$(tf_hostport "$1")"
  _esp="$(tf_svcport "$1")"; _esvc="$(printf '%s\n' "$TF_SVC" | sed -n '1{s/^S|\([^|]*\)|.*/\1/p;}')"
  _elb="$(printf '%s\n' "$TF_SVC" | sed -n '1{s/^S|[^|]*|[^|]*|\(.*\)$/\1/p;}')"
  if [ -n "$_eh" ]; then
    EP_URL="http://$(node_addr):$_eh"; EP_NOTE="Traefik entrypoint \"$1\": hostPort $_eh on every node that runs Traefik"
  elif [ -n "$_elb" ] && [ -n "$_esp" ]; then
    EP_URL="http://$_elb:${_esp%%|*}"; EP_NOTE="Traefik entrypoint \"$1\": port ${_esp%%|*} of the Service's load balancer"
  elif [ -n "$_esp" ] && [ -n "${_esp#*|}" ]; then
    EP_URL="http://$(node_addr):${_esp#*|}"; EP_NOTE="Traefik entrypoint \"$1\": NodePort ${_esp#*|} of Service $_esvc, on every node"
  else
    EP_NOTE="Traefik entrypoint \"$1\" (container port $_ec): no hostPort, load balancer or NodePort reaches it yet, so expose it first"
  fi
}

# tf_expose_set: the Helm --set key that publishes an entrypoint on the Service ("expose.default" since chart 34, a boolean before)
tf_expose_set() {
  _maj="${TF_CHART#traefik-}"; _maj="${_maj%%.*}"
  case "$_maj" in ""|*[!0-9]*) _maj=99 ;; esac
  if [ "$_maj" -ge 34 ]; then printf 'ports.%s.expose.default=true' "$ID_EP"; else printf 'ports.%s.expose=true' "$ID_EP"; fi
}

tf_manual() { # tf_manual WHY: fail before installing, with the change to make by hand
  die 2 "Traefik $TF_NS/$TF_NAME has no entrypoint \"$ID_EP\" on port $ID_OWNPORT, which identity.host=$IDNAME:$ID_OWNPORT needs (browsers are sent there to sign in), and $1.
Add it, then re-run this installer:
  1. give the Traefik container the argument   --entryPoints.$ID_EP.address=:$ID_CPORT/tcp
  2. publish port $ID_OWNPORT to container port $ID_CPORT (a hostPort, or a port on its Service)
With the official Traefik Helm chart that is:
  helm upgrade <release> traefik/traefik -n <namespace> --reuse-values --set ports.$ID_EP.port=$ID_CPORT --set ports.$ID_EP.exposedPort=$ID_OWNPORT --set ports.$ID_EP.expose.default=true
(use --set ports.$ID_EP.hostPort=$ID_OWNPORT instead of expose when Traefik uses hostPorts, and do not use --wait on a LoadBalancer without an address).
Or avoid the extra port: --set identity.host=id.${FACT_HOST:-<routes.host>} (a second host name, no entrypoint needed)."
}

tf_has_ep() { tf_reload; [ -n "$(tf_cport "$ID_EP")" ]; }

# tf_wait_applied: the controller carries the entrypoint and has rolled out (a change may arrive asynchronously, as with k3s).
tf_wait_applied() {
  poll_until "$TIMEOUT_S" tf_has_ep \
    || die 4 "the Traefik change was applied but $TF_NS/$TF_NAME did not get the \"$ID_EP\" entrypoint within $TIMEOUT. Look at: kubectl -n $TF_NS get $TF_RES -o yaml; kubectl -n $TF_NS get pods"
  kc -n "$TF_NS" rollout status "$TF_RES" --timeout "$TIMEOUT" >&2 \
    || die 4 "$TF_RES did not finish rolling out within $TIMEOUT. Look at: kubectl -n $TF_NS get pods -l app.kubernetes.io/name=traefik; kubectl -n $TF_NS describe pod -l app.kubernetes.io/name=traefik"
  tf_has_ep || die 4 "$TF_RES rolled out without the \"$ID_EP\" entrypoint"
}

# (a) a Helm-installed Traefik: upgrade its own release in place. Never --wait (a LoadBalancer Service without an address, as on
# microk8s, would never become ready); a DaemonSet or Deployment on hostPorts needs maxSurge=0 or its rolling update deadlocks
# (the surged pod cannot bind the ports the old one holds). The chart repo is passed with --repo so no repository is added to the
# user's Helm configuration, and Helm's caches live in the installer's temporary directory.
tf_add_helm() {
  case "$TF_CHART" in traefik-[0-9]*) ;; *) return 1 ;; esac
  [ -n "$TF_REL" ] || return 1
  _wh="$(tf_hostport "$WEB_EP")"
  set -- upgrade "$TF_REL" traefik --repo "$TRAEFIK_CHART_REPO" --version "${TF_CHART#traefik-}" -n "${TF_RELNS:-$TF_NS}" --reuse-values \
    --set "ports.$ID_EP.port=$ID_CPORT" --set "ports.$ID_EP.protocol=TCP"
  if [ -n "$_wh" ]; then
    set -- "$@" --set "ports.$ID_EP.hostPort=$ID_OWNPORT" --set updateStrategy.rollingUpdate.maxSurge=0 --set updateStrategy.rollingUpdate.maxUnavailable=1
  else
    set -- "$@" --set "ports.$ID_EP.exposedPort=$ID_OWNPORT" --set "$(tf_expose_set)"
  fi
  say "Traefik: adding the \"$ID_EP\" entrypoint (:$ID_CPORT, public port $ID_OWNPORT) to $TF_RES: helm upgrade of its release \"$TF_REL\" (namespace ${TF_RELNS:-$TF_NS}, chart $TF_CHART), values kept. Use --no-traefik-changes to be told instead."
  say "  helm $*"
  [ -z "$DRY_RUN" ] || { say "dry run: Traefik is not changed"; return 0; }
  mk_tmp
  ( export HELM_CACHE_HOME="$TMP/helm/cache" HELM_CONFIG_HOME="$TMP/helm/config" HELM_DATA_HOME="$TMP/helm/data"; hm "$@" ) \
    || die 3 "helm could not upgrade the Traefik release \"$TF_REL\" (output above); nothing of this release was installed. Is $TRAEFIK_CHART_REPO reachable from here? Make the change by hand with --no-traefik-changes for the exact steps."
  tf_wait_applied
}

# (b) k3s's bundled Traefik: a HelmChartConfig named traefik in kube-system (k3s's Helm controller applies it). An existing one
# is merged, never replaced: our `identity` block goes under its `ports:` key (or a new `ports:` is appended); other fields of
# the object (valuesSecrets, ...) stay, since `kubectl apply` only sets what is written.
tf_is_k3s() {
  [ "$TF_NS/$TF_NAME" = kube-system/traefik ] && kc -n kube-system get helmchart.helm.cattle.io traefik -o name >/dev/null 2>&1
}
# tf_add_global FILE: make sure FILE (HelmChartConfig values) has global.checkNewVersion/sendAnonymousUsage; user-set keys stay.
tf_add_global() {
  _gf="$1"
  if ! grep -Eq '^global:' "$_gf"; then
    printf 'global:\n  checkNewVersion: false\n  sendAnonymousUsage: false\n' >> "$_gf"; return 0
  fi
  grep -Eq '^global:[[:space:]]*$' "$_gf" || return 0   # inline `global:` form: left as the user wrote it
  for _k in checkNewVersion sendAnonymousUsage; do
    awk -v k="$_k" '
      /^global:[ \t]*$/ { ing = 1; print; next }
      ing && /^[^ \t#]/ { ing = 0 }
      ing && $0 ~ "^[ \t]+" k ":" { have = 1 }
      { print } END { exit have ? 0 : 1 }' "$_gf" > /dev/null && continue
    sed "/^global:[[:space:]]*\$/a\\
  $_k: false" "$_gf" > "$_gf.new" && mv "$_gf.new" "$_gf"
  done
  return 0
}
# tf_add_k3s [global]: the HelmChartConfig merge. With "global" only the version-check / usage-stats keys are ensured (no ports).
tf_add_k3s() {
  _gonly="${1:-}"
  _cur="$(kc -n kube-system get helmchartconfig.helm.cattle.io traefik -o 'jsonpath={.spec.valuesContent}' 2>/dev/null)" || _cur=""
  mk_tmp
  _ind=2
  _pi="$(printf '%s\n' "$_cur" | awk 'f && NF { match($0, /^ */); print RLENGTH; exit } /^ports:[ \t]*$/ { f = 1 }')"
  [ -z "$_pi" ] || [ "$_pi" = 0 ] || _ind="$_pi"
  _sp="$(awk -v n="$_ind" 'BEGIN { printf "%" n "s", "" }')"
  _maj="${TF_CHART#traefik-}"; _maj="${_maj%%.*}"; case "$_maj" in ""|*[!0-9]*) _maj=99 ;; esac
  {
    printf '%s%s:\n%s  port: %s\n%s  exposedPort: %s\n%s  protocol: TCP\n' "$_sp" "$ID_EP" "$_sp" "$ID_CPORT" "$_sp" "$ID_OWNPORT" "$_sp"
    if [ "$_maj" -ge 34 ]; then printf '%s  expose:\n%s    default: true\n' "$_sp" "$_sp"; else printf '%s  expose: true\n' "$_sp"; fi
  } > "$TMP/hcc-block.yaml"
  # Our own manifest file (pre-seeded before k3s started) is the one source of truth: k3s re-applies it on restart.
  _mf="${APS_K3S_MANIFESTS_DIR:-/var/lib/rancher/k3s/server/manifests}/traefik-config.yaml"
  _own=""; [ -f "$_mf" ] && [ "$(head -n 1 "$_mf")" = "$K3S_TC_MARK" ] && _own=1
  if [ -z "$_cur" ] && [ -n "$_own" ]; then   # k3s has not applied the file yet: its values are the current ones
    _cur="$(sed -n '/^  valuesContent:/,$p' "$_mf" | sed 1d | sed 's/^    //')"
  fi
  if [ -n "$_gonly" ] || printf '%s\n' "$_cur" | grep -Eq "^[[:space:]]+$ID_EP:[[:space:]]*\$"; then
    printf '%s\n' "$_cur" > "$TMP/hcc-values.yaml"
  elif [ -z "$_cur" ]; then { printf 'ports:\n'; cat "$TMP/hcc-block.yaml"; } > "$TMP/hcc-values.yaml"
  elif printf '%s\n' "$_cur" | grep -Eq '^ports:[[:space:]]*$'; then
    printf '%s\n' "$_cur" | sed "/^ports:[[:space:]]*\$/r $TMP/hcc-block.yaml" > "$TMP/hcc-values.yaml"
  elif printf '%s\n' "$_cur" | grep -Eq '^ports:'; then
    return 1   # `ports:` in flow style or inline: not merged blindly
  else { printf '%s\n' "$_cur"; printf 'ports:\n'; cat "$TMP/hcc-block.yaml"; } > "$TMP/hcc-values.yaml"
  fi
  tf_add_global "$TMP/hcc-values.yaml" || return 1
  printf '%s\n' "$_cur" > "$TMP/hcc-cur.yaml"
  if [ "$(cat "$TMP/hcc-cur.yaml")" = "$(cat "$TMP/hcc-values.yaml")" ]; then
    [ -z "$_gonly" ] || return 0
    say "Traefik: the HelmChartConfig kube-system/traefik already defines ports.$ID_EP; waiting for k3s to roll it out"
    [ -n "$DRY_RUN" ] || tf_wait_applied
    return 0
  fi
  {
    [ -z "$_own" ] || printf '%s\n' "$K3S_TC_MARK"
    printf 'apiVersion: helm.cattle.io/v1\nkind: HelmChartConfig\nmetadata:\n  name: traefik\n  namespace: kube-system\nspec:\n  valuesContent: |2-\n'
    sed 's/^/    /' "$TMP/hcc-values.yaml"
  } > "$TMP/hcc.yaml"
  if [ -n "$_gonly" ]; then
    say "Traefik: turning off Traefik's version check and usage stats in k3s's bundled Traefik through the HelmChartConfig kube-system/traefik$([ -z "$_cur" ] || printf ' (merged into yours)'). Use --no-traefik-changes to leave them."
  else
    say "Traefik: adding the \"$ID_EP\" entrypoint (:$ID_CPORT, public port $ID_OWNPORT) to k3s's bundled Traefik through the HelmChartConfig kube-system/traefik$([ -z "$_cur" ] || printf ' (merged into yours)'). Use --no-traefik-changes to be told instead."
  fi
  [ -z "$DRY_RUN" ] || { say "dry run: Traefik is not changed"; return 0; }
  if [ -n "$_own" ]; then   # k3s's deploy controller picks the changed file up (and keeps it on restart)
    (umask 077; cp "$TMP/hcc.yaml" "$_mf.aps-new") && mv "$_mf.aps-new" "$_mf" || die 3 "could not write $_mf; nothing of this release was installed"
  else
    kc apply -f "$TMP/hcc.yaml" >&2 || die 3 "could not apply the HelmChartConfig kube-system/traefik; nothing of this release was installed"
  fi
  if [ -n "$_gonly" ]; then
    kc -n "$TF_NS" rollout status "$TF_RES" --timeout "$TIMEOUT" >&2 \
      || die 4 "$TF_RES did not finish rolling out within $TIMEOUT. Look at: kubectl -n $TF_NS get pods -l app.kubernetes.io/name=traefik"
    return 0
  fi
  tf_wait_applied
}

ensure_identity_entrypoint() {
  [ "$TRAEFIK_REUSED" = 1 ] || return 0
  _wantid=""; [ "$IDENTITY_CHECK" = 1 ] && [ -n "$ID_OWNPORT" ] && _wantid=1
  if [ -z "$TRAEFIK_CTL" ] || ! tf_load "${TRAEFIK_CTL%%/*}" "${TRAEFIK_CTL#*/}"; then
    [ -z "$_wantid" ] || warn "traefik.install=false but no Traefik controller was found; cannot check for the \"$ID_EP\" entrypoint (port $ID_OWNPORT)"
    return 0
  fi
  if tf_is_k3s; then
    if [ -n "$NO_TRAEFIK_CHANGES" ]; then
      say "Traefik: --no-traefik-changes: k3s's bundled Traefik version check and usage stats are left as the cluster has them"
    elif [ -z "$_wantid" ]; then
      tf_add_k3s global || true
    fi
  fi
  [ -n "$_wantid" ] || return 0
  _have="$(tf_cport "$ID_EP")"
  if [ -n "$_have" ]; then
    if [ "$_have" = "$ID_CPORT" ] || [ "$_have" = "$ID_OWNPORT" ]; then
      say "Traefik: $TF_NS/$TF_NAME already has the \"$ID_EP\" entrypoint on :$_have; nothing to change"
      if [ -z "$NO_TRAEFIK_CHANGES" ] && tf_is_k3s; then tf_add_k3s global || true; fi
      return 0
    fi
    die 2 "Traefik $TF_NS/$TF_NAME already has an entrypoint named \"$ID_EP\" but on port $_have, not the $ID_CPORT that identity.host=$IDNAME:$ID_OWNPORT maps to. Use --set identity.host=$IDNAME:$_have, or rename the entrypoint the chart uses with --set traefik.entryPoints.identity=<name>."
  fi
  [ -z "$NO_TRAEFIK_CHANGES" ] || tf_manual "--no-traefik-changes was given"
  if tf_is_k3s; then
    tf_add_k3s || tf_manual "the HelmChartConfig kube-system/traefik already sets ports in a form this script does not merge"
  elif tf_add_helm; then :
  else
    tf_manual "it was not installed by the official Traefik Helm chart (no meta.helm.sh annotations / chart label), so this script does not know how to change it"
  fi
}

# ---------------------------------------------------------------- is sign-in possible?
# probe_identity URL HOSTHEADER: the identity provider's discovery document answers 200 within PROBE_WAIT seconds.
probe_identity() {
  _pe=$(( $(date +%s) + PROBE_WAIT ))
  while :; do
    _sv="$POLL_HOST"; POLL_HOST="$2"; _c="$(http_code "$1/.well-known/openid-configuration")"; POLL_HOST="$_sv"
    [ "$_c" = 200 ] && return 0
    [ "$(date +%s)" -ge "$_pe" ] && return 1
    sleep "$POLL"
  done
}

# check_signin: the app being up is not enough, people sign in through the identity provider. (1) With its own port, Traefik must
# have the entrypoint. (2) Its discovery document must answer through Traefik with the identity Host header. With TLS upstream
# the public https URL is tried first: if it answers the proxy mapping is proven; if not, the mapping is a REQUIRED step the
# installer cannot do (UPSTREAM_REQUIRED=1, printed at the end). Anything else that cannot work exits 4.
check_signin() {
  UPSTREAM_REQUIRED=""
  [ "$IDENTITY_CHECK" = 1 ] || return 0
  _pubport="${ID_OWNPORT:-$ID_PORT}"; _pubsfx=""; [ -z "$_pubport" ] || _pubsfx=":$_pubport"
  if [ -n "$ID_OWNPORT" ] && tf_locate && [ -z "$(tf_cport "$ID_EP")" ]; then
    die 4 "sign-in cannot work: identity.host is $IDNAME:$ID_OWNPORT but Traefik $TF_NS/$TF_NAME has no \"$ID_EP\" entrypoint, so nothing serves that port (browsers are redirected there to sign in). Add the entrypoint (re-run this installer without --no-traefik-changes, or see docs/install.md, One host name only)."
  fi
  if [ "$TLS_MODE" = upstream ]; then
    _save="$PROBE_WAIT"; PROBE_WAIT=$((PROBE_WAIT / 3))
    if probe_identity "https://$IDNAME$_pubsfx" ""; then
      PROBE_WAIT="$_save"
      say "Sign-in: https://$IDNAME$_pubsfx/ answers: the TLS proxy / tunnel reaches the identity provider"
      return 0
    fi
    PROBE_WAIT="$_save"
    UPSTREAM_REQUIRED=1
  fi
  if [ "$DISCOVERED" != 1 ] || [ "${POLL_OK:-0}" != 1 ]; then
    say "Sign-in: the identity provider's discovery document was not probed (Traefik is not reachable from this machine; see above)."
    return 0
  fi
  _base="$(printf '%s' "$POLL_URL" | sed 's#^\([a-z]*://[^:/]*\).*#\1#')"
  if [ -n "$ID_OWNPORT" ]; then _base="$_base:$ID_OWNPORT"; else _base="$POLL_URL"; fi
  if probe_identity "$_base" "$IDNAME"; then
    say "Sign-in: the identity provider answers through Traefik at $_base (Host: $IDNAME)"
    return 0
  fi
  if [ "$TLS_MODE" = upstream ] && [ -n "$ID_OWNPORT" ]; then
    warn "the identity provider does not answer at $_base from this machine; with TLS upstream that port may only exist on the proxy side. Sign-in works only once the mapping below is in place."
    return 0
  fi
  die 4 "sign-in cannot work: the identity provider's discovery document does not answer at $_base (Host: $IDNAME)${ID_OWNPORT:+. Traefik has the \"$ID_EP\" entrypoint, but port $ID_OWNPORT is not published/open on this address (hostPort, Service port, firewall)}. Browsers are sent to $IDNAME${ID_OWNPORT:+:$ID_OWNPORT} to sign in. Look at: kubectl -n $NS get pods -l app.kubernetes.io/name=zitadel; kubectl -n $NS get ingressroute"
}

# TLS in front of Traefik: the mapping the proxy / tunnel must provide, with the real addresses
print_upstream_mapping() {
  tf_locate >/dev/null 2>&1 || { TF_ARGS=""; TF_PORTS=""; TF_SVC=""; }
  _pp="${ID_PORT:-443}"
  tf_ep_target "$WEB_EP"; _wurl="$EP_URL"; _wnote="$EP_NOTE"
  if [ -n "$UPSTREAM_REQUIRED" ]; then
    printf '\n  REQUIRED, and only you can do it: sign-in works once your TLS proxy / tunnel maps the public https ports to Traefik\n  (already done? this machine could not reach the public address to check; a proxy on this same host often cannot be\n  reached from the host itself, so open the app in a browser to confirm).\n'
  else
    printf '\n  TLS proxy / tunnel mapping (checked from here, it works):\n'
  fi
  printf '  TLS ends in front of the cluster (tls.mode=upstream); Traefik speaks plain HTTP. Forward, keeping the Host header unchanged:\n'
  _iurl=""
  if [ -n "$ID_OWNPORT" ]; then
    printf '      https://%s:%s   ->   %s\n          (%s)\n' "${FACT_HOST:-<routes.host>}" "$_pp" "${_wurl:-<Traefik web entrypoint>}" "$_wnote"
    tf_ep_target "$ID_EP"; _iurl="$EP_URL"
    printf '      https://%s:%s   ->   %s\n          (%s)\n' "$IDNAME" "$ID_OWNPORT" "${_iurl:-<Traefik identity entrypoint>}" "$EP_NOTE"
  else
    printf '      https://%s:%s  and  https://%s:%s   ->   %s\n          (%s)\n' "${FACT_HOST:-<routes.host>}" "$_pp" "$IDNAME" "$_pp" "${_wurl:-<Traefik web entrypoint>}" "$_wnote"
  fi
  if [ -n "$_wurl" ]; then
    printf '      for example with Caddy:   %s:%s { reverse_proxy %s }\n' "${FACT_HOST:-<routes.host>}" "$_pp" "${_wurl#http://}"
    if [ -n "$_iurl" ]; then printf '                                %s:%s { reverse_proxy %s }\n' "$IDNAME" "$ID_OWNPORT" "${_iurl#http://}"; fi
  fi
  if [ -n "$ID_OWNPORT" ] && [ -n "$UPSTREAM_REQUIRED" ]; then
    printf '      (a proxy on this same host cannot listen on a port that Traefik already holds as a hostPort: use another host or a tunnel for it.)\n'
  fi
}

# ---------------------------------------------------------------- chart
fetch_chart() {
  CHART_REF=""
  CHART_VERSIONED=""
  if [ -n "$CHART_SHA256" ]; then
    CHART_SHA256="$(printf '%s' "$CHART_SHA256" | tr 'A-F' 'a-f')"
    printf '%s' "$CHART_SHA256" | grep -Eq '^[0-9a-f]{64}$' || die 2 "--chart-sha256 must be 64 hex digits"
  fi
  if [ -n "$CHART" ]; then
    [ -e "$CHART" ] || die 2 "--chart $CHART does not exist"
    CHART_REF="$CHART"
    if [ -n "$CHART_SHA256" ]; then
      [ -f "$CHART" ] || die 2 "--chart-sha256 applies to a packaged chart (.tgz), not the directory $CHART"
      [ "$(sha256_of "$CHART")" = "$CHART_SHA256" ] || die 2 "checksum mismatch for $CHART; refusing to install it"
    fi
    if [ -d "$CHART" ] && ! { ls "$CHART"/charts/argo-workflows-*.tgz && ls "$CHART"/charts/traefik-*.tgz && ls "$CHART"/charts/zitadel-*.tgz; } >/dev/null 2>&1; then
      say "building chart dependencies"
      hm dependency build "$CHART" >&2 || die 2 "helm dependency build failed"
    fi
    return 0
  fi
  _u="${CHART_URL:-$DEFAULT_CHART_URL}"
  [ -n "$_u" ] || die 2 "no chart source: pass --chart DIR|TGZ or --chart-url URL"
  case "$_u" in
    oci://*)
      [ -z "$CHART_SHA256" ] || die 2 "--chart-sha256 applies to a .tgz chart; an oci:// chart is checked by its registry digest"
      CHART_REF="$_u"; CHART_VERSIONED=1 ;;
    http://*|https://*)
      case "$_u" in
        http://*) [ -n "$PLAIN_HTTP" ] || die 2 "refusing to download the chart over plain http ($_u); use https://, or pass --plain-http for a local/lab server" ;;
      esac
      mk_tmp
      _f="$TMP/chart.tgz"
      say "downloading the chart from $_u"
      fetch "$_u" "$_f" || die 2 "download of $_u failed"
      if [ -n "$CHART_SHA256" ]; then
        _sum="$CHART_SHA256"
      else
        fetch "$_u.sha256" "$TMP/chart.tgz.sha256" || die 2 "download of $_u.sha256 failed (the checksum file is required unless --chart-sha256 is given)"
        _sum="$(cut -d' ' -f1 <"$TMP/chart.tgz.sha256" | head -n 1)"
      fi
      [ "$(sha256_of "$_f")" = "$_sum" ] || die 2 "checksum mismatch for the downloaded chart $_u; refusing to install it"
      CHART_REF="$_f" ;;
    *) die 2 "unsupported chart URL \"$_u\" (use https://...tgz or oci://...)" ;;
  esac
}

# ---------------------------------------------------------------- install
run_helm() {
  set -- upgrade --install "$REL" "$CHART_REF" -n "$NS" --wait --timeout "$TIMEOUT" --reset-then-reuse-values
  if [ -n "$TRAEFIK_VALUES" ]; then set -- "$@" -f "$TRAEFIK_VALUES"; fi
  if [ -n "$SEC_VALUES" ]; then set -- "$@" -f "$SEC_VALUES"; fi
  if [ -n "$ID_VALUES" ]; then set -- "$@" -f "$ID_VALUES"; fi
  if [ -n "$CHART_VERSIONED" ] && [ -n "$VERSION" ]; then set -- "$@" --version "$VERSION"; fi
  eval "set -- \"\$@\" $HELM_USER"
  [ -z "$DRY_RUN" ] || set -- "$@" --dry-run
  if [ -n "$PLAIN_HTTP" ] && [ -n "$CHART_VERSIONED" ]; then set -- "$@" --plain-http; fi
  # Zitadel's init/setup Jobs are ordinary Jobs whose pod template is immutable: remove the finished ones so an upgrade
  # recreates them (migrations re-run) instead of failing on the patch.
  if [ -z "$DRY_RUN" ] && hm status "$REL" -n "$NS" >/dev/null 2>&1; then
    kc -n "$NS" delete job "$REL-zitadel-init" "$REL-zitadel-setup" --ignore-not-found >/dev/null 2>&1 || true
  fi
  say "Installing release \"$REL\" into namespace \"$NS\" (pulls images and waits for the pods; a first install takes a few minutes)"
  if ! hm "$@"; then
    warn "helm failed. Release status and recent warning events follow; re-running this installer resumes where it stopped."
    hm status "$REL" -n "$NS" >&2 || true
    kc -n "$NS" get events --field-selector type=Warning --sort-by=.lastTimestamp 2>&1 | tail -n 15 >&2
    exit 3
  fi
}

# ---------------------------------------------------------------- waiting and reporting
# Stamp the Argo CRDs (applied by the chart's hook Job, which sets no Helm ownership) as belonging to this release, so
# a re-run or a reinstall after uninstall.sh is not mistaken for a foreign Argo (see preflight).
mark_crds() {
  kc annotate crd workflows.argoproj.io "meta.helm.sh/release-name=$REL" "meta.helm.sh/release-namespace=$NS" --overwrite >/dev/null 2>&1 || true
}

http_code() { # http_code URL -> 3-digit code (000 on failure)
  if command -v curl >/dev/null 2>&1; then
    # POLL_HOST: the public host name goes in the Host header, so the address can be used without DNS
    curl -s -o /dev/null -m 5 ${POLL_HOST:+-H "Host: $POLL_HOST"} -w '%{http_code}' "$1" </dev/null 2>/dev/null || printf '000'
  elif command -v wget >/dev/null 2>&1; then
    if wget -q -T 5 -O /dev/null ${POLL_HOST:+--header="Host: $POLL_HOST"} "$1" </dev/null 2>/dev/null; then printf '200'; else printf '000'; fi
  else
    printf '000'
  fi
}

# poll_ready BASE SECONDS: success once BASE/readyz answers 200 within SECONDS.
poll_ready() {
  _end=$(( $(date +%s) + $2 ))
  while :; do
    [ "$(http_code "$1/readyz")" = 200 ] && return 0
    [ "$(date +%s)" -ge "$_end" ] && return 1
    sleep "$POLL"
  done
}

# Sets BASE_URL and DISCOVERED (1 = a usable address was found or given), and TRAEFIK_NS / TRAEFIK_SVC (the Traefik Service
# that serves this release; used for the port-forward hint).
discover_url() {
  # BASE_URL: where the app is opened (names); POLL_URL + POLL_HOST: where this machine reaches it for the readiness check
  # (an address, with the public host as the Host header, so no DNS is needed).
  BASE_URL=""; DISCOVERED=0; POLL_URL=""; POLL_HOST="${PUBLIC_HOST:-}"; POLL_OK=0
  TRAEFIK_NS="$NS"; TRAEFIK_SVC="$REL-traefik"
  if [ -n "$URL_OVERRIDE" ]; then
    POLL_URL="${URL_OVERRIDE%/}"; BASE_URL="$POLL_URL"; DISCOVERED=1
    if [ -n "$PUBLIC_HOST" ]; then
      case "$POLL_URL" in https://*) _os=https ;; *) _os=http ;; esac
      [ "$(release_value tls mode)" != upstream ] || _os=https
      BASE_URL="$_os://$PUBLIC_HOST${ID_PORT:+:$ID_PORT}"
    fi
    # TLS ends in front of Traefik: the given https URL leads to the proxy, which this machine may not reach (it may be
    # the proxy's own host); probe Traefik's own plain-HTTP entrypoint on the node instead, with the public Host header.
    if { [ "${TLS_MODE:-}" = upstream ] || [ "$(release_value tls mode)" = upstream ]; } && tf_locate; then
      tf_ep_target "$WEB_EP"; [ -z "$EP_URL" ] || POLL_URL="$EP_URL"
    fi
    return 0
  fi
  # The public host and TLS come from the release's IngressRoute (routes.host / tls.mode).
  _r="$(kc -n "$NS" get ingressroute "$REL" -o 'jsonpath={.spec.tls.secretName}|{.spec.routes[0].match}' 2>/dev/null)" || _r=""
  _match=""; _tls=""
  IFS='|' read -r _tls _match <<EOF   # the match is last: it contains | itself
$_r
EOF
  _host="$(printf '%s' "$_match" | sed -n 's/.*Host(`\([^`]*\)`).*/\1/p')"
  # The Traefik Service(s) (ours or the cluster's): the first one with a load-balancer address wins.
  _svcs="$(kc get svc -A -l app.kubernetes.io/name=traefik -o 'jsonpath={range .items[*]}{.metadata.namespace}|{.metadata.name}|{.status.loadBalancer.ingress[0].ip}|{.status.loadBalancer.ingress[0].hostname}{"\n"}{end}' 2>/dev/null)" || _svcs=""
  _ip=""; _hn=""; _first=1
  while IFS='|' read -r _sn _sv _sip _shn; do
    [ -n "$_sv" ] || continue
    if [ "$_first" = 1 ]; then TRAEFIK_NS="$_sn"; TRAEFIK_SVC="$_sv"; _first=0; fi
    if [ -n "$_sip$_shn" ]; then TRAEFIK_NS="$_sn"; TRAEFIK_SVC="$_sv"; _ip="$_sip"; _hn="$_shn"; break; fi
  done <<EOF
$_svcs
EOF
  _addr="${_host:-${_ip:-$_hn}}"
  # k3s's Traefik answers on every node address through its host ports 80/443.
  [ -n "$_addr" ] || { [ -z "$BOOTSTRAPPED" ] || _addr="$(host_ip)"; }
  [ -n "$_addr" ] || return 0
  _scheme=http
  [ -z "$_tls" ] || _scheme=https
  _pt="${ID_PORT:-$(release_value routes port)}"
  BASE_URL="$_scheme://$_addr${_pt:+:$_pt}"
  POLL_URL="$BASE_URL"
  if [ "${TLS_MODE:-}" = upstream ] || [ "$(release_value tls mode)" = upstream ]; then
    # TLS ends in front of Traefik: people use https://host[:port], but from here the only thing to probe is Traefik's own
    # plain-HTTP entrypoint (no certificate, and the public port is the proxy's, not Traefik's).
    BASE_URL="https://${_host:-$_addr}${_pt:+:$_pt}"; POLL_URL="http://${_ip:-${_hn:-$_addr}}"
    # no load-balancer address (microk8s): the public name leads to the proxy, not to Traefik; use Traefik's own node address
    if [ -z "${_ip:-$_hn}" ] && tf_locate; then tf_ep_target "$WEB_EP"; [ -z "$EP_URL" ] || POLL_URL="$EP_URL"; fi
    [ -z "$_host" ] || POLL_HOST="$_host"
    DISCOVERED=1
    return 0
  fi
  # reach the cluster by its load-balancer address when there is one, naming the host in the Host header
  if [ -n "$_host" ] && [ -n "${_ip:-$_hn}" ]; then POLL_URL="$_scheme://${_ip:-$_hn}${_pt:+:$_pt}"; POLL_HOST="$_host"; fi
  DISCOVERED=1
}

# Temporary port-forward to the API (it answers /readyz itself); sets PF_URL.
start_portforward() {
  PF_URL=""
  mk_tmp
  kubectl ${CTX:+--context "$CTX"} -n "$NS" port-forward "svc/$REL-api" :80 </dev/null >"$TMP/pf.out" 2>&1 &
  PF_PID=$!
  _n=0
  while [ "$_n" -lt 30 ]; do
    _port="$(sed -n 's/.*127\.0\.0\.1:\([0-9][0-9]*\) *->.*/\1/p' "$TMP/pf.out" 2>/dev/null | head -n 1)"
    if [ -n "$_port" ]; then PF_URL="http://127.0.0.1:$_port"; return 0; fi
    sleep 1; _n=$((_n + 1))
  done
  return 1
}

wait_app() {
  # api.replicaCount=0 (e.g. while restoring a database before the first start): nothing can answer /readyz, so do
  # not wait for the app; only the web Deployment is checked.
  _rep="$(kc -n "$NS" get deploy "$REL-api" -o 'jsonpath={.spec.replicas}' 2>/dev/null)" || _rep=""
  if [ "$_rep" = 0 ]; then
    say "the API is scaled to 0 replicas (api.replicaCount=0): not waiting for the app to answer; scale it up to start serving."
    kc -n "$NS" rollout status "deploy/$REL-web" --timeout "$TIMEOUT" >&2 \
      || die 4 "deployment $REL-web did not become ready within $TIMEOUT. Look at: kubectl -n $NS get pods"
    discover_url
    APSD_ZERO=1
    return 0
  fi
  # argo-server (every processing verb goes through it; with the Argo UI on it also holds for the identity bootstrap Secret)
  # is waited for too, so "ready" never leaves Argo unreachable.
  _ds="api orchestrator web"
  ! kc -n "$NS" get deploy "$REL-argo-workflows-server" >/dev/null 2>&1 || _ds="$_ds argo-workflows-server"
  for _d in $_ds; do
    kc -n "$NS" rollout status "deploy/$REL-$_d" --timeout "$TIMEOUT" >&2 \
      || die 4 "deployment $REL-$_d did not become ready within $TIMEOUT. Look at: kubectl -n $NS get pods; kubectl -n $NS describe pod -l app.kubernetes.io/instance=$REL"
  done
  discover_url
  if [ "$DISCOVERED" = 1 ]; then
    _b1="$TIMEOUT_S"; [ "$_b1" -le 60 ] || _b1=60
    if poll_ready "$POLL_URL" "$_b1"; then POLL_OK=1; return 0; fi
    [ "$TIMEOUT_S" -gt "$_b1" ] || die 4 "the app did not answer $POLL_URL/readyz within $TIMEOUT"
    warn "$POLL_URL/readyz does not answer from this machine yet; checking the app through a port-forward instead"
  fi
  start_portforward || die 4 "could not open a port-forward to svc/$REL-api"
  _rest=$((TIMEOUT_S - 1)); [ "$_rest" -ge 1 ] || _rest=1
  poll_ready "$PF_URL" "$_rest" || die 4 "the app did not answer /readyz within $TIMEOUT (checked through a port-forward to the API). Look at: kubectl -n $NS logs deploy/$REL-api (and deploy/$REL-orchestrator)"
  [ "$DISCOVERED" = 0 ] || warn "the app is ready, but $POLL_URL does not answer from this machine (firewall, DNS, or Traefik still starting: kubectl -n $TRAEFIK_NS get pods -l app.kubernetes.io/name=traefik)"
}

# Sets IX_READY IX_TOTAL IX_SET IX_LINE; IX_TOTAL=-1 when there is no index DaemonSet (plate solving disabled, or referenceData.mode=volume).
# The DaemonSet lives in the chart's system namespace (namespaces.system, else <namespace>-system).
index_state() {
  IX_READY=0; IX_TOTAL=-1; IX_SET=""; IX_LINE=""
  _sysns="$(user_value namespaces system)"; [ -n "$_sysns" ] || _sysns="${NS}-system"
  _ds="$(kc -n "$_sysns" get ds "$REL-index-fetcher" -o 'jsonpath={.status.desiredNumberScheduled}|{.spec.template.spec.containers[0].env[?(@.name=="SET_ID")].value}|{.spec.template.spec.containers[0].env[?(@.name=="LABEL_KEY")].value}' 2>/dev/null)" || return 0
  _tot=""; _lk=""
  IFS='|' read -r _tot IX_SET _lk <<EOF
$_ds
EOF
  IX_TOTAL="${_tot:-0}"; _lk="${_lk:-aps/index-set}"
  _pk="${_lk%/*}/index-progress"
  _lke="$(printf '%s' "$_lk" | sed 's/\./\\./g')"; _pke="$(printf '%s' "$_pk" | sed 's/\./\\./g')"
  _nodes="$(kc get nodes -o 'jsonpath={range .items[*]}{.metadata.name}{"|"}{.metadata.labels.'"$_lke"'}{"|"}{.metadata.annotations.'"$_pke"'}{"\n"}{end}' 2>/dev/null)"
  _prog=""
  while IFS='|' read -r _n _l _a; do
    [ -n "$_n" ] || continue
    if [ -n "$_l" ] && [ "$_l" = "$IX_SET" ]; then IX_READY=$((IX_READY + 1))
    elif [ -n "$_a" ]; then _prog="$_prog $_n=$_a"; fi
  done <<EOF
$_nodes
EOF
  IX_LINE="index sets: $IX_READY of $IX_TOTAL eligible nodes ready (set $IX_SET)"
  [ -z "$_prog" ] || IX_LINE="$IX_LINE; progress:$_prog"
}

# referenceData.mode=volume: the newest refdata-populate Job of this release fills the shared volume (the chart names one per selection).
# Sets RD_JOB (empty: none), RD_STATE (running | complete | failed) and RD_LINE (with the last progress line of each container).
refdata_state() {
  RD_JOB=""; RD_STATE=""; RD_LINE=""
  _rj="$(kc -n "$NS" get job -l "app.kubernetes.io/component=refdata-populate,app.kubernetes.io/instance=$REL" --sort-by=.metadata.creationTimestamp \
    -o 'jsonpath={range .items[*]}{.metadata.name}|{.status.succeeded}|{.status.conditions[?(@.type=="Failed")].status}|{.status.failed}{"\n"}{end}' 2>/dev/null | tail -n 1)"
  [ -n "$_rj" ] || return 0
  IFS='|' read -r RD_JOB _rs _rf _rn <<EOF
$_rj
EOF
  [ -n "$RD_JOB" ] || return 0
  if [ "${_rs:-0}" -ge 1 ] 2>/dev/null; then RD_STATE=complete
  elif [ "$_rf" = True ]; then RD_STATE=failed
  else RD_STATE=running; fi
  RD_LINE="reference data: populate Job $RD_JOB $RD_STATE"
  [ "${_rn:-0}" -ge 1 ] 2>/dev/null && [ "$RD_STATE" = running ] && RD_LINE="$RD_LINE (retry after $_rn failed attempt(s))"
  if [ "$RD_STATE" = running ]; then
    for _c in indexes catalog; do
      _p="$(kc -n "$NS" logs "job/$RD_JOB" -c "$_c" --tail=50 2>/dev/null | sed -n 's/.*run\.sh: progress: //p' | tail -n 1)"
      [ -z "$_p" ] || RD_LINE="$RD_LINE; $_c $_p files"
    done
  fi
  return 0
}

report_refdata() {
  refdata_state
  if [ -z "$RD_JOB" ]; then
    say "reference data: referenceData.mode=volume without a populate Job (referenceData.writeVolume is empty): the shared volume must already hold the sets (docs/cloud.md); nothing to wait for"
    return 0
  fi
  say "$RD_LINE"
  if [ "$WAIT_INDEXES" -gt 0 ] && [ "$RD_STATE" = running ]; then
    _end=$(( $(date +%s) + WAIT_INDEXES ))
    say "waiting up to ${WAIT_INDEXES}s for the populate Job (Ctrl-C is safe: it continues in the cluster)"
    while [ "$RD_STATE" = running ] && [ "$(date +%s)" -lt "$_end" ]; do
      sleep "$POLL"
      refdata_state
    done
    say "$RD_LINE"
  fi
  case "$RD_STATE" in
    running) say "solve and photometry are not ready until it completes; the app is usable (follow it: kubectl -n $NS logs -f job/$RD_JOB --all-containers --prefix)" ;;
    failed) warn "the populate Job $RD_JOB ran out of retries: kubectl -n $NS logs job/$RD_JOB --all-containers --prefix. Fix the cause, delete the Job (kubectl -n $NS delete job $RD_JOB) and re-run this installer" ;;
  esac
  return 0
}

report_indexes() {
  index_state
  if [ "$IX_TOTAL" -lt 0 ]; then
    _rdm="$(user_value referenceData mode)"; [ -n "$_rdm" ] || _rdm="$(release_value referenceData mode)"
    if [ "$_rdm" = volume ]; then report_refdata; return 0; fi
    say "index sets: plate solving is disabled (plateSolve.enabled=false)"; return 0
  fi
  say "$IX_LINE"
  if [ "$WAIT_INDEXES" -gt 0 ] && [ "$IX_READY" -lt "$IX_TOTAL" ]; then
    _end=$(( $(date +%s) + WAIT_INDEXES ))
    say "waiting up to ${WAIT_INDEXES}s for the indexes (Ctrl-C is safe: the download continues in the cluster)"
    while [ "$IX_READY" -lt "$IX_TOTAL" ] && [ "$(date +%s)" -lt "$_end" ]; do
      sleep "$POLL"
      index_state
    done
    say "$IX_LINE"
  fi
  if [ "$IX_READY" -lt "$IX_TOTAL" ]; then
    say "solve is not ready on $((IX_TOTAL - IX_READY)) nodes yet; the app is usable (solve runs wait until a node is ready)"
  fi
}

final_message() {
  if [ "$DISCOVERED" = 1 ]; then _url="$BASE_URL"; else _url="http://localhost:8080"; fi
  _ready="${BRAND_NAME} is ready."
  [ -z "${UPSTREAM_REQUIRED:-}" ] || _ready="${BRAND_NAME} is installed. The public https address could not be reached from this machine, so the TLS proxy / tunnel mapping below is unverified: sign-in works once it is in place (REQUIRED)."
  [ "${APSD_ZERO:-0}" != 1 ] || _ready="${BRAND_NAME} is installed, with apsd scaled to 0 (it does not serve yet: re-run without api.replicaCount=0)."
  cat <<MSG

$_ready

  Open:      $_url/
MSG
  if [ "$DISCOVERED" = 0 ]; then
    cat <<MSG
             (no Traefik address was found: make the host names (routes.host and id.<routes.host>) resolve to Traefik;
              for a local try: kubectl -n $TRAEFIK_NS port-forward svc/$TRAEFIK_SVC 8080:80 with routes.port=8080)
MSG
  fi
  if [ "${TLS_MODE:-}" = upstream ] && [ "${IDENTITY_CHECK:-}" = 1 ]; then print_upstream_mapping; fi
  if [ -n "$WITH_MONITORING" ]; then
    # own host (grafana.<name>) in subdomains mode, else the /grafana/ path on the app host
    _gurl="$_url/grafana/"
    if [ -n "$(user_value domain name)" ] && [ "$(user_value domain mode)" != single-host ] && [ -n "${PUBLIC_HOST:-}" ]; then
      _gurl="$(printf '%s/' "$_url" | sed "s#://$PUBLIC_HOST#://grafana.$PUBLIC_HOST#")"
    fi
    cat <<MSG

  Grafana:   $_gurl
             (sign in with your platform account; platform administrators only)
MSG
  fi
  cat <<MSG

  First user: open it and create your account (the first account becomes the owner, a platform administrator).
  Further sign-ups follow identity.enrollment (default first-user: closed after the first). Accounts, passwords and
  passkeys live in the identity provider; its admin login is in the Secret aps-zitadel (see docs/install.md, Identity).

  Solve progress per node:   kubectl get nodes -L aps/index-set   (referenceData.mode=volume: kubectl -n $NS get job -l app.kubernetes.io/component=refdata-populate)
  Upgrade:                   re-run this installer (same flags); data and secrets are kept
  Uninstall (keeps data):    curl -sfL $UNINSTALL_URL | sh -s -- -n $NS --release $REL --yes
                             (add --purge-data to delete the database and stored frames too)
MSG
  if [ -n "$BOOTSTRAPPED" ]; then
    cat <<MSG

  This host runs single-node k3s (installed by --bootstrap):
    kubectl:                 export KUBECONFIG=$K3S_KUBECONFIG   (root-only file; or: sudo k3s kubectl ...)
    Remove k3s as well:      curl -sfL $UNINSTALL_URL | sudo sh -s -- --remove-k3s --purge-indexes --yes
                             (deletes the whole single-node cluster and everything stored in it)
MSG
  fi
}

# The bundled identity provider is configured by a Job (project, OIDC clients, service account): wait for it, since the
# first login needs it. Nothing to wait for with an external provider.
wait_identity() {
  [ "$(kc -n "$NS" get job -l app.kubernetes.io/component=identity-bootstrap -o name 2>/dev/null | grep -c .)" -gt 0 ] || return 0
  say "Waiting for the identity provider bootstrap Job"
  # the Job is named per release revision: wait for the newest only (a Job left by an earlier, failed revision must not block)
  _bj="$(kc -n "$NS" get job -l app.kubernetes.io/component=identity-bootstrap --sort-by=.metadata.creationTimestamp -o name 2>/dev/null | tail -n 1)"
  [ -n "$_bj" ] || _bj="job -l app.kubernetes.io/component=identity-bootstrap"
  # shellcheck disable=SC2086
  kc -n "$NS" wait --for=condition=complete $_bj --timeout "$TIMEOUT" >&2 \
    || die 4 "the identity bootstrap Job did not complete within $TIMEOUT. Look at: kubectl -n $NS logs job -l app.kubernetes.io/component=identity-bootstrap; kubectl -n $NS get pods -l app.kubernetes.io/name=zitadel"
}

post_install() {
  mark_crds
  wait_identity
  wait_app
  check_signin
  report_indexes
  final_message
}

# ---------------------------------------------------------------- --download-bundle: the offline bundle, fetched with curl + sha256sum
# Format: deploy/airgap/FORMAT.md. Speaks the OCI distribution API directly (anonymous pull token, manifests by digest, blobs
# with the CDN redirect and resume), verifies every byte against its digest and writes an OCI image layout. Nothing is
# trusted but the root digest stamped into this script (or given with --bundle-digest): content addressing does the rest.

# json_flat: JSON on stdin -> one `path<TAB>value` line per scalar (path = keys and array indexes joined by "/", like
# manifests/0/platform/architecture). jq when present, otherwise a small awk parser (same output; APS_NO_JQ=1 forces it).
json_flat() {
  if [ -z "${APS_NO_JQ:-}" ] && command -v jq >/dev/null 2>&1; then
    jq -r 'paths(scalars) as $p | (($p | map(tostring) | join("/")) + "\t" + (getpath($p) | tostring))'
    return
  fi
  awk '
    { s = s $0 "\n" }
    END {
      n = length(s); d = 0; i = 1
      while (i <= n) {
        c = substr(s, i, 1)
        if (c == " " || c == "\t" || c == "\n" || c == "\r" || c == ":") { i++; continue }
        if (c == "{") { d++; t[d] = "o"; k[d] = ""; ek[d] = 1; i++; continue }
        if (c == "[") { d++; t[d] = "a"; k[d] = 0; ek[d] = 0; i++; continue }
        if (c == "}" || c == "]") { d--; i++; continue }
        if (c == ",") { if (t[d] == "a") k[d]++; else ek[d] = 1; i++; continue }
        if (c == "\"") {
          v = ""; i++
          while (i <= n) {
            c = substr(s, i, 1)
            if (c == "\\") { v = v c substr(s, i + 1, 1); i += 2; continue }
            if (c == "\"") break
            v = v c; i++
          }
          i++
          if (t[d] == "o" && ek[d]) { k[d] = v; ek[d] = 0; continue }
        } else {
          v = ""
          while (i <= n) {
            c = substr(s, i, 1)
            if (c == "," || c == "}" || c == "]" || c == " " || c == "\n" || c == "\t" || c == "\r") break
            v = v c; i++
          }
        }
        p = k[1]; for (j = 2; j <= d; j++) p = p "/" k[j]
        printf "%s\t%s\n", p, v
      }
    }'
}

# jget FLATFILE PATH: the value at PATH ("" when absent).
jget() { awk -F'\t' -v p="$2" '$1 == p { print $2; exit }' "$1"; }
# jcount PREFIX FLATFILE: how many array elements PREFIXN/... exist (PREFIX ends with "/").
jcount() { awk -F'\t' -v p="$1" 'BEGIN { m = -1 } index($1, p) == 1 { split(substr($1, length(p) + 1), a, "/"); if (a[1] + 0 > m) m = a[1] + 0 } END { print m + 1 }' "$2"; }

# The root digest of this release's offline bundle, stamped at publish time (deploy/airgap/publish-bundle.sh).
BUNDLE_DIGEST_STAMPED="sha256:51782be9ef0dc3f4463e7d21719509c3193ea88b27b79deb455fd2e239ba62d7" # @bundle-digest
# The manifest digests of the published astrometry index sets ("SET=sha256:... SET=sha256:..."), stamped at release time from
# deploy/airgap/index-sets.lock. A set is never read by tag alone: its manifest must match this list or --indexes-digest.
INDEX_SET_DIGESTS_STAMPED="wide=sha256:f2567eedf4b6d4d1ce614a091cbcec98b0a999cd2b1bd5445de5a4dcdd8d267e" # @index-set-digests
INDEXES_DIGEST="${APS_INDEXES_DIGEST:-}"
# Same for the reference-catalog packs ("PRESET=sha256:..."), stamped from deploy/airgap/catalog-sets.lock.
CATALOG_SET_DIGESTS_STAMPED="standard=sha256:ecac9b58f20b529a2a2629315f3c90a2ab7858ca623f64225e2e07b12f6ac691 deep=sha256:d4142e5d0c9a9020ef88611906554d5ae9eb97804861a3d69271b6e174fd62f1" # @catalog-set-digests
CATALOG_DIGEST="${APS_CATALOG_DIGEST:-}"
BUNDLE_DIGEST="${APS_BUNDLE_DIGEST:-}"; BUNDLE_DIGEST_GIVEN="${APS_BUNDLE_DIGEST:+1}"
BUNDLE_REPO="${APS_BUNDLE_REPO:-parsecpipeline/aps-bundle}"
BUNDLE_REGISTRY="${APS_BUNDLE_REGISTRY:-https://ghcr.io}"   # a test/lab seam; plain http is accepted only for loopback hosts
BUNDLE_ARCH="amd64"
DOWNLOAD_BUNDLE=""; INDEXES_SET=""; REG_REPO=""
INDEXES_REPO="${APS_INDEXES_REPO:-${BUNDLE_REPO%/*}/aps-indexes}"
CATALOG_PRESET=""
CATALOG_REPO="${APS_CATALOG_REPO:-${BUNDLE_REPO%/*}/aps-catalog}"
BREG_REALM=""; BREG_SERVICE=""
DL_ACCEPT="application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json"

valid_digest() { printf '%s' "$1" | grep -Eq '^sha256:[0-9a-f]{64}$'; }
digest_of() { sha256sum < "$1" | cut -d' ' -f1; }   # the hex sha256 of a file
blob_ok() { [ -f "$1" ] && [ "$(digest_of "$1")" = "${2#sha256:}" ]; }   # blob_ok FILE DIGEST

# Anonymous pull token for the bundle repository from the realm the registry announced (one repository holds the whole bundle).
reg_token() {
  curl -fsS -o "$TMP/tok.json" "$BREG_REALM?service=$BREG_SERVICE&scope=repository:${REG_REPO:-$BUNDLE_REPO}:pull" || return 1
  json_flat < "$TMP/tok.json" | awk -F'\t' '$1 == "token" || $1 == "access_token" { print $2; exit }'
}

reg_probe() {
  case "$BUNDLE_REGISTRY" in
    https://*) ;;
    http://127.0.0.1*|http://localhost*|http://\[::1\]*) ;;
    *) die 2 "the bundle registry must be an https:// URL (plain http only for loopback), got: $BUNDLE_REGISTRY" ;;
  esac
  curl -sS -D "$TMP/probe.h" -o /dev/null "$BUNDLE_REGISTRY/v2/" || die 2 "cannot reach the registry at $BUNDLE_REGISTRY (this step needs outbound network)"
  _ch="$(tr -d '\r' < "$TMP/probe.h" | sed -n 's/^[Ww][Ww][Ww]-[Aa]uthenticate: *//p' | head -1)"
  [ -n "$_ch" ] || return 0
  case "$_ch" in [Bb]earer*) ;; *) die 2 "the registry asks for credentials ($_ch); anonymous download is not possible here" ;; esac
  BREG_REALM="$(printf '%s' "$_ch" | sed -n 's/.*realm="\([^"]*\)".*/\1/p')"
  BREG_SERVICE="$(printf '%s' "$_ch" | sed -n 's/.*service="\([^"]*\)".*/\1/p')"
  [ -n "$BREG_REALM" ] || die 2 "cannot read the registry's token realm from: $_ch"
}

# reg_fetch KIND DIGEST DEST: download manifests|blobs/DIGEST of the bundle repository into DEST (resumes a .part file), verified by digest.
# The pull token is fetched once and reused; a failed attempt drops it, so an expired token is renewed.
BREG_TOK=""
reg_fetch() {
  _kind="$1"; _dg="$2"; _dest="$3"; _repo="${REG_REPO:-$BUNDLE_REPO}"
  valid_digest "$_dg" || die 3 "malformed digest in the bundle: $_dg"
  if [ -f "$_dest" ]; then blob_ok "$_dest" "$_dg" && return 0; rm -f "$_dest"; fi
  _tries=0; _fresh=0
  while [ "$_tries" -lt 4 ]; do
    _tries=$((_tries + 1))
    [ -z "$BREG_REALM" ] || [ -n "$BREG_TOK" ] || BREG_TOK="$(reg_token)" || BREG_TOK=""
    [ -z "$BREG_REALM" ] || [ -n "$BREG_TOK" ] || { sleep "${APS_DL_RETRY_WAIT:-2}"; continue; }
    _tok="$BREG_TOK"
    set -- -fsSL -C - -o "$_dest.part"
    [ "$_kind" != manifests ] || set -- "$@" -H "Accept: $DL_ACCEPT"
    [ -z "$_tok" ] || set -- "$@" -H "Authorization: Bearer $_tok"
    _rc=0; curl "$@" "$BUNDLE_REGISTRY/v2/$_repo/$_kind/$_dg" || _rc=$?
    if blob_ok "$_dest.part" "$_dg"; then mv "$_dest.part" "$_dest"; return 0; fi
    if [ "$_rc" = 0 ]; then   # complete but wrong: never resume onto it
      rm -f "$_dest.part"; _fresh=$((_fresh + 1))
      [ "$_fresh" -lt 2 ] || die 3 "digest mismatch for $_repo $_kind/$_dg (the registry served different bytes); refusing it"
    else
      BREG_TOK=""; sleep "${APS_DL_RETRY_WAIT:-2}"
    fi
  done
  die 3 "download of $_repo $_kind/$_dg failed after $_tries attempts (re-run to resume)"
}

# dl_image_manifest DIGEST: one image manifest, its config and layers.
dl_image_manifest() {
  _m="$DL_DIR/blobs/sha256/${1#sha256:}"
  reg_fetch manifests "$1" "$_m"
  json_flat < "$_m" > "$TMP/m.flat"
  _cfg="$(jget "$TMP/m.flat" config/digest)"
  _nl="$(jcount layers/ "$TMP/m.flat")"; _i=0
  { [ -z "$_cfg" ] || echo "$_cfg"
    while [ "$_i" -lt "$_nl" ]; do jget "$TMP/m.flat" "layers/$_i/digest"; _i=$((_i + 1)); done; } > "$TMP/layers.$$"
  while read -r _ld; do
    reg_fetch blobs "$_ld" "$DL_DIR/blobs/sha256/${_ld#sha256:}"
  done < "$TMP/layers.$$"
  rm -f "$TMP/layers.$$"
}

# dl_image DIGEST: an image (index or manifest): all of its linux/$BUNDLE_ARCH content; other platforms and attestations are skipped.
dl_image() {
  _ix="$DL_DIR/blobs/sha256/${1#sha256:}"
  reg_fetch manifests "$1" "$_ix"
  json_flat < "$_ix" > "$TMP/ix.flat"
  _nc="$(jcount manifests/ "$TMP/ix.flat")"
  if [ "$_nc" = 0 ]; then dl_image_manifest "$1"; return; fi
  : > "$TMP/kids.$$"; _i=0
  while [ "$_i" -lt "$_nc" ]; do
    if [ "$(jget "$TMP/ix.flat" "manifests/$_i/platform/os")/$(jget "$TMP/ix.flat" "manifests/$_i/platform/architecture")" = "linux/$BUNDLE_ARCH" ]; then
      jget "$TMP/ix.flat" "manifests/$_i/digest" >> "$TMP/kids.$$"
    fi
    _i=$((_i + 1))
  done
  [ -s "$TMP/kids.$$" ] || die 3 "image $1 has no linux/$BUNDLE_ARCH manifest"
  while read -r _kd; do dl_image_manifest "$_kd"; done < "$TMP/kids.$$"
  rm -f "$TMP/kids.$$"
}

# dl_files DIGEST: the artifact manifest (application/vnd.aps.bundle.v1): each layer is a file, named by its title.
dl_files() {
  _am="$DL_DIR/blobs/sha256/${1#sha256:}"
  reg_fetch manifests "$1" "$_am"
  json_flat < "$_am" > "$TMP/a.flat"
  _nl="$(jcount layers/ "$TMP/a.flat")"; _i=0
  mkdir -p "$DL_DIR/files"
  while [ "$_i" -lt "$_nl" ]; do
    _ld="$(jget "$TMP/a.flat" "layers/$_i/digest")"
    _title="$(jget "$TMP/a.flat" "layers/$_i/annotations/org.opencontainers.image.title")"
    printf '%s' "$_title" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9._-]*$' || die 3 "bundle file with an unusable name: '$_title'"
    reg_fetch blobs "$_ld" "$DL_DIR/blobs/sha256/${_ld#sha256:}"
    ln -sf "../blobs/sha256/${_ld#sha256:}" "$DL_DIR/files/$_title"
    say "  file $_title"
    _i=$((_i + 1))
  done
}

download_bundle() {
  _miss=""
  for _t in curl sha256sum; do command -v "$_t" >/dev/null 2>&1 || _miss="$_miss $_t"; done
  [ -z "$_miss" ] || die 2 "--download-bundle needs curl and sha256sum on PATH (missing:$_miss)"
  [ -n "$BUNDLE_DIGEST" ] || BUNDLE_DIGEST="$BUNDLE_DIGEST_STAMPED"
  [ -n "$BUNDLE_DIGEST" ] || die 2 "this copy of install.sh has no stamped bundle digest (a development copy): pass --bundle-digest sha256:... (the digest the release notes list)"
  valid_digest "$BUNDLE_DIGEST" || die 2 "--bundle-digest must look like sha256:<64 hex digits>, got: $BUNDLE_DIGEST"
  if [ -z "$BUNDLE_DIGEST_GIVEN" ] && [ -n "$VERSION" ] && [ "$VERSION" != "$DEFAULT_VERSION" ]; then
    die 2 "--version $VERSION is not the version this script was published with ($DEFAULT_VERSION): pass --bundle-digest for that release's bundle, or use that release's install.sh"
  fi
  mk_tmp
  DL_DIR="$DOWNLOAD_BUNDLE"
  mkdir -p "$DL_DIR/blobs/sha256" || die 2 "cannot create $DL_DIR"
  reg_probe
  say "Downloading bundle $BUNDLE_REPO@$BUNDLE_DIGEST into $DL_DIR"
  reg_fetch manifests "$BUNDLE_DIGEST" "$DL_DIR/blobs/sha256/${BUNDLE_DIGEST#sha256:}"
  cp "$DL_DIR/blobs/sha256/${BUNDLE_DIGEST#sha256:}" "$DL_DIR/bundle-index.json"
  json_flat < "$DL_DIR/bundle-index.json" > "$TMP/root.flat"
  [ "$(jget "$TMP/root.flat" mediaType)" = "application/vnd.oci.image.index.v1+json" ] || die 3 "the bundle root is not an OCI image index"
  _bv="$(jget "$TMP/root.flat" annotations/io.aps.bundle.version)"
  [ -z "$VERSION" ] || [ -z "$_bv" ] || [ "$_bv" = "$VERSION" ] || die 3 "the bundle is version $_bv, not $VERSION"
  _bn="$(jcount manifests/ "$TMP/root.flat")"; _bi=0; : > "$TMP/entries"
  while [ "$_bi" -lt "$_bn" ]; do
    _bp="manifests/$_bi"
    _bdg="$(jget "$TMP/root.flat" $_bp/digest)"; _bmt="$(jget "$TMP/root.flat" $_bp/mediaType)"; _bsz="$(jget "$TMP/root.flat" $_bp/size)"
    _brole="$(jget "$TMP/root.flat" $_bp/annotations/io.aps.bundle.role)"
    _bref="$(jget "$TMP/root.flat" $_bp/annotations/org.opencontainers.image.ref.name)"
    _bos="$(jget "$TMP/root.flat" $_bp/platform/os)"; _bar="$(jget "$TMP/root.flat" $_bp/platform/architecture)"
    _bi=$((_bi + 1))
    if [ -n "$_bar$_bos" ] && [ "$_bos/$_bar" != "linux/$BUNDLE_ARCH" ]; then say "[$_bi/$_bn] skipping $_bref ($_bos/$_bar is not linux/$BUNDLE_ARCH)"; continue; fi
    valid_digest "$_bdg" || die 3 "bundle entry $_bi has a malformed digest"
    printf '%s' "$_bmt" | grep -Eq '^[A-Za-z0-9./+-]+$' || die 3 "bundle entry $_bi has a malformed mediaType"
    printf '%s' "$_bsz" | grep -Eq '^[0-9]+$' || die 3 "bundle entry $_bi has a malformed size"
    case "$_brole" in
      image)
        printf '%s' "$_bref" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9._:/@-]*$' || die 3 "bundle entry $_bi has no usable image reference"
        say "[$_bi/$_bn] $_bref"
        dl_image "$_bdg"
        printf '{"mediaType":"%s","digest":"%s","size":%s,"annotations":{"org.opencontainers.image.ref.name":"%s","io.aps.bundle.role":"image"}}\n' "$_bmt" "$_bdg" "$_bsz" "$_bref" >> "$TMP/entries" ;;
      files)
        say "[$_bi/$_bn] bundle files"
        dl_files "$_bdg"
        printf '{"mediaType":"%s","digest":"%s","size":%s,"annotations":{"io.aps.bundle.role":"files"}}\n' "$_bmt" "$_bdg" "$_bsz" >> "$TMP/entries" ;;
      *) die 3 "bundle entry $_bi has an unknown role '$_brole'" ;;
    esac
  done
  printf '%s\n' '{"imageLayoutVersion":"1.0.0"}' > "$DL_DIR/oci-layout"
  { printf '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json","manifests":['
    awk 'NR > 1 { printf "," } { printf "%s", $0 }' "$TMP/entries"
    printf ']}\n'; } > "$DL_DIR/index.json"
  say "Bundle ready in $DL_DIR (root $BUNDLE_DIGEST). Install offline with: install.sh --airgap $DL_DIR"
  [ -z "$INDEXES_SET" ] || download_indexes
  [ -z "$CATALOG_PRESET" ] || download_catalog
}

# valid_index_set NAME: the sets deploy/airgap/publish-indexes.sh publishes (profile per set: index_profile).
valid_index_set() { case "$1" in wide|5200-lite|full) return 0 ;; *) return 1 ;; esac; }
index_profile() { case "$1" in wide) echo index-wide.yaml ;; 5200-lite) echo index-5200lite.yaml ;; full) echo index-full.yaml ;; esac; }

# index_set_want: the manifest digest the set INDEXES_SET must have (--indexes-digest, else the stamped list); refuses when there is none.
index_set_want() {
  _w="$INDEXES_DIGEST"
  if [ -z "$_w" ]; then
    for _e in $INDEX_SET_DIGESTS_STAMPED; do [ "${_e%%=*}" = "$INDEXES_SET" ] && _w="${_e#*=}"; done
  fi
  [ -n "$_w" ] || die 2 "this copy of install.sh has no stamped digest for the index set $INDEXES_SET (a development copy, or a set published after this release): pass --indexes-digest sha256:... (the digest deploy/airgap/publish-indexes.sh printed or the release notes list)"
  valid_digest "$_w" || die 2 "--indexes-digest must look like sha256:<64 hex digits>, got: $_w"
  printf '%s' "$_w"
}

# download_set WHAT REPO NAME WANT ARTIFACT_TYPE DEST TITLE_ERE HINT: the artifact REPO:NAME into DEST (manifest.json, blobs/sha256/<hex>,
# files/<title>). The manifest is fetched by its pinned digest WANT and refused unless its bytes hash to it; every file is then verified
# against the digest the manifest lists (reg_fetch). Sets DL_NFILES and DL_MD. WHAT ("index set", "reference catalog") words the messages.
download_set() {
  _what="$1"; _repo="$2"; _name="$3"; _want="$4"; _atype="$5"; _xd="$6"; _ere="$7"; _hint="$8"
  REG_REPO="$_repo"; BREG_TOK=""
  mkdir -p "$_xd/blobs/sha256" "$_xd/files" || die 2 "cannot create $_xd"
  say "Downloading $_what $_repo:$_name into $_xd"
  _tries=0; : > "$TMP/set.json"
  while :; do
    _tries=$((_tries + 1))
    [ -z "$BREG_REALM" ] || [ -n "$BREG_TOK" ] || BREG_TOK="$(reg_token)" || BREG_TOK=""
    set -- -fsSL -o "$TMP/set.json" -H "Accept: application/vnd.oci.image.manifest.v1+json"
    [ -z "$BREG_TOK" ] || set -- "$@" -H "Authorization: Bearer $BREG_TOK"
    curl "$@" "$BUNDLE_REGISTRY/v2/$_repo/manifests/$_want" && break
    [ "$_tries" -lt 4 ] || die 2 "cannot read the $_what $_repo:$_name (published? run $_hint)"
    BREG_TOK=""; sleep "${APS_DL_RETRY_WAIT:-2}"
  done
  DL_MD="sha256:$(digest_of "$TMP/set.json")"
  [ "$DL_MD" = "$_want" ] || die 3 "the $_what manifest is $DL_MD, not the pinned $_want: refusing it (the registry served other bytes, or the set was republished)"
  cp "$TMP/set.json" "$_xd/blobs/sha256/${DL_MD#sha256:}"; cp "$TMP/set.json" "$_xd/manifest.json"
  json_flat < "$_xd/manifest.json" > "$TMP/set.flat"
  [ "$(jget "$TMP/set.flat" mediaType)" = "application/vnd.oci.image.manifest.v1+json" ] || die 3 "the $_what is not an OCI image manifest"
  [ "$(jget "$TMP/set.flat" artifactType)" = "$_atype" ] || die 3 "$_repo:$_name is not a valid $_what (artifactType)"
  layer_rows "$TMP/set.flat" > "$TMP/set.rows"
  DL_NFILES="$(grep -c . "$TMP/set.rows")"; _i=0
  [ "$DL_NFILES" -gt 0 ] || die 3 "the $_what lists no files"
  while read -r _ld _lsz _title; do
    printf '%s' "$_title" | grep -Eq "$_ere" || die 3 "$_what file with an unusable name: '$_title'"
    valid_digest "$_ld" || die 3 "malformed digest for $_title in the $_what"
    _i=$((_i + 1))
    say "  [$_i/$DL_NFILES] $_title"
    reg_fetch blobs "$_ld" "$_xd/blobs/sha256/${_ld#sha256:}"
    ln -sf "../blobs/sha256/${_ld#sha256:}" "$_xd/files/$_title"
  done < "$TMP/set.rows"
  REG_REPO=""
}

# layer_rows FLATFILE: one "<digest> <size> <file title>" line per layer of a flattened manifest ("-" for a missing field), in one pass.
layer_rows() {
  awk -F'\t' '$1 ~ /^layers\/[0-9]+\// {
      split($1, a, "/"); n = a[2] + 0; k = substr($1, length("layers/" a[2] "/") + 1)
      if (k == "digest") d[n] = $2; else if (k == "size") z[n] = $2; else if (k == "annotations/org.opencontainers.image.title") t[n] = $2
      if (n > m) m = n; seen = 1 }
    END { if (seen) for (i = 0; i <= m; i++) print (i in d ? d[i] : "-"), (i in z ? z[i] : "-"), (i in t ? t[i] : "-") }' "$1"
}

download_indexes() {
  _want="$(index_set_want)" || exit $?
  download_set "index set" "$INDEXES_REPO" "$INDEXES_SET" "$_want" application/vnd.aps.indexes.v1 "$DL_DIR/indexes/$INDEXES_SET" \
    '^index-[0-9]{4}(-[0-9]{2})?\.fits$' "deploy/airgap/publish-indexes.sh $INDEXES_SET"
  say "Index set $INDEXES_SET ready in $DL_DIR/indexes/$INDEXES_SET (manifest $DL_MD, $DL_NFILES files). Install offline with: install.sh --airgap $DL_DIR --indexes $INDEXES_SET"
}

# The reference-catalog presets deploy/airgap/publish-catalog.sh publishes.
valid_catalog_preset() { case "$1" in bright|standard|deep) return 0 ;; *) return 1 ;; esac; }
# catalog_want: the manifest digest of the pack CATALOG_PRESET (--catalog-digest, else the stamped list); refuses when there is none.
catalog_want() {
  _w="$CATALOG_DIGEST"
  if [ -z "$_w" ]; then
    for _e in $CATALOG_SET_DIGESTS_STAMPED; do [ "${_e%%=*}" = "$CATALOG_PRESET" ] && _w="${_e#*=}"; done
  fi
  [ -n "$_w" ] || die 2 "this copy of install.sh has no stamped digest for the reference catalog $CATALOG_PRESET (a development copy, or a pack published after this release): pass --catalog-digest sha256:... (the digest deploy/airgap/publish-catalog.sh printed or the release notes list)"
  valid_digest "$_w" || die 2 "--catalog-digest must look like sha256:<64 hex digits>, got: $_w"
  printf '%s' "$_w"
}
# download_catalog: <owner>/aps-catalog:PRESET into DIR/catalog/PRESET, same layout and verification as an index set.
download_catalog() {
  _want="$(catalog_want)" || exit $?
  download_set "reference catalog" "$CATALOG_REPO" "$CATALOG_PRESET" "$_want" application/vnd.aps.catalog.v1 "$DL_DIR/catalog/$CATALOG_PRESET" \
    '^(tiles-[0-9]{2}\.tar|manifest\.json)$' "deploy/airgap/publish-catalog.sh $CATALOG_PRESET"
  say "Reference catalog $CATALOG_PRESET ready in $DL_DIR/catalog/$CATALOG_PRESET (manifest $DL_MD, $DL_NFILES files). Install offline with: install.sh --airgap $DL_DIR --catalog $CATALOG_PRESET"
}

# ---------------------------------------------------------------- --airgap DIR: install from the offline bundle
# DIR is the layout --download-bundle wrote (deploy/airgap/FORMAT.md). Nothing in it is trusted until verified: the root
# (bundle-index.json) against the stamped digest, every blob against its file name. The image list and the files are then read
# from the verified root and manifests, never from index.json or the files/ symlinks (which are conveniences, not evidence).
AIRGAP=""; REG_HOST=""
AG_IMAGES=""; AG_FILES=""
ag_blob() { printf '%s/blobs/sha256/%s' "$AIRGAP" "${1#sha256:}"; }
# ag_file TITLE: path of the verified blob holding the bundle file TITLE ("" when the bundle lacks it)
ag_file() {
  _agd="$(awk -F'\t' -v t="$1" '$1 == t { print $2; exit }' "$AG_FILES")"
  [ -z "$_agd" ] || ag_blob "$_agd"
}
ag_need() { _agp="$(ag_file "$1")"; [ -n "$_agp" ] && [ -f "$_agp" ] || die 3 "the bundle has no $1 (an incomplete or foreign bundle; download it again with --download-bundle)"; printf '%s' "$_agp"; }

airgap_verify() {
  _d="$AIRGAP"
  [ -f "$_d/oci-layout" ] && [ -f "$_d/bundle-index.json" ] && [ -d "$_d/blobs/sha256" ] \
    || die 2 "$_d is not an offline bundle. On a connected machine run: install.sh --download-bundle $_d, then copy it here."
  _want="${BUNDLE_DIGEST:-$BUNDLE_DIGEST_STAMPED}"
  [ -n "$_want" ] || die 2 "this copy of install.sh has no stamped bundle digest (a development copy): pass --bundle-digest sha256:..."
  valid_digest "$_want" || die 2 "--bundle-digest must look like sha256:<64 hex digits>, got: $_want"
  blob_ok "$_d/bundle-index.json" "$_want" || die 3 "bundle-index.json does not match the bundle digest $_want: this is not the bundle this installer was published with"
  say "Verifying the bundle in $_d (root $_want, then every blob)"
  _n=0
  for _f in "$_d"/blobs/sha256/*; do
    [ -e "$_f" ] || continue
    _b="${_f##*/}"
    printf '%s' "$_b" | grep -Eq '^[0-9a-f]{64}$' || die 3 "unexpected file in the bundle (an unfinished download?): $_f"
    [ "$(digest_of "$_f")" = "$_b" ] || die 3 "blob $_b is corrupt (its sha256 differs): download the bundle again"
    _n=$((_n + 1))
  done
  [ "$_n" -gt 0 ] || die 3 "the bundle holds no blobs"
  say "Bundle verified: $_n blobs"
  BUNDLE_DIGEST="$_want"
}

# Reads the verified root: $TMP/ag-images lines "digest<TAB>ref", $TMP/ag-files lines "title<TAB>digest".
airgap_load() {
  mk_tmp
  AG_IMAGES="$TMP/ag-images"; AG_FILES="$TMP/ag-files"; : > "$AG_IMAGES"; : > "$AG_FILES"
  json_flat < "$AIRGAP/bundle-index.json" > "$TMP/ag-root.flat"
  [ "$(jget "$TMP/ag-root.flat" mediaType)" = "application/vnd.oci.image.index.v1+json" ] || die 3 "the bundle root is not an OCI image index"
  _n="$(jcount manifests/ "$TMP/ag-root.flat")"; _i=0
  while [ "$_i" -lt "$_n" ]; do
    _p="manifests/$_i"; _i=$((_i + 1)); _i0=$((_i - 1))
    _dg="$(jget "$TMP/ag-root.flat" manifests/$_i0/digest)"; _ro="$(jget "$TMP/ag-root.flat" manifests/$_i0/annotations/io.aps.bundle.role)"
    _rf="$(jget "$TMP/ag-root.flat" manifests/$_i0/annotations/org.opencontainers.image.ref.name)"
    _os="$(jget "$TMP/ag-root.flat" manifests/$_i0/platform/os)"; _ar="$(jget "$TMP/ag-root.flat" manifests/$_i0/platform/architecture)"
    if [ -n "$_os$_ar" ] && [ "$_os/$_ar" != "linux/$BUNDLE_ARCH" ]; then continue; fi
    valid_digest "$_dg" || die 3 "bundle entry $_i0 has a malformed digest"
    case "$_ro" in
      image)
        printf '%s' "$_rf" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9._:/@-]*$' || die 3 "bundle entry $_i0 has no usable image reference"
        [ -f "$(ag_blob "$_dg")" ] || die 3 "the bundle lacks the manifest of $_rf"
        printf '%s\t%s\n' "$_dg" "$_rf" >> "$AG_IMAGES" ;;
      files)
        [ -f "$(ag_blob "$_dg")" ] || die 3 "the bundle lacks its files manifest"
        json_flat < "$(ag_blob "$_dg")" > "$TMP/ag-fm.flat"
        _ln="$(jcount layers/ "$TMP/ag-fm.flat")"; _l=0
        while [ "$_l" -lt "$_ln" ]; do
          _t="$(jget "$TMP/ag-fm.flat" layers/$_l/annotations/org.opencontainers.image.title)"; _ld="$(jget "$TMP/ag-fm.flat" layers/$_l/digest)"
          _l=$((_l + 1))
          printf '%s' "$_t" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9._-]*$' || die 3 "the bundle has a file with an unusable name"
          valid_digest "$_ld" || die 3 "the bundle file $_t has a malformed digest"
          printf '%s\t%s\n' "$_t" "$_ld" >> "$AG_FILES"
        done ;;
      *) die 3 "bundle entry $_i0 has an unknown role '$_ro'" ;;
    esac
  done
  [ -s "$AG_IMAGES" ] || die 3 "the bundle lists no images"
  [ -s "$AG_FILES" ] || die 3 "the bundle has no files entry"
  ag_need aps-chart.tgz >/dev/null; ag_need helm >/dev/null
}

airgap_prepare() {
  command -v sha256sum >/dev/null 2>&1 || die 2 "--airgap needs sha256sum on PATH"
  [ -z "$NO_IDENTITY_VALUES" ] && [ -z "$URL_OVERRIDE" ] && [ -z "$(user_value routes host)" ] \
    && die 2 "offline there is no sslip.io name for this node: pass --domain NAME (a name your browsers resolve to this host), --url URL, or --set routes.host=NAME"
  [ -z "$REG_HOST" ] || [ -z "$BOOTSTRAP" ] || die 2 "--registry and --bootstrap cannot be combined: k3s imports the images itself"
  airgap_verify
  airgap_load
  # no image is ever pulled: the images are already on the node (or in --registry), and an unset policy must not become Always
  [ -n "$(set_value global.imagePullPolicy)" ] || { add_user "--set"; add_user "global.imagePullPolicy=IfNotPresent"; }
  # the index preset is copied from the bundle; the fetcher only verifies it (chart: plateSolve.indexSource.mode=preSeeded)
  [ -n "$(set_value plateSolve.indexSource.mode)" ] || { add_user "--set"; add_user "plateSolve.indexSource.mode=preSeeded"; }
  if [ -z "$CHART" ]; then
    CHART="$TMP/aps-chart.tgz"
    cp "$(ag_need aps-chart.tgz)" "$CHART" || die 2 "cannot copy the bundled chart"
  fi
  airgap_index_profile
  airgap_catalog_values
}

# --catalog PRESET with --airgap: the pack must have been downloaded (DIR/catalog/PRESET) and match its pinned digest; the chart is then
# told which pack the node holds (referenceCatalog.preset and .digest). With the digest pinned the catalog DaemonSet never resolves a
# tag: it finds the seeded set intact on disk, activates it and labels the node without touching the network. referenceCatalog.source=preSeeded
# (set here even without --catalog) keeps the fetcher off the network entirely.
airgap_catalog_values() {
  [ "$(user_value referenceCatalog enabled)" != false ] || return 0
  # seeded or not, the catalog fetcher must never reach a registry on an air-gapped install (chart: referenceCatalog.source=preSeeded)
  [ -n "$(user_value referenceCatalog source)" ] || { add_user "--set"; add_user "referenceCatalog.source=preSeeded"; }
  if [ -z "$CATALOG_PRESET" ]; then
    warn "no reference catalog was seeded: photometry reports \"no reference catalog installed\" until one is. Download it with --download-bundle DIR --catalog PRESET and pass --catalog PRESET here, or copy a set onto the node later (the fetcher then picks it up; docs/install.md), or set referenceCatalog.enabled=false"
    return 0
  fi
  [ -f "$AIRGAP/catalog/$CATALOG_PRESET/manifest.json" ] || die 2 "the reference catalog $CATALOG_PRESET is not in $AIRGAP: on a connected machine run install.sh --download-bundle $AIRGAP --catalog $CATALOG_PRESET"
  _want="$(catalog_want)" || exit $?
  blob_ok "$AIRGAP/catalog/$CATALOG_PRESET/manifest.json" "$_want" || die 3 "the catalog manifest in $AIRGAP/catalog/$CATALOG_PRESET does not match the pinned digest $_want: not the pack this installer was published with"
  _ud="$(set_value referenceCatalog.digest)"
  [ -z "$_ud" ] || [ "$_ud" = "$_want" ] || die 2 "--set referenceCatalog.digest=$_ud contradicts the seeded pack ($_want)"
  [ -n "$_ud" ] || { add_user "--set"; add_user "referenceCatalog.digest=$_want"; }
  [ -n "$(set_value referenceCatalog.preset)" ] || { add_user "--set"; add_user "referenceCatalog.preset=$CATALOG_PRESET"; }
}

# Online install: pin the catalog the way a release was published. When the user has not set referenceCatalog.digest (-f or --set) and
# the stamped list has a digest for the effective preset (referenceCatalog.preset, else the chart default "standard"), pass it, so
# the nodes pull exactly the pack this release names instead of following a moving tag.
online_catalog_pin() {
  [ "$(user_value referenceCatalog enabled)" != false ] || return 0
  [ -z "$(user_value referenceCatalog digest)" ] || return 0
  _op="$(user_value referenceCatalog preset)"; _op="${_op:-standard}"
  _od=""
  for _e in $CATALOG_SET_DIGESTS_STAMPED; do [ "${_e%%=*}" = "$_op" ] && _od="${_e#*=}"; done
  [ -n "$_od" ] || return 0
  valid_digest "$_od" || return 0
  add_user "--set"; add_user "referenceCatalog.digest=$_od"
}

# --indexes SET with --airgap: the set must have been downloaded (DIR/indexes/SET) and the chart must provision exactly its files, so the
# set's profile (the chart's profiles/index-*.yaml the publisher derived the file list from) is applied as a values file.
airgap_index_profile() {
  [ -n "$INDEXES_SET" ] || return 0
  [ -f "$AIRGAP/indexes/$INDEXES_SET/manifest.json" ] || die 2 "the index set $INDEXES_SET is not in $AIRGAP: on a connected machine run install.sh --download-bundle $AIRGAP --indexes $INDEXES_SET"
  _want="$(index_set_want)" || exit $?
  blob_ok "$AIRGAP/indexes/$INDEXES_SET/manifest.json" "$_want" || die 3 "the index set manifest in $AIRGAP/indexes/$INDEXES_SET does not match the pinned digest $_want: not the set this installer was published with"
  [ "$INDEXES_SET" != wide ] || return 0
  _pf="$(index_profile "$INDEXES_SET")"
  if [ -d "$CHART" ]; then cp "$CHART/profiles/$_pf" "$TMP/index-profile.yaml" 2>/dev/null
  else
    _pm="$(tar -tzf "$CHART" 2>/dev/null | grep "^[^/]*/profiles/$_pf\$" | head -n 1)"
    [ -n "$_pm" ] && tar -xzOf "$CHART" "$_pm" > "$TMP/index-profile.yaml" 2>/dev/null
  fi
  [ -s "$TMP/index-profile.yaml" ] || die 2 "the chart has no profiles/$_pf (is it the chart of this release?)"
  add_user "-f"; add_user "$TMP/index-profile.yaml"
}

airgap_helm() {
  mkdir -p "$TMP/helm-bin" && cp "$(ag_need helm)" "$TMP/helm-bin/helm" && chmod 0755 "$TMP/helm-bin/helm" || die 2 "cannot unpack the bundled helm"
  HELM="$TMP/helm-bin/helm"
  helm_ok "$HELM" || die 3 "the bundled helm does not run on this machine (linux/amd64 only) or is older than 3.14"
}

# --bootstrap from the bundle: the pinned k3s binary, its airgap images and its install script, each checked against the
# sha256 pinned in this script (the bundle's own digest already covers them, the pin ties them to this installer's k3s version).
airgap_install_k3s() {
  _v="${K3S_VERSION:-$PINNED_K3S_VERSION}"
  [ "$_v" = "$PINNED_K3S_VERSION" ] || die 2 "the bundle carries k3s $PINNED_K3S_VERSION only, not $_v"
  _kb="$(ag_need k3s)"; _ki="$(ag_need k3s-airgap-images-amd64.tar.zst)"; _ks="$(ag_need k3s-install.sh)"
  [ "$(sha256_of "$_kb")" = "${APS_K3S_BINARY_SHA256:-$K3S_BINARY_SHA256_PINNED}" ] || die 2 "the bundled k3s binary does not match the pinned checksum; refusing to install it"
  [ "$(sha256_of "$_ki")" = "${APS_K3S_AIRGAP_SHA256:-$K3S_AIRGAP_SHA256_PINNED}" ] || die 2 "the bundled k3s airgap images do not match the pinned checksum; refusing to use them"
  [ "$(sha256_of "$_ks")" = "${APS_K3S_INSTALL_SHA256:-$K3S_INSTALL_SHA256_PINNED}" ] || die 2 "the bundled k3s installer does not match the pinned checksum; refusing to run it"
  _bd="${APS_K3S_BIN_DIR:-/usr/local/bin}"; _id="${APS_K3S_IMAGES_DIR:-/var/lib/rancher/k3s/agent/images}"
  say "Installing single-node k3s $_v from the bundle (no download)"
  mkdir -p "$_bd" "$_id" || die 2 "cannot create $_bd or $_id"
  cp "$_kb" "$_bd/k3s.aps-new" && chmod 0755 "$_bd/k3s.aps-new" && mv "$_bd/k3s.aps-new" "$_bd/k3s" || die 2 "cannot install the k3s binary into $_bd"
  cp "$_ki" "$_id/k3s-airgap-images-amd64.tar.zst" || die 2 "cannot place the k3s airgap images in $_id"
  k3s_preseed_traefik
  INSTALL_K3S_SKIP_DOWNLOAD=true INSTALL_K3S_VERSION="$_v" INSTALL_K3S_BIN_DIR="$_bd" sh "$_ks" </dev/null \
    || die 2 "the k3s installer failed (see its output above). Nothing else was installed; fix the cause and re-run, or remove a half-installed k3s with k3s-uninstall.sh"
}

# ag_canon_ref REF: the name a container runtime gives REF (Docker Hub default host and library/ namespace made explicit).
ag_canon_ref() {
  _r="$1"; _h="${_r%%/*}"
  case "$_r" in
    */*) case "$_h" in *.*|*:*|localhost) ;; *) _r="docker.io/$_r"; _h=docker.io ;; esac ;;
    *) _r="docker.io/library/$_r"; _h=docker.io ;;
  esac
  case "$_h" in docker.io|registry-1.docker.io|index.docker.io)
    _rest="${_r#*/}"; case "$_rest" in */*) ;; *) _rest="library/$_rest" ;; esac; _r="docker.io/$_rest" ;;
  esac
  printf '%s' "$_r"
}

# ag_collect DIGEST DIR: link the blob and everything it references (children, config, layers) that the bundle holds.
ag_collect() {
  _acb="$(ag_blob "$1")"; [ -f "$_acb" ] || return 0
  [ -e "$2/blobs/sha256/${1#sha256:}" ] && return 0
  ln -s "$_acb" "$2/blobs/sha256/${1#sha256:}"
  [ "$(head -c 1 "$_acb")" = "{" ] || return 0
  _ack="$(json_flat < "$_acb" | awk -F'\t' '$1 ~ /^(manifests|layers)\/[0-9]+\/digest$/ || $1 == "config/digest" { print $2 }')"
  for _acd in $_ack; do valid_digest "$_acd" && ag_collect "$_acd" "$2"; done
}

# ag_stage DIGEST REF DIR: a one-image OCI layout (only that image's blobs, symlinked; index.json names it REF).
ag_stage() {
  rm -rf "$3"; mkdir -p "$3/blobs/sha256" || die 2 "cannot create a staging directory"
  printf '%s\n' '{"imageLayoutVersion":"1.0.0"}' > "$3/oci-layout"
  _mt="$(json_flat < "$(ag_blob "$1")" | awk -F'\t' '$1 == "mediaType" { print $2; exit }')"
  [ -n "$_mt" ] || _mt="application/vnd.oci.image.manifest.v1+json"
  ag_collect "$1" "$3"
  printf '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[{"mediaType":"%s","digest":"%s","size":%s,"annotations":{"org.opencontainers.image.ref.name":"%s"}}]}\n' \
    "$_mt" "$1" "$(wc -c < "$(ag_blob "$1")" | tr -d ' ')" "$(ag_canon_ref "$2")" > "$3/index.json"
}

# airgap_pin TOOL ctr REF: label an imported image so the kubelet's image GC never deletes it (offline it could not be pulled again).
airgap_pin() {
  "$1" ctr -n k8s.io images label "$3" io.cri-containerd.pinned=pinned >/dev/null </dev/null || die 2 "$1 could not pin $3 (the image is imported but may be garbage-collected)"
}

airgap_import_images() {
  _how=""
  if [ -n "$REG_HOST" ]; then
    command -v skopeo >/dev/null 2>&1 || die 2 "--registry needs skopeo on PATH to push the images (not found). Install skopeo, or import into the node's containerd (k3s, microk8s) by leaving --registry out."
    _how=push
  elif command -v k3s >/dev/null 2>&1; then _how=k3s
  elif command -v microk8s >/dev/null 2>&1; then _how=microk8s
  else die 2 "no way to load the images: neither k3s nor microk8s is on this host. Pass --registry HOST (a registry the cluster pulls from; needs skopeo) or use --bootstrap."
  fi
  _total="$(grep -c . "$AG_IMAGES")"; _k=0
  mk_tmp
  while IFS="$(printf '\t')" read -r _dg _rf; do
    _k=$((_k + 1))
    ag_stage "$_dg" "$_rf" "$TMP/ag-stage"
    _cr="$(ag_canon_ref "$_rf")"
    case "$_how" in
      k3s) say "[$_k/$_total] importing $_cr"
        tar -chf - -C "$TMP/ag-stage" . | k3s ctr -n k8s.io images import - >/dev/null || die 2 "k3s could not import $_cr (run as root?)"
        airgap_pin k3s ctr "$_cr" ;;
      microk8s) say "[$_k/$_total] importing $_cr"
        tar -chf - -C "$TMP/ag-stage" . | microk8s images import >/dev/null || die 2 "microk8s could not import $_cr"
        airgap_pin microk8s ctr "$_cr" ;;
      push) _dst="$REG_HOST/${_cr#*/}"; say "[$_k/$_total] pushing $_dst"
        skopeo copy --override-os linux --override-arch amd64 ${PLAIN_HTTP:+--dest-tls-verify=false} "oci:$TMP/ag-stage" "docker://$_dst" >/dev/null </dev/null || die 2 "skopeo could not push $_dst" ;;
    esac
  done < "$AG_IMAGES"
  rm -rf "$TMP/ag-stage"
  if [ "$_how" = push ]; then
    say "Images pushed to $REG_HOST under their original names (host dropped). The cluster's runtime must pull ghcr.io/..., docker.io/... etc. from there (a containerd registry mirror)."
  elif [ "$(kc get nodes -o name 2>/dev/null | grep -c .)" -gt 1 ]; then
    warn "this cluster has several nodes and the images were loaded on this node only: repeat on every node, or use --registry."
  fi
}

# The wide index preset is copied into the fetcher's node directory; the fetcher (plateSolve.indexSource.mode=preSeeded) then
# only checks the files exist, writes its own set marker and labels the node. Only THIS node is seeded.
airgap_seed_indexes() {
  [ "$(user_value plateSolve enabled)" != false ] || return 0
  [ -z "$INDEXES_SET" ] || { airgap_seed_set; return 0; }
  case "$(user_value plateSolve preset)" in ""|wide) ;;
    *) warn "the bundle ships the wide index preset only: copy the index files for plateSolve.preset=$(user_value plateSolve preset) into the nodes' index directory yourself"; return 0 ;; esac
  _m="$(ag_file index-wide.manifest)"
  [ -n "$_m" ] || { warn "the bundle has no index files: plate solving needs them copied onto the nodes (docs/install.md, plateSolve.indexSource.mode=preSeeded)"; return 0; }
  _dir="$(set_value plateSolve.indexes.hostPath)"; _dir="${_dir:-${APS_INDEX_DIR:-/var/lib/aps/astrometry-index}}"
  mkdir -p "$_dir/.part" && chmod 0755 "$_dir" "$_dir/.part" 2>/dev/null || die 2 "cannot create the index directory $_dir (run as root, or pass --set plateSolve.indexes.hostPath=DIR)"
  say "Seeding the astrometry indexes into $_dir"
  while read -r _n _s _h || [ -n "$_n" ]; do
    case "$_n" in ""|\#*) continue ;; esac   # blank lines and the manifest's comment header
    printf '%s' "$_n" | grep -Eq '^index-[0-9A-Za-z._-]+$' || die 3 "bad index file name in the bundle: $_n"
    _src="$(ag_need "$_n")"
    [ "$(sha256_of "$_src")" = "$_h" ] || die 3 "index file $_n does not match its manifest checksum"
    if [ -f "$_dir/$_n" ] && [ "$(wc -c < "$_dir/$_n" | tr -d ' ')" = "$_s" ]; then continue; fi
    cp "$_src" "$_dir/.part/$_n" && chmod 0644 "$_dir/.part/$_n" && mv "$_dir/.part/$_n" "$_dir/$_n" || die 2 "cannot write $_dir/$_n"
  done < "$_m"
}

# airgap_seed_set: --indexes SET: copy the downloaded set's files (DIR/indexes/SET, listed by its manifest) into the node directory, each
# verified against the digest the manifest lists. Same destination and skip rule as the bundled wide preset.
airgap_seed_set() {
  _xd="$AIRGAP/indexes/$INDEXES_SET"
  _dir="$(set_value plateSolve.indexes.hostPath)"; _dir="${_dir:-${APS_INDEX_DIR:-/var/lib/aps/astrometry-index}}"
  mkdir -p "$_dir/.part" && chmod 0755 "$_dir" "$_dir/.part" 2>/dev/null || die 2 "cannot create the index directory $_dir (run as root, or pass --set plateSolve.indexes.hostPath=DIR)"
  json_flat < "$_xd/manifest.json" > "$TMP/seed.flat"
  _nl="$(jcount layers/ "$TMP/seed.flat")"; _i=0
  [ "$_nl" -gt 0 ] || die 3 "the index set $INDEXES_SET lists no files"
  say "Seeding the $INDEXES_SET astrometry index set ($_nl files) into $_dir"
  while [ "$_i" -lt "$_nl" ]; do
    _h="$(jget "$TMP/seed.flat" "layers/$_i/digest")"; _s="$(jget "$TMP/seed.flat" "layers/$_i/size")"
    _n="$(jget "$TMP/seed.flat" "layers/$_i/annotations/org.opencontainers.image.title")"; _i=$((_i + 1))
    printf '%s' "$_n" | grep -Eq '^index-[0-9]{4}(-[0-9]{2})?\.fits$' || die 3 "bad index file name in the set: $_n"
    valid_digest "$_h" || die 3 "malformed digest for $_n in the set"
    _src="$(ag_blobdir "$_xd")/${_h#sha256:}"
    [ -f "$_src" ] || die 3 "the index set lacks $_n (download it again with --download-bundle $AIRGAP --indexes $INDEXES_SET)"
    if [ -f "$_dir/$_n" ] && [ "$(wc -c < "$_dir/$_n" | tr -d ' ')" = "$_s" ]; then continue; fi
    [ "$(sha256_of "$_src")" = "${_h#sha256:}" ] || die 3 "index file $_n does not match its digest in the set manifest"
    say "  [$_i/$_nl] $_n"
    cp "$_src" "$_dir/.part/$_n" && chmod 0644 "$_dir/.part/$_n" && mv "$_dir/.part/$_n" "$_dir/$_n" || die 2 "cannot write $_dir/$_n"
  done
}
# airgap_seed_catalog: --catalog PRESET: lay the downloaded pack out exactly as the catalog DaemonSet would: <hostPath>/<first 12 hex of the
# manifest digest>/ holding the pack's manifest.json and every tile (the bundles tiles-KK.tar unpacked, each bundle's members checked before
# extraction and every tile verified against the sha256 in the pack's manifest.json, like verbs/solve/index-fetcher/catalog-fetch.sh) and
# the set marker .set-<id> (one "name size" line per file, written last and atomically: its presence is what run.sh's verify_set trusts).
# The `current` link and the node label are the DaemonSet's job (it switches `current` and labels once it finds the set intact;
# referenceCatalog.digest is pinned, so no network). Needs tar on this host.
airgap_seed_catalog() {
  [ -n "$CATALOG_PRESET" ] && [ "$(user_value referenceCatalog enabled)" != false ] || return 0
  _xd="$AIRGAP/catalog/$CATALOG_PRESET"; _want="$(catalog_want)" || exit $?
  _id="$(printf '%s' "${_want#sha256:}" | cut -c1-12)"
  _root="$(user_value referenceCatalog hostPath)"; _root="${_root:-${APS_REFCAT_DIR:-/var/lib/aps/refcat}}"
  _dir="$_root/$_id"
  command -v tar >/dev/null 2>&1 || die 2 "tar is required to unpack the reference catalog"
  mkdir -p "$_dir/.part" && chmod 0755 "$_root" "$_dir" "$_dir/.part" 2>/dev/null || die 2 "cannot create the catalog directory $_dir (run as root, or pass --set referenceCatalog.hostPath=DIR)"
  json_flat < "$_xd/manifest.json" > "$TMP/cseed.flat"
  layer_rows "$TMP/cseed.flat" > "$TMP/cseed.rows"
  _nl="$(grep -c . "$TMP/cseed.rows")"; _i=0
  [ "$_nl" -gt 0 ] || die 3 "the reference catalog $CATALOG_PRESET lists no files"
  # every layer: allowed name, well-formed digest and size, blob present and matching its digest; the layer of each name
  : > "$TMP/cseed.layers"
  while read -r _h _s _n; do
    printf '%s' "$_n" | grep -Eq '^(tiles-[0-9]{2}\.tar|manifest\.json)$' || die 3 "bad file name in the reference catalog: $_n"
    valid_digest "$_h" || die 3 "malformed digest for $_n in the reference catalog"
    printf '%s' "$_s" | grep -Eq '^[0-9]+$' || die 3 "malformed size for $_n in the reference catalog"
    _src="$(ag_blobdir "$_xd")/${_h#sha256:}"
    [ -f "$_src" ] || die 3 "the reference catalog lacks $_n (download it again with --download-bundle $AIRGAP --catalog $CATALOG_PRESET)"
    [ "$(sha256_of "$_src")" = "${_h#sha256:}" ] || die 3 "catalog file $_n does not match its digest in the pack manifest"
    printf '%s %s\n' "$_n" "$_src" >> "$TMP/cseed.layers"
  done < "$TMP/cseed.rows"
  [ "$(cut -d' ' -f1 "$TMP/cseed.layers" | sort -u | wc -l)" = "$_nl" ] || die 3 "two files of the reference catalog share a name"
  _pm="$(awk '$1 == "manifest.json" {print $2}' "$TMP/cseed.layers")"
  [ -n "$_pm" ] || die 3 "the reference catalog has no manifest.json"
  # the pack manifest: "<tile file> <sha256> <bundle NN>" per tile (bundle k = tiles 64k..64k+63). Leading zeros are stripped before
  # the tile number becomes a number: busybox 1.35 awk (Debian 12) reads "0064" as octal 52.
  json_flat < "$_pm" | awk -F'\t' '
    $1 ~ /^tiles\/[0-9]+\/file$/ { split($1, a, "/"); f[a[2]] = $2 }
    $1 ~ /^tiles\/[0-9]+\/sha256$/ { split($1, a, "/"); h[a[2]] = $2 }
    END { for (i in f) if (f[i] ~ /^tile-[0-9][0-9][0-9][0-9]\.fits$/ && h[i] ~ /^[0-9a-f]+$/ && length(h[i]) == 64) { n = substr(f[i], 6, 4); sub(/^0+/, "", n); printf "%s %s %02d\n", f[i], h[i], int((n + 0) / 64) } else bad = 1
            for (i in h) if (!(i in f)) bad = 1
            if (bad) print "BAD" }' | sort > "$TMP/cseed.tiles"
  [ -s "$TMP/cseed.tiles" ] && ! grep -q '^BAD' "$TMP/cseed.tiles" || die 3 "the reference catalog's manifest.json lists no tiles, or a malformed tile entry"
  [ "$(cut -d' ' -f1 "$TMP/cseed.tiles" | sort -u | wc -l)" = "$(wc -l < "$TMP/cseed.tiles")" ] || die 3 "a tile is listed twice in the reference catalog's manifest.json"
  cut -d' ' -f3 "$TMP/cseed.tiles" | sort -u | sed 's/^/tiles-/; s/$/.tar/' > "$TMP/cseed.need"
  grep '^tiles-' "$TMP/cseed.layers" | cut -d' ' -f1 | sort > "$TMP/cseed.have"
  [ "$(cat "$TMP/cseed.need")" = "$(cat "$TMP/cseed.have")" ] || die 3 "the bundles of the reference catalog are not exactly those holding the tiles its manifest.json lists"
  _nt="$(wc -l < "$TMP/cseed.tiles")"
  say "Seeding the $CATALOG_PRESET reference catalog ($_nt tiles in $(wc -l < "$TMP/cseed.need" | tr -d ' ') bundles) into $_dir"
  while read -r _bt; do
    _i=$((_i + 1)); _k="${_bt#tiles-}"; _k="${_k%.tar}"; _src="$(awk -v b="$_bt" '$1 == b {print $2}' "$TMP/cseed.layers")"
    awk -v k="$_k" '$3 == k {print $1, $2}' "$TMP/cseed.tiles" > "$TMP/cseed.exp"
    _ok=1; while read -r _f _th; do [ -f "$_dir/$_f" ] && [ "$(sha256_of "$_dir/$_f")" = "$_th" ] || { _ok=0; break; }; done < "$TMP/cseed.exp"
    [ "$_ok" = 0 ] || continue
    # members and their types before extracting: regular tile files, exactly this bundle's listed tiles
    tar -tf "$_src" > "$TMP/cseed.tn" 2> "$TMP/cseed.te" && [ ! -s "$TMP/cseed.te" ] && tar -tvf "$_src" > "$TMP/cseed.tv" 2>/dev/null && cut -c1 "$TMP/cseed.tv" > "$TMP/cseed.tt" || die 3 "catalog bundle $_bt is not a readable tar (or has absolute or .. member names)"
    { [ "$(wc -l < "$TMP/cseed.tn")" = "$(wc -l < "$TMP/cseed.tt")" ] && ! grep -qv '^-$' "$TMP/cseed.tt" && ! grep -q ' -> ' "$TMP/cseed.tv"; } || die 3 "catalog bundle $_bt has a member that is not a regular file"
    [ "$(sort "$TMP/cseed.tn")" = "$(cut -d' ' -f1 "$TMP/cseed.exp" | sort)" ] || die 3 "catalog bundle $_bt does not hold exactly the tiles its manifest.json lists (or has members that are not tile-NNNN.fits)"
    rm -rf "$_dir/.part/x-$_k"; mkdir "$_dir/.part/x-$_k" && tar -xf "$_src" -C "$_dir/.part/x-$_k" || die 2 "cannot unpack $_bt into $_dir"
    while read -r _f _th; do
      [ -f "$_dir/.part/x-$_k/$_f" ] && [ ! -L "$_dir/.part/x-$_k/$_f" ] && [ "$(ls -ld "$_dir/.part/x-$_k/$_f" | awk '{print $2}')" = 1 ] || { rm -rf "$_dir/.part/x-$_k"; die 3 "catalog tile $_f was not extracted as a plain file with a single link"; }
      [ "$(sha256_of "$_dir/.part/x-$_k/$_f")" = "$_th" ] || { rm -rf "$_dir/.part/x-$_k"; die 3 "catalog tile $_f does not match its sha256 in the pack manifest"; }
    done < "$TMP/cseed.exp"
    while read -r _f _th; do
      chmod 0644 "$_dir/.part/x-$_k/$_f" && mv "$_dir/.part/x-$_k/$_f" "$_dir/$_f" || die 2 "cannot write $_dir/$_f"
    done < "$TMP/cseed.exp"
    rm -rf "$_dir/.part/x-$_k"
    [ $((_i % 8)) -ne 1 ] || say "  [$_i/$(wc -l < "$TMP/cseed.need" | tr -d ' ')] $_bt"
  done < "$TMP/cseed.need"
  # the pack manifest itself, then the marker (name + size per file)
  if ! { [ -f "$_dir/manifest.json" ] && [ "$(sha256_of "$_dir/manifest.json")" = "$(sha256_of "$_pm")" ]; }; then
    cp "$_pm" "$_dir/.part/manifest.json" && chmod 0644 "$_dir/.part/manifest.json" && mv "$_dir/.part/manifest.json" "$_dir/manifest.json" || die 2 "cannot write $_dir/manifest.json"
  fi
  { cut -d' ' -f1 "$TMP/cseed.tiles" | while read -r _f; do printf '%s %s\n' "$_f" "$(wc -c < "$_dir/$_f" | tr -d ' ')"; done
    printf 'manifest.json %s\n' "$(wc -c < "$_dir/manifest.json" | tr -d ' ')"; } > "$TMP/cseed.marker"
  cp "$TMP/cseed.marker" "$_dir/.part/.set-$_id.tmp" && chmod 0644 "$_dir/.part/.set-$_id.tmp" && mv "$_dir/.part/.set-$_id.tmp" "$_dir/.set-$_id" || die 2 "cannot write the set marker in $_dir"
}
ag_blobdir() { printf '%s/blobs/sha256' "$1"; }

main() {
  parse_args "$@"
  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  [ -z "$INDEXES_SET" ] || [ -n "$DOWNLOAD_BUNDLE" ] || [ -n "$AIRGAP" ] || die 2 "--indexes goes with --download-bundle DIR (fetch the set) or --airgap DIR (seed it)"
  [ -z "$CATALOG_PRESET" ] || [ -n "$DOWNLOAD_BUNDLE" ] || [ -n "$AIRGAP" ] || die 2 "--catalog goes with --download-bundle DIR (fetch the pack) or --airgap DIR (seed it)"
  [ -z "$DOWNLOAD_BUNDLE" ] || { download_bundle; exit 0; }
  [ -z "$AIRGAP" ] || airgap_prepare
  if [ -n "$BOOTSTRAP" ]; then bootstrap; else apparmor_stacking_check_k3s_like; fi
  preflight
  resolve_traefik
  security_values
  ensure_namespace
  if [ -n "$AIRGAP" ]; then airgap_helm; else ensure_helm; fi
  check_release_state
  resolve_identity
  identity_facts
  ensure_identity_entrypoint
  if [ -n "$AIRGAP" ] && [ -z "$DRY_RUN" ]; then airgap_import_images; airgap_seed_indexes; airgap_seed_catalog; fi
  [ -n "$AIRGAP" ] || online_catalog_pin
  fetch_chart
  run_helm
  [ -z "$DRY_RUN" ] || { say "dry run: nothing was installed"; exit 0; }
  post_install
}

main "$@"
exit $?
