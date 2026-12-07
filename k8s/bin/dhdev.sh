#!/usr/bin/env bash
# Day-2 helper for the k8s dev overlay on a local minikube cluster.
#
#   k8s/bin/dhdev.sh externals [git-args...]
#                                Without extra args: create externals/ at
#                                the repo root, clone/pull the app repos,
#                                and check for the SURF credentials the dev
#                                overlay embeds for epicpid (not in the
#                                public repo - must be placed manually).
#                                With extra git args (e.g. checkout kubernetes,
#                                status, branch, pull --rebase, clone):
#                                run that git command across every repo in
#                                externals/ (replaces rit.sh / lib-dh.sh).
#
#   k8s/bin/dhdev.sh pull-external
#                                pull the upstream external images (postgres,
#                                garage, openldap, nginx, traefik) into
#                                minikube's Docker daemon so imagePullPolicy:
#                                Never works for every pod.
#
#   k8s/bin/dhdev.sh build       build all images directly inside minikube's
#                                Docker daemon (no docker-compose), keeping the
#                                registry.prod.dh.unimaas.nl/docker-dev/*:latest
#                                tags (so they can be pushed when needed) without
#                                pulling from the remote registry. Supports
#                                --profile <full|minimal> [service...].
#
#   k8s/bin/dhdev.sh dev-up      spin up / refresh the dev overlay on
#                                local minikube: externals check, iRODS dev
#                                TLS cert generation (if missing), minikube
#                                (4 CPU / 8Gi / 80Gi), external image pulls +
#                                local image build (skip with --no-build),
#                                loadbalancer addon, Traefik with Gateway API
#                                (minikube-traefik.sh), the host nginx gateway
#                                for LAN clients (k8s/gateway-nginx/, dev
#                                overlay only), apply of the dev overlay
#                                (with the real ATLASSIAN_API_* credentials
#                                from irods.secrets.cfg injected into the dev
#                                secrets - local, gitignored), readiness checks.
#                                icat/ires-hnas take the same secret: a first
#                                boot is refused without irods.secrets.cfg
#                                (no placeholder iRODS bootstrap), and a
#                                re-run that changes the secret waits for the
#                                bootstrap to finish and rolls the statefulsets
#                                itself (no manual rollout). Idempotent - re-run
#                                after a git pull to roll out changes.
#
#                                RIT_ENV selects the overlay to apply:
#                                RIT_ENV=dev = *.dev.dh.unimaas.nl on the
#                                shared dev server; RIT_ENV=local (or RIT_ENV
#                                unset/empty) = the original
#                                *.local.dh.unimaas.nl setup for a developer's
#                                own minikube.
#
#                                --profile <full|minimal> (default full):
#                                'minimal' is the compose 'minimal' set -
#                                iRODS (db, icat, ires-um, garage), keycloak,
#                                ldap, epicpid, elastic, mdr - and skips the
#                                full-only workloads (ires-hnas-azm, davrods,
#                                help-center, dh-home, admin-tools, ...).
#                                Switching back to 'full' re-adds them; it
#                                never deletes workloads of a bigger
#                                previous profile.
#
#                                The dev overlay carries the corporate proxy
#                                env (HTTP_PROXY/HTTPS_PROXY/NO_PROXY) statically
#                                in its config/*.env files (like the tst overlay)
#                                - the dev server sits behind the corporate proxy
#                                and direct egress hangs. The local overlay
#                                (developer machines with direct internet
#                                access) does not.
#
# Usage:  k8s/bin/dhdev.sh <externals [git-args...]|pull-external|build [--profile full|minimal] [svc...]|dev-up [--profile full|minimal] [--no-build]|help>
#
# Dependencies: minikube and kubectl are checked on every run and installed
# automatically (user-local, into ~/.local/bin, no sudo) when missing; set
# DHDEV_NO_INSTALL=1 for check-only. docker and git are check-only.
# `minikube start` (dev overlay only) passes the corporate proxy to the
# node container via --docker-env with a no_proxy covering the cluster-local
# ranges; the local overlay (direct internet access) starts without proxy
# env (see the start block in cmd_dev_up and the Troubleshooting row in
# k8s/README.md).
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../.." && pwd)
EXTERNALS_DIR=$REPO_ROOT/externals
EXTERNALS_DEFAULT_BRANCH=${EXTERNALS_DEFAULT_BRANCH:-kubernetes}
SURF_DIR=$EXTERNALS_DIR/epicpid-microservice/credentials
SURF_FILES="305_21_T12996_USER01_UM_privkey.pem
305_21_T12996_USER01_UM_certificate_only.pem"

# --- terminal formatting (TTY-aware, respects NO_COLOR / FORCE_COLOR) --------
if { [ -t 1 ] || [ "${FORCE_COLOR:-0}" = "1" ]; } && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-}" != "dumb" ]; then
  C_RESET=$'\033[0m'
  C_BOLD=$'\033[1m'
  C_DIM=$'\033[2m'
  C_RED=$'\033[31m'
  C_GREEN=$'\033[32m'
  C_YELLOW=$'\033[33m'
  C_BLUE=$'\033[34m'
  C_CYAN=$'\033[36m'
else
  C_RESET='' C_BOLD='' C_DIM='' C_RED='' C_GREEN='' C_YELLOW='' C_BLUE='' C_CYAN=''
fi

log_section() {
  local title="$1"
  local pad=$(( 56 - ${#title} ))
  local rule=''
  if [ "$pad" -gt 0 ]; then
    printf -v rule '%*s' "$pad" ''
    rule=${rule// /─}
  fi
  printf '\n%s%s── %s %s%s%s\n' "$C_BOLD" "$C_CYAN" "$title" "$C_DIM" "$rule" "$C_RESET"
}
log_step() { printf '%s%s▸%s %s%s%s\n' "$C_BOLD" "$C_BLUE" "$C_RESET" "$C_BOLD" "$1" "$C_RESET"; }
log_ok()   { printf '  %s%s✓%s %s\n' "$C_BOLD" "$C_GREEN" "$C_RESET" "$1"; }
log_info() { printf '  %s· %s%s\n' "$C_DIM" "$1" "$C_RESET"; }
log_warn() { printf '  %s%s⚠ WARNING:%s %s\n' "$C_BOLD" "$C_YELLOW" "$C_RESET" "$1" >&2; }
log_err()  { printf '  %s%s✖ ERROR:%s %s\n' "$C_BOLD" "$C_RED" "$C_RESET" "$1" >&2; }

# --- dependency checks / installs --------------------------------------------
# dhdev does not install system packages. What it CAN install without root
# are the minikube and kubectl single binaries (into $DHDEV_BIN_DIR, default
# ~/.local/bin). Docker and git are check-only: they need a package manager
# / service setup that must not run unattended.
# Set DHDEV_NO_INSTALL=1 for check-only behavior.

_http_get() {
  if command -v curl >/dev/null 2>&1; then curl -fsSL "$1"
  elif command -v wget >/dev/null 2>&1; then wget -qO- "$1"
  else log_err "need curl or wget to download $1"; return 1; fi
}

_install_tool() {
  local tool="$1" dest="${2:-$HOME/.local/bin}" os arch ver url
  os=$(uname -s | tr '[:upper:]' '[:lower:]')
  case "$(uname -m)" in
    x86_64|amd64) arch=amd64 ;;
    aarch64|arm64) arch=arm64 ;;
    *) log_err "unsupported architecture: $(uname -m)"; return 1 ;;
  esac
  case "$os" in linux|darwin) ;; *) log_err "unsupported OS: $os"; return 1 ;; esac
  mkdir -p "$dest" || return 1
  case "$tool" in
    minikube)
      ver=$(_http_get "https://api.github.com/repos/kubernetes/minikube/releases/latest" 2>/dev/null \
        | grep -oE '"tag_name":\s*"v[0-9]+\.[0-9]+\.[0-9]+"' | head -1 | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+')
      [ -n "$ver" ] || { log_err "could not determine the latest minikube release"; return 1; }
      url="https://github.com/kubernetes/minikube/releases/download/${ver}/minikube-${os}-${arch}.tar.gz"
      # the binary sits top-level in older releases and under out/ in newer
      # ones (e.g. out/minikube-linux-amd64) - extract and find it
      local tmpd bin
      tmpd=$(mktemp -d) || return 1
      _http_get "$url" | tar -xz -C "$tmpd" || { rm -rf "$tmpd"; return 1; }
      bin=$(find "$tmpd" -type f -name 'minikube*' ! -name '*.sha256' | head -1)
      [ -n "$bin" ] || { log_err "minikube binary not found in the archive"; rm -rf "$tmpd"; return 1; }
      mv "$bin" "$dest/minikube" && rm -rf "$tmpd"
      ;;
    kubectl)
      # dl.k8s.io/stable.txt is gone; the latest tag comes from the GitHub release
      ver=$(_http_get "https://api.github.com/repos/kubernetes/kubernetes/releases/latest" 2>/dev/null \
        | grep -oE '"tag_name":\s*"v[0-9]+\.[0-9]+\.[0-9]+"' | head -1 | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+')
      [ -n "$ver" ] || { log_err "could not determine the latest kubernetes release"; return 1; }
      url="https://dl.k8s.io/${ver}/bin/${os}/${arch}/kubectl"
      _http_get "$url" > "$dest/kubectl" || return 1
      ;;
    *) log_err "no auto-install for '$tool'"; return 1 ;;
  esac
  chmod +x "$dest/$tool" || return 1
  # version-check without a cluster: minikube 'version' is standalone;
  # kubectl needs --client (plain 'version' or '--version' fail without one)
  local ver_cmd="$dest/$tool version"
  [ "$tool" = kubectl ] && ver_cmd="$dest/$tool version --client"
  if ! $ver_cmd >/dev/null 2>&1; then
    log_err "installed $tool binary failed its version check - removing it"
    rm -f "$dest/$tool"; return 1
  fi
  log_ok "installed $tool $ver -> $dest"
}

