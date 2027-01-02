# Metrics about Bazarr and LAPSE that exportarr (server/monitoring.nix) doesn't
# have: subtitles synced, rejected and translated per day, missing per language,
# blocked providers, and whether LAPSE answers. Bazarr doesn't complain when
# LAPSE is down, it syncs with the less capable ffsubsync instead.
#
# Every 5 minutes subtitle-metrics.py writes them for node_exporter's textfile
# collector; alerts and the "Polaris subtitles" dashboard are in k8s-config
# (config/bases/polaris). Tests: python3 modules/media/test_subtitle_metrics.py
{ config, pkgs, ... }:
let
  subtitleMetrics = pkgs.writers.writePython3 "subtitle-metrics" {
    flakeIgnore = [ "E501" ];
  } (builtins.readFile ./subtitle-metrics.py);
  metricsDir = "/var/lib/subtitle-metrics";
  bazarr = config.services.bazarr;
in
{
  services.prometheus.exporters.node.extraFlags = [
    "--collector.textfile.directory=${metricsDir}"
  ];
  # Has to exist before node_exporter restarts; see arr-queue-cleaner.nix.
  systemd.tmpfiles.rules = [ "d ${metricsDir} 0755 bazarr bazarr - -" ];

  systemd.services.subtitle-metrics = {
    description = "Write Bazarr and LAPSE metrics";
    after = [ "bazarr.service" "docker-lapse.service" ];
    unitConfig.RequiresMountsFor = [ bazarr.dataDir ];
    environment = {
      BAZARR_DATA_DIR = bazarr.dataDir;
      LAPSE_URL = bazarr.settings.subsync.lapse_url;
      METRICS_DIR = metricsDir;
    };
    serviceConfig = {
      Type = "oneshot";
      ExecStart = subtitleMetrics;
      # Bazarr's data directory is only readable by Bazarr itself.
      User = "bazarr";
      Group = "bazarr";
      ProtectSystem = "strict";
      # The script opens the database read-only, but SQLite needs its lock files
      # (bazarr.db-shm, -wal) next to it, which are gone while Bazarr is stopped.
      ReadWritePaths = [ metricsDir "${bazarr.dataDir}/db" ];
      PrivateTmp = true;
      NoNewPrivileges = true;
      RestrictSUIDSGID = true;
      RemoveIPC = true;
      ProtectHome = true;
      PrivateDevices = true;
      RestrictAddressFamilies = [ "AF_INET" "AF_INET6" ];
      IPAddressDeny = "any";
      IPAddressAllow = "localhost";
    };
  };
  systemd.timers.subtitle-metrics = {
    wantedBy = [ "timers.target" ];
    timerConfig.OnCalendar = "*:0/5";
  };
}
