# vega: GMKtec M6 Ultra running single-node k3s (k8s-config's vega flavour).
# Replaces the Hetzner cluster.
{ config, pkgs, lib, ... }:

{
  imports = [
    ../modules/server/tailscale.nix
    ../modules/server/k3s.nix
  ];

  networking.hostName = "vega";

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
