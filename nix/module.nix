# Copyright (c) 2026 Brad Root
# SPDX-License-Identifier: MPL-2.0

{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.lurker-previews;
  port = toString cfg.port;
  hostNftables = config.networking.nftables.enable;
  firewallUnit = lib.optional cfg.egressFirewall.enable (
    if hostNftables then "nftables.service" else "lurker-previews-firewall.service"
  );

  # The listener is already up when the self-test probes it.
  probeHost =
    if cfg.host == "0.0.0.0" then
      "127.0.0.1"
    else if cfg.host == "::" then
      "[::1]"
    else if lib.hasInfix ":" cfg.host then
      "[${cfg.host}]"
    else
      cfg.host;

  root = pkgs.runCommand "lurker-previews-root" { } ''
    mkdir -p $out/{dev,etc,home,nix/store,proc,root,run,sys,tmp,var/tmp}
    touch $out/etc/{hosts,nsswitch.conf,resolv.conf}
  '';
  nsswitch = pkgs.writeText "lurker-previews-nsswitch.conf" ''
    hosts: files dns
  '';
  resolvConf =
    if cfg.resolvers == null then
      "/etc/resolv.conf"
    else
      pkgs.writeText "lurker-previews-resolv.conf" (
        lib.concatMapStrings (address: "nameserver ${address}\n") cfg.resolvers
      );

  sandbox = {
    NoNewPrivileges = true;
    PrivateIPC = true;
    PrivateDevices = true;
    ProtectSystem = "strict";
    ProtectHome = true;
    ProtectHostname = true;
    ProtectClock = true;
    ProtectKernelTunables = true;
    ProtectKernelModules = true;
    ProtectKernelLogs = true;
    ProtectControlGroups = true;
    RestrictNamespaces = true;
    RestrictSUIDSGID = true;
    RestrictRealtime = true;
    LockPersonality = true;
    SystemCallArchitectures = "native";
    SystemCallFilter = [
      "@system-service"
      "~@privileged"
    ];
    SystemCallErrorNumber = "EPERM";
    ProtectProc = "invisible";
    UMask = "0077";
  };

  # Anyone on IRC can post a link that redirects to a private service or cloud metadata.
  # Filter the service's UID in the kernel so the block holds even if a media parser is compromised.
  firewallRules = ''
    chain output {
      type filter hook output priority -10; policy accept;
      # Kernel-sent packets (neighbour discovery) have no skuid; a negated uid match would drop them.
      meta skuid "lurker-previews" jump previews_egress
    }
    chain previews_egress {
      # Let lurker-previews reply to Lurker but block connections it initiates to the host
      # or private networks. This also blocks local DNS resolvers.
      ct direction reply accept
      fib daddr type local drop
      ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24, 192.0.2.0/24, 192.168.0.0/16, 198.18.0.0/15, 198.51.100.0/24, 203.0.113.0/24, 224.0.0.0/4, 240.0.0.0/4 } drop
      ip6 daddr != 2000::/3 drop
      ip6 daddr { 2001::/23, 2001:db8::/32, 2002::/16, 3fff::/20 } drop
    }
    chain input {
      type filter hook input priority -10; policy accept;
      # The preview API has no authentication. Only accept calls over loopback.
      iifname != "lo" tcp dport ${port} drop
    }
  '';

  firewall = pkgs.writeShellApplication {
    name = "lurker-previews-firewall";
    runtimeInputs = [ pkgs.nftables ];
    text = ''
      nft -f - <<'EOF'
      add table inet lurker_previews
      flush table inet lurker_previews
      table inet lurker_previews {
        ${firewallRules}
      }
      EOF
    '';
  };
