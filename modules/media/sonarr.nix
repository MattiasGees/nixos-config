# Sonarr (TV series automation). Config on the fast pool (SQLite DB worth
# keeping on the redundant NVMe mirror), library access via the shared
# `media` group. No openFirewall — localhost only, Caddy is the only ingress
# (port 8989).
{ config, pkgs, lib, ... }:
let
  # See the script's docstring: imports downloads Sonarr blocks only because
  # the release matched the series by ID, not by title.
  idMatchImport = pkgs.writers.writePython3 "sonarr-id-match-import" {
    flakeIgnore = [ "E501" ];
  } (builtins.readFile ./sonarr-id-match-import.py);
  # Its state directory, holding the metrics file node_exporter reads.
  metricsDir = "/var/lib/sonarr-id-match-import";
in
{
  services.sonarr = {
    enable = true;
    dataDir = "/srv/fast/appdata/sonarr";
    # nixpkgs ships Sonarr v5, which is still a beta: on the default "main"
    # branch Sonarr raises a permanent health warning ("Sonarr v5 is currently
    # in beta, change the update branch to 'develop'"). The branch only drives
    # the in-app update check; nixpkgs decides the version either way.
    settings.update.branch = "develop";
  };

  # media = read/write /srv/media (root folder: /srv/media/Series).
  users.users.sonarr.extraGroups = [ "media" ];

  # Create library dirs group-writable (2775) so other media-group members
  # (e.g. Bazarr's sidecar subtitles) can write next to the video. Under the
  # upstream-pinned UMask=0022 they'd be 2755: setgid passes on the group but
  # not write permission. mkForce overrides that pin.
  systemd.services.sonarr.serviceConfig.UMask = lib.mkForce "0002";

  # The module doesn't create a custom dataDir and /srv/fast/appdata is
  # root-owned, so Sonarr fails with "Access to the path ... is denied".
  # `+` runs this as root; the module's RequiresMountsFor on dataDir ensures
  # the dataset is mounted first, so it never writes under the mountpoint.
  systemd.services.sonarr.serviceConfig.ExecStartPre = lib.mkBefore [
    "+${pkgs.coreutils}/bin/install -d -o sonarr -g sonarr -m 0700 /srv/fast/appdata/sonarr"
  ];

  # Sonarr has no per-series title aliases (only its central scene mappings),
  # so a show whose releases carry a different title than TheTVDB's, like the
  # 2026 "Harry Potter" ("Harry.Potter.and.the.Philosophers.Stone.S01E01..."),
  # gets grabbed but every episode waits in the queue for a Manual Import.
  # Every 5 minutes, do that Manual Import for files Sonarr maps cleanly.
  # Reads the API key from Sonarr's own config.xml, like exportarr
  # (server/monitoring.nix). DRY_RUN=1 only logs what it would import.
  #
  # Each run's results (blocked downloads, files imported and skipped) go to
  # node_exporter's textfile collector; alerts and dashboard panels are in
  # k8s-config (config/bases/polaris). That's why this runs as a static user
  # rather than a DynamicUser: a DynamicUser's StateDirectory lives under
  # /var/lib/private (0700), which node-exporter can't traverse. The
  # hardening below repeats what DynamicUser implied.
  users.users.sonarr-id-match-import = {
    isSystemUser = true;
    group = "sonarr-id-match-import";
  };
  users.groups.sonarr-id-match-import = { };
  services.prometheus.exporters.node.extraFlags = [
    "--collector.textfile.directory=${metricsDir}"
  ];
  # StateDirectory only creates the directory on the job's first start, up to
  # 5 minutes after a switch; until then node_exporter can't read it and the
  # default NodeTextFileCollectorScrapeError fires (it has no `for:`).
  # tmpfiles creates it at activation, before node-exporter restarts.
  systemd.tmpfiles.rules = [
    "d ${metricsDir} 0755 sonarr-id-match-import sonarr-id-match-import - -"
  ];
  systemd.services.sonarr-id-match-import = {
    description = "Import Sonarr downloads blocked as matched to the series by ID";
    after = [ "sonarr.service" ];
    environment = {
      SONARR_URL = "http://127.0.0.1:${toString config.services.sonarr.settings.server.port}";
      CONFIG = "%d/config.xml";
      METRICS_DIR = metricsDir;
    };
    serviceConfig = {
      Type = "oneshot";
      ExecStart = idMatchImport;
      User = "sonarr-id-match-import";
      Group = "sonarr-id-match-import";
      StateDirectory = "sonarr-id-match-import";
      StateDirectoryMode = "0755";
      ProtectSystem = "strict";
      PrivateTmp = true;
      NoNewPrivileges = true;
      RestrictSUIDSGID = true;
      RemoveIPC = true;
      LoadCredential = "config.xml:${config.services.sonarr.dataDir}/config.xml";
      ProtectHome = true;
      PrivateDevices = true;
      RestrictAddressFamilies = [ "AF_INET" "AF_INET6" ];
      IPAddressDeny = "any";
      IPAddressAllow = "localhost";
    };
  };
  systemd.timers.sonarr-id-match-import = {
    wantedBy = [ "timers.target" ];
    timerConfig.OnCalendar = "*:0/5";
  };
}
