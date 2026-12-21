# Host side of the agent sandbox VMs: bridge, NAT, egress observability, and
# reachability from Windows.
#
# Counterpart to lib/mkAgentVm.nix. The host sets agentVms.registry (see
# vms/registry.nix in a host config) and builds each VM from the same
# attrset with lib.mkAgentVm, so each VM's `id` is declared exactly once.
{ config, lib, pkgs, inputs, ... }:

let
  cfg = config.agentVms;
  registry = cfg.registry;
  subnet = "10.42.0";
  bridge = "br-agents";

  # 10.42.0.0/24 was picked because it is free on this host. Note virbr0 holds
  # 192.168.122.0/24 as stale leftover state from a libvirtd that is no longer
  # enabled -- do not reuse that range.
  hostIp = "${subnet}.1";

  guestIp = vm: "${subnet}.${toString vm.id}";
  sshPort = vm: vm.hostSshPort or (2200 + vm.id);

  # Network access beyond the public internet, granted per VM in the
  # registry (`access`). Off by default. A change takes a switch, not a VM
  # restart: these are host-side firewall rules.
  accessOf = vm: { tailscaleNames = false; networks = [ ]; ports = [ ]; } // (vm.access or { });
  ipsWhere = pred: lib.mapAttrsToList (_: guestIp) (lib.filterAttrs (_: vm: pred (accessOf vm)) registry);
  tailscaleNameIps = ipsWhere (a: a.tailscaleNames);
  namedNetworks = cfg.networks;
  ipsWithNetwork = net: ipsWhere (a: lib.elem net a.networks);
  portGrants = lib.concatLists (lib.mapAttrsToList
    (_: vm: map (port: "${guestIp vm} . ${toString port}") (accessOf vm).ports) registry);
  exposedPorts = lib.unique (lib.concatLists (lib.mapAttrsToList (_: vm: (accessOf vm).ports) registry));
  setElements = xs: lib.optionalString (xs != [ ]) "elements = { ${lib.concatStringsSep ", " xs} }";
  # Read by modules/vpn-split.nix: route this VM's connections to the names
  # it sends through Tailscale, as the host's own.
  agentTailscaleMark = "0x04000000";
  # Read by the host firewall (extraInputRules below): this VM may reach
  # this port on ${hostIp}.
  agentPortMark = "0x10000000";
  # vpn-split.nix's mark for connections through Tailscale.
  tailscaleRouteMark = "0x02000000";
