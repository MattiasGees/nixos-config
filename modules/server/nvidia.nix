# NVIDIA RTX 3080 (Ampere) driver for HOST use — NVENC transcoding (Plex,
# Immich), CUDA (Ollama). Imported from hardware/polaris-extra.nix.
#
# ⚠️ Mutually exclusive with GPU passthrough. To pass the card to a VM, drop
#    this import and bind the GPU to vfio-pci instead (blacklist nvidia).
{ config, ... }:
{
  # Selects the NVIDIA driver on a headless box (does NOT enable an X server).
  services.xserver.videoDrivers = [ "nvidia" ];

  # Userspace graphics/compute libraries.
  hardware.graphics.enable = true;

  hardware.nvidia = {
    # TEMPORARY: held at the 595 branch (nixpkgs' production moved to 620).
    # A driver change needs a reboot: until then the loaded kernel module and
    # the new userspace libs mismatch and nvidia-smi, NVENC (Plex, Immich) and
    # CUDA (Ollama) all fail. Drop this pin in the same switch as the next
    # planned reboot. Hashes are from nixpkgs 0bb8272's nvidiaPackages.production.
    package = config.boot.kernelPackages.nvidiaPackages.mkDriver {
      version = "595.112.07";
      sha256_64bit = "sha256-Gjjs1Tii2mIypzMBhAY69Z6fyUbJCMylVb0HkJhIufA=";
      sha256_aarch64 = "sha256-7qQuOKX9xS/wpKa+bEOqsS2euJjJu182vl+6UU6bxR0=";
      openSha256 = "sha256-nQnXGCcvo4i7eGaVft3Xc9dRUPPH0v9Zi87cfI4i/Ys=";
      settingsSha256 = "sha256-2bWSou/9J3EojhSRXBol/+yGGu2XZ6EuCptb5qXHM14=";
      persistencedSha256 = "sha256-cGMEUXN7WPu822zZDLTSu6Owj8VXG4PNmhe9oKqMMKI=";
    };
    modesetting.enable = true;
    # Proprietary kernel module: the conservative choice. Ampere also supports
    # NVIDIA's open modules (open = true).
    open = false;
    nvidiaSettings = false;
    powerManagement.enable = false;
    # Keeps the driver initialised with no X session holding the GPU open.
    nvidiaPersistenced = true;
  };

  # GPU utilisation, VRAM, temperature, power and NVENC/NVDEC load from
  # nvidia-smi, scraped by the k8s Prometheus (k8s-config ScrapeConfig
  # polaris-gpu). nvidia-smi failing (e.g. driver/library mismatch after an
  # update) shows up as nvidia_smi_last_collect_success == 0. Tailnet only.
  services.prometheus.exporters.nvidia-gpu = {
    enable = true;
    port = 9835;
  };
  networking.firewall.interfaces.tailscale0.allowedTCPPorts = [
    config.services.prometheus.exporters.nvidia-gpu.port
  ];
}
