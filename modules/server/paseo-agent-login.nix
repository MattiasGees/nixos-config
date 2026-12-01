# Read-only SSH login for the Paseo investigation agent (darwin/paseo-agent.nix
# on the MacBook). Imported by polaris and vega.
#
# systemd-journal lets it read logs; deliberately NOT in wheel/docker/libvirtd,
# and NOT in nix.settings.trusted-users. The private key is held by the agent
# user on the Mac; only the public key is declared here.
{ pkgs, lib, ... }:

let
  # Pinned, and the same as the Mac's paseo-agent. Unpinned it would get the
  # next free normal uid (1001 on vega), the uid Dex's container runs as, so
  # the agent could signal Dex. Containers on vega use 1000, 1001, 2000,
  # 65532 and 65534.
  uid = 2001;
in
{
  users.groups.paseo-agent.gid = uid;
  users.users.paseo-agent = {
    isNormalUser = true;
    inherit uid;
    home = "/home/paseo-agent";
    group = "paseo-agent";
    extraGroups = [ "systemd-journal" ];
    shell = pkgs.zsh;
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBdx8VAsOS3SjaTZgvKnfRdg6fyQ1AfUmcQsASzhqbyA paseo-agent@mattias-macbook"
    ];
  };

  # No network at all for the agent's own processes. Its job on these hosts is
  # local (journalctl, systemctl status, reading files); without this, a shell
  # on vega could reach the pod/service networks (e.g. unauthenticated admin
  # APIs on ClusterIPs, Alertmanager's silence API) and, on either host,
  # localhost-only services. Every session and the user manager of this uid
  # run under user-<uid>.slice, so IPAddressDeny=any there filters every IP
  # socket they create (loopback included; AF_UNIX, e.g. D-Bus, is unaffected).
  # A drop-in (user-<uid>.slice.d/overrides.conf), not a unit file: logind
  # creates the slice itself. The ssh connection keeps working: its TCP socket
  # was accepted by sshd and stays in sshd's cgroup, so only sockets the
  # agent's processes create are filtered. `paseo-agent-setup verify`'s ssh
  # checks are the live confirmation after a deploy.
  systemd.slices."user-${toString uid}" = {
    overrideStrategy = "asDropin";
    sliceConfig.IPAddressDeny = "any";
  };

  # Lock down what the agent's SSH session can do: DisableForwarding covers
  # TCP, agent, X11 and stream-local (unix socket) forwarding; no tunnels.
  # Must stay the last block in sshd_config (mkAfter).
  services.openssh.extraConfig = lib.mkAfter ''
    Match User paseo-agent
      DisableForwarding yes
      PermitTunnel no
  '';
}
