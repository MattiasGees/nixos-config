# vega-temp: rented dedicated server (OneProvider), legacy BIOS boot, 2x 256 GB
# SATA SSD. Unlike the other hosts, the disks are declared with disko, because
# nixos-anywhere partitions them (this WIPES both drives).
{ config, lib, modulesPath, ... }:

let
  # Both drives get the same layout, so it doesn't matter which one is sda or
  # which one the BIOS boots from.
  drive = device: {
    type = "disk";
    inherit device;
    content = {
      type = "gpt";
      partitions = {
        # GRUB's core image. disko adds every drive with an EF02 partition to
        # boot.loader.grub.devices, so don't set that option as well.
        grub = {
          size = "1M";
          type = "EF02";
        };
        boot = {
          size = "1G";
          content = { type = "mdraid"; name = "boot"; };
        };
        root = {
          size = "100%";
          content = { type = "mdraid"; name = "root"; };
        };
      };
    };
  };
in
{
  # Network card firmware (enableRedistributableFirmware).
  imports = [ (modulesPath + "/installer/scan/not-detected.nix") ];

  disko.devices = {
    disk.one = drive "/dev/sda";
    disk.two = drive "/dev/sdb";

    mdadm.boot = {
      type = "mdadm";
      level = 1;
      content = {
        type = "filesystem";
        format = "ext4";
        mountpoint = "/boot";
      };
    };

    # RAID 0 for capacity: losing either drive loses the host. Accepted, as this
    # is temporary and Flux rebuilds the cluster.
    mdadm.root = {
      type = "mdadm";
      level = 0;
      content = {
        type = "filesystem";
        format = "ext4";
        mountpoint = "/";
      };
    };
  };

  # mdmonitor refuses to run without a mail address or a program.
  boot.swraid.mdadmConf = "PROGRAM /run/current-system/sw/bin/true";

  boot.initrd.availableKernelModules = [
    "ahci" "ata_piix" "mpt3sas" "megaraid_sas" "sd_mod"
    "ehci_pci" "xhci_pci" "usbhid" "usb_storage"
  ];

  hardware.cpu.intel.updateMicrocode = lib.mkDefault config.hardware.enableRedistributableFirmware;
  hardware.cpu.amd.updateMicrocode = lib.mkDefault config.hardware.enableRedistributableFirmware;
}