# ensure_deps TOOL...: verify the given tools are available. minikube and
# kubectl are auto-installed (user-local, no sudo) when missing unless
# DHDEV_NO_INSTALL=1; everything else is check-only with a clear message.
ensure_deps() {
  local dest="${DHDEV_BIN_DIR:-$HOME/.local/bin}" tool ok=0
  for tool in "$@"; do
    if command -v "$tool" >/dev/null 2>&1; then continue; fi
    case "$tool" in
      minikube|kubectl)
        if [ "${DHDEV_NO_INSTALL:-0}" = "1" ]; then
          log_err "MISSING: $tool (auto-install disabled by DHDEV_NO_INSTALL=1)"
          ok=1; continue
        fi
        log_step "$tool not found - installing to $dest (no sudo needed)"
        _install_tool "$tool" "$dest" || ok=1
        ;;
      *)
        case "$tool" in
          docker) log_err "MISSING: docker - install Docker Engine/CLI for your OS first (no auto-install)" ;;
          git)    log_err "MISSING: git - install it with your package manager first (no auto-install)" ;;
          *)      log_err "MISSING: $tool - install it first (no auto-install)" ;;
        esac
        ok=1 ;;
    esac
  done
  if [ "$ok" = 1 ]; then
    log_err "Fix the missing tools above and re-run '$(basename "$0")'."
    return 1
  fi
  # make this run see the freshly installed binaries
  if [ -d "$dest" ] && [[ ":$PATH:" != *":$dest:"* ]]; then
    export PATH="$dest:$PATH"
    log_info "added $dest to PATH for this run; add it to your shell profile to use the tools outside this script"
  fi
  return 0
}


# Same list as the compose repo's rit.sh (its `externals=` variable).
EXTERNALS="irods-helper-cmd https://github.com/MaastrichtUniversity/irods-helper-cmd.git
irods-ruleset https://github.com/MaastrichtUniversity/irods-ruleset.git
rit-davrods https://github.com/MaastrichtUniversity/rit-davrods.git
epicpid-microservice https://github.com/MaastrichtUniversity/epicpid-microservice.git
dh-mdr https://github.com/MaastrichtUniversity/dh-mdr.git
irods-rule-wrapper https://github.com/MaastrichtUniversity/irods-rule-wrapper.git
sram-sync https://github.com/MaastrichtUniversity/sram-sync.git
dh-faker https://github.com/MaastrichtUniversity/dh-faker.git
dh-irods https://github.com/MaastrichtUniversity/dh-irods.git
dh-python-irods-utils https://github.com/MaastrichtUniversity/dh-python-irods-utils.git
cedar-parsing-utils https://github.com/MaastrichtUniversity/cedar-parsing-utils.git
dh-elasticsearch https://github.com/MaastrichtUniversity/dh-elasticsearch.git
dh-help-center https://github.com/MaastrichtUniversity/dh-help-center.git
dh-admin-tools https://github.com/MaastrichtUniversity/dh-admin-tools
dh-home https://github.com/MaastrichtUniversity/dh-home
dh-mdr-home https://github.com/MaastrichtUniversity/dh-mdr-home"

cmd_externals() {
  ensure_deps git || exit 1
  local fail=0 name url
  while read -r name url <&3; do
    [ -z "$name" ] && continue
    if [ -d "$EXTERNALS_DIR/$name/.git" ]; then
      if git -C "$EXTERNALS_DIR/$name" pull --ff-only --quiet 2>/dev/null; then
        printf '  %s%s✓ pull %s  %s\n' "$C_BOLD" "$C_GREEN" "$C_RESET" "$name"
      else
        log_warn "$name - pull failed (dirty tree or no upstream), keeping as-is"
      fi
    else
      printf '  %s%s+ clone%s  %s (%s)\n' "$C_BOLD" "$C_CYAN" "$C_RESET" "$name" "$EXTERNALS_DEFAULT_BRANCH"
      git clone --quiet -b "$EXTERNALS_DEFAULT_BRANCH" "$url" "$EXTERNALS_DIR/$name" 2>/dev/null \
        || git clone --quiet "$url" "$EXTERNALS_DIR/$name" || {
        log_err "clone of $url failed"
        fail=1
      }
    fi
  done 3<<< "$EXTERNALS"

  # The dev overlay embeds these SURF files for the epicpid credentials
  # Secret; they are untracked in the public epicpid-microservice repo, so
  # a fresh clone does not contain them.
  local missing=0 f
  for f in $SURF_FILES; do
    if [ ! -f "$SURF_DIR/$f" ]; then
      missing=1
      log_err "MISSING: $SURF_DIR/$f"
    fi
  done
  if [ "$missing" = 1 ]; then
    printf '\n%sThe SURF credentials for epicpid are NOT committed in the public\n' "$C_YELLOW" >&2
    printf 'epicpid-microservice repo, so a fresh clone lacks them. Copy them from an\n' >&2
    printf 'existing checkout, e.g. your compose tree:%s\n\n' "$C_RESET" >&2
    printf '  %scp <compose-tree>/externals/epicpid-microservice/credentials/*.pem \\\n' "$C_CYAN" >&2
    printf '     externals/epicpid-microservice/credentials/%s\n\n' "$C_RESET" >&2
    printf '%s(They must exist before the dev overlay can be built.)%s\n' "$C_DIM" "$C_RESET" >&2
  fi
  [ "$fail" = 1 ] && return 1
  [ "$missing" = 1 ] && return 1
  return 0
}

# Standalone git runner across all external repos (replaces lib-dh.sh's
# run_repo_action). Passes extra git args verbatim to each repo, e.g.:
#   k8s/bin/dhdev.sh externals checkout kubernetes
#   k8s/bin/dhdev.sh externals status -sb
#   k8s/bin/dhdev.sh externals pull --rebase
#   k8s/bin/dhdev.sh externals clone
cmd_externals_git() {
  if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
    printf '%sUsage:%s %s externals [<git-subcommand> [args...]]\n' "$C_BOLD" "$C_RESET" "$(basename "$0")"
    printf '  %s(no args)%s              clone missing externals, pull --ff-only existing, check SURF certs\n' "$C_CYAN" "$C_RESET"
    printf '  %scheckout <ref>%s         checkout a branch/tag/ref across all externals\n' "$C_CYAN" "$C_RESET"
    printf '  %sclone [git-args...]%s    clone any missing externals\n' "$C_CYAN" "$C_RESET"
    printf '  %s<git-cmd> [args...]%s    run any git command (status, branch, fetch, pull, diff, ...) across all externals\n' "$C_CYAN" "$C_RESET"
    return 0
  fi

  ensure_deps git || exit 1
  local fail=0 name url
  while read -r name url <&3; do
    [ -z "$name" ] && continue
    log_step "externals/$name"
    if [ "$1" = "clone" ]; then
      if [ -d "$EXTERNALS_DIR/$name/.git" ]; then
        log_info "already cloned, skipping"
      elif [ "$#" -eq 1 ]; then
        if ! git clone -b "$EXTERNALS_DEFAULT_BRANCH" "$url" "$EXTERNALS_DIR/$name" 2>/dev/null \
          && ! git clone "$url" "$EXTERNALS_DIR/$name"; then
          log_warn "git clone failed for $name"
          fail=1
        fi
      elif ! git clone "${@:2}" "$url" "$EXTERNALS_DIR/$name"; then
        log_warn "git clone failed for $name"
        fail=1
      fi
    else
      if [ ! -d "$EXTERNALS_DIR/$name/.git" ]; then
        log_warn "$EXTERNALS_DIR/$name is not cloned yet (run '$(basename "$0") externals' first)"
        fail=1
        continue
      fi
      if ! git -C "$EXTERNALS_DIR/$name" "$@"; then
        log_warn "git $* failed for $name"
        fail=1
      fi
    fi
  done 3<<< "$EXTERNALS"
  return "$fail"
}

