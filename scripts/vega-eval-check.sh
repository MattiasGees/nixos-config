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
    trusted = c.networking.firewall.trustedInterfaces;
    docker = c.virtualisation.docker.enable;
    nm = c.networking.networkmanager.enable;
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

[ "$(jq 'any(.tcpPorts[]; . == 6443)' <<<"$cfg")" = false ] || fail "firewall allows TCP 6443"
for i in cni0 flannel.1; do
  [ "$(jq --arg i "$i" 'any(.trusted[]; . == $i)' <<<"$cfg")" = true ] || fail "$i not in trustedInterfaces"
done
[ "$(q .docker)" = false ] || fail "virtualisation.docker.enable != false"
[ "$(q .nm)" = false ] || fail "networking.networkmanager.enable != false"

echo "vega eval checks passed"