in
{
  options.services.lurker-previews = {
    enable = lib.mkEnableOption "the Lurker link and media preview service";

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.callPackage ./package.nix { };
      defaultText = lib.literalExpression "pkgs.callPackage ./package.nix { }";
      description = "The lurker-previews package to run.";
    };

    host = lib.mkOption {
      type = lib.types.nonEmptyStr;
      default = "127.0.0.1";
      description = "Address to listen on. Only trusted clients should have access.";
    };

    port = lib.mkOption {
      type = lib.types.ints.between 1 65535;
      default = 8030;
      description = "TCP port to listen on.";
    };

    allowPrivate = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Skip the egress self-test for local development. This leaves firewall rules in place.";
    };

    userAgentContact = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Contact URL for the outbound User-Agent. Null keeps the upstream default.";
    };

    resolvers = lib.mkOption {
      type = lib.types.nullOr (lib.types.nonEmptyListOf lib.types.singleLineStr);
      default =
        if cfg.egressFirewall.enable then
          [
            "9.9.9.9"
            "149.112.112.112"
          ]
        else
          null;
      defaultText = lib.literalMD "Quad9 when the egress firewall is enabled, otherwise `null`";
      description = ''
        DNS server addresses for lurker-previews. Set to `null` to use the system resolvers.
        The egress firewall blocks DNS servers on loopback and private networks.
      '';
    };

    environment = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      description = "Extra environment variables, such as LURKER_PREVIEWS_SELFTEST_TARGETS.";
    };

    egressFirewall.enable = lib.mkEnableOption ''
      the recommended nftables rules that block local and private destinations for
      lurker-previews and restrict incoming connections to loopback.
      The service probes its own listener unless you supply LURKER_PREVIEWS_SELFTEST_TARGETS
    '';
  };

  config = lib.mkIf cfg.enable {
    users.users.lurker-previews = {
      isSystemUser = true;
      group = "lurker-previews";
    };
    users.groups.lurker-previews = { };

    # Install the table in the same transaction as the host's ruleset flush.
    networking.nftables = lib.mkIf (cfg.egressFirewall.enable && hostNftables) {
      tables.lurker_previews = {
        family = "inet";
        content = firewallRules;
      };

      # The build sandbox lacks the service account. Resolve its real UID on the host.
      preCheckRuleset = ''
        substituteInPlace ruleset.conf --replace-fail \
          'meta skuid "lurker-previews" jump previews_egress' \
          'meta skuid 65534 jump previews_egress'
      '';
    };

    systemd.services.lurker-previews-firewall = lib.mkIf (cfg.egressFirewall.enable && !hostNftables) {
      description = "Lurker preview network isolation";
      after = [ "nftables.service" ];
      before = [ "lurker-previews.service" ];
      reloadIfChanged = true;
      serviceConfig = sandbox // {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = lib.getExe firewall;
        ExecReload = lib.getExe firewall;
        ExecStop = "${lib.getExe pkgs.nftables} delete table inet lurker_previews";
        CapabilityBoundingSet = [ "CAP_NET_ADMIN" ];
        PrivateTmp = true;
        RestrictAddressFamilies = [
          "AF_NETLINK"
          "AF_UNIX"
        ];
      };
    };

    systemd.services.lurker-previews = {
      description = "Lurker link and media preview service";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      bindsTo = firewallUnit;
      partOf = firewallUnit;
      after = [ "network-online.target" ] ++ firewallUnit;
      environment =
        lib.optionalAttrs cfg.egressFirewall.enable {
          LURKER_PREVIEWS_SELFTEST_TARGETS = "${probeHost}:${port}";
        }
        // cfg.environment
        // {
          NODE_EXTRA_CA_CERTS = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
          HOST = cfg.host;
          PORT = port;
          LURKER_PREVIEWS_ALLOW_PRIVATE = if cfg.allowPrivate then "1" else "0";
        }
        // lib.optionalAttrs (cfg.userAgentContact != null) {
          USER_AGENT_CONTACT = cfg.userAgentContact;
        };
      serviceConfig = sandbox // {
        ExecStart = lib.getExe cfg.package;
        User = "lurker-previews";
        Group = "lurker-previews";
        RootDirectory = root;
        MountAPIVFS = true;
        ProcSubset = "pid";
        KeyringMode = "private";
        RemoveIPC = true;
        BindReadOnlyPaths = [
          "/nix/store"
          "${nsswitch}:/etc/nsswitch.conf"
          "${resolvConf}:/etc/resolv.conf"
        ];
        TemporaryFileSystem = [
          "/tmp:rw,noexec,nosuid,nodev,mode=1777,size=256M"
          "/var/tmp:rw,noexec,nosuid,nodev,mode=1777,size=16M"
        ];
        CapabilityBoundingSet = [ "" ];
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
        ];
        MemoryMax = "512M";
        MemorySwapMax = 0;
        TasksMax = 128;
        SocketBindDeny = [ "any" ];
        SocketBindAllow = [ "tcp:${port}" ];
        Restart = "on-failure";
        RestartSec = 5;
        TimeoutStopSec = 10;
      };
    };
  };
}
