#!/usr/bin/env bash
# Evaluation checks for nixosConfigurations.vega (single-node k3s host).
# Asserts the config values the k3s setup depends on, without building.
set -euo pipefail
cd "$(dirname "$0")/.."

export NIX_CONFIG="experimental-features = nix-command flakes"

fail() { echo "FAIL: $*" >&2; exit 1; }

cfg=$(nix eval --impure --json '.#nixosConfigurations.vega.config' --apply '
  c: {
    hostName = c.networking.hostName;
    k3sEnable = c.services.k3s.enable;
    k3sRole = c.services.k3s.role;
    k3sVersion = c.services.k3s.package.version;
    extraFlags = c.services.k3s.extraFlags;
    tcpPorts = c.networking.firewall.allowedTCPPorts;
    eno1TcpPorts = c.networking.firewall.interfaces.eno1.allowedTCPPorts or [ ];
    trusted = c.networking.firewall.trustedInterfaces;
    docker = c.virtualisation.docker.enable;
    nm = c.networking.networkmanager.enable;
    tailscale = c.services.tailscale.enable;
    addr = map (a: a.address) c.networking.interfaces.eno1.ipv4.addresses;
    gateway = c.networking.defaultGateway.address;
  }') || fail "could not evaluate nixosConfigurations.vega"

q() { jq -r "$1" <<<"$cfg"; }

[ "$(q .hostName)" = vega ] || fail "networking.hostName != vega"
[ "$(q .k3sEnable)" = true ] || fail "services.k3s.enable != true"
[ "$(q .k3sRole)" = server ] || fail "services.k3s.role != server"
case "$(q .k3sVersion)" in 1.36.*) ;; *) fail "k3s version $(q .k3sVersion) is not 1.36.x" ;; esac

# extraFlags may be a list or a string; normalise to one flag per line.
flags=$(jq -r 'if (.extraFlags|type)=="array" then .extraFlags[] else .extraFlags end' <<<"$cfg" | tr ' ' '\n' | sed '/^$/d')
for f in \
  --disable=traefik \
  --disable=servicelb \
  --kube-apiserver-arg=service-account-issuer=https://oidc-vega.s3.amazonaws.com \
  --kube-controller-manager-arg=bind-address=0.0.0.0 \
  --kube-scheduler-arg=bind-address=0.0.0.0 \
  --kube-proxy-arg=metrics-bind-address=0.0.0.0; do
  grep -qxF -- "$f" <<<"$flags" || fail "k3s extraFlags missing $f"
done
# k3s collapses repeated keys, so a second issuer flag would override the first.
n=$(grep -c -- '^--kube-apiserver-arg=service-account-issuer=' <<<"$flags" || true)
[ "$n" = 1 ] || fail "expected exactly one service-account-issuer flag, found $n"

[ "$(jq 'any(.tcpPorts[]; . == 6443)' <<<"$cfg")" = false ] || fail "firewall allows TCP 6443 on every interface (only eno1 should)"
[ "$(jq 'any(.eno1TcpPorts[]; . == 6443)' <<<"$cfg")" = true ] || fail "firewall doesn't allow TCP 6443 on eno1"
for i in cni0 flannel.1; do
  [ "$(jq --arg i "$i" 'any(.trusted[]; . == $i)' <<<"$cfg")" = true ] || fail "$i not in trustedInterfaces"
done
[ "$(q .docker)" = false ] || fail "virtualisation.docker.enable != false"
[ "$(q .nm)" = false ] || fail "networking.networkmanager.enable != false"
[ "$(q '.addr | join(",")')" = 192.168.1.85 ] || fail "eno1 address is not 192.168.1.85"
[ "$(q .gateway)" = 192.168.1.1 ] || fail "default gateway is not 192.168.1.1"
[ "$(q .tailscale)" = false ] || fail "services.tailscale.enable != false (no host-level Tailscale on vega)"

# ESO token bootstrap: service + path unit.
eso=$(nix eval --impure --json '.#nixosConfigurations.vega.config' --apply '
  c: let s = c.systemd.services.k3s-eso-bootstrap; in {
    after = s.after;
    requires = s.requires;
    type = s.serviceConfig.Type;
    wantedBy = s.wantedBy;
    pathChanged = c.systemd.paths.k3s-eso-bootstrap.pathConfig.PathChanged;
  }') || fail "systemd.services.k3s-eso-bootstrap missing"
for k in after requires; do
  [ "$(jq --arg k "$k" '.[$k] | any(.[]; . == "k3s.service")' <<<"$eso")" = true ] || fail "k3s-eso-bootstrap $k lacks k3s.service"
done
[ "$(jq -r .type <<<"$eso")" = oneshot ] || fail "k3s-eso-bootstrap Type != oneshot"
[ "$(jq 'any(.wantedBy[]; . == "multi-user.target")' <<<"$eso")" = true ] || fail "k3s-eso-bootstrap not wantedBy multi-user.target"
[ "$(jq -r .pathChanged <<<"$eso")" = /etc/op/token ] || fail "k3s-eso-bootstrap PathChanged != /etc/op/token"

nix eval --impure --raw '.#nixosConfigurations.vega.config.systemd.services.k3s-eso-bootstrap.script' >"${TMPDIR:-/tmp}/k3s-eso-bootstrap.sh" \
  || fail "could not eval k3s-eso-bootstrap script"
if command -v shellcheck >/dev/null; then sc=(shellcheck); else sc=(nix run nixpkgs#shellcheck --); fi
"${sc[@]}" -s bash "${TMPDIR:-/tmp}/k3s-eso-bootstrap.sh" || fail "shellcheck on k3s-eso-bootstrap script"

echo "vega eval checks passed"
