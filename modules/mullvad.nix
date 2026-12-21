# Mullvad VPN (daemon and GUI) beside this host's other tunnels: Tailscale,
# the VPN split (vpn-split.nix), the AWS Client VPN tunnels (aws-vpn.nix),
# Docker and the agent VMs. Off until connected: auto-connect and lockdown
# stay at Mullvad's defaults (off), and while disconnected it has no
# firewall table or routing rules.
#
# Unpatched, a connected Mullvad breaks all of those (from its 2026.6
# source):
#   - Its two routing rules get no priority, so the kernel puts them ahead
#     of every existing rule. Tailscale's table 52 and vpn-split's rules are
#     never reached: the tailnet goes dark, and traffic marked for Tailscale
#     follows the main table instead (into the other VPN, where vpn-split's
#     guard drops it).
#   - Its firewall drops everything it doesn't list. Allow-LAN opens only
#     the RFC 1918 and link-local ranges (not the tailnet's 100.64/10), and
#     port 53 is rejected before that, so the tailnet's private resolver
#     goes too. Its one exemption is the split-tunnel conntrack mark 0xf41,
#     compared as a whole value, which would wipe vpn-split's mark bit.
#
# So (patches/mullvad-coexist.patch, set through the daemon's environment):
#   - TALPID_ROUTING_RULE_PRIORITY puts its rules at rulePriority and +1,
#     after Tailscale's (5210-5270) and vpn-split's (5255-5265): whatever
#     those don't route goes to Mullvad.
#   - TALPID_FIREWALL_ALLOW_INTERFACES accepts the other tunnels'
#     interfaces like loopback, by name, in, out and forwarded. Mullvad's
#     accept is not final: this host's own firewall still applies.
#   - The other VPNs' own outer packets (tailscaled's UDP and control
#     connections, OpenVPN's UDP) get Mullvad's split-tunnel mark from the
#     table below, matched by their socket marks, so they keep leaving
#     through eth0 (needs Mullvad's split-tunnel rules, i.e. a cgroup it
#     can use: it mounts net_cls itself).
#
# DNS: /etc/resolv.conf stays 10.53.0.1 (vpn-split's dnsmasq). The daemon
# runs with TALPID_DNS_MODULE=resolvconf and finds `mullvadResolvconf`
# below first on its PATH: instead of touching resolv.conf, it makes
# Mullvad's resolvers dnsmasq's default upstream while connected (through
# the tunnel), and puts vpn-split's upstream back on disconnect. Domains
# with their own server in vpn-split keep it.
{ config, lib, options, pkgs, pkgsUnstable, ... }:

let
  cfg = config.services.mullvadCoexist;
  split = config.networking.vpnSplit;
  iface = "wg0-mullvad";

  mullvad = pkgsUnstable.mullvad.overrideAttrs (old: {
    # By content, not as part of this repo's source: a commit elsewhere in
    # the repo must not rebuild Mullvad.
    patches = (old.patches or [ ]) ++ [
      (builtins.path { path = ./patches/mullvad-coexist.patch; name = "mullvad-coexist.patch"; })
    ];
  });
  # The GUI only; the daemon, CLI and mullvad-exclude are in `mullvad`.
  gui = pkgsUnstable.mullvad-vpn.override { inherit mullvad; };

  # Mullvad's conntrack mark that its firewall accepts as split-tunnelled
  # (talpid).
  splitTunnelCtMark = "0x00000f41";
  # Tailscale's mark on tailscaled's own sockets.
  tailscaleBypassMark = "0x00080000";
  tailscaleBypassMask = "0x00ff0000";

  resetUpstream = ''
    echo "server=${split.upstream}" > ${split.upstreamFile}.tmp
    mv ${split.upstreamFile}.tmp ${split.upstreamFile}
    systemctl reload dnsmasq-host
  '';

  # Called by mullvad-daemon as `resolvconf -a wg0-mullvad.mullvad` (the
  # servers as "nameserver X" lines on stdin) and `resolvconf -d
  # wg0-mullvad.mullvad -f`. A failure puts Mullvad in its blocking error
  # state, which is the safe side.
  mullvadResolvconf = pkgs.writeShellApplication {
    name = "resolvconf";
    runtimeInputs = [ pkgs.iproute2 pkgs.coreutils pkgs.gnugrep pkgs.systemd ];
    text = ''
      case "''${1:-}" in
        -a)
          servers=()
          while read -r keyword address _; do
            [ "$keyword" = nameserver ] || continue
            # Only servers reached through the tunnel. Mullvad's
            # content-blocking resolvers are 100.64.0.x, which can be
            # tailnet peers here (table 52 comes first).
            if ip -o route get "$address" | grep -q " dev ${iface} "; then
              servers+=("$address")
            else
              echo "mullvad resolvconf: $address doesn't route through ${iface}, skipped" >&2
            fi
          done
          if [ "''${#servers[@]}" -eq 0 ]; then
            echo "mullvad resolvconf: no resolver reachable through ${iface}." >&2
            echo "mullvad resolvconf: content blocking's resolvers (100.64.0.x) are tailnet peers here; turn it off." >&2
            exit 1
          fi
          printf 'server=%s\n' "''${servers[@]}" > ${split.upstreamFile}.tmp
          mv ${split.upstreamFile}.tmp ${split.upstreamFile}
          systemctl reload dnsmasq-host
          ;;
        -d)
          ${resetUpstream}
          ;;
        *)
          echo "mullvad resolvconf: unsupported call: $*" >&2
          exit 1
          ;;
      esac
    '';
  };
