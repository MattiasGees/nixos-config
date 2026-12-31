# Bazarr — subtitle automation for Sonarr/Radarr. Downloads sidecar .srt files
# next to each video; Plex's Local Media Assets agent picks them up (no Plex
# Pass needed). Config on the fast pool (SQLite DB worth keeping on the redundant
# NVMe mirror), library access via the shared `media` group. No openFirewall —
# localhost only, Caddy is the only ingress (port 6767).
{ lib, pkgs, ... }:
{
  services.bazarr = {
    enable = true;
    # TEMPORARY: two fixes for the translation fallback, which
    # subtitle-translation.nix turns on (details in the patch). The assert
    # fails evaluation once nixpkgs ships them: then drop this and the patch.
    package =
      assert lib.assertMsg (lib.versionOlder pkgs.bazarr.version "1.6.4")
        "Bazarr translation fixes are in 1.6.4; remove bazarr-translation-fallback.patch";
      pkgs.bazarr.overrideAttrs (old: {
        patches = (old.patches or [ ]) ++ [ ./bazarr-translation-fallback.patch ];
      });
    dataDir = "/srv/fast/appdata/bazarr";
    settings.general.port = 6767;
  };

  # media = read /srv/media and write sidecar subtitles next to each video.
  # The upstream module creates dataDir itself (tmpfiles) and sets
  # RequiresMountsFor, so no ExecStartPre create step like sonarr.nix.
  users.users.bazarr.extraGroups = [ "media" ];

  # Subtitles group-writable (0664) so other media-group members can manage
  # them; same 0002 UMask as sonarr.nix (see there), mkForce for parity.
  systemd.services.bazarr.serviceConfig.UMask = lib.mkForce "0002";
}