# Validate that $1 contains a complete, self-consistent k8s iRODS TLS bundle
# (all 5 leaf cert+key pairs, ca.pem with X509_STRICT CA extensions, dhparams).
# ca.key is optional so a bundle restored from the cluster secrets is valid
# without storing the CA private key in Kubernetes; if ca.key IS present it
# must match ca.pem. Sets irods_tls_invalid_reason on failure.
irods_tls_dir_is_valid() {
  local dir="$1" f leaf ca_text
  irods_tls_invalid_reason=""
  for f in \
    ca.pem dhparams.pem \
    icat.crt icat.key \
    ires-hnas-um.crt ires-hnas-um.key \
    ires-hnas-azm.crt ires-hnas-azm.key \
    garage1.crt garage1.key \
    garage2.crt garage2.key
  do
    if [ ! -s "$dir/$f" ]; then
      irods_tls_invalid_reason="missing $f"
      return 1
    fi
  done
  ca_text=$(openssl x509 -in "$dir/ca.pem" -noout -text 2>/dev/null || true)
  if ! grep -q "CA:TRUE" <<<"$ca_text" \
     || ! grep -q "Certificate Sign" <<<"$ca_text" \
     || ! grep -q "Subject Key Identifier" <<<"$ca_text"; then
    irods_tls_invalid_reason="ca.pem lacks X509_STRICT CA extensions"
    return 1
  fi
  if [ -f "$dir/ca.key" ]; then
    if ! openssl x509 -in "$dir/ca.pem" -noout -pubkey 2>/dev/null \
         | cmp -s - <(openssl pkey -in "$dir/ca.key" -pubout 2>/dev/null); then
      irods_tls_invalid_reason="ca.pem does not match ca.key"
      return 1
    fi
  fi
  for leaf in icat ires-hnas-um ires-hnas-azm garage1 garage2; do
    if ! openssl verify -CAfile "$dir/ca.pem" "$dir/$leaf.crt" >/dev/null 2>&1; then
      irods_tls_invalid_reason="$leaf.crt does not chain to ca.pem"
      return 1
    fi
    if ! openssl x509 -in "$dir/$leaf.crt" -noout -pubkey 2>/dev/null \
         | cmp -s - <(openssl pkey -in "$dir/$leaf.key" -pubout 2>/dev/null); then
      irods_tls_invalid_reason="$leaf.crt does not match $leaf.key"
      return 1
    fi
  done
  return 0
}

# Bootstrap irods/k8s-ssl-certs/ from the existing minikube cluster secrets
# when running in a clean workspace (e.g. Jenkins) so the CA is preserved
# instead of rotated out from under running pods. Refuses to read if kubectl
# does not point at the expected minikube context.
restore_irods_tls_from_cluster() {
  local cert_dir="$1"
  command -v kubectl >/dev/null 2>&1 || return 1
  command -v openssl >/dev/null 2>&1 || return 1

  local expected_context=${MINIKUBE_PROFILE:-minikube}
  local current_context
  current_context=$(kubectl config current-context 2>/dev/null || true)
  [ "$current_context" = "$expected_context" ] || return 1
  kubectl -n irods get secret icat-tls >/dev/null 2>&1 || return 1

  local stage
  stage=$(mktemp -d "${TMPDIR:-/tmp}/dhdev-tls-restore.XXXXXX")

  _extract_secret_file() {
    local secret="$1" key="$2" dest="$3" mode="$4" val
    val=$(kubectl -n irods get secret "$secret" \
      -o go-template="{{index .data \"$key\"}}" 2>/dev/null || true)
    if [ -z "$val" ] || [ "$val" = "<no value>" ]; then
      return 1
    fi
    printf '%s' "$val" | base64 -d > "$stage/$dest" 2>/dev/null || return 1
    chmod "$mode" "$stage/$dest"
  }

  local ok=1
  _extract_secret_file icat-tls     test_only_dev_irods_dh_ca_cert.pem ca.pem           0644 || ok=0
  _extract_secret_file icat-tls     dhparams.pem                       dhparams.pem     0644 || ok=0
  _extract_secret_file icat-tls     icat.dh.local.crt                  icat.crt         0644 || ok=0
  _extract_secret_file icat-tls     icat.dh.local.key                  icat.key         0600 || ok=0
  _extract_secret_file ires-um-tls  ires-hnas-um.dh.local.crt          ires-hnas-um.crt 0644 || ok=0
  _extract_secret_file ires-um-tls  ires-hnas-um.dh.local.key          ires-hnas-um.key 0600 || ok=0
  _extract_secret_file ires-azm-tls ires-hnas-azm.dh.local.crt         ires-hnas-azm.crt 0644 || ok=0
  _extract_secret_file ires-azm-tls ires-hnas-azm.dh.local.key         ires-hnas-azm.key 0600 || ok=0
  _extract_secret_file garage1-tls  garage1.dh.local.crt               garage1.crt      0644 || ok=0
  _extract_secret_file garage1-tls  garage1.dh.local.key               garage1.key      0600 || ok=0
  _extract_secret_file garage2-tls  garage2.dh.local.crt               garage2.crt      0644 || ok=0
  _extract_secret_file garage2-tls  garage2.dh.local.key               garage2.key      0600 || ok=0

  if [ "$ok" = 1 ] && irods_tls_dir_is_valid "$stage"; then
    mkdir -p "$cert_dir"
    # Remove any leftover CA private key/serial that would not match the restored CA.
    rm -f "$cert_dir/ca.key" "$cert_dir/ca.srl"
    cp -a "$stage"/. "$cert_dir"/
    rm -rf "$stage"
    return 0
  fi

  rm -rf "$stage"
  return 1
}

# Ensure the k8s dev iRODS TLS certs are present and consistent before
# building images (which bake ca.pem into client images) or applying the
# overlay. Order of preference:
#   1. Reuse an existing valid local bundle in irods/k8s-ssl-certs/.
#   2. Bootstrap from the existing minikube cluster secrets (preserves the CA
#      on clean Jenkins workspaces so running pods do not need a CA rotation).
#   3. Generate with gen-irods-tls.sh (reuses valid ca.key/ca.pem if present,
#      otherwise issues a fresh CA and leaf set).
ensure_irods_tls() {
  local cert_dir=$REPO_ROOT/irods/k8s-ssl-certs
  if irods_tls_dir_is_valid "$cert_dir"; then
    log_ok "iRODS dev TLS certs consistent - reusing"
    return 0
  fi
  local local_reason="${irods_tls_invalid_reason:-unknown}"
  log_section "iRODS dev TLS certs"
  if restore_irods_tls_from_cluster "$cert_dir"; then
    log_ok "bootstrapped iRODS dev TLS certs from existing cluster secrets (CA preserved; local was: $local_reason)"
    return 0
  fi
  log_info "regenerating: $local_reason"
  ensure_deps openssl || exit 1
  "$SCRIPT_DIR/gen-irods-tls.sh" "$cert_dir"
  log_ok "generated iRODS dev TLS certs"
}

# minikube start's --cpus/--memory/--disk-size only apply when the profile
# is CREATED. An existing profile (running or stopped) keeps its old size,
# so verify it is big enough for the dev overlay (sum of pod requests:
# 2.45 CPU / 6Gi) before starting.
check_minikube_size() {
  command -v jq >/dev/null || return 0
  local profile=${MINIKUBE_PROFILE:-minikube} spec
  # minikube >= 1.38: {invalid:[], valid:[{Name, Config:{CPUs, Memory, DiskSize(MB)}, ...}]}
  spec=$(minikube profile list -o json 2>/dev/null \
    | jq -r --arg p "$profile" '.valid[] | select(.Name==$p) | "\(.Config.CPUs) \(.Config.Memory) \(.Config.DiskSize)"' 2>/dev/null || true)
  [ -n "$spec" ] || return 0   # no profile yet - start flags will apply
  local cpus mem disk
  read -r cpus mem disk <<< "$spec"
  if [ "${cpus:-0}" -lt 4 ] || [ "${mem:-0}" -lt 8192 ] || [ "${disk:-0}" -lt 81920 ]; then
    log_err "minikube profile '$profile' is ${cpus} CPU / ${mem}Mi / $(( ${disk:-0} / 1024 ))Gi, but the dev overlay needs at least 4 CPU / 8192Mi / 80Gi (sum of pod requests: 2.45 CPU / 6Gi)."
    printf "  'start' does not resize an existing profile, so delete it and re-run:\n\n" >&2
    printf '    %sminikube delete%s\n' "$C_CYAN" "$C_RESET" >&2
    printf '    %sk8s/bin/dhdev.sh dev-up%s\n' "$C_CYAN" "$C_RESET" >&2
    exit 1
  fi
}

