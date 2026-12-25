# Copyright (c) 2026 Brad Root
# SPDX-License-Identifier: MPL-2.0

{ runNixOSTest }:

runNixOSTest {
  name = "lurker-previews";

  defaults =
    { pkgs, ... }:
    {
      imports = [ ./module.nix ];
      services.lurker-previews = {
        enable = true;
        port = 18030;
        egressFirewall.enable = true;
        environment.LURKER_PREVIEWS_SELFTEST_INTERVAL_MS = "1000";
      };
      environment.systemPackages = [
        pkgs.curl
        pkgs.nftables
        pkgs.util-linux
      ];
    };

  nodes.standalone = { };
  nodes.managed.networking.nftables = {
    enable = true;
    flushRuleset = true;
  };

  testScript =
    { nodes, ... }:
    let
      inherit (nodes.standalone.services.lurker-previews) host port;
    in
    ''
      target = "${host}:${toString port}"
      health = f"http://{target}/health"
      service = "lurker-previews.service"

      def check_isolation(machine):
          # Root can reach the listener and receive replies while the firewall is active.
          machine.wait_for_unit(service)
          machine.succeed("nft list table inet lurker_previews")
          machine.wait_until_succeeds(f"curl -fsS {health} | grep -Fx ok")

          # The same request from the lurker-previews user must time out (curl 28).
          # A closed port would fail immediately and prove nothing about the DROP rule.
          status, output = machine.execute(
              f"runuser -u lurker-previews -- curl -sS --connect-timeout 2 {health}"
          )
          assert status == 28, output

      for machine, host_firewall, owner in (
          (standalone, "firewall.service", "lurker-previews-firewall.service"),
          (managed, "nftables.service", "nftables.service"),
      ):
          check_isolation(machine)
          invocation = machine.get_unit_property(service, "InvocationID")

          # Only a full ruleset flush removes this unrelated table.
          machine.succeed("nft add table inet reload_marker")
          machine.succeed(f"systemctl reload {host_firewall}")
          if machine is managed:
              machine.fail("nft list table inet reload_marker")
          else:
              machine.succeed("nft list table inet reload_marker")
          check_isolation(machine)

          if machine is standalone:
              # Without the rules, the preview service reaches its own listener and reports the breach.
              machine.succeed("nft flush table inet lurker_previews")
              machine.wait_until_succeeds(f"curl -sS {health} | grep -F '{target}'")

              # The next probe should restore health without restarting lurker-previews.
              machine.succeed(f"systemctl reload {owner}")
              check_isolation(machine)
          assert machine.get_unit_property(service, "InvocationID") == invocation

          # A firewall restart must bring the service back under the new rules.
          machine.succeed(f"systemctl restart {owner}")
          check_isolation(machine)
          assert machine.get_unit_property(service, "InvocationID") != invocation

          # The service must not outlive the unit that enforces its isolation.
          machine.succeed(f"systemctl stop {owner}")
          assert machine.get_unit_property(service, "ActiveState") == "inactive"
          machine.shutdown()
    '';
}
