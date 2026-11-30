# vega: GMKtec M6 Ultra running single-node k3s (k8s-config's vega flavour).
# Replaces the Hetzner cluster.
{ config, pkgs, lib, githubKeys, ... }:

{
  # No host-level Tailscale: the LAN is already on the tailnet through pi1's
  # subnet route (ssh to vega's LAN address, or `ssh -J polaris`), and the
  # cluster's tailnet presence comes from the Tailscale operator in k3s.
  imports = [
    ../modules/server/k3s.nix
  ];

  networking.hostName = "vega";

  # SSH: key-only, with the keys from github.com/mattiasgees.keys (the
  # `github-keys` flake input), as on polaris.
  users.users.mattias.openssh.authorizedKeys.keyFiles = [ githubKeys ];
  services.openssh.settings.PasswordAuthentication = false;

  boot.kernelPackages = pkgs.linuxPackages;
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;

  # Plain DHCP; the address is pinned by a DHCP reservation on the router.
  # NetworkManager (enabled by users/default/nixos-server.nix) would fight
  # k3s/flannel over the CNI interfaces.
  networking.networkmanager.enable = lib.mkForce false;
  networking.useDHCP = true;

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