cmd_pull_external() {
  ensure_deps minikube docker || exit 1

  local profile=${MINIKUBE_PROFILE:-minikube}
  if ! minikube -p "$profile" ip >/dev/null 2>&1; then
    log_err "minikube profile '$profile' is not running; start it or run '$0 dev-up' first."
    exit 1
  fi

  (
    eval "$(minikube -p "$profile" docker-env)"

    # Make sure we're using Minikube's Docker daemon
    if ! docker info 2>/dev/null | grep -q "minikube"; then
      log_err "Not connected to Minikube's Docker daemon!"
      log_info "Please run: eval \$(minikube -p $profile docker-env)" >&2
      exit 1
    fi

    log_section "pulling external images (minikube Docker)"

    log_step "PostgreSQL (irods-db, mdr-db, admin-tools-db)"
    docker pull postgres:17.12-alpine3.24

    log_step "Garage (garage1, garage2, garage-setup)"
    docker pull dxflrs/garage:v2.3.0

    log_step "OpenLDAP (ldap)"
    docker pull osixia/openldap:1.3.0

    log_step "Nginx (garage1-s3-tls, garage2-s3-tls)"
    docker pull nginx:alpine

    log_step "Traefik (Gateway API controller)"
    docker pull traefik:v3.7

    log_ok "all external images pulled into minikube's Docker daemon"
  )
}

# Host nginx gateway (k8s/gateway-nginx/): terminates TLS for the public
# *.dev.dh.unimaas.nl names on the host's 80/443 (test-only CA from
# k8s/tls/gateway/) and forwards them to the traefik metallb LB, so LAN
# clients (laptops) reach the dev overlay without a port suffix. Dev overlay
# only - the 'local' overlay resolves its names via /etc/hosts to the metallb
# LB IP and does not need it.
deploy_gateway_nginx() {
  local overlay="$1"
  if ! docker compose version >/dev/null 2>&1; then
    log_err "docker compose (v2 plugin) not found - install it first: https://docs.docker.com/compose/install/"
    return 1
  fi
  if [ ! -f "$REPO_ROOT/k8s/tls/gateway/gateway.crt" ] || [ ! -f "$REPO_ROOT/k8s/tls/gateway/gateway.key" ]; then
    log_step "gateway TLS missing - generating (gen-gateway-tls.sh, RIT_ENV=$overlay)"
    ensure_deps openssl || return 1
    RIT_ENV="$overlay" "$SCRIPT_DIR/gen-gateway-tls.sh" || return 1
  fi
  log_step "deploying the host nginx gateway (k8s/gateway-nginx/)"
  if ! docker compose -f "$REPO_ROOT/k8s/gateway-nginx/docker-compose.yml" up -d; then
    log_err "gateway-nginx deployment failed (host port 80/443 already taken?)"
    return 1
  fi
  if [ "$(docker inspect -f '{{.State.Running}}' dh-dev-gateway 2>/dev/null)" != "true" ]; then
    log_err "gateway container 'dh-dev-gateway' is not running"
    return 1
  fi
  local lb_ip gateway_up
  lb_ip=$(kubectl -n default get svc traefik -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)
  gateway_up=$(sed -n 's/^[[:space:]]*GATEWAY_UPSTREAM:[[:space:]]*"\([^"]*\)".*/\1/p' \
    "$REPO_ROOT/k8s/gateway-nginx/docker-compose.yml" | head -1)
  if [ -n "$lb_ip" ] && [ "$gateway_up" != "$lb_ip:80" ]; then
    log_warn "traefik LB IP is $lb_ip but GATEWAY_UPSTREAM in k8s/gateway-nginx/docker-compose.yml is '$gateway_up' - update it, then: docker compose -f k8s/gateway-nginx/docker-compose.yml up -d"
  fi
  log_ok "gateway-nginx running (host 80/443 -> traefik LB)"
  return 0
}

bake_k8s_sources() {
  local reg=$1 tag=$2
  shift 2
  local -a only=("$@")

  _wants_bake() {
    local target=$1 s
    [ "${#only[@]}" -eq 0 ] && return 0
    for s in "${only[@]}"; do
      case "$target:$s" in
        sram-sync:sram-sync|faker:faker|mdr:mdr|admin-tools-backend:admin-tools-backend|davrods:davrods|davrods-upload:davrods-upload|icat:icat|ires-hnas:ires-hnas*) return 0 ;;
      esac
    done
    return 1
  }

  if _wants_bake sram-sync; then
    log_step "baking local irods-rule-wrapper into $reg/docker-dev/sram-sync:$tag"
    # Install irods-rule-wrapper from the local externals checkout into the
    # image (overrides the upstream pip install from Dockerfile).
    # --no-deps: runtime image is multi-stage without git, and all deps
    # (including VCS deps like cedar-parsing-utils) are already in /opt/venv.
    local sram_stage
    sram_stage=$(mktemp -d)
    cp -a "$REPO_ROOT/externals/irods-rule-wrapper" "$sram_stage/irods-rule-wrapper"
    rm -rf "$sram_stage/irods-rule-wrapper/.git"
    docker build -t "$reg/docker-dev/sram-sync:$tag" -f - "$sram_stage" <<EOF
FROM $reg/docker-dev/sram-sync:$tag
COPY irods-rule-wrapper/ /tmp/irods-rule-wrapper/
RUN pip3 install --no-cache-dir --no-deps --force-reinstall /tmp/irods-rule-wrapper && rm -rf /tmp/irods-rule-wrapper
EOF
    rm -rf "$sram_stage"
  fi

  if _wants_bake mdr; then
    log_step "baking irods-rule-wrapper and dh-python-irods-utils into $reg/docker-dev/mdr:$tag"
    local mdr_stage
    mdr_stage=$(mktemp -d)
    mkdir -p "$mdr_stage/irods-rule-wrapper" "$mdr_stage/dh-python-irods-utils"
    cp -a "$REPO_ROOT/externals/irods-rule-wrapper/." "$mdr_stage/irods-rule-wrapper/"
    cp -a "$REPO_ROOT/externals/dh-python-irods-utils/." "$mdr_stage/dh-python-irods-utils/"
    rm -rf "$mdr_stage/irods-rule-wrapper/.git" "$mdr_stage/dh-python-irods-utils/.git"
    docker build -t "$reg/docker-dev/mdr:$tag" -f - "$mdr_stage" <<EOF
FROM $reg/docker-dev/mdr:$tag
COPY irods-rule-wrapper/ /opt/src/irods-rule-wrapper/
COPY dh-python-irods-utils/ /tmp/dh-python-irods-utils/
# Install from the local externals checkouts into the active venv
# (replaces the compose bind-mounts). --no-deps avoids invoking git in the
# multi-stage runtime image; all deps are already installed in /opt/venv.
RUN pip install --no-cache-dir --no-deps --force-reinstall /opt/src/irods-rule-wrapper /tmp/dh-python-irods-utils \
 && rm -rf /tmp/dh-python-irods-utils
EOF
    rm -rf "$mdr_stage"
  fi

  local ca_file=$REPO_ROOT/irods/k8s-ssl-certs/ca.pem
  if [ -f "$ca_file" ]; then
    local client_img
    for client_img in sram-sync faker mdr admin-tools-backend davrods davrods-upload; do
      if _wants_bake "$client_img"; then
        log_step "baking k8s iRODS CA into $reg/docker-dev/$client_img:$tag"
        docker build -t "$reg/docker-dev/$client_img:$tag" -f - "$REPO_ROOT/irods/k8s-ssl-certs" <<EOF
FROM $reg/docker-dev/$client_img:$tag
USER root
COPY ca.pem /usr/local/share/ca-certificates/k8s_irods_ca.crt
RUN update-ca-certificates
EOF
      fi
    done
  fi

  local need_irods=0
  _wants_bake icat && need_irods=1
  _wants_bake ires-hnas && need_irods=1
  if [ "$need_irods" -eq 1 ]; then
    local stage
    stage=$(mktemp -d)
    mkdir -p "$stage/rules" "$stage/helpers" "$stage/dh-python-irods-utils"
    cp -a "$REPO_ROOT/externals/irods-ruleset/." "$stage/rules/"
    cp -a "$REPO_ROOT/externals/irods-helper-cmd/." "$stage/helpers/"
    cp -a "$REPO_ROOT/externals/dh-python-irods-utils/." "$stage/dh-python-irods-utils/"
    rm -rf "$stage/rules/.git" "$stage/helpers/.git" "$stage/dh-python-irods-utils/.git"
    python3 - "$stage/rules/setup.py" "$stage/rules/Makefile" <<'PY'
