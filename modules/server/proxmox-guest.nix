{ config, lib, modulesPath, ... }:

let
  cfg = config.proxmoxGuest;
  inherit (lib) mkOption mkIf types optionalAttrs optionalString;

  diskOptions = lib.concatStringsSep "," [
    "discard=on"          # pass TRIM through so zvols can free space
    "iothread=1"          # dedicated IO thread per disk
    "cache=${cfg.diskCache}"
  ];

  netQueues = if cfg.netQueues != null then cfg.netQueues else lib.min cfg.cores 8;
in
{
  imports = [
    (modulesPath + "/virtualisation/proxmox-image.nix")
    (modulesPath + "/profiles/qemu-guest.nix")
  ];

  options.proxmoxGuest = {
    name = mkOption {
      type = types.str;
      default = config.networking.hostName;
      description = "VM name in Proxmox (must be a valid DNS name).";
    };
    storage = mkOption {
      type = types.str;
      default = "main-zfs";
      description = "Proxmox storage ID (ZFS pool) the disk and cloud-init drive land on.";
    };
    cores = mkOption { type = types.ints.positive; default = 2; };
    memory = mkOption {
      type = types.ints.positive;
      default = 2048;
      description = "RAM in MiB.";
    };
    balloon = mkOption {
      type = types.bool;
      default = true;
      description = "Keep the balloon device active. Off = fixed memory.";
    };
    cpuType = mkOption {
      type = types.str;
      default = "host";
      description = ''"host" is fastest. Use e.g. "x86-64-v3" if you live-migrate between different CPUs.'';
    };
    uefi = mkOption {
      type = types.bool;
      default = true;
      description = "OVMF + EFI partition layout. false = SeaBIOS + legacy.";
    };
    machine = mkOption {
      type = types.enum [ "q35" "i440fx" ];
      default = "q35";
    };
    bridge = mkOption { type = types.str; default = "vmbr0"; };
    vlanTag = mkOption { type = types.nullOr types.int; default = 10; };
    netQueues = mkOption {
      type = types.nullOr types.ints.positive;
      default = null;
      description = "virtio-net multiqueue. null = min(cores, 8).";
    };
    diskSize = mkOption {
      type = types.str;
      default = "auto";
      description = ''Disk size in MiB, or "auto" (contents + additionalSpace). Can be grown later with qm resize.'';
    };
    additionalSpace = mkOption { type = types.str; default = "1G"; };
    diskCache = mkOption {
      type = types.enum [ "none" "writeback" "directsync" ];
      default = "none";
      description = "ZFS already caches in ARC, so none avoids double caching.";
    };
    cloudInit.enable = mkOption { type = types.bool; default = false; };
    serialConsole = mkOption {
      type = types.bool;
      default = true;
      description = "Add serial0 so `qm terminal` / xterm.js works (VGA stays available).";
    };
    extraQemuConf = mkOption {
      type = types.attrsOf (types.oneOf [ types.str types.int ]);
      default = { };
      description = "Extra raw lines for the Proxmox VM config, merged last.";
    };
  };

  config = {
    proxmox = {
      partitionTableType = if cfg.uefi then "efi" else "legacy";
      cloudInit = {
        enable = cfg.cloudInit.enable;
        defaultStorage = cfg.storage;
      };
      qemuConf = {
        name = cfg.name;
        inherit (cfg) cores memory diskSize additionalSpace;
        cpuType = cfg.cpuType;
        bios = if cfg.uefi then "ovmf" else "seabios";
        virtio0 = "${cfg.storage}:vm-9999-disk-0,${diskOptions}";
        net0 = "virtio=00:00:00:00:00:00,bridge=${cfg.bridge},firewall=1,queues=${toString netQueues}"
          + optionalString (cfg.vlanTag != null) ",tag=${toString cfg.vlanTag}";
      };
      qemuExtraConf =
        {
          agent = "enabled=1,fstrim_cloned_disks=1";  # trim after clone/migrate/restore
          rng0 = "source=/dev/urandom";               # virtio-rng, avoids entropy starvation
          tablet = 0;                                 # headless, saves idle CPU
        }
        // optionalAttrs (cfg.machine == "q35") { machine = "q35"; }
        // optionalAttrs (!cfg.balloon) { balloon = 0; }
        // optionalAttrs cfg.serialConsole { serial0 = "socket"; }
        // cfg.extraQemuConf;
    };

    # Guest side
    services.qemuGuest.enable = true;
    services.fstrim.enable = true;                   # weekly TRIM instead of mount-time discard
    fileSystems."/".options = [ "noatime" ];
    boot.kernelParams = mkIf cfg.serialConsole [ "console=ttyS0,115200" ];
    # systemd-boot keeps every generation by default, which fills the small ESP.
    boot.loader.systemd-boot.configurationLimit = 6;
    boot.loader.efi.canTouchEfiVariables = true;
    networking.useDHCP = lib.mkDefault true;
  };
}
