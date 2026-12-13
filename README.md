# nixos-wsl-workstation

NixOS modules for a developer workstation on [NixOS-WSL](https://github.com/nix-community/NixOS-WSL):
a KDE Plasma 6 desktop over RDP, composited on the Windows GPU; sandbox
MicroVMs for coding agents; AWS Client VPN with SAML sign-in through Windows;
and a name-based split for two VPNs that share one address block.

This is a personal configuration published as a library. It works on my
machine (Intel graphics on WSL 2.7 and later); expect to adapt
things. Most modules assume the default NixOS-WSL user, `nixos`.

## Modules

| Output | File | What it does |
| --- | --- | --- |
| `nixosModules.base` | `modules/base.nix` | nix settings, binary caches, sshd hardening, fish; shared with the agent VMs |
| `nixosModules.wsl-host` | `modules/wsl-host.nix` | Windows GPU libraries, interop, a guard for the binfmt_misc table all distros share, sudo that always asks (with a popup for callers without a terminal), nix-ld, gc |
| `nixosModules.plasma-rdp` | `modules/plasma-rdp.nix` | Plasma 6 on KWin's virtual backend, served by a patched krdp; see below |
| `nixosModules.wslg-desktop` | `modules/wslg-desktop.nix` | Secret service and Windows-toast notifications for WSLg apps |
| `nixosModules.dev-host` | `modules/dev-host.nix` | Docker (rootless by default, rootful behind sudo), Tailscale's daemon, AppImages |
| `nixosModules.microvm-host` | `modules/microvm-host.nix` | Host side of the agent VMs: bridge, NAT, egress logging, per-VM grants (`agentVms.*`) |
| `nixosModules.aws-vpn` | `modules/aws-vpn.nix` | AWS Client VPN on OpenVPN with the SAML patch, signing in through Windows' Firefox (`services.awsVpnSaml.*`) |
| `nixosModules.vpn-split` | `modules/vpn-split.nix` | One address block split between Tailscale and another VPN by DNS name (`networking.vpnSplit.*`) |
| `nixosModules.mullvad` | `modules/mullvad.nix` | Mullvad VPN, patched to coexist with Tailscale, vpn-split and the AWS tunnels; DNS through the tunnel via vpn-split's dnsmasq (`services.mullvadCoexist.*`) |
| `homeModules.common` | `home/common.nix` | The home-manager environment shared with the agent VMs |
| `homeModules.{dev-tools,shell,user-tools}` | `home/*.nix` | Host CLI tools, shell integration with Windows Terminal, declared agent CLIs |
| `homeModules.gui-apps` | `home/gui-apps.nix` | Desktop apps for WSLg and the Plasma session (VS Code, Letos, QDirStat) |
| `lib.mkAgentVm` | `lib/mkAgentVm.nix` | Agent VM factory (cloud-hypervisor, virtiofs, TAP) |
| `packages.mesa-d3d12` | `pkgs/mesa-d3d12.nix` | Mesa with d3d12/dzn only, no LLVM, with WSL fixes |

Importing a module turns it on. The modules close over this flake's own
inputs, so a consumer doesn't need to pass them as `specialArgs`.

## Using it

```nix
{
  inputs = {
    nixos-wsl-workstation.url = "github:FlyingWolFox/nixos-wsl-workstation";
    nixpkgs.follows = "nixos-wsl-workstation/nixpkgs";
  };

  outputs = { self, nixpkgs, nixos-wsl-workstation, ... }:
    let
      ws = nixos-wsl-workstation;
      mkAgentVm = ws.lib.mkAgentVm { commonModules = [ ./ssh-keys.nix ]; };
      registry = import ./vms.nix;   # { myproject = { id = 3; ... }; }
    in {
      nixosConfigurations = {
        nixos = nixpkgs.lib.nixosSystem {
          system = "x86_64-linux";
          modules = [
            ws.inputs.nixos-wsl.nixosModules.default
            { wsl.enable = true; wsl.defaultUser = "nixos"; system.stateVersion = "26.05"; }
            ./ssh-keys.nix
            ws.nixosModules.base
            ws.nixosModules.wsl-host
            ws.nixosModules.plasma-rdp
            ws.nixosModules.microvm-host
            { agentVms = { inherit registry; flake = self; }; }
          ];
        };
      } // nixpkgs.lib.mapAttrs'
        (name: args: nixpkgs.lib.nameValuePair "agent-${name}" (mkAgentVm (args // { inherit name; })))
        registry;
    };
}
```

## Plasma desktop over RDP

WSLg cannot host Plasma: its Weston lacks protocols KWin's nested backend
requires, and it cannot scale a nested window. `plasma-rdp` runs KWin on a
virtual output instead and serves it with krdp:

```sh
plasma-rdp            # in any WSL shell; blocks while the session runs
plasma-rdp-connect    # opens the desktop as a full-screen RemoteApp window
```

- KWin composites on the Windows GPU through Mesa's d3d12 driver
  (`pkgs/mesa-d3d12.nix`), falling back to llvmpipe when the probe fails.
  Stencil writes remove the D3D12 device on the Intel driver this was built
  on (microsoft/WSL#12634); the package carries a workaround.
- `plasma-rdp-connect` starts msrdc in RemoteApp mode, the way WSLg does. krdp
  answers with one window whose pixels live in WSLg's shared-memory section,
  so nothing is encoded or decoded. Plain `mstsc /v:localhost:3390` still
  works, with H.264.
- `plasma-keys.exe` (`pkgs/plasma-keys`) takes Meta, Alt+Tab, Alt+F4 and
  unclamped touchpad wheel events from Windows while the desktop has focus,
  and passes them to krdp over a Hyper-V socket.
- `gpu-run <cmd>` runs one program on the GPU; Firefox has a GPU launcher.

The patches under `modules/patches/` (krdp, kpipewire, KWin, Mesa, FreeRDP)
each start with a description of what they change and why. `TODO.md` has the
open work and the measurements behind it.

## Agent VMs

Each VM is one registry entry; a unique `id` derives its IP (`10.42.0.<id>`),
MAC, TAP name (`vm-<name>`) and host SSH port (`2200 + id`):

```nix
myproject = {
  id = 3;
  vcpu = 8;
  mem = 8192;
  workspaceVolumeSize = 8192;    # clone the repo inside the VM
  credentialsDir = "/home/nixos/.agent-credentials/myproject";
  # Off by default: private networks by name (agentVms.networks), host
  # ports, and the names vpn-split sends through Tailscale.
  access = { networks = [ "lan" ]; ports = [ 6432 ]; tailscaleNames = false; };
};
```

```sh
sudo systemctl start microvm@agent-myproject
ssh -p 2203 nixos@127.0.0.1        # also localhost:2203 from Windows
journalctl -kf | grep agent-egress # new outbound connections
journalctl -u dnsmasq -f           # DNS queries
```

Root is a tmpfs, the guest mounts the host's `/nix/store`, and SSH host keys
persist in `/var/lib/agent-vms/<name>/`. Traffic to private ranges is
denied unless granted, and logged as `agent-private-drop`.

**Other distros' firewalls:** all WSL2 distros share one network namespace.
A distro running firewalld puts its chains after NixOS's, and its rejects
win, so guests can ping the bridge but nothing else works. Exempt the bridge
from that distro:

```sh
sudo firewall-cmd --permanent --zone=trusted --change-interface=br-agents
sudo firewall-cmd --permanent --zone=trusted --add-source=10.42.0.0/24
sudo firewall-cmd --reload
```

## AWS Client VPN and the split

`aws-vpn` runs one unit per profile (`aws-vpn-<name>`). Sign-in opens a
headless Windows Firefox, so Windows SSO and Conditional Access see a
Windows device; the answer reaches the Linux side through WSL's localhost
forwarding. A dropped tunnel ends the process, and systemd signs in again.

`vpn-split` is for the case where that VPN and a Tailscale subnet route use
the same block with interleaved hosts. A host dnsmasq records the addresses
of names you list into nft sets; connections to them are marked and routed
through Tailscale, the rest of the block through the other VPN, and
addresses in neither list are logged or refused. The module header explains
the rules, and the options document a staged rollout.

## License

GPL-2.0-only; see `LICENSE`. The patches under `modules/patches/` change
other projects (krdp, kpipewire and KWin from KDE, Mesa, FreeRDP, OpenVPN);
each is offered under its upstream project's license, so it can go upstream.
Some are upstream's own fixes, carried until a release has them; their
headers name the authors. `pkgs/` only packages third-party software, which
keeps its own license.