import re, sys
setup_p, make_p = sys.argv[1], sys.argv[2]
s = open(setup_p).read()
s = re.sub(r'"dh-python-irods-utils[^"]*"', '"dh-python-irods-utils"', s)
open(setup_p, "w").write(s)

m = open(make_p).read()
new_target = (
    "pip-install:\n"
    "\techo \"from datahubirodsruleset import *\\n\" > /etc/irods/core.py\n"
    "\tset -e; tmpdir=\"$$(mktemp -d /tmp/datahub-irods-ruleset.XXXXXX)\"; \\\n"
    "\ttrap 'rm -rf \"$$tmpdir\"' EXIT; \\\n"
    "\tcp -a . \"$$tmpdir/src\"; \\\n"
    "\trm -rf \"$$tmpdir/src/build\" \"$$tmpdir/src/datahub_irods_ruleset.egg-info\"; \\\n"
    "\tpip3 install --user --no-index --find-links=/opt/rules-wheels --no-deps --force-reinstall /opt/rules-wheels/dh_python_irods_utils-*.whl $(PIP_BREAK_FLAG) --no-warn-script-location; \\\n"
    "\tpip3 install --user --no-build-isolation --no-index --find-links=/opt/rules-wheels \"$$tmpdir/src\" $(PIP_BREAK_FLAG) --no-warn-script-location\n"
)
m = re.sub(r"pip-install:.*?(?=\n\.PHONY:|\Z)", lambda _: new_target, m, flags=re.S)
open(make_p, "w").write(m)
PY
    local img
    for img in icat ires-hnas; do
      if _wants_bake "$img"; then
        log_step "baking /rules, /helpers, and offline /opt/rules-wheels into $reg/docker-dev/$img:$tag"
        docker build -t "$reg/docker-dev/$img:$tag" -f - "$stage" <<EOF
FROM $reg/docker-dev/$img:$tag
COPY --chown=irods:irods rules/ /rules/
COPY --chmod=0755 helpers/ /helpers/
COPY dh-python-irods-utils/ /tmp/dh-python-irods-utils/
RUN pip3 wheel --wheel-dir=/opt/rules-wheels setuptools wheel /tmp/dh-python-irods-utils /rules \
 && rm -rf /tmp/dh-python-irods-utils
EOF
      fi
    done
    rm -rf "$stage"
  fi
}

# Build one image directly from its standalone Dockerfile (no docker-compose).
# Contexts and Dockerfile paths match docker-jenkins/pipelines/build-k3s-images.groovy
# plus the repo-local keycloak and garage-init images.
build_service_image() {
  local svc=$1 reg=$2 tag=$3 ssl_env=$4
  local img="$reg/docker-dev/$svc:$tag"
  log_step "building $img"
  case "$svc" in
    mdr)
      docker build -t "$img" --build-arg "SSL_ENV=$ssl_env" \
        -f "$EXTERNALS_DIR/dh-mdr/Dockerfile" "$EXTERNALS_DIR/dh-mdr" ;;
    elastic)
      docker build -t "$img" \
        -f "$EXTERNALS_DIR/dh-elasticsearch/Dockerfile" "$EXTERNALS_DIR/dh-elasticsearch" ;;
    faker)
      docker build -t "$img" --build-arg "SSL_ENV=$ssl_env" \
        -f "$EXTERNALS_DIR/dh-faker/docker/Dockerfile" "$EXTERNALS_DIR/dh-faker" ;;
    keycloak)
      docker build -t "$img" \
        -f "$REPO_ROOT/keycloak/Dockerfile" "$REPO_ROOT/keycloak" ;;
    davrods)
      docker build -t "$img" --build-arg "SSL_ENV=$ssl_env" \
        -f "$EXTERNALS_DIR/rit-davrods/Dockerfile" "$EXTERNALS_DIR/rit-davrods" ;;
    davrods-upload)
      docker build -t "$img" --build-arg "SSL_ENV=$ssl_env" \
        --build-arg VHOST_FILE=upload-davrods-vhost.conf \
        --build-arg FILEBEAT_CONFIG_FILE=filebeat-upload.yml \
        --build-arg ALLOWED_METHODS_FILE=allowed_methods_upload.conf \
        -f "$EXTERNALS_DIR/rit-davrods/Dockerfile" "$EXTERNALS_DIR/rit-davrods" ;;
    epicpid)
      docker build -t "$img" \
        -f "$EXTERNALS_DIR/epicpid-microservice/docker/Dockerfile" "$EXTERNALS_DIR/epicpid-microservice" ;;
    sram-sync)
      docker build -t "$img" --build-arg "SSL_ENV=$ssl_env" \
        -f "$EXTERNALS_DIR/sram-sync/Dockerfile" "$EXTERNALS_DIR/sram-sync" ;;
    icat)
      docker build -t "$img" --target icat \
        -f "$EXTERNALS_DIR/dh-irods/irods-base/Dockerfile" "$EXTERNALS_DIR/dh-irods" ;;
    ires-hnas)
      docker build -t "$img" --target ires-hnas \
        -f "$EXTERNALS_DIR/dh-irods/irods-base/Dockerfile" "$EXTERNALS_DIR/dh-irods" ;;
    garage-init)
      docker build -t "$img" \
        -f "$REPO_ROOT/irods/garage/Dockerfile" "$REPO_ROOT/irods/garage" ;;
    help-center-backend)
      docker build -t "$img" \
        -f "$EXTERNALS_DIR/dh-help-center/backend/Dockerfile" "$EXTERNALS_DIR/dh-help-center/backend" ;;
    help-center)
      docker build -t "$img" --target dev \
        -f "$EXTERNALS_DIR/dh-help-center/frontend/Dockerfile" "$EXTERNALS_DIR/dh-help-center/frontend" ;;
    dh-home)
      docker build -t "$img" --target dev \
        -f "$EXTERNALS_DIR/dh-home/Dockerfile" "$EXTERNALS_DIR/dh-home" ;;
    dh-mdr-home)
      docker build -t "$img" --target dev \
        -f "$EXTERNALS_DIR/dh-mdr-home/Dockerfile" "$EXTERNALS_DIR/dh-mdr-home" ;;
    admin-tools-backend)
      docker build -t "$img" --build-arg "SSL_ENV=$ssl_env" \
        -f "$EXTERNALS_DIR/dh-admin-tools/backend/Dockerfile" "$EXTERNALS_DIR/dh-admin-tools/backend" ;;
    admin-tools)
      docker build -t "$img" --target dev \
        -f "$EXTERNALS_DIR/dh-admin-tools/frontend/Dockerfile" "$EXTERNALS_DIR/dh-admin-tools/frontend" ;;
    *)
      log_err "unknown build service: '$svc'"
      return 1 ;;
  esac
}

cmd_build() {
  local deploy_profile=full
  local -a services=()
  local -a args=("$@")
  local i=0
  while [ "$i" -lt "${#args[@]}" ]; do
    case "${args[$i]}" in
      --profile) deploy_profile=${args[$((i+1))]:-}; i=$((i+2)) ;;
      *) services+=("${args[$i]}"); i=$((i+1)) ;;
    esac
  done
  case "$deploy_profile" in
    full|minimal) ;;
    *) log_err "unknown profile: '$deploy_profile' (use: full|minimal)"; exit 1 ;;
  esac

  ensure_deps minikube docker || exit 1

  local profile=${MINIKUBE_PROFILE:-minikube}
  if ! minikube -p "$profile" ip >/dev/null 2>&1; then
    log_err "minikube profile '$profile' is not running; start it or run '$0 dev-up' first."
    exit 1
  fi

  ensure_irods_tls

  local -a targets=()
  if [ "${#services[@]}" -gt 0 ]; then
    local s
    for s in "${services[@]}"; do
      # Normalize legacy compose service names to canonical image names.
      case "$s" in
        dh-faker)                 s=faker ;;
        mdr-home)                 s=dh-mdr-home ;;
        ires-hnas-um|ires-hnas-azm) s=ires-hnas ;;
      esac
      targets+=("$s")
    done
  elif [ "$deploy_profile" = minimal ]; then
    targets=(mdr elastic keycloak epicpid sram-sync icat ires-hnas garage-init)
  else
    targets=(mdr elastic keycloak epicpid sram-sync icat ires-hnas garage-init
             faker davrods davrods-upload help-center-backend help-center
             dh-home dh-mdr-home admin-tools-backend admin-tools)
  fi

  local reg tag
  reg=$(awk -F= '/^ENV_REGISTRY_HOST=/{print $2}' "$REPO_ROOT/.env" 2>/dev/null | tail -n1 | tr -d '"\r')
  tag=$(awk -F= '/^ENV_TAG=/{print $2}' "$REPO_ROOT/.env" 2>/dev/null | tail -n1 | tr -d '"\r')
  reg=${ENV_REGISTRY_HOST:-${reg:-registry.prod.dh.unimaas.nl}}
  tag=${ENV_TAG:-${tag:-latest}}

  log_section "building dev images (profile: $deploy_profile)"
  (
    local ssl_env=${RIT_ENV:-local}
    eval "$(minikube -p "$profile" docker-env)"
    local svc
    for svc in "${targets[@]}"; do
      build_service_image "$svc" "$reg" "$tag" "$ssl_env"
    done
    bake_k8s_sources "$reg" "$tag" "${targets[@]}"
  )
}

