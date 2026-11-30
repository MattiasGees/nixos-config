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

  # Seed the 1Password service-account token for External Secrets Operator
  # (installed later by Flux) as a Kubernetes Secret, from the hand-placed
  # /etc/op/token (same file op-secrets uses on polaris). A missing token, or
  # an API server not ready within 300 s, logs a warning and exits 0. A failed
  # `kubectl apply` fails the unit (visible in `make switch` and the journal)
  # without blocking boot. To retry manually: `systemctl start k3s-eso-bootstrap`.
  # The path unit re-runs it whenever the token file changes. The token only
  # travels via a 0600 temp file, never argv, logs or the Nix store.
  systemd.services.k3s-eso-bootstrap = {
    description = "Seed ESO 1Password token Secret into k3s";
    after = [ "k3s.service" ];
    requires = [ "k3s.service" ];
    wantedBy = [ "multi-user.target" ];
    path = [ pkgs.kubectl pkgs.coreutils ];
    environment.KUBECONFIG = "/etc/rancher/k3s/k3s.yaml";
    serviceConfig.Type = "oneshot";
    script = ''
      if [ ! -s /etc/op/token ]; then
        echo "k3s-eso-bootstrap: WARNING /etc/op/token missing; ESO cannot reach 1Password" >&2
        exit 0
      fi

      ready=0
      for _ in $(seq 60); do
        if kubectl get --raw=/readyz >/dev/null 2>&1; then
          ready=1
          break
        fi
        sleep 5
      done
      if [ "$ready" != 1 ]; then
        echo "k3s-eso-bootstrap: WARNING k3s API not ready after 300s; skipping" >&2
        exit 0
      fi

      tmp="$(mktemp)"
      trap 'rm -f "$tmp"' EXIT
      tr -d '\r\n' < /etc/op/token > "$tmp"

      kubectl create namespace external-secrets --dry-run=client -o yaml | kubectl apply -f -
      kubectl -n external-secrets create secret generic onepassword-token \
        --from-file=token="$tmp" --dry-run=client -o yaml | kubectl apply -f -
    '';
  };

  systemd.paths.k3s-eso-bootstrap = {
    wantedBy = [ "paths.target" ];
    pathConfig.PathChanged = "/etc/op/token";
  };

  # Pod/CNI traffic must not be filtered. 6443 (API server) is deliberately
  # NOT opened; reach it through the Tailscale operator's API proxy
  # (vega-k8s), or on the box itself.
  networking.firewall.trustedInterfaces = [ "cni0" "flannel.1" ];
  networking.firewall.checkReversePath = "loose";
}
