# Hand-maintained polaris hardware config. Wired in via flake.nix
# `extraModules` (not imported by hardware/ or machines/polaris.nix) so that:
#   - hardware/polaris.nix stays pure nixos-generate-config output and can be
#     overwritten wholesale (docs/polaris/setup.md Part 1), and
#   - the aarch64 polaris-vm doesn't inherit the NVIDIA driver or real pools.
{ lib, ... }:
{
  imports = [
    # NVIDIA RTX 3080 driver (x86_64-only, hence here).
    ../modules/server/nvidia.nix
    # Local model for Bazarr's subtitle translation (needs the GPU).
    ../modules/media/subtitle-translation.nix
  ];

  # ZFS requires a stable, unique host id: exactly 8 hex chars. Generate with:
  #   head -c4 /dev/urandom | od -An -tx4 | tr -d ' '
  networking.hostId = "8207d6f3";

  # Import the pools by name (stable across reinstalls). Datasets mount at the
  # /srv mountpoints stored in the pools themselves.
  boot.zfs.extraPools = [ "tank" "fast" "scratch" ];

  # Cap the ZFS ARC at 32 GiB (of 64). Since OpenZFS 2.3 the Linux default is
  # all RAM minus 1 GiB; at that size the kernel kept swapping process memory
  # out (and back in) rather than waiting for the ARC to shrink. A kernel
  # parameter applies whenever the module loads, initrd or not. To apply
  # without rebooting:
  #   echo 34359738368 | sudo tee /sys/module/zfs/parameters/zfs_arc_max
  boot.kernelParams = [ "zfs.zfs_arc_max=34359738368" ];

  # Encrypted swap: a fresh random key each boot means no stable filesystem
  # UUID, so reference the GPT partlabel. Merges with generate-config's
  # `swapDevices = [ ]`.
  swapDevices = [
    { device = "/dev/disk/by-partlabel/swap"; randomEncryption.enable = true; }
  ];

  # Lock down the ESP so systemd-boot's random-seed isn't world-readable.
  # mkForce REPLACES generate-config's world-readable `fmask=0022 dmask=0022`;
  # merging would yield contradictory, order-dependent mount options.
  fileSystems."/boot".options = lib.mkForce [ "umask=0077" ];
}