# RIT_ENV is the source of truth for the overlay to apply:
#   RIT_ENV=dev    -> k8s/overlays/dev    (*.dev.dh.unimaas.nl, shared dev server)
#   RIT_ENV=local  -> k8s/overlays/local  (*.local.dh.unimaas.nl, own minikube)
#   unset/empty    -> local (fallback)
# Any other value is not a dev-up overlay - warn and fall back to local.
resolve_overlay() {
  case "${RIT_ENV:-}" in
    dev|local) printf '%s\n' "$RIT_ENV" ;;
    "")        printf 'local\n' ;;
    *)         log_warn "RIT_ENV='$RIT_ENV' is not a dev-up overlay (dev|local) - falling back to 'local'"
               printf 'local\n' ;;
  esac
}

# Stages a copy of the overlay selected by RIT_ENV (default 'local';
# generator file references stay valid via repo symlinks).
# inject_atlassian_secrets replaces the ATLASSIAN_API_*
# values in the staged secret env files with the real ones from
# irods.secrets.cfg (local, gitignored via *.secrets.cfg); the committed
# files keep their placeholders, so real credentials never land in git.
# build_dev_overlay prints the kustomize build on stdout and sets
# dev_overlay_injected=1 (in the caller's shell) if anything was replaced.
stage_dev_overlay() {
  # Sets STAGE_DIR in the caller's shell. No cleanup trap here: a RETURN
  # trap fires at the return of *every* function it is active in, which
  # would delete the stage before build_dev_overlay is done with it.
  local t overlay
  overlay=$(resolve_overlay)
  STAGE_DIR=$(mktemp -d "${TMPDIR:-/tmp}/dhdev-overlay.XXXXXX")
  mkdir -p "$STAGE_DIR/k8s/overlays"
  cp -a "$REPO_ROOT/k8s/overlays/$overlay" "$STAGE_DIR/k8s/overlays/$overlay"
  # The dev kustomization resolves ../../base to $STAGE_DIR/k8s/base, and
  # base/ generator files resolve ../../ (resp. ../../../ from the overlay)
  # to the repo root - symlink the trees they read.
  ln -s "$REPO_ROOT/k8s/base" "$STAGE_DIR/k8s/base"
  for t in externals irods keycloak; do
    ln -s "$REPO_ROOT/$t" "$STAGE_DIR/$t"
  done
}

