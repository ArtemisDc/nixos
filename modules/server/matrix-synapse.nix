# matrix.nix: Synapse + mautrix-whatsapp / -telegram / -signal, all from nixpkgs.
# TLS and public exposure are handled by your central reverse proxy, not here.
#
# Usage (in your host config):
#
#   imports = [ ./matrix.nix ];
#   my.matrix-synapse = {
#     enable     = true;
#     serverName = "example.com";          # MUST equal your existing server_name
#     publicHost = "matrix.example.com";   # public URL host (used for public_baseurl)
#     adminLocalpart = "alice";            # becomes bridge admin: @alice:example.com
#
#     # Central proxy lives on another host: also bind this VM's LAN address
#     # and only let the proxy reach it (firewall rule needs the nftables backend).
#     extraListenAddress = "10.0.20.11";
#     proxyAddresses     = [ "10.0.10.5" ];
#
#     # Secrets live OUTSIDE the nix store (sops-nix / agenix paths, as strings):
#     synapseExtraConfigFile = "/run/secrets/synapse-extra.yaml";
#     bridges.telegram.environmentFile = "/run/secrets/mautrix-telegram.env";
#   };
#
# Your proxy must forward /_matrix and /_synapse/client to <this VM>:8008
# (plus /.well-known/matrix/* from serverName if serverName != publicHost).
#
# NOTE: not evaluated against a live nixpkgs. Bridge settings follow the
# bridgev2 layout the nixpkgs modules document; verify key names with
#   nix-shell -p mautrix-<name> --run "mautrix-<name> -e -c example.yaml"
# before the first deploy (especially telegram, see the comment there).

{ config, lib, pkgs, ... }:

let
  cfg = config.my.matrix-synapse;
  inherit (lib) mkOption mkEnableOption mkIf types;

  # Bridges always talk to Synapse over loopback.
  synapseUrl = "http://127.0.0.1:${toString cfg.listenPort}";

  # Appservice listen ports (localhost only; Synapse talks to them here).
  bridgePorts = {
    whatsapp = 29318;
    signal = 29328;
    telegram = 29317;
  };

  enabledBridges = lib.filter (n: cfg.bridges.${n}.enable) (lib.attrNames bridgePorts);
  bridgeDbs = map (n: "mautrix-${n}") enabledBridges;
  bridgeUnits = map (n: "mautrix-${n}.service") enabledBridges;

  # Shared settings for every bridge. The nixpkgs modules merge this over
  # their defaults (recursiveUpdate), so only deviations need to be listed.
  mkBridge = name: extraSettings: {
    enable = true;
    environmentFile = cfg.bridges.${name}.environmentFile;

    # Wait for Postgres. Deliberately NOT waiting for Synapse: Synapse needs
    # the registration file the bridge generates on first start, so the
    # ordering goes the other way (see systemd.services.matrix-synapse below).
    serviceDependencies = [ "postgresql.service" ];

    settings = lib.recursiveUpdate {
      homeserver = {
        address = synapseUrl;
        domain = cfg.serverName;
      };
      appservice = {
        address = "http://127.0.0.1:${toString bridgePorts.${name}}";
        hostname = "127.0.0.1";
        port = bridgePorts.${name};
        # Own DB + own role per bridge. The role name equals the system user
        # name (mautrix-<name>), so peer auth over the unix socket just works.
        database = {
          type = "postgres";
          uri = "postgresql:///mautrix-${name}?host=/run/postgresql";
        };
      };
      bridge.permissions = {
        ${cfg.serverName} = "user";
        "@${cfg.adminLocalpart}:${cfg.serverName}" = "admin";
      };
    } extraSettings;
  };
