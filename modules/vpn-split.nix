# Two networks behind one address block, told apart by name. Typical case:
# a VPN (AWS Client VPN, OpenVPN, Windows' own client) and a Tailscale subnet
# route both use, say, 10.20.0.0/16, and their hosts' addresses interleave, so
# routing by subnet can't separate them. networking.vpnSplit routes by the
# name a program looked up instead:
#
#   - A host dnsmasq (127.0.0.1 and 10.53.0.1) resolves everything. When a
#     name listed under tailscale.names resolves, dnsmasq adds the address to
#     the nft set tsdns before it answers, so the set is filled before the
#     program's first packet. Names under main.names fill maindns the same way.
#   - A new connection into the range whose address is in a Tailscale set
#     gets a conntrack mark. Every packet of it carries the mark, so the
#     connection keeps its route even after the set entry expires.
#   - ip rule: marked packets use Tailscale's table 52, or are unreachable
#     when tailscaled is down. They fail closed and never fall through to the
#     other network.
#   - ip rule: unmarked traffic to the range uses the main table (the other
#     VPN's tunnel), ahead of Tailscale's own catch-all rule (5270).
#   - A new unmarked connection into the range whose address is in neither
#     set is logged as "vpn-split-unknown:" and, with unknownPolicy =
#     "reject", refused (EHOSTUNREACH). So a Tailscale-side service missing
#     from tailscale.names fails with a log line instead of reaching the
#     other network.
#   - Forwarded traffic is marked the same way before its route is chosen,
#     for rootful Docker containers (which resolve through dnsmasq-host) and
#     for agent VMs granted access.tailscaleNames (microvm-host.nix). Other
#     VMs can't reach private ranges at all.
#   - The mark is set after the kernel picked a source address, so marked
#     packets leaving through tailscale0 are masqueraded to the tailnet
#     address.
#
# Names that are public records pointing to private addresses resolve
# through any upstream; dnsmasq only records the answers. A private zone
# needs its resolver in tailscale.resolvers (whose addresses must be in
# tailscale.addresses, since dnsmasq's own queries skip DNS).
#
# A collision, one address used by both networks, goes to Tailscale until a
# day after the last new Tailscale connection to it. A program that skips
# dnsmasq (a bare IP, its own DNS over HTTPS) hits the unknown check, unless
# the address was resolved here within the last day. Certificate checks are
# the second line.
#
# Rule priorities sit between Tailscale's fwmark rules (5210-5250), which
# its own packets need, and its catch-all lookup 52 at 5270.
{ config, lib, pkgs, ... }:

