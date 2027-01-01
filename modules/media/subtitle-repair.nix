# Repairs broken symbols ("â™ª" instead of "♪") in the .srt files next to the
# videos, once a day. Bazarr does that itself for what it downloads, but not for
# files that come with a release: through "Import Extra Files" in Sonarr and
# Radarr, or copied in by hand. The translation model copies them from an English
# file, so those get repaired here too. In translations it also repairs line breaks
# and italics that the model damaged.
#
# The log says what changed: journalctl -u subtitle-repair.
# Tests: python3 modules/media/test_subtitle_repair.py
{ pkgs, ... }:
let
  subtitleRepair = pkgs.writers.writePython3 "subtitle-repair" {
    flakeIgnore = [ "E501" ];
  } (builtins.readFile ./subtitle-repair.py);
  library = [ "/srv/media/Series" "/srv/media/Movies" ];
in
{
  systemd.services.subtitle-repair = {
    description = "Repair broken symbols and line breaks in subtitles";
    unitConfig.RequiresMountsFor = library;
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${subtitleRepair} ${toString library}";
      # Owns nearly all subtitles and may write to the library (bazarr.nix).
      User = "bazarr";
      Group = "bazarr";
      ProtectSystem = "strict";
      ReadWritePaths = library;
      PrivateTmp = true;
      NoNewPrivileges = true;
      RestrictSUIDSGID = true;
      RemoveIPC = true;
      ProtectHome = true;
      PrivateDevices = true;
      PrivateNetwork = true;
    };
  };
  systemd.timers.subtitle-repair = {
    wantedBy = [ "timers.target" ];
    timerConfig.OnCalendar = "02:00";
  };
}