in
{
  options.my.matrix-synapse = {
    enable = mkEnableOption "Synapse homeserver with mautrix bridges";

    serverName = mkOption {
      type = types.str;
      example = "example.com";
      description = "Matrix server name (domain part of user IDs). Must match the existing instance when migrating.";
    };

    publicHost = mkOption {
      type = types.str;
      example = "matrix.example.com";
      description = "Public hostname clients use; becomes public_baseurl (https://<publicHost>).";
    };

    adminLocalpart = mkOption {
      type = types.str;
      default = "admin";
      description = "Localpart of the user who gets admin rights on the bridges.";
    };

    listenPort = mkOption {
      type = types.port;
      default = 8008;
      description = "Port Synapse's HTTP listener binds (plain HTTP; TLS is done by your proxy).";
    };

    extraListenAddress = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "10.0.20.11";
      description = ''
        Additional address Synapse binds besides 127.0.0.1. Set this to this
        VM's LAN address when the reverse proxy runs on another host.
      '';
    };

    proxyAddresses = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [ "10.0.10.5" ];
      description = ''
        IPv4 addresses of your reverse proxy(ies). When non-empty, only these may
        reach listenPort, via networking.firewall.extraInputRules. That option
        only works with the nftables firewall backend; if you don't use it,
        enforce the restriction in the Proxmox firewall / router instead.
      '';
    };

    synapseExtraConfigFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = ''
        YAML file (outside the nix store) with Synapse secrets:
        registration_shared_secret, macaroon_secret_key, form_secret.
        When migrating, reuse the values from your old homeserver.yaml.
      '';
    };

    signingKeyPath = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = ''
        Path to the homeserver signing key (must be readable by matrix-synapse).
        When migrating, point this at a copy of your OLD key: it is your
        server's federation identity. If null, the module's default
        (/var/lib/matrix-synapse/homeserver.signing.key) is used and a new key
        is generated if none exists.
      '';
    };

    mediaStorePath = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = "Override the media store location, e.g. a separate disk. Null keeps the module default.";
    };

    bridges = lib.genAttrs (lib.attrNames bridgePorts) (name: {
      enable = mkEnableOption "the mautrix-${name} bridge" // { default = true; };
      environmentFile = mkOption {
        type = types.nullOr types.path;
        default = null;
        description = "Environment file with secrets for mautrix-${name} (outside the nix store).";
      };
    });
  };

  config = mkIf cfg.enable {

    # ── Postgres: Synapse needs C collation, bridges get a DB each ───────────
    services.postgresql = {
      enable = true;
      # Runs only when the cluster is first initialised. On an existing cluster,
      # create the Synapse role/database by hand with the same statements.
      initialScript = pkgs.writeText "synapse-init.sql" ''
        CREATE ROLE "matrix-synapse" WITH LOGIN;
        CREATE DATABASE "matrix-synapse" WITH OWNER "matrix-synapse"
          TEMPLATE template0
          LC_COLLATE = 'C'
          LC_CTYPE = 'C';
      '';
      ensureDatabases = bridgeDbs;
      ensureUsers = map (db: { name = db; ensureDBOwnership = true; }) bridgeDbs;
    };

    # ── Synapse ─────────────────────────────────────────────────────────────
    services.matrix-synapse = {
      enable = true;
      extraConfigFiles = lib.optional (cfg.synapseExtraConfigFile != null) cfg.synapseExtraConfigFile;
      settings = {
        server_name = cfg.serverName;
        public_baseurl = "https://${cfg.publicHost}";
        report_stats = false;
        enable_registration = false;
        max_upload_size = "50M";

        database = {
          name = "psycopg2";
          args = {
            user = "matrix-synapse";
            database = "matrix-synapse";
          };
        };

        listeners = [{
          port = cfg.listenPort;
          bind_addresses = [ "127.0.0.1" ]
            ++ lib.optional (cfg.extraListenAddress != null) cfg.extraListenAddress;
          type = "http";
          tls = false;
          x_forwarded = true; # trust X-Forwarded-For from your proxy
          resources = [{
            names = [ "client" "federation" ];
            compress = false;
          }];
        }];
      }
      // lib.optionalAttrs (cfg.signingKeyPath != null) { signing_key_path = toString cfg.signingKeyPath; }
      // lib.optionalAttrs (cfg.mediaStorePath != null) { media_store_path = toString cfg.mediaStorePath; };
    };

    # Bridges first, so their registration files exist when Synapse reads
    # app_service_config_files (registerToSynapse is on by default in the modules).
    systemd.services.matrix-synapse = {
      wants = bridgeUnits;
      after = bridgeUnits;
    };

    # ── Bridges (nixpkgs modules) ───────────────────────────────────────────
    services.mautrix-whatsapp = mkIf cfg.bridges.whatsapp.enable (mkBridge "whatsapp" { });

    services.mautrix-signal = mkIf cfg.bridges.signal.enable (mkBridge "signal" { });

    # The Telegram bridge was rewritten in Go/bridgev2 upstream in April 2026
    # (v0.2604.0). The nixpkgs module started life for the old Python bridge,
    # and I could not verify how it handles the new config on your channel.
    # Check the module source and `mautrix-telegram -e` output for:
    #   - network.api_id / network.api_hash (from https://my.telegram.org/apps).
    #     Put them in the environment file, not here: settings end up
    #     world-readable in the nix store.
    #   - permission levels: relay / commands / user / admin
    services.mautrix-telegram = mkIf cfg.bridges.telegram.enable (mkBridge "telegram" { });

    # ── Network ─────────────────────────────────────────────────────────────
    # Nothing is opened to the world. Bridges listen on 127.0.0.1 only; Synapse
    # is reachable only from the listed proxy addresses (if any).
    networking.firewall.extraInputRules = mkIf (cfg.proxyAddresses != [ ]) ''
      ip saddr { ${lib.concatStringsSep ", " cfg.proxyAddresses} } tcp dport ${toString cfg.listenPort} accept
    '';
  };
}
