# Bazarr — subtitle automation for Sonarr/Radarr. Downloads sidecar .srt files
# next to each video; Plex's Local Media Assets agent picks them up (no Plex
# Pass needed). Config on the fast pool (SQLite DB worth keeping on the redundant
# NVMe mirror), library access via the shared `media` group. No openFirewall —
# localhost only, Caddy is the only ingress (port 6767).
{ lib, pkgs, ... }:
{
  services.bazarr = {
    enable = true;
    # The lapse patch makes the sync with LAPSE (lapse.nix) stricter. The others are
    # for the translation fallback, which subtitle-translation.nix turns on.
    # Details in the patches. The first is TEMPORARY: the assert fails evaluation
    # once nixpkgs ships those fixes; then drop it and the assert, but keep the
    # others. Runbook: docs/polaris/bazarr.md.
    package =
      assert lib.assertMsg (lib.versionOlder pkgs.bazarr.version "1.6.4")
        "Bazarr 1.6.4 has the fixes in bazarr-translation-fallback.patch: remove that patch, keep the others (docs/polaris/bazarr.md)";
      pkgs.bazarr.overrideAttrs (old: {
        patches = (old.patches or [ ]) ++ [
          ./bazarr-translation-fallback.patch
          ./bazarr-translation-reuse-source.patch
          ./bazarr-translation-sync.patch
          ./bazarr-translation-after-rejections.patch
          ./bazarr-lapse-english-reference.patch
          ./bazarr-upgrade-old-translations.patch
          ./bazarr-translation-line-breaks.patch
          ./bazarr-translation-capitals.patch
        ];
      });
    dataDir = "/srv/fast/appdata/bazarr";
    settings.general.port = 6767;
    # Lowest match score for series, in percent (Bazarr's default is 90). The
    # right episode scores 86 without a matching release; that mostly means other
    # timing, which LAPSE fixes (lapse.nix). Series, season and episode always
    # have to match.
    settings.general.minimum_score = 86;
  };

  # media = read /srv/media and write sidecar subtitles next to each video.
  # The upstream module creates dataDir itself (tmpfiles) and sets
  # RequiresMountsFor, so no ExecStartPre create step like sonarr.nix.
  users.users.bazarr.extraGroups = [ "media" ];

  # Subtitles group-writable (0664) so other media-group members can manage
  # them; same 0002 UMask as sonarr.nix (see there), mkForce for parity.
  systemd.services.bazarr.serviceConfig.UMask = lib.mkForce "0002";
}