# Runs in the caller's shell so the dev_overlay_injected flag survives.
inject_atlassian_secrets() {
  local overlay_dir="$1"
  local src k v file
  dev_overlay_injected=0
  src=$REPO_ROOT/irods.secrets.cfg
  if [ ! -f "$src" ]; then
    log_warn "irods.secrets.cfg not found at the repo root - building with the committed placeholder secrets."
    return 0
  fi
  for k in ATLASSIAN_API_USERNAME ATLASSIAN_API_KEY; do
    v=$(grep -E "^${k}=" "$src" | head -1 | cut -d= -f2- | tr -d '\r')
    if [ -z "$v" ]; then
      log_warn "$k missing from irods.secrets.cfg - keeping committed placeholder."
      continue
    fi
    for file in "$overlay_dir"/secrets/*.env; do
      grep -qE "^${k}=" "$file" || continue
      awk -v k="$k" -v v="$v" 'index($0, k "=") == 1 { print k "=" v; next } { print }' \
        "$file" > "$file.tmp" && mv "$file.tmp" "$file"
      log_info "injected real $k into $(basename "$file")" >&2
      dev_overlay_injected=1
    done
  done
}

# Writes the kustomize build of the staged overlay to $1 (a file the caller
# passes in). Runs in the main shell so the dev_overlay_injected flag
# survives for the caller. Also keeps the staged (injected)
# irods-secrets-cfg env file in IRODS_CFG_STAGE_FILE so the caller can
# compare it against the dh-irods-secrets-cfg secret in the cluster: env is
# snapshotted into pods at start, so a changed secret means the running
# icat/ires-hnas need a roll.
build_dev_overlay() {
  local out_file="$1" rc=0 overlay
  overlay=$(resolve_overlay)
  stage_dev_overlay
  inject_atlassian_secrets "$STAGE_DIR/k8s/overlays/$overlay"
  kubectl kustomize "$STAGE_DIR/k8s/overlays/$overlay" --load-restrictor LoadRestrictionsNone > "$out_file" || rc=$?
  IRODS_CFG_STAGE_FILE=
  if [ -f "$STAGE_DIR/k8s/overlays/$overlay/secrets/irods-secrets-cfg.env" ]; then
    IRODS_CFG_STAGE_FILE=$(mktemp "${TMPDIR:-/tmp}/dhdev-irods-cfg.XXXXXX")
    cp "$STAGE_DIR/k8s/overlays/$overlay/secrets/irods-secrets-cfg.env" "$IRODS_CFG_STAGE_FILE"
  fi
  rm -rf "$STAGE_DIR"
  STAGE_DIR=
  return "$rc"
}

# Roll the iRODS statefulsets (icat, ires-hnas-um, ires-hnas-azm) after the
# one-time bootstrap is done. A mid-bootstrap restart is unsafe: the icat
# init container re-evaluates the vault state against a half-populated DB,
# which risks a broken re-bootstrap. Readiness is /dh_is_ready.sh, which only
# passes once the dev mockup is complete, so waiting for Ready pods is
# exactly "bootstrap finished". Rolls in dependency order (icat first; the
# iRES bootstrap waits on iCAT). $1 = reason (for the log). Returns 1 (and
# prints the manual commands) if the bootstrap is not Ready within
# $DHDEV_IRODS_BOOTSTRAP_TIMEOUT (default 2700s).
roll_irods_after_bootstrap() {
  local reason="$1" s manual=''
  local -a sts=()
  for s in icat ires-hnas-um ires-hnas-azm; do
    kubectl -n irods get statefulset "$s" >/dev/null 2>&1 && sts+=("$s")
  done
  if [ "${#sts[@]}" -eq 0 ]; then
    log_info "no iRODS statefulsets in the cluster - nothing to roll"
    return 0
  fi
  local timeout=${DHDEV_IRODS_BOOTSTRAP_TIMEOUT:-2700}
  local deadline now tick=0 ready
  deadline=$(( $(date +%s) + timeout ))
  log_step "waiting for the iRODS bootstrap to finish before rolling icat/ires-hnas ($reason; timeout: $(( timeout / 60 )) min)"
  while :; do
    ready=0
    for s in "${sts[@]}"; do
      if [ "$(kubectl -n irods get pod "$s-0" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = "True" ]; then
        ready=$(( ready + 1 ))
      fi
    done
    [ "$ready" -eq "${#sts[@]}" ] && break
    now=$(date +%s)
    if [ "$now" -ge "$deadline" ]; then
      log_err "timed out after $(( timeout / 60 )) min waiting for the iRODS bootstrap ($ready/${#sts[@]} ready)."
      printf '  %sWatch the bootstrap:%s kubectl -n irods logs icat-0 --all-containers\n' "$C_CYAN" "$C_RESET" >&2
      for s in "${sts[@]}"; do manual="$manual statefulset/$s"; done
      printf '  %sThen roll manually:%s\n' "$C_CYAN" "$C_RESET" >&2
      printf '    %skubectl -n irods rollout restart%s%s\n' "$C_CYAN" "$manual" "$C_RESET" >&2
      return 1
    fi
    if [ $(( tick % 4 )) -eq 0 ]; then
      log_info "still waiting for the iRODS bootstrap: $ready/${#sts[@]} ready (~$(( (deadline - now) / 60 )) min left)"
    fi
    tick=$(( tick + 1 ))
    sleep 15
  done
  log_ok "iRODS bootstrap finished - rolling icat/ires-hnas ($reason)"
  for s in "${sts[@]}"; do
    kubectl -n irods rollout restart "statefulset/$s" || return 1
    kubectl -n irods rollout status "statefulset/$s" --timeout=20m || {
      log_err "rollout of statefulset/$s did not finish in 20 min - check: kubectl -n irods logs $s-0 --all-containers"
      return 1
    }
  done
  log_ok "icat/ires-hnas rolled"
}

# Roll non-iRODS workloads that serve or trust the iRODS dev TLS CA when
# icat-tls rotates:
#   servers: garage1-s3-tls / garage2-s3-tls (nginx caches certs in memory)
#   clients: CA-baked client deployments (pick up rebuilt images with the new
#            k8s_irods_ca.crt after icat is serving the new cert).
roll_irods_tls_workloads() {
  local phase="$1"
  local -a targets=()
  case "$phase" in
    servers)
      targets=(
        "irods deploy/garage1-s3-tls"
        "irods deploy/garage2-s3-tls"
      )
      ;;
    clients)
      targets=(
        "irods deploy/sram-sync"
        "external deploy/mdr"
        "external deploy/davrods"
        "external deploy/davrods-upload"
        "internal deploy/admin-tools-backend"
      )
      ;;
  esac
  local entry ns wl
  for entry in "${targets[@]}"; do
    read -r ns wl <<< "$entry"
    if kubectl -n "$ns" get "$wl" >/dev/null 2>&1; then
      kubectl -n "$ns" rollout restart "$wl"
      if [ "$phase" = servers ]; then
        kubectl -n "$ns" rollout status "$wl" --timeout=2m || return 1
      fi
    fi
  done
}

cmd_dev_up() {
  local deploy_profile=full
  local do_build=1
  local -a args=("$@")
  local i=0
  while [ "$i" -lt "${#args[@]}" ]; do
    case "${args[$i]}" in
      --profile) deploy_profile=${args[$((i+1))]:-}; i=$((i+2)) ;;
      --no-build) do_build=0; i=$((i+1)) ;;
      *) log_err "unknown option: ${args[$i]}"; exit 1 ;;
    esac
  done
  case "$deploy_profile" in
    full|minimal) ;;
    *) log_err "unknown profile: '$deploy_profile' (use: full|minimal)"; exit 1 ;;
  esac

  local overlay
  overlay=$(resolve_overlay)
  log_info "RIT_ENV='${RIT_ENV:-<unset>}' -> overlay '$overlay'"

  ensure_deps minikube kubectl docker git || exit 1

  log_section "externals"
  if ! cmd_externals; then
    echo >&2
    log_err "externals incomplete - fix the above (SURF credentials!) and re-run."
    exit 1
  fi

  log_section "minikube"
  check_minikube_size
  local expected_context=${MINIKUBE_PROFILE:-minikube}
  local current_context
  current_context=$(kubectl config current-context 2>/dev/null || true)
  if [ -n "$current_context" ] && [ "$current_context" != "$expected_context" ]; then
    log_err "kubectl context is '$current_context', expected '$expected_context'; refusing before starting or modifying a cluster."
    exit 1
  fi
  if minikube ip >/dev/null 2>&1; then
    log_ok "already running"
  else
    # Guarantee the 'minikube' docker network is on 192.168.49.0/24 BEFORE
    # start: minikube reuses an existing 'minikube' network. If that network
    # was created by docker's pool allocator on a different subnet (e.g.
    # 192.168.58.0/24, when the .49 subnet was transiently unavailable), the
    # node gets an IP outside the corporate no_proxy lists and the kubelet's
    # apiserver traffic dies in the proxy (it answers '403 Forbidden').
    # Only touch the network of OUR profile; leave 'minikube-<other>' alone.
    local minikube_net_subnet
    minikube_net_subnet=$(docker network inspect minikube \
      --format '{{(index .IPAM.Config 0).Subnet}}' 2>/dev/null || true)
    case "$minikube_net_subnet" in
      192.168.49.0/24) : ;;
      "") docker network create --subnet 192.168.49.0/24 minikube >/dev/null 2>&1 \
          || log_warn "could not pre-create docker network minikube@192.168.49.0/24" ;;
      *)  log_info "docker network 'minikube' is on $minikube_net_subnet (want 192.168.49.0/24) - recreating it"
          docker network rm minikube >/dev/null 2>&1 \
            || log_warn "network 'minikube' is in use - start may land on the wrong subnet"
          docker network create --subnet 192.168.49.0/24 minikube >/dev/null 2>&1 \
            || log_err "could not create docker network minikube@192.168.49.0/24 (subnet in use by another network? - check: docker network ls)"
          ;;
    esac
    # Corporate proxy (UM) - dev overlay only: the shared dev server sits
    # behind the corporate proxy and direct egress hangs. The node container
    # inherits the docker daemon's proxy env, whose NO_PROXY lacks the
    # cluster-local ranges - so the kubelet routes its apiserver traffic
    # (192.168.49.2:6443) through the proxy, never registers the node, and
    # kubeadm init dies with 'nodes "minikube" not found' (GUEST_START).
    # --docker-env sets the node container env explicitly:
    # 192.168.49.0/24 = node/LB range, 10.96.0.0/12 = service CIDR,
    # 10.244.0.0/16 = pod CIDR, plus the corporate bypass domains. NOTE:
    # --docker-env only applies at node creation - if these values change,
    # run `minikube delete` first. The local overlay (developer machines
    # with direct internet access) starts WITHOUT proxy env - the corporate
    # proxy is unreachable outside the corporate network and would break
    # egress (image pulls etc.) there.
    if [ "$overlay" = dev ]; then
      minikube start --cpus 4 --memory 8192 --disk-size 80g --driver=docker \
        --docker-env http_proxy="http://proxy.unimaas.nl:3128/" \
        --docker-env https_proxy="http://proxy.unimaas.nl:3128/" \
        --docker-env no_proxy="localhost,127.0.0.1,192.168.49.0/24,10.96.0.0/12,10.244.0.0/16,.dh.local,.unimaas.nl,.datahubmaastricht.nl,epic-pid.storage.surfsara.nl"
    else
      minikube start --cpus 4 --memory 8192 --disk-size 80g --driver=docker
    fi
  fi

  # Hard fail if the node ended up on a different subnet - the metallb pool,
  # /etc/hosts LB IP and the no_proxy lists all assume 192.168.49.x.
  local node_ip
  node_ip=$(minikube ip 2>/dev/null || true)
  case "$node_ip" in
    192.168.49.*) ;;
    *) log_err "minikube node IP is '$node_ip' (expected 192.168.49.x)."
       printf "    The 'minikube' docker network is likely on another subnet. Fix:\n" >&2
       printf '      %sminikube delete && docker network rm minikube%s\n' "$C_CYAN" "$C_RESET" >&2
       printf '      %sdocker network create --subnet 192.168.49.0/24 minikube && k8s/bin/dhdev.sh dev-up%s\n' "$C_CYAN" "$C_RESET" >&2
       exit 1 ;;
  esac

  current_context=$(kubectl config current-context 2>/dev/null || true)
  if [ "$current_context" != "$expected_context" ]; then
    log_err "kubectl context is '$current_context', expected '$expected_context'; refusing to apply dev resources."
    exit 1
  fi

  ensure_irods_tls

  log_section "minikube storage provisioner"
  minikube addons enable storage-provisioner
  minikube addons enable default-storageclass
  if ! kubectl get storageclass standard >/dev/null 2>&1; then
    log_err "Minikube storage-provisioner addon did not provide StorageClass 'standard'."
    kubectl get storageclass >&2 || true
    exit 1
  fi

  if [ "$do_build" = 1 ]; then
    cmd_pull_external
  fi

  log_section "traefik (Gateway API)"
  RIT_ENV="$overlay" "$SCRIPT_DIR/minikube-traefik.sh"

  log_section "gateway-nginx (host LAN gateway)"
  if [ "$overlay" = dev ]; then
    deploy_gateway_nginx "$overlay" || exit 1
  else
    log_info "skipped - dev overlay only (LAN clients); 'local' resolves via /etc/hosts to the metallb LB IP"
  fi

  if [ "$do_build" = 1 ]; then
    cmd_build --profile "$deploy_profile"
  fi

  log_section "applying dev overlay (profile: $deploy_profile)"
  local build_manifest build
  build_manifest=$(mktemp "${TMPDIR:-/tmp}/dhdev-manifest.XXXXXX")
  trap 'rm -f "${tmp_env:-}" "${build_manifest:-}" "${IRODS_CFG_STAGE_FILE:-}"' RETURN
  build_dev_overlay "$build_manifest"
  build=$(<"$build_manifest")
  rm -f "$build_manifest"

  # The dh-irods-secrets-cfg secret also feeds icat/ires-hnas (env is
  # snapshotted into pods at start). Compare the in-cluster copy against the
  # staged (injected) one before applying, to decide whether the iRODS
  # statefulsets need a roll after the apply. The secret carries the raw
  # irods.secrets.cfg file, whose content determines every env key.
  local irods_cfg_desired_b64="" irods_cfg_current_b64="" irods_first_boot=0
  if [ -n "${IRODS_CFG_STAGE_FILE:-}" ]; then
    irods_cfg_desired_b64=$(base64 < "$IRODS_CFG_STAGE_FILE" | tr -d '\n')
    irods_cfg_current_b64=$(kubectl -n irods get secret dh-irods-secrets-cfg \
      -o go-template='{{index .data "irods.secrets.cfg"}}' 2>/dev/null || true)
  fi
  [ -z "$irods_cfg_current_b64" ] && irods_first_boot=1

  if [ "$irods_first_boot" = 1 ] && [ "${dev_overlay_injected:-0}" != 1 ]; then
    log_err "irods.secrets.cfg is missing or has empty ATLASSIAN_API_* - refusing to start iRODS with the committed placeholder secrets."
    printf '  On a first boot the placeholder would ride with the icat/ires-hnas pods through the ~30-minute\n' >&2
    printf '  bootstrap, and only a manual rollout afterwards could replace it. Fix the cfg and re-run:\n\n' >&2
    printf '    %sk8s/bin/dhdev.sh dev-up%s %s(irods.secrets.cfg at the repo root - k8s/README.md, "What you need")%s\n' "$C_CYAN" "$C_RESET" "$C_DIM" "$C_RESET" >&2
    exit 1
  fi

  # Also compare the iRODS dev CA against the in-cluster icat-tls secret before
  # applying. In a fresh workspace (e.g. Jenkins) irods/k8s-ssl-certs/ is
  # gitignored, so ensure_irods_tls generates a new CA; without rolling icat,
  # ires-hnas, garage TLS proxies, and CA-baked clients, pods end up split
  # across two CAs and TLS handshakes fail with self-signed cert errors.
  local irods_ca_desired_b64="" irods_ca_current_b64="" irods_tls_rotated=0
  if [ -f "$REPO_ROOT/irods/k8s-ssl-certs/ca.pem" ]; then
    irods_ca_desired_b64=$(base64 < "$REPO_ROOT/irods/k8s-ssl-certs/ca.pem" | tr -d '\n')
    irods_ca_current_b64=$(kubectl -n irods get secret icat-tls \
      -o go-template='{{index .data "test_only_dev_irods_dh_ca_cert.pem"}}' 2>/dev/null || true)
    if [ -n "$irods_ca_current_b64" ] && [ "$irods_ca_current_b64" != "<no value>" ] \
       && [ "$irods_ca_current_b64" != "$irods_ca_desired_b64" ]; then
      irods_tls_rotated=1
    fi
  fi

  if [ "$deploy_profile" = minimal ]; then
    # workloads (and their Services) that only the 'full' profile needs
    # carry the label datahub.dh/profile=full
    printf '%s\n' "$build" | kubectl apply -f - -l 'datahub.dh/profile!=full'
    log_info "skipped (full-only workloads):"
    printf '%s\n' "$build" \
      | kubectl apply --dry-run=client -f - -l 'datahub.dh/profile=full' -o name 2>/dev/null \
      | grep -v '^service/' | sed "s/^/      ${C_DIM}/;s/\$/${C_RESET}/"
  else
    printf '%s\n' "$build" | kubectl apply -f -
  fi

  if [ "${dev_overlay_injected:-0}" = 1 ]; then
    # env is snapshotted into pods at start - roll the consumers so the
    # injected secrets take effect. When the iRODS CA also rotated, mdr and
    # admin-tools-backend are rolled once below after icat comes up with the
    # new cert.
    log_section "rolling workloads with injected secrets"
    local -a roll_targets=("public deploy/help-center-backend")
    if [ "$irods_tls_rotated" = 0 ]; then
      roll_targets+=(
        "internal deploy/admin-tools-backend"
        "external deploy/mdr"
      )
    fi
    local entry ns wl
    for entry in "${roll_targets[@]}"; do
      read -r ns wl <<< "$entry"
      if kubectl -n "$ns" get "$wl" >/dev/null 2>&1; then
        kubectl -n "$ns" rollout restart "$wl"
      fi
    done
  fi

  if [ "$irods_tls_rotated" = 1 ]; then
    log_section "rolling garage S3 TLS proxies (iRODS CA rotated)"
    roll_irods_tls_workloads servers
  fi

  # icat/ires-hnas take the same secret and TLS certs but cannot be rolled mid-bootstrap.
  local irods_cfg_changed=0 irods_roll_reason=""
  if [ -n "$irods_cfg_current_b64" ] && [ "$irods_cfg_current_b64" != "$irods_cfg_desired_b64" ]; then
    irods_cfg_changed=1
  fi
  if [ "$irods_cfg_changed" = 1 ] && [ "$irods_tls_rotated" = 1 ]; then
    irods_roll_reason="the iRODS secret and TLS CA changed"
  elif [ "$irods_tls_rotated" = 1 ]; then
    irods_roll_reason="the iRODS TLS CA rotated"
  elif [ "$irods_cfg_changed" = 1 ]; then
    irods_roll_reason="the iRODS secret changed"
  fi

  if [ -n "$irods_roll_reason" ]; then
    roll_irods_after_bootstrap "$irods_roll_reason" || exit 1
  elif [ "$irods_first_boot" = 1 ]; then
    log_ok "first boot - icat/ires-hnas start with the injected secret and current TLS certs, no iRODS roll needed"
  else
    log_ok "irods-secrets-cfg and icat-tls unchanged - icat/ires-hnas already current, no iRODS roll needed"
  fi

  if [ "$irods_tls_rotated" = 1 ]; then
    if [ "$do_build" = 0 ]; then
      log_warn "iRODS CA rotated with --no-build: client images still carry the old baked CA; run '$0 build' so clients trust the new CA."
    fi
    log_section "rolling CA-baked client workloads (iRODS CA rotated)"
    roll_irods_tls_workloads clients
  fi

  log_section "waiting for PVCs to bind (standard)"
  for _ in $(seq 1 30); do
    pending=$(kubectl get pvc -A --no-headers 2>/dev/null | grep -c Pending || true)
    [ "$pending" = 0 ] && break
    sleep 2
  done
  if [ "$pending" = 0 ]; then
    log_ok "all PVCs bound"
  else
    log_warn "some PVCs still Pending"
  fi

  if getent hosts "mdr.${overlay}.dh.unimaas.nl" >/dev/null 2>&1; then
    log_ok "/etc/hosts OK"
  else
    log_warn "mdr.${overlay}.dh.unimaas.nl does not resolve yet - add the /etc/hosts block printed by the traefik step above first."
  fi

  printf '\n%s%s✓ dev overlay applied%s %s(first deployment includes the ~30-minute iRODS bootstrap)%s\n\n' \
    "$C_BOLD" "$C_GREEN" "$C_RESET" "$C_DIM" "$C_RESET"
  printf '  %sWatch progress:%s\n' "$C_BOLD" "$C_RESET"
  printf '    %skubectl get pods -A -w%s\n' "$C_CYAN" "$C_RESET"
  printf '    %skubectl -n irods logs icat-0 --all-containers%s %s(when it is up)%s\n\n' "$C_CYAN" "$C_RESET" "$C_DIM" "$C_RESET"
  printf '  %sThen verify:%s\n' "$C_BOLD" "$C_RESET"
  printf '    %scurl -s http://mdr.%s.dh.unimaas.nl/ | head%s\n' "$C_CYAN" "$overlay" "$C_RESET"
  printf '    %skubectl -n irods exec icat-0 -- iadmin whoami%s\n' "$C_CYAN" "$C_RESET"
}

case "${1:-help}" in
  externals)
    shift
    if [ "$#" -gt 0 ]; then
      cmd_externals_git "$@"
    else
      log_section "externals"
      cmd_externals
    fi
    ;;
  pull-external) cmd_pull_external ;;
  build)         shift; cmd_build "$@" ;;
  dev-up)        shift; cmd_dev_up "$@" ;;
  help|-h|--help)
    sed -n '2,/^# Usage:/p' "$0" | sed 's/^# \{0,1\}//'
    ;;
  *) log_err "unknown command: $1 (try: externals, pull-external, build, dev-up, help)"; exit 1 ;;
esac
