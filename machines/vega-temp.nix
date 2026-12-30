# vega-temp: rented dedicated server standing in for vega (single-node k3s)
# while vega's hardware is under warranty. Delete this host once vega is back.
#
# This one is on the public internet, not the home LAN: only SSH (key-only) and
# mosh are open. The k3s API (6443) stays closed; reach it through the Tailscale
# operator's API proxy, or `ssh -L 6443:127.0.0.1:6443`.
{ pkgs, lib, githubKeys, ... }:

{
  imports = [
    ../modules/server/k3s.nix
  ];

  networking.hostName = "vega-temp";

  # The repo is public, so the password hash (for sudo) is a file on the host,
  # put there at install with nixos-anywhere's --extra-files. Without it, there
  # is no way to become root.
  users.users.mattias = {
    openssh.authorizedKeys.keyFiles = [ githubKeys ];
    hashedPasswordFile = "/etc/secrets/mattias-password-hash";
  };
  services.openssh.settings = {
    PasswordAuthentication = false;
    KbdInteractiveAuthentication = false;
  };

  boot.kernelPackages = pkgs.linuxPackages;

  # Legacy BIOS: GRUB instead of the systemd-boot that
  # users/default/nixos-server.nix enables.
  boot.loader.systemd-boot.enable = lib.mkForce false;
  boot.loader.efi.canTouchEfiVariables = lib.mkForce false;
  boot.loader.grub = {
    enable = true;
    configurationLimit = 10; # /boot is 1 GB
  };

  # The provider assigns the public address over DHCP. networkd only manages the
  # physical ports (en*), so it leaves k3s' cni0/flannel/veth interfaces alone.
  # The address is also `nodeIP` in k8s-config's clusters/vega cluster-values.
  networking.networkmanager.enable = lib.mkForce false;
  networking.useNetworkd = true;
  networking.useDHCP = false;
  systemd.network.networks."10-wan" = {
    matchConfig.Name = "en*";
    networkConfig = {
      DHCP = "ipv4";
      IPv6AcceptRA = true;
    };
  };
  # The second port has no cable; don't let it hold up boot.
  systemd.network.wait-online.anyInterface = true;

  # Docker's iptables FORWARD DROP breaks k3s pod networking (k3s ships its
  # own containerd).
  virtualisation.docker.enable = lib.mkForce false;

  environment.systemPackages = [
    pkgs.kubectl
    pkgs.fluxcd
    pkgs._1password-cli
  ];

  system.stateVersion = lib.mkForce "27.05";
}
