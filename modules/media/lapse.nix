# LAPSE — moves subtitles onto the speech in the video. Bazarr sends it every
# subtitle it downloads and gets the synced one back. Unlike Bazarr's built-in
# ffsubsync it can split a file, which subtitles made for a TV broadcast with ad
# breaks need. Setup follows upstream's docs/bazarr.md.
#
# Not in nixpkgs, so it runs as a Docker container; Renovate bumps the tag.
{ config, lib, ... }:
let
  port = 8082;
  uid = 3001;
in
{
  # mkDefault so this coexists with pihole.nix, which also sets the backend.
  virtualisation.oci-containers.backend = lib.mkDefault "docker";

  virtualisation.oci-containers.containers.lapse = {
    image = "ghcr.io/schwponaco-org/lapse:2.6.1";
    # Its web page has no login: localhost only, and not behind Caddy.
    ports = [ "127.0.0.1:${toString port}:8080" ];
    # Only answer Bazarr, never scan the library by itself.
    environment.SCAN = "0";
    volumes = [
      # Bazarr sends the video's path, so it has to be the same in here.
      "/srv/media:/srv/media:ro"
      "/var/lib/lapse:/data"
    ];
    # Its own user instead of PUID/PGID, which start the container as root.
    user = "${toString uid}:${toString config.users.groups.media.gid}";
    capabilities.ALL = false;
  };

  users.users.lapse = {
    isSystemUser = true;
    inherit uid;
    group = "media";
  };

  # Database and cache of analysed audio; safe to lose.
  systemd.tmpfiles.rules = [ "d /var/lib/lapse 0750 lapse media - -" ];

  # These override Bazarr's web UI. Bazarr only saves results LAPSE is sure of.
  # Our patch in bazarr.nix gives it a second try against the English subtitle and
  # then rejects the download. Bazarr falls back to ffsubsync when the container
  # is down.
  services.bazarr.settings.subsync = {
    use_subsync = true;
    engine = "lapse";
    lapse_url = "http://127.0.0.1:${toString port}";
    # Listen to the audio even if the video has its own subtitle track. Those
    # tracks are often timed differently: one moved a good file by 0.6 s.
    force_audio = true;
    # Sync whatever the match score: a high score doesn't mean good timing.
    use_subsync_threshold = false;
    use_subsync_movie_threshold = false;
  };
}
