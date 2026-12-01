# Read-only SSH login for the Paseo investigation agent (darwin/paseo-agent.nix
# on the MacBook). Imported by polaris and vega.
#
# systemd-journal lets it read logs; deliberately NOT in wheel/docker/libvirtd,
# and NOT in nix.settings.trusted-users. The private key is held by the agent
# user on the Mac; only the public key is declared here.
{ pkgs, lib, ... }:

{
  users.users.paseo-agent = {
    isNormalUser = true;
    home = "/home/paseo-agent";
    group = "users";
    extraGroups = [ "systemd-journal" ];
    shell = pkgs.zsh;
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBdx8VAsOS3SjaTZgvKnfRdg6fyQ1AfUmcQsASzhqbyA paseo-agent@mattias-macbook"
    ];
  };

  # Lock down what the agent's SSH session can do: no forwarding or tunnels.
  services.openssh.extraConfig = lib.mkAfter ''
    Match User paseo-agent
      AllowTcpForwarding no
      AllowAgentForwarding no
      X11Forwarding no
      PermitTunnel no
  '';
}
