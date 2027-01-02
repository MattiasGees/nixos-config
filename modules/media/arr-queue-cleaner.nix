# Queue upkeep for Sonarr and Radarr, every 30 minutes (see the script's
# docstring): imports downloads blocked only because the release matched by ID,
# removes "not an upgrade" leftovers from the queue and keeps the default delay
# profile as declared below.
#
# Sonarr has no per-series title aliases (only its central scene mappings), so
# a show whose releases carry a different title than TheTVDB's, like the 2026
# "Harry Potter" ("Harry.Potter.and.the.Philosophers.Stone.S01E01..."), gets
# grabbed but every episode waits in the queue for a Manual Import. The job
# does that Manual Import for files the app maps cleanly.
# It reads the API key from the app's own config.xml, like exportarr
# (server/monitoring.nix). DRY_RUN=1 only logs what it would do.
#
# Each run's results go to node_exporter's textfile collector; alerts and
# dashboard panels are in k8s-config (config/bases/polaris). That's why this
# runs as a static user rather than a DynamicUser: a DynamicUser's
# StateDirectory lives under /var/lib/private (0700), which node-exporter can't
# traverse. The hardening below repeats what DynamicUser implied.
{ config, pkgs, lib, ... }:
let
  queueCleaner = pkgs.writers.writePython3 "arr-queue-cleaner" {
    flakeIgnore = [ "E501" ];
  } (builtins.readFile ./arr-queue-cleaner.py);
  # Its state directory, holding the metrics files node_exporter reads.
  metricsDir = "/var/lib/arr-queue-cleaner";

  # delayProfile: the fields put back on the app's default delay profile; any
  # other field is left as set in the UI.
  apps = {
    # Movies wait 6 hours (counted from the release's publish date, so older
    # movies don't wait), so a release day doesn't grab every better copy as it
    # appears. No bypass: the highest quality isn't the best copy.
    radarr.delayProfile = {
      enableTorrent = true;
      preferredProtocol = "torrent";
      torrentDelay = 360;
      bypassIfHighestQuality = false;
      bypassIfAboveCustomFormatScore = false;
    };
    # TV doesn't wait.
    sonarr.delayProfile = {
      torrentDelay = 0;
    };
  };
  eachApp = f: lib.mapAttrs' (app: cfg: lib.nameValuePair "arr-queue-cleaner-${app}" (f app cfg)) apps;
in
{
  users.users.arr-queue-cleaner = {
    isSystemUser = true;
    group = "arr-queue-cleaner";
  };
  users.groups.arr-queue-cleaner = { };
  services.prometheus.exporters.node.extraFlags = [
    "--collector.textfile.directory=${metricsDir}"
  ];
  # StateDirectory only creates the directory on the job's first start, up to
  # 30 minutes after a switch; until then node_exporter can't read it and the
  # default NodeTextFileCollectorScrapeError fires (it has no `for:`).
  # tmpfiles creates it at activation, before node-exporter restarts.
  systemd.tmpfiles.rules = [
    "d ${metricsDir} 0755 arr-queue-cleaner arr-queue-cleaner - -"
    # Left over from sonarr-id-match-import, this job's predecessor.
    "R /var/lib/sonarr-id-match-import - - - - -"
  ];

  systemd.services = eachApp (app: { delayProfile }: {
    description = "Clean up the ${app} queue and keep its delay profile";
    after = [ "${app}.service" ];
    environment = {
      APP = app;
      ARR_URL = "http://127.0.0.1:${toString config.services.${app}.settings.server.port}";
      CONFIG = "%d/config.xml";
      METRICS_DIR = metricsDir;
      DELAY_PROFILE = builtins.toJSON delayProfile;
    };
    serviceConfig = {
      Type = "oneshot";
      ExecStart = queueCleaner;
      User = "arr-queue-cleaner";
      Group = "arr-queue-cleaner";
      StateDirectory = "arr-queue-cleaner";
      StateDirectoryMode = "0755";
      ProtectSystem = "strict";
      PrivateTmp = true;
      NoNewPrivileges = true;
      RestrictSUIDSGID = true;
      RemoveIPC = true;
      LoadCredential = "config.xml:${config.services.${app}.dataDir}/config.xml";
      ProtectHome = true;
      PrivateDevices = true;
      RestrictAddressFamilies = [ "AF_INET" "AF_INET6" ];
      IPAddressDeny = "any";
      IPAddressAllow = "localhost";
    };
  });
  systemd.timers = eachApp (_: _: {
    wantedBy = [ "timers.target" ];
    timerConfig.OnCalendar = "*:0/30";
  });
}