in
{
  options.services.mullvadCoexist = {
    enable = lib.mkEnableOption "Mullvad VPN alongside the host's other tunnels";
    rulePriority = lib.mkOption {
      type = lib.types.ints.between 1 32760;
      default = 5280;
      description = ''
        Priority of Mullvad's suppress rule (its fwmark rule gets the next
        one). Must be after every rule that has to see traffic before
        Mullvad's default route does.
      '';
    };
    allowInterfaces = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = ''
        Other tunnels' interfaces that Mullvad's firewall lets through.
        tailscale0 and the AWS VPN devices are added when those modules are
        on.
      '';
    };
    openvpnMark = lib.mkOption {
      type = lib.types.str;
      default = "0x20000000";
      description = ''
        Socket mark for the AWS VPN tunnels' OpenVPN (aws-vpn.nix
        socketMark), by which their outer packets are exempted. Must not
        share a bit with the host's other marks: vpn-split 0x02000000,
        microvm-host 0x04000000 and 0x10000000, Tailscale 0x00ff0000.
      '';
    };
  };

  config = lib.mkIf cfg.enable (lib.mkMerge [
    {
      assertions = [{
        assertion = options.networking ? vpnSplit;
        message = "services.mullvadCoexist needs the vpn-split module (its dnsmasq carries the DNS hand-over).";
      }];

      services.mullvad-vpn = {
        enable = true;
        package = mullvad;
      };
      environment.systemPackages = [ gui ];

      services.mullvadCoexist.allowInterfaces =
        lib.optional config.services.tailscale.enable config.services.tailscale.interfaceName
        ++ lib.optionals (options.services ? awsVpnSaml)
          (lib.mapAttrsToList (_: p: p.dev) config.services.awsVpnSaml.profiles)
        # WSL mirrored networking's second loopback (see wsl-host.nix):
        # without it Mullvad rejects all 127.0.0.1 traffic (EPERM).
        ++ [ "loopback0" ];

      systemd.services.mullvad-daemon = {
        environment = {
          TALPID_ROUTING_RULE_PRIORITY = toString cfg.rulePriority;
          TALPID_FIREWALL_ALLOW_INTERFACES = lib.concatStringsSep " " cfg.allowInterfaces;
          TALPID_DNS_MODULE = "resolvconf";
          # Mullvad raises arp_ignore to 2 on connect and never restores it.
          TALPID_FIREWALL_DONT_SET_ARP_IGNORE = "1";
        };
        path = lib.mkBefore [ mullvadResolvconf ];
        # A stopped daemon doesn't reset DNS (after a crash it never runs
        # the reset): give dnsmasq its normal upstream back.
        serviceConfig.ExecStopPost = "${pkgs.writeShellScript "mullvad-dns-reset" resetUpstream}";
        # Restarts keep the connection state. Without this a restart (a
        # switch that changes this unit) came back disconnected, silently.
        # `mullvad-setup prepare-restart` is what Mullvad's own packages run
        # before restarting the daemon: it saves the target state and blocks
        # until the next daemon takes over. Only for a restart job, though:
        # after a plain stop (or this module's removal) the block would stay
        # with no daemon to lift it. stopIfChanged = false makes a switch
        # restart the unit instead of stopping and starting it, so its job is
        # a restart too. A reboot needs neither: the daemon keeps its state.
        stopIfChanged = false;
        serviceConfig.ExecStop = "${pkgs.writeShellScript "mullvad-stop" ''
          if ${pkgs.systemd}/bin/systemctl list-jobs --no-legend mullvad-daemon.service \
              | ${pkgs.gnugrep}/bin/grep -qw restart; then
            exec ${mullvad}/bin/mullvad-setup prepare-restart
          fi
        ''}";
      };

      # Settings that must hold before any connect. Mullvad keeps them in
      # /etc/mullvad-vpn/settings.json; this reapplies them at every start.
      # Allow-LAN: SSH and the Windows host reach this distro over eth0's
      # private range, and containers and VMs reach the host's resolver.
      systemd.services.mullvad-settings = {
        description = "Mullvad settings this host needs";
        wantedBy = [ "mullvad-daemon.service" ];
        after = [ "mullvad-daemon.service" ];
        partOf = [ "mullvad-daemon.service" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          Restart = "on-failure";
          RestartSec = 2;
        };
        startLimitBurst = 10;
        script = ''
          # The daemon's socket appears a moment after it starts.
          for _ in $(seq 30); do
            ${mullvad}/bin/mullvad status >/dev/null 2>&1 && break
            sleep 1
          done
          ${mullvad}/bin/mullvad lan set allow
          # IPv6 through the tunnel too. Under WSL's mirrored networking this
          # side has Windows' global IPv6, which programs prefer; with IPv6
          # off in the tunnel Mullvad's firewall rejects it (no fallback for
          # ping and the like).
          ${mullvad}/bin/mullvad tunnel set ipv6 on
        '';
        path = [ pkgs.coreutils ];
      };

      networking.nftables.tables.mullvad-exempt = {
        family = "inet";
        content = ''
          # After Tailscale's iptables rule in ip mangle OUTPUT (priority
          # mangle), which sets every new connection's conntrack mark from
          # its packet mark (`ct mark set mark and 0xff0000`): run before
          # it, the exemption was overwritten on the first packet and
          # Mullvad rejected tailscaled's new DERP connections ("connection
          # refused"). Still well before Mullvad's filter (priority 0).
          chain output {
            type route hook output priority mangle + 10; policy accept;
            # tailscaled's own packets (underlay UDP, DERP, control) and
            # OpenVPN's outer packets. Their socket marks already route
            # them by the main table ahead of Mullvad's rules (Tailscale's
            # 5210, and mullvad-exempt-rules below), so they never get a
            # tunnel source address; only Mullvad's conntrack mark is
            # added. (Changing the mark here instead re-routed OpenVPN's
            # packets after the kernel had picked wg0-mullvad's source
            # address, and Mullvad's masquerade then moved them to a new
            # port, which AWS doesn't follow: the tunnels dropped.)
            meta mark & ${tailscaleBypassMask} == ${tailscaleBypassMark} counter ct mark set ${splitTunnelCtMark}
            meta mark ${cfg.openvpnMark} counter ct mark set ${splitTunnelCtMark}
          }
        '';
      };
    }

    (lib.optionalAttrs (options.services ? awsVpnSaml) {
      services.awsVpnSaml.socketMark = cfg.openvpnMark;

      # OpenVPN's marked socket uses the main table (eth0) from the first
      # route lookup, before Mullvad's rules. Harmless without Mullvad.
      systemd.services.mullvad-exempt-rules = {
        description = "Routing rule for the AWS tunnels' outer packets, ahead of Mullvad's";
        wantedBy = [ "multi-user.target" ];
        before = [ "mullvad-daemon.service" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = pkgs.writeShellScript "mullvad-exempt-rules-up" ''
            ${pkgs.iproute2}/bin/ip rule del priority ${toString (cfg.rulePriority - 5)} 2>/dev/null || true
            ${pkgs.iproute2}/bin/ip rule add fwmark ${cfg.openvpnMark} lookup main priority ${toString (cfg.rulePriority - 5)}
          '';
          ExecStop = "${pkgs.iproute2}/bin/ip rule del priority ${toString (cfg.rulePriority - 5)}";
        };
      };
    })

    (lib.optionalAttrs (options ? agentVms) {
      # VM traffic leaving through the tunnel is masqueraded like on the
      # other VPN interfaces.
      agentVms.vpnInterfaces = [ iface ];
    })
  ]);
}
