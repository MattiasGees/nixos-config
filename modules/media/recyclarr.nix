# Recyclarr — syncs TRaSH-Guides quality profiles + custom formats into Sonarr
# and Radarr. CLI only, no timer (by choice); usage is in the header of
# ./recyclarr.yml. Could be promoted to services.recyclarr (timer + Nix-attrset
# config) later.
{ pkgs, lib, ... }:
let
  # Radarr custom formats for language tags its parser doesn't know. Radarr
  # reads e.g. "Digger (2026) [Bluray 1080p][Esp]" as "no language", assumes
  # the movie's original language, and the profiles' "Original" check passes.
  # Each format matches when the title carries the tag (bracketed, or after the
  # year so the movie's own title can't trip it) AND the release language isn't
  # that language (i.e. the movie isn't in it: an unparsed tag falls back to the
  # original language) AND there's no English/dual marker (dual audio includes
  # the original, same as "iTA ENG" which Radarr already allows).
  # Tags Radarr already parses (ITA, GER, RUS, FRENCH, Castellano, ...) are
  # handled by the profile and "Language: Not Original". Tags that usually mean
  # subtitles (NL, NORDiC, SWE, HEB, CHS, ...) are left out on purpose.
  # Language ids: GET /api/v3/language. Scores are set in ./recyclarr.yml.
  afterYear = tags: "\\[(?:${tags})\\]|\\b(?:19|20)\\d{2}\\b.*\\b(?:${tags})\\b";
  unparsedLanguages = {
    spanish = { name = "Spanish"; id = 3; tags = "esp|spa"; };
    portuguese = { name = "Portuguese"; id = 18; tags = "por|pt|pt-br|ptbr"; };
    polish = { name = "Polish"; id = 12; tags = "pol"; };
    czech = { name = "Czech"; id = 25; tags = "cze"; };
    turkish = { name = "Turkish"; id = 17; tags = "tur|tr"; };
    hindi = { name = "Hindi"; id = 26; tags = "hin"; };
  };
  titleSpec = name: negate: value: {
    inherit name negate;
    implementation = "ReleaseTitleSpecification";
    required = true;
    fields.value = value;
  };
  notDual = titleSpec "No English/dual marker" true (afterYear "eng|english|dual|multi");
  languageCf = key: l: {
    trash_id = "local-radarr-unparsed-${key}";
    name = "Language: Unparsed ${l.name} Tag";
    includeCustomFormatWhenRenaming = false;
    specifications = [
      (titleSpec "${l.name} tag" false (afterYear l.tags))
      {
        name = "Movie not in ${l.name}";
        implementation = "LanguageSpecification";
        negate = true;
        required = true;
        fields = { value = l.id; exceptLanguage = false; };
      }
      notDual
    ];
  };
  # "DUB"/"Dubbed" with no language we can parse (e.g. seleZen's Russian dubs):
  # a dub is never the original audio, whatever the movie's language.
  dubbedCf = {
    trash_id = "local-radarr-unparsed-dubbed";
    name = "Language: Unparsed Dub Tag";
    includeCustomFormatWhenRenaming = false;
    specifications = [
      (titleSpec "DUB tag" false (afterYear "dub|dubbed"))
      (titleSpec "No dual/multi marker" true (afterYear "dual|multi"))
    ];
  };
  radarrCustomFormats = pkgs.linkFarm "recyclarr-radarr-custom-formats" (
    lib.mapAttrsToList (key: l: {
      name = "unparsed-${key}.json";
      path = pkgs.writeText "unparsed-${key}.json" (builtins.toJSON (languageCf key l));
    }) unparsedLanguages
    ++ [{
      name = "unparsed-dubbed.json";
      path = pkgs.writeText "unparsed-dubbed.json" (builtins.toJSON dubbedCf);
    }]
  );
in
{
  environment.systemPackages = [ pkgs.recyclarr ];
  environment.etc."recyclarr/recyclarr.yml".source = ./recyclarr.yml;

  # Loaded through the resource provider in ./recyclarr-settings.yml.
  environment.etc."recyclarr/custom-formats/radarr".source = radarrCustomFormats;

  # Recyclarr runs as mattias and only reads settings.yml from its config dir
  # (~/.config/recyclarr). force: that file was recyclarr's generated,
  # comment-only template.
  home-manager.users.mattias.xdg.configFile."recyclarr/settings.yml" = {
    source = ./recyclarr-settings.yml;
    force = true;
  };
}