in
{
  imports = [ inputs.microvm.nixosModules.host ];

  options.agentVms = {
    registry = lib.mkOption {
      type = lib.types.attrsOf lib.types.attrs;
      default = { };
      description = ''
        The agent VMs, by name: the same attrset the flake passes to
        lib.mkAgentVm. Here it drives the host side (bridge ports, socket
        proxies, firewall grants, microvm.vms).
      '';
    };
    flake = lib.mkOption {
      type = lib.types.raw;
      description = "The flake whose nixosConfigurations hold agent-<name> for every VM in the registry.";
    };
    updateFlake = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "git+file:///home/nixos/nixos-config";
      description = "Passed to microvm.vms.<name>.updateFlake.";
    };
    networks = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      description = ''
        Private networks a VM can be granted by name (access.networks). Each
        is reached as you: your VPN sessions, your tailnet node, your
        address. Anything private not listed (other 10.x, 169.254/16) is
        never reachable. Add VPN ranges here; names routed by
        networking.vpnSplit go by access.tailscaleNames instead.
      '';
    };
    warnNetworks = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "prod" ];
      description = "Networks whose grant warns at build (production, say).";
    };
    vpnInterfaces = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = ''
        Interfaces besides the uplink and tailscale0 that granted traffic
        leaves through (VPN tunnels). VM traffic is masqueraded on them.
      '';
    };
  };

  config = {
  agentVms.vpnInterfaces = [ "tailscale0" ];
  agentVms.networks = {
    # Your LAN (and phone hotspots that use 192.168.x).
    "lan" = "192.168.0.0/16";
    # Under WSL's NAT: the Windows host and the NAT subnet (eth0's /20),
    # plus Windows' own VPN adapters. Under mirrored networking the Windows
    # host shares the LAN address ("lan"); this range then holds no Windows
    # address (the AWS tunnels' /27s fall inside it).
    "windows" = "172.16.0.0/12";
    # Other tailnet nodes, not the networks they route.
    "tailnet" = "100.64.0.0/10";
  };

  ###########################################################################
  # VM lifecycle
  ###########################################################################

  # Each VM is taken from agentVms.flake's nixosConfigurations.agent-<name>.
  microvm.vms = lib.mapAttrs' (name: _vm: {
    name = "agent-${name}";
    value = {
      inherit (cfg) flake updateFlake;
      # Manual start: these are per-project sandboxes, not boot-time
      # services.  systemctl start microvm@agent-example
      # Per VM: its default (true) adds it to microvm.autostart, a list that
      # merges, so `microvm.autostart = [ ]` alone didn't keep it out of
      # microvms.target.
      autostart = false;
    };
  }) registry;

  ###########################################################################
  # Bridge
  ###########################################################################

  # systemd.network.enable rather than networking.useNetworkd: networkd only
  # manages links it explicitly matches, so WSL's eth0 is left alone. Turning
  # on useNetworkd would make networkd authoritative for every interface.
  systemd.network.enable = true;

  # Silences (and avoids) the "both networkd and dhcpcd may manage the same
  # interfaces ... can lead to loss of networking" warning that the above
  # otherwise triggers. Safe here: WSL configures eth0 itself and dhcpcd is
  # not running.
  networking.useDHCP = false;

  # networkd-wait-online waits for every link networkd manages, and
  # br-agents has no carrier until a VM starts, so it always ran into its
  # 2 minute timeout. Anything wanting network-online.target (dockerd does)
  # hung that long. WSL brings eth0 up before systemd, so there is nothing
  # to wait for.
  systemd.network.wait-online.enable = false;

  # systemd.network.enable turns systemd-resolved on by default (verified:
  # flipping networkd off flips resolved off). Resolved would take over
  # /etc/resolv.conf, which WSL generates -- exactly the breakage that cost us
  # DNS on the first switch attempt. Nothing here needs it.
  services.resolved.enable = false;

  systemd.network.netdevs."20-${bridge}" = {
    netdevConfig = {
      Name = bridge;
      Kind = "bridge";
    };
  };

  systemd.network.networks."20-${bridge}" = {
    matchConfig.Name = bridge;
    address = [ "${hostIp}/24" ];
    networkConfig.ConfigureWithoutCarrier = true;
  };

  # microvm.nix creates the TAP device but does not attach it to anything;
  # this is what puts it on the bridge. The name comes from
  # microvm.interfaces.*.id, which mkAgentVm sets to vm-<name>.
  systemd.network.networks."25-vm-taps" = {
    matchConfig.Name = "vm-*";
    networkConfig.Bridge = bridge;
  };

  ###########################################################################
  # Egress: NAT out through whichever interface the route picks
  ###########################################################################

  # No externalInterface: VM traffic is masqueraded on every interface it
  # leaves by. Under WSL's NAT that was eth0; mirrored networking names its
  # interfaces after Windows' adapters (the Wi-Fi came up as eth1 on one
  # boot), so a fixed name breaks.
  networking.nat = {
    enable = true;
    internalInterfaces = [ bridge ];
    externalInterface = null;
  };

  ###########################################################################
  # Observability (stage one: who talked to what)
  ###########################################################################

  # nftables backend, so the egress table below can coexist with the ordinary
  # firewall. allowedTCPPorts and friends keep working -- NixOS reimplements
  # the same firewall on nftables.
  networking.nftables.enable = true;

  networking.nftables.tables.agent-egress = {
    family = "inet";
    content = ''
      # Granted in the registry (`access`); see accessOf above.
      set access-tailscale-names {
        type ipv4_addr
        ${setElements tailscaleNameIps}
      }
${lib.concatMapStrings (net: ''
      set net-${net} {
        type ipv4_addr
        ${setElements (ipsWithNetwork net)}
      }
'') (lib.attrNames namedNetworks)}
      set access-ports {
        type ipv4_addr . inet_service
        ${setElements portGrants}
      }
      # Everything that isn't the public internet: the VPNs, the tailnet,
      # the LAN, the Windows host and WSL's NAT subnet.
      set private-ranges {
        type ipv4_addr
        flags interval
        elements = { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10, 169.254.0.0/16 }
      }

      # Before vpn-split.nix's prerouting chain (priority mangle).
      chain prerouting {
        type filter hook prerouting priority mangle - 10; policy accept;
        iifname "${bridge}" ip saddr @access-tailscale-names meta mark set meta mark or ${agentTailscaleMark}
      }

      # Before the host firewall's input chain, which accepts the mark.
      chain input {
        type filter hook input priority filter - 10; policy accept;
        iifname "${bridge}" ip saddr . tcp dport @access-ports meta mark set meta mark or ${agentPortMark}
      }

      chain forward {
        type filter hook forward priority filter; policy accept;

        # Log every new connection leaving a sandbox. Internet egress is
        # deliberately observe-only: buduroiu tried strict allowlisting
        # first and retreated to logging because SNI-based interception
        # proved brittle. No `accept` here: it would end the chain before
        # the rules below.
        iifname "${bridge}" ct state new \
          log prefix "agent-egress: " level info

        # Sandboxes must not talk to each other.
        iifname "${bridge}" oifname "${bridge}" drop

        # Private ranges only by grant. A VM with access.tailscaleNames has
        # vpn-split's mark on those connections by now; the rest is per
        # network.
        iifname "${bridge}" ip daddr @private-ranges meta mark and ${tailscaleRouteMark} == ${tailscaleRouteMark} accept
${lib.concatStrings (lib.mapAttrsToList (net: range: ''
        iifname "${bridge}" ip daddr ${range} ip saddr @net-${net} accept
'') namedNetworks)}
        iifname "${bridge}" ip daddr @private-ranges \
          counter log prefix "agent-private-drop: " level info drop
      }

      # networking.nat below masquerades on every interface already; this
      # names the tunnels (agentVms.vpnInterfaces) explicitly as well.
      chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        iifname "${bridge}" oifname { ${lib.concatMapStringsSep ", " (i: ''"${i}"'') cfg.vpnInterfaces} } masquerade
      }
    '';
  };

  # Domain-level visibility. Packet logs only give addresses; the guests point
  # their resolver here (mkAgentVm sets dns = 10.42.0.1) so every lookup lands
  # in the journal.
  services.dnsmasq = {
    enable = true;

    # CRITICAL on WSL. The default (true) sets networking.nameservers to
    # 127.0.0.1 *and* enables systemd-resolved, which overwrites the
    # /etc/resolv.conf that WSL generates. When dnsmasq then failed to start,
    # the host lost DNS entirely. This dnsmasq serves the sandboxes only; it
    # must never become the host's resolver.
    resolveLocalQueries = false;

    settings = {
      # bind-dynamic rather than bind-interfaces: the bridge may not exist yet
      # when dnsmasq starts, and this copes with it appearing later.
      bind-dynamic = true;
      interface = bridge;
      # Without this dnsmasq also binds loopback, where WSL's own DNS proxy
      # already holds 10.255.255.254:53 -- "Address already in use", and
      # dnsmasq dies. Verified: with except-interface it binds only 10.42.0.1.
      except-interface = "lo";
      log-queries = true;
      # Do not serve the host's own /etc/hosts to the sandboxes.
      no-hosts = true;
      cache-size = 0;
    };
  };

  # DNS from the sandboxes, and forwarding for the NAT above.
  networking.firewall.interfaces.${bridge} = {
    allowedUDPPorts = [ 53 ];
    allowedTCPPorts = [ 53 ];
  };

  ###########################################################################
  # Reachability from Windows
  ###########################################################################

  # A real listening socket, not a DNAT rule: Windows reaches sockets
  # listening inside the WSL VM, and a netfilter rule is not one. VS Code
  # Remote-SSH on Windows then targets localhost:<port>. On 127.0.0.1: under
  # WSL's mirrored networking Windows' 127.0.0.1 reaches it through loopback0
  # (trusted in wsl-host.nix) and the LAN doesn't. Under NAT the localhost
  # relay arrived on eth0, which needed 0.0.0.0 and an open port.
  systemd.sockets = lib.mapAttrs'
    (name: vm: {
      name = "agent-ssh-${name}";
      value = {
        description = "SSH proxy socket for agent VM ${name}";
        listenStreams = [ "127.0.0.1:${toString (sshPort vm)}" ];
        wantedBy = [ "sockets.target" ];
      };
    })
    registry
  # Host ports granted to VMs (access.ports): ${hostIp}:<port> proxies to
  # 127.0.0.1:<port>, where a local service or a `kubectl port-forward`
  # listens. The firewall decides which VM may use which port.
  // lib.listToAttrs (map
    (port: lib.nameValuePair "agent-port-${toString port}" {
      description = "Host port ${toString port}, for agent VMs granted it";
      listenStreams = [ "${hostIp}:${toString port}" ];
      # br-agents may not have its address yet at boot.
      socketConfig.FreeBind = true;
      wantedBy = [ "sockets.target" ];
    })
    exposedPorts);

  systemd.services = lib.mapAttrs'
    (name: vm: {
      name = "agent-ssh-${name}";
      value = {
        description = "SSH proxy for agent VM ${name}";
        requires = [ "agent-ssh-${name}.socket" ];
        after = [ "agent-ssh-${name}.socket" ];
        serviceConfig = {
          ExecStart = "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd ${guestIp vm}:22";
          # Socket-activated: no point starting before something connects, and
          # the VM may not be running yet.
          Type = "notify";
        };
      };
    })
    registry
  // lib.listToAttrs (map
    (port: lib.nameValuePair "agent-port-${toString port}" {
      description = "Proxy agent VMs to host port ${toString port}";
      requires = [ "agent-port-${toString port}.socket" ];
      after = [ "agent-port-${toString port}.socket" ];
      serviceConfig = {
        ExecStart = "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd 127.0.0.1:${toString port}";
        Type = "notify";
      };
    })
    exposedPorts);

  # A port granted to one VM, marked by agent-egress's input chain. Other
  # VMs (and everything else) still meet the firewall.
  networking.firewall.extraInputRules = ''
    meta mark and ${agentPortMark} == ${agentPortMark} accept
  '';

  # A typo in a grant must not pass silently (nor the old `private` flag,
  # which granted every network at once).
  assertions = lib.mapAttrsToList (name: vm: {
    assertion =
      lib.all (k: lib.elem k [ "tailscaleNames" "networks" "ports" ]) (lib.attrNames (vm.access or { }))
      && lib.all (n: namedNetworks ? ${n}) (accessOf vm).networks;
    message = "agentVms.registry, agent ${name}: `access` takes tailscaleNames, networks and ports; "
      + "networks must be among: ${lib.concatStringsSep ", " (lib.attrNames namedNetworks)}.";
  }) registry;
  warnings = lib.concatLists (lib.mapAttrsToList (name: vm:
    map (net: "agent VM ${name} can reach ${net} (access.networks), which agentVms.warnNetworks flags, as you.")
      (lib.intersectLists cfg.warnNetworks (accessOf vm).networks)
  ) registry);

  ###########################################################################
  # Per-VM host state
  ###########################################################################

  # SSH host keys must exist before first boot; sshd generates into this
  # directory and the VM then keeps a stable identity across reboots.
  # Owned by microvm:kvm because that is the user microvm@.service runs as.
  # Volume images are NOT here -- they use relative paths so they land in
  # /var/lib/microvms/<vm>, which microvm.nix creates with the right owner.
  systemd.tmpfiles.rules =
    [ "d /var/lib/agent-vms 0755 root root -" ]
    ++ lib.concatMap
      (name: [
        "d /var/lib/agent-vms/${name} 0700 microvm kvm -"
        "d /var/lib/agent-vms/${name}/ssh-host-keys 0700 microvm kvm -"
      ])
      (lib.attrNames registry);
  };
}