let
  cfg = config.networking.vpnSplit;

  mark = "0x02000000";
  # Tailscale's mark on its own sockets' packets, so they skip table 52.
  tailscaleBypassMark = "0x00080000";
  # Set by modules/microvm-host.nix on packets from agent VMs granted
  # access.tailscaleNames.
  agentTailscaleMark = "0x04000000";
  # Rootful Docker's bridges (dev-host.nix: bip and default-address-pools).
  # Rootless containers leave through slirp4netns as host sockets, so the
  # output chain already covers them.
  dockerRootful = [ "10.210.0.0/24" "10.211.0.0/16" ];
  # dnsmasq-host's address for containers (both Docker daemons, dev-host.nix).
  # Docker won't pass on a loopback nameserver (it substitutes Google's, which
  # bypasses the sets), and rootless containers can't reach the host's
  # 127.0.0.1. On lo, so it exists without any bridge; 10.53/16 is unused.
  containerResolver = "10.53.0.1";

  setElements = xs: lib.optionalString (xs != [ ]) "elements = { ${lib.concatStringsSep ", " xs} }";
  nftset = names: set: lib.optionalString (names != [ ])
    "nftset=/${lib.concatStringsSep "/" names}/4#inet#vpn-split#${set}";

  upstreamFile = "/run/dnsmasq-host/upstream.conf";

  # A reload of nftables (any rebuild that changes a table) recreates the
  # tables, and the addresses dnsmasq learned are gone. An app that keeps
  # a resolved address (pgbouncer) would then send Tailscale-side traffic
  # the main way until it looks the name up again. So the reload saves the
  # learned sets first and puts their entries back after, each with the
  # lifetime it had left.
  learnedSets = [ "tsdns" "maindns" ];
  savedSets = "/run/vpn-split-learned.json";
  saveLearnedSets = pkgs.writeShellScript "vpn-split-save-sets" ''
    ${pkgs.nftables}/bin/nft -j list table inet vpn-split > ${savedSets}.tmp 2>/dev/null \
      && mv ${savedSets}.tmp ${savedSets} || rm -f ${savedSets}.tmp
    exit 0
  '';
  restoreLearnedSets = pkgs.writeShellScript "vpn-split-restore-sets" ''
    [ -s ${savedSets} ] || exit 0
    ${pkgs.jq}/bin/jq -r --argjson sets '${builtins.toJSON learnedSets}' '
      .nftables[] | select(.set) | .set | select(.name as $n | $sets | index($n))
      | .name as $n | (.elem // [])[] | .elem
      | select(type == "object" and .expires > 0)
      | "add element inet vpn-split \($n) { \(.val) timeout \(.expires)s }"
    ' ${savedSets} > ${savedSets}.nft || exit 0
    n=$(wc -l < ${savedSets}.nft)
    if [ "$n" -gt 0 ]; then
      ${pkgs.nftables}/bin/nft -f ${savedSets}.nft \
        && echo "vpn-split: restored $n learned address(es) after the reload" \
        || echo "vpn-split: could not restore the learned addresses" >&2
    fi
    rm -f ${savedSets} ${savedSets}.nft
    exit 0
  '';

  dnsmasqConf = pkgs.writeText "dnsmasq-host.conf" ''
    port=53
    # ${containerResolver}: for containers (see containerResolver). Added to
    # lo by vpn-split-rules, hence bind-dynamic.
    listen-address=127.0.0.1,${containerResolver}
    bind-dynamic
    no-resolv
    no-poll
    no-negcache
    cache-size=1000
    # The default upstream (cfg.upstream) is in a file that other modules
    # may rewrite at runtime, then SIGHUP dnsmasq (mullvad.nix, while its
    # tunnel is up). Domain servers below still win for their domains.
    servers-file=${upstreamFile}
    ${lib.concatStringsSep "\n" (lib.mapAttrsToList (domain: server: "server=/${domain}/${server}")
      (cfg.tailscale.resolvers // cfg.resolvers))}
    ${nftset cfg.tailscale.names "tsdns"}
    ${nftset cfg.main.names "maindns"}
  '';

  # Local bridges whose forwarded traffic gets marked: the agent VMs
  # (microvm-host.nix) and rootful Docker. NixOS's reverse-path filter runs
  # after the marking and looks up the *source* with the packet's mark;
  # without these rules that lookup hits 5260/5261 and drops the packet.
  # Never split destinations, so main is always right for them.
  localBridges = [ "10.42.0.0/24" ] ++ dockerRootful;

  rules = map (net: "to ${net} lookup main priority 5255") localBridges ++ [
    "fwmark ${mark}/${mark} lookup 52 priority 5260"
    "fwmark ${mark}/${mark} unreachable priority 5261"
  ] ++ lib.optional cfg.cutover "to ${cfg.range} lookup main priority 5265";
  ip = "${pkgs.iproute2}/bin/ip";
in
{
  options.networking.vpnSplit = {
    range = lib.mkOption {
      type = lib.types.str;
      example = "10.20.0.0/16";
      description = "The address block both networks use.";
    };
    cutover = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Stage 2 of a rollout. Off: the sets fill and marked traffic routes
        through Tailscale, but the rest of the range still goes wherever it
        went before (usually Tailscale's table 52). On: unmarked traffic to
        the range takes the main table, and /etc/resolv.conf points only at
        the host dnsmasq. A second nameserver would let a lookup skip the
        sets.
      '';
    };
    upstream = lib.mkOption {
      type = lib.types.str;
      default = "10.255.255.254";
      description = "dnsmasq's upstream. The default is WSL's DNS proxy (Windows DNS).";
    };
    upstreamFile = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = upstreamFile;
      description = ''
        dnsmasq's servers-file with the default upstream. Written with
        `server=''${upstream}` at boot (when missing); another module may
        rewrite it and then `systemctl reload dnsmasq-host`.
      '';
    };
    resolvers = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = { "headscale.example.com" = "10.255.255.254"; };
      description = ''
        Per-domain dnsmasq servers that override tailscale.resolvers, e.g. to
        resolve a Headscale control server publicly when it sits inside a
        private zone: tailscaled's own sockets (outside table 52) can't
        reach a private answer.
      '';
    };
    unknownPolicy = lib.mkOption {
      type = lib.types.enum [ "log" "reject" ];
      default = "log";
      description = ''
        A new unmarked connection into the range whose address isn't in the
        main sets either. "log": log it as "vpn-split-unknown:" and let it
        through. "reject": refuse it (EHOSTUNREACH) and log it as
        "vpn-split-unknown-rejected:". Both match
        `journalctl _TRANSPORT=kernel -g vpn-split-unknown` (all boots;
        `journalctl -k` reads only the current one). Roll out with "log"
        first to find names missing from main.names.
      '';
    };
    tailscale = {
      names = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "example.com" "abcdefgh1234.us-east-1.rds.amazonaws.com" ];
        description = ''
          Domains (with their subdomains) whose addresses go through
          Tailscale. Only answers inside the range matter. AWS-owned names
          match well by account tag, the part of the hostname shared by
          every resource of one account and region.
        '';
      };
      addresses = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Addresses that go through Tailscale without a lookup, such as the private zone's resolver.";
      };
      resolvers = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = { };
        example = { "dev.example.com" = "10.20.0.2"; };
        description = "Private zones and their resolvers on the Tailscale side.";
      };
      maxSegmentSize = lib.mkOption {
        type = lib.types.nullOr (lib.types.ints.between 536 1240);
        default = null;
        example = 1160;
        description = ''
          Clamp TCP through tailscale0 to this MSS, both ways: outgoing SYNs
          (what the far side sends) and incoming SYN-ACKs (what this host
          and its VMs send). Null clamps outgoing SYNs to tailscale0's MTU
          only. For a Tailscale direct path whose MTU is below what
          Tailscale assumes (1280 inside): full-size packets are lost while
          handshakes and pings pass. Over WSL's NAT and Wi-Fi it varies.
        '';
      };
    };
    main = {
      names = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Domains whose addresses are expected on the main side; see unknownPolicy.";
      };
      addresses = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Main-side addresses used without a name. A bare IP into that network should be rare and deliberate.";
      };
    };
  };

  config = {
    networking.nftables.tables.vpn-split = {
      family = "inet";
      content = ''
        set tsstatic {
          type ipv4_addr
          ${setElements cfg.tailscale.addresses}
        }
        # Entries expire a day after their last new connection: dnsmasq
        # doesn't re-add on cache hits, so use refreshes them instead.
        set tsdns {
          type ipv4_addr
          flags dynamic, timeout
          timeout 1d
        }
        set mainstatic {
          type ipv4_addr
          ${setElements cfg.main.addresses}
        }
        # Like tsdns.
        set maindns {
          type ipv4_addr
          flags dynamic, timeout
          timeout 1d
        }

        # Marks connections to Tailscale-side addresses; the rest of the
        # range goes to the main side, if check-unknown lets it.
        chain mark-ts {
          ct state new ip daddr @tsstatic counter ct mark set ct mark or ${mark}
          ct state new ip daddr @tsdns counter update @tsdns { ip daddr timeout 1d } ct mark set ct mark or ${mark}
          ct mark and ${mark} == ${mark} meta mark set meta mark or ${mark}
        }

        # This host's own connections.
        chain output {
          type route hook output priority mangle; policy accept;
          ip daddr != ${cfg.range} return
          jump mark-ts
        }

        # Forwarded connections, before their route is chosen: rootful Docker
        # containers, and agent VMs granted access.tailscaleNames. Other VMs
        # are never marked; microvm-host.nix drops their traffic to private
        # ranges.
        chain prerouting {
          type filter hook prerouting priority mangle; policy accept;
          ip daddr != ${cfg.range} return
          ip saddr { ${lib.concatStringsSep ", " dockerRootful} } jump mark-ts
          meta mark and ${agentTailscaleMark} == ${agentTailscaleMark} jump mark-ts
        }

        # New unmarked connections into the range (ct state new and the daddr
        # test are the callers'). Runs after the marking, at filter priority.
        chain check-unknown {
          ct mark and ${mark} == ${mark} return
          ip daddr @mainstatic return
          ip daddr @maindns update @maindns { ip daddr timeout 1d } return
          # tailscaled's own packets (its bypass mark): direct-path probes to
          # a peer's private address, such as a subnet router's address
          # inside its VPC. That path works only inside the VPC; from here it
          # would land on the main side. The peer stays reachable on its
          # public address. Refused under either policy, and not logged (one
          # every few seconds).
          meta mark & ${tailscaleBypassMark} == ${tailscaleBypassMark} counter reject with icmpx admin-prohibited
          # The prefix says what happened: "vpn-split-unknown-rejected: "
          # under "reject" (the connection failed with EHOSTUNREACH),
          # "vpn-split-unknown: " under "log" (it went through).
          limit rate 20/minute burst 20 packets log prefix "vpn-split-unknown${lib.optionalString (cfg.unknownPolicy == "reject") "-rejected"}: " level warn
          counter${lib.optionalString (cfg.unknownPolicy == "reject") " reject with icmpx admin-prohibited"}
        }

        chain filter-output {
          type filter hook output priority filter; policy accept;
          ip daddr ${cfg.range} ct state new jump check-unknown
        }

        # Rootful Docker, and agent VMs granted a network in the range
        # (microvm-host.nix drops the other VMs' private traffic on its own).
        chain filter-forward {
          type filter hook forward priority filter; policy accept;
          ip daddr ${cfg.range} ct state new jump check-unknown
        }

        # Fail closed even without the routing rules (their unit stopped or
        # failed): a marked packet leaves through tailscale0 or not at all.
        # TCP segments are clamped to the route actually taken: the MSS was
        # chosen with the first route lookup, before the mark existed.
        chain guard {
          type filter hook postrouting priority filter; policy accept;
          meta mark and ${mark} != ${mark} return
          oifname != "tailscale0" counter drop
          tcp flags syn / syn,rst counter tcp option maxseg size set rt mtu
          ${lib.optionalString (cfg.tailscale.maxSegmentSize != null) "tcp flags syn / syn,rst tcp option maxseg size > ${toString cfg.tailscale.maxSegmentSize} counter tcp option maxseg size set ${toString cfg.tailscale.maxSegmentSize}"}
        }
      '' + lib.optionalString (cfg.tailscale.maxSegmentSize != null) ''

        # The other half of maxSegmentSize: SYN-ACKs coming back through
        # tailscale0 set the segment size this host and its VMs send.
        chain clamp-in {
          type filter hook prerouting priority mangle; policy accept;
          iifname "tailscale0" tcp flags syn,ack / syn,ack,rst tcp option maxseg size > ${toString cfg.tailscale.maxSegmentSize} counter tcp option maxseg size set ${toString cfg.tailscale.maxSegmentSize}
        }
      '' + ''

        chain postrouting {
          type nat hook postrouting priority srcnat; policy accept;
          oifname "tailscale0" meta mark and ${mark} == ${mark} counter masquerade
        }
      '';
    };

    # Stage 2: this host resolves through dnsmasq-host, and only through it.
    # A second nameserver would let a lookup skip the sets and send a
    # Tailscale-side name to the main side.
    wsl.wslConf.network.generateResolvConf = lib.mkIf cfg.cutover false;
    # containerResolver, not 127.0.0.1: under WSL's mirrored networking,
    # queries to 127.0.0.1 go out through loopback0 to Windows and back;
    # 10.53.0.1 is the same dnsmasq, on lo.
    networking.nameservers = lib.mkIf cfg.cutover [ containerResolver ];
    # While WSL managed it, /etc/resolv.conf was a link to /mnt/wsl/resolv.conf,
    # which every WSL distro shares. openresolv writes through that link (and
    # its chgrp/chmod follow it). Two units run it (resolvconf and
    # network-local-commands), in no guaranteed order during a switch, so the
    # link goes in activation, which runs before either, at boot too.
    system.activationScripts.resolvconfUnlinkWsl = lib.mkIf cfg.cutover {
      deps = [ "etc" ];
      text = ''
        # An empty file (glibc then uses 127.0.0.1) that resolvconf fills.
        if [ -L /etc/resolv.conf ]; then
          rm /etc/resolv.conf
          : > /etc/resolv.conf
        fi
      '';
    };

    # Containers resolve through dnsmasq-host too, at containerResolver, so
    # their lookups fill the sets and their connections are split like the
    # host's. Docker won't pass on the host's 127.0.0.1; it substitutes
    # Google's DNS, which skips the sets.
    virtualisation.docker.daemon.settings.dns = lib.mkIf config.virtualisation.docker.enable [ containerResolver ];
    virtualisation.docker.rootless.daemon.settings.dns =
      lib.mkIf config.virtualisation.docker.rootless.enable [ containerResolver ];
    # Rootful queries from the default bridge arrive as input on docker0;
    # from user-defined networks (10.211.0.0/16, br-* interfaces) Docker's
    # embedded resolver may send them from the container's own namespace.
    # Both need port 53.
    networking.firewall.interfaces.docker0 = lib.mkIf config.virtualisation.docker.enable {
      allowedUDPPorts = [ 53 ];
      allowedTCPPorts = [ 53 ];
    };
    networking.firewall.extraInputRules = lib.mkIf config.virtualisation.docker.enable ''
      ip saddr 10.211.0.0/16 meta l4proto { tcp, udp } th dport 53 accept
    '';

    # networkd removes routing rules it didn't create, which would include
    # these and Tailscale's.
    systemd.network.config.networkConfig.ManageForeignRoutingPolicyRules = false;

    systemd.services.vpn-split-rules = {
      description = "Routing rules for the Tailscale / VPN split, and the container resolver address";
      wantedBy = [ "multi-user.target" ];
      after = [ "systemd-networkd.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = pkgs.writeShellScript "vpn-split-rules-up" (
          lib.concatMapStrings (r: ''
            ${ip} rule del ${r} 2>/dev/null || true
            ${ip} rule add ${r}
          '') rules
          + ''
            ${ip} addr replace ${containerResolver}/32 dev lo
          ''
        );
        ExecStop = pkgs.writeShellScript "vpn-split-rules-down" (
          lib.concatMapStrings (r: ''
            ${ip} rule del ${r} 2>/dev/null || true
          '') rules
          + ''
            ${ip} addr del ${containerResolver}/32 dev lo 2>/dev/null || true
          ''
        );
      };
    };

    # The host's resolver. Separate from services.dnsmasq, which serves the
    # MicroVMs on br-agents (microvm-host.nix).
    systemd.services.nftables.serviceConfig.ExecReload = lib.mkMerge [
      (lib.mkBefore [ saveLearnedSets ])
      (lib.mkAfter [ restoreLearnedSets ])
    ];

    systemd.services.dnsmasq-host = {
      description = "DNS resolver for this host, feeding the VPN split";
      wantedBy = [ "multi-user.target" ];
      after = [ "network.target" "nftables.service" ];
      wants = [ "nftables.service" "nss-lookup.target" ];
      before = [ "nss-lookup.target" ];
      # A reload of nftables recreates the sets empty; drop the cache so the
      # next lookups fill them again.
      unitConfig.ReloadPropagatedFrom = [ "nftables.service" ];
      serviceConfig = {
        # Kept across restarts (a switch restarts dnsmasq), so an upstream
        # set at runtime stays; only written when missing, i.e. at boot.
        RuntimeDirectory = "dnsmasq-host";
        RuntimeDirectoryPreserve = true;
        ExecStartPre = pkgs.writeShellScript "dnsmasq-host-upstream" ''
          [ -e ${upstreamFile} ] || echo "server=${cfg.upstream}" > ${upstreamFile}
        '';
        ExecStart = "${pkgs.dnsmasq}/bin/dnsmasq --keep-in-foreground --conf-file=${dnsmasqConf}";
        ExecReload = "${pkgs.coreutils}/bin/kill -HUP $MAINPID";
        Restart = "always";
        RestartSec = 2;
      };
    };
  };
}
