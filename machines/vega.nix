# vega: GMKtec M6 Ultra running single-node k3s (k8s-config's vega flavour).
{ config, pkgs, lib, githubKeys, ... }:

{
  # No host-level Tailscale: the LAN is already on the tailnet through pi1's
  # subnet route (ssh to vega's LAN address, or `ssh -J polaris`), and the
  # cluster's tailnet presence comes from the Tailscale operator in k3s.
  imports = [
    ../modules/server/k3s.nix
    # Read-only SSH login for the Paseo investigation agent (journal access,
    # e.g. `journalctl -u k3s`; no sudo, no forwarding, no network). The k3s admin
    # kubeconfig and /etc/op/token stay root-only.
    ../modules/server/paseo-agent-login.nix
  ];

  networking.hostName = "vega";

  # SSH: key-only, with the keys from github.com/mattiasgees.keys (the
  # `github-keys` flake input), as on polaris.
  users.users.mattias.openssh.authorizedKeys.keyFiles = [ githubKeys ];
  services.openssh.settings.PasswordAuthentication = false;

  boot.kernelPackages = pkgs.linuxPackages;
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;

  # Static networking, as on polaris. 192.168.1.85 is also `nodeIP` in
  # k8s-config's clusters/vega cluster-values (Prometheus scrapes the k3s
  # control plane there), so change both together. Keep it out of the router's
  # DHCP pool. NetworkManager (enabled by users/default/nixos-server.nix) is
  # forced off: it would fight this config and k3s/flannel over the CNI
  # interfaces.
  networking.networkmanager.enable = lib.mkForce false;
  networking.useDHCP = false;
  networking.interfaces.eno1.ipv4.addresses = [
    { address = "192.168.1.85"; prefixLength = 24; }
  ];
  networking.defaultGateway = "192.168.1.1";
  # The two Pi-holes: the Pi (primary) first, then polaris's (its HA
  # secondary, modules/services/pihole). No public fallback: with both down,
  # vega has no DNS (image pulls fail) until one is back.
  networking.nameservers = [ "192.168.1.86" "192.168.1.50" ];

  # k3s API server on the LAN only, so kubectl works from the home network (and
  # from the tailnet via pi1's subnet route) with the k3s admin kubeconfig.
  # Anonymous requests get 401. The Tailscale operator's API proxy (vega-k8s)
  # is the identity-based alternative.
  networking.firewall.interfaces.eno1.allowedTCPPorts = [ 6443 ];

  # Docker's iptables FORWARD DROP breaks k3s pod networking (k3s ships its
  # own containerd).
  virtualisation.docker.enable = lib.mkForce false;

  environment.systemPackages = [
    pkgs.kubectl
    pkgs.fluxcd
    pkgs._1password-cli
  ];

  # users/default/nixos-server.nix sets 23.05; this host starts on the current
  # release.
  system.stateVersion = lib.mkForce "26.11";
}
