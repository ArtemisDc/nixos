{ ... }:

{
  imports = [
    ./hardware-configuration.nix
    ../../modules/server/base.nix
    ../../modules/server/users.nix
    ../../modules/server/proxmox-guest.nix
    ../../modules/server/matrix-synapse.nix
  ];

  proxmoxGuest = {
    cores = 2;
    memory = 4096;
    diskSize = "40960";
  };

  my.matrix-synapse = {
    enable = true;
    serverName = "matrix.trester.net";
    publicHost = "matrix.trester.net";
    adminLocalpart = "root";

    etraListenAddress = "192.168.10.230";
    proxyAddresses = ["192.168.10.229"];

    synapseExtraConfigFile = "/run/secrets/synapse-extra.yaml";
    bridges.telegram.environmentFile = "/run/secrets/mautrix-telegram.env";
  };

  system.stateVersion = "26.05";
}
