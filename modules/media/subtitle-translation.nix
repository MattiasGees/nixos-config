# Subtitle translation for Bazarr with a local model: when no provider has a
# good enough Dutch or Brazilian Portuguese subtitle, Bazarr translates the
# English one through this llama.cpp server. It also does that once two online
# ones have been rejected for bad timing. Bazarr keeps looking for a real
# subtitle afterwards and replaces the translation when one appears.
#
# Needs the NVIDIA GPU, so it's imported from hardware/polaris-extra.nix and
# polaris-vm doesn't get it. Needs the Bazarr patch in bazarr.nix: without it
# the fallback mislabels pt-BR and the upgrade job can delete good subtitles.
{ config, pkgs, ... }:
let
  cfg = config.services.llama-cpp.settings;

  # Gemma 4 12B, 4-bit (7.4 GB): Ollama's gemma4:12b file, addressed by digest.
  # Ollama itself doesn't work here: it ignores Bazarr's enable_thinking=false,
  # so the model spends the whole token limit thinking and returns nothing.
  modelDigest = "bb722270d54346adc198f213851dbe0207e87c3ecf2a0aff4d92262726215391";
  model = pkgs.fetchurl {
    name = "gemma4-12b.gguf";
    url = "https://registry.ollama.ai/v2/library/gemma4/blobs/sha256:${modelDigest}";
    sha256 = modelDigest;
  };
in
{
  services.llama-cpp = {
    enable = true;
    # Vulkan, not CUDA: it's in the binary cache, the CUDA build isn't.
    package = pkgs.llama-cpp-vulkan;
    # No n-gpu-layers: llama.cpp then fits the model into the VRAM that is free
    # when it loads (it needs ~8 of the 10 GB), next to Plex and Immich.
    settings = {
      host = "127.0.0.1";
      port = 8090;
      inherit model;
      ctx-size = 8192;
      parallel = 1;
      # Unload after 5 idle minutes (~0.4 GB stays). The next request reloads
      # it in a few seconds; health checks and /metrics don't wake it.
      sleep-idle-seconds = 300;
      metrics = true;
      no-ui = true;
    };
  };
  systemd.services.llama-cpp.serviceConfig.Nice = 5;

  # These override Bazarr's web UI, like the ones in bazarr.nix and lapse.nix; all
  # others live in Bazarr's own config and database. Bazarr copies them into its
  # config.yaml at startup, so removing one here doesn't undo it: to turn the
  # fallback off, set translate_fallback_enabled = false.
  services.bazarr.settings = {
    translator = {
      translator_type = "openai_compatible";
      openai_base_url = "http://${cfg.host}:${toString cfg.port}/v1";
      openai_model = "gemma4-12b"; # a label: the server has one model
      openai_batch_size = 12;
      openai_timeout = 180;
      translate_fallback_enabled = true;
      translate_fallback_source_language = "en";
    };
    general = {
      upgrade_subs = true;
      # Also upgrade manually downloaded and translated subtitles.
      upgrade_manual = true;
      upgrade_frequency = 12; # hours
      # Bazarr's maximum. Our patch keeps rechecking translations after that, weekly.
      days_to_upgrade_subs = 30;
    };
  };

  # Tailnet-only metrics listener (caddy.nix).
  services.caddy.virtualHosts."http://:9180".extraConfig = ''
    handle_path /llama-cpp/* {
      rewrite * /metrics
      reverse_proxy ${cfg.host}:${toString cfg.port}
    }
  '';
}
