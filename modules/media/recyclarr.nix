# Recyclarr — syncs TRaSH-Guides quality profiles + custom formats into Sonarr
# and Radarr. CLI only, no timer (by choice); usage is in the header of
# ./recyclarr.yml. Could be promoted to services.recyclarr (timer + Nix-attrset
# config) later.
{ pkgs, ... }:
{
  environment.systemPackages = [ pkgs.recyclarr ];
  environment.etc."recyclarr/recyclarr.yml".source = ./recyclarr.yml;

  # Our own custom formats (TRaSH JSON format), loaded through the
  # resource provider in ./recyclarr-settings.yml.
  environment.etc."recyclarr/custom-formats/radarr".source = ./recyclarr-custom-formats/radarr;

  # Recyclarr runs as mattias and only reads settings.yml from its config dir
  # (~/.config/recyclarr). force: that file was recyclarr's generated,
  # comment-only template.
  home-manager.users.mattias.xdg.configFile."recyclarr/settings.yml" = {
    source = ./recyclarr-settings.yml;
    force = true;
  };
}
