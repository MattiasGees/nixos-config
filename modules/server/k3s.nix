# Single-node k3s server for vega.
#
# Flags:
#  --disable=traefik / --disable=servicelb: ingress and load balancing come
#     from k8s-config (Tailscale operator etc.), not k3s' bundled add-ons.
#  service-account-issuer: the OIDC issuer URL used for IRSA (pod identity
#     against AWS). Keep exactly ONE such flag: k3s collapses repeated keys,
#     so a second one would silently override the first.
#  bind-address / metrics-bind-address 0.0.0.0: control-plane components
#     default to 127.0.0.1, which kube-prometheus-stack cannot scrape.
{ config, pkgs, lib, ... }:

{
  services.k3s = {
    enable = true;
    role = "server";
    package = pkgs.k3s_1_36;
    extraFlags = [
      "--disable=traefik"
      "--disable=servicelb"
      "--kube-apiserver-arg=service-account-issuer=https://oidc-vega.s3.amazonaws.com"
      "--kube-controller-manager-arg=bind-address=0.0.0.0"
      "--kube-scheduler-arg=bind-address=0.0.0.0"
      "--kube-proxy-arg=metrics-bind-address=0.0.0.0"
    ];
  };

  # Pod/CNI traffic must not be filtered. 6443 (API server) is deliberately
  # NOT opened; reach it over Tailscale.
  networking.firewall.trustedInterfaces = [ "cni0" "flannel.1" ];
  networking.firewall.checkReversePath = "loose";
}
