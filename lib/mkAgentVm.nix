# Factory for agent-sandbox MicroVMs.
#
# One `id` per VM drives the MAC address, the host SSH port, and (in step 2)
# the bridge IP -- so adding a project can't collide with an existing one.
# Stapelberg calls manual IP tracking out as a live annoyance; this avoids it.
#
# STEP 2 (current): cloud-hypervisor + virtiofs + TAP on a bridge, started by
# systemd via microvm.vms on the host. All three need privileges, which is why
# these VMs are no longer runnable with a bare `nix run`:
#   - TAP needs CAP_NET_ADMIN; microvm.nix runs `ip tuntap add` in its
#     generated tap-up script (nixos-modules/microvm/interfaces.nix).
#   - virtiofs needs a separate virtiofsd daemon, which microvm.nix runs from
#     microvm-virtiofsd@.service with no User= -- i.e. as root.
#   - cloud-hypervisor rejects every interface type except tap/macvtap, and
#     accepts only virtiofs shares (lib/runners/cloud-hypervisor.nix).
# In exchange: virtiofs is faster than 9p and maps ownership properly, and all
# guest egress crosses the host bridge where it can be logged and filtered.
#
# Host-side counterpart (bridge, NAT, nftables logging, DNS logging, the
# per-VM socket proxy for Windows) lives in modules/microvm-host.nix.
# commonModules: the host config's modules for every VM (authorized keys,
# say), next to modules/base.nix.
{ inputs, nixpkgs, system, commonModules ? [ ] }:

{ name
, id
  # Host directory shared read-write into the guest at the same path, so the
  # agent edits real files. Set to null to keep the host tree out of the VM
  # entirely and clone into workspaceVolumeSize instead.
, workspace ? null
  # Size in MiB of a persistent volume for in-guest work. Use this instead of
  # `workspace` when the repo is cloned inside the VM (origin removed) so the
  # clone survives reboots -- the root filesystem is a tmpfs.
, workspaceVolumeSize ? null
, workspaceMountPoint ? "/home/nixos/work"
  # Host directory holding agent credentials, mounted separately from the
  # workspace so they are not reachable from the tree the agent edits.
  # Mounted read-only as a *source* and copied into a small persistent volume
  # on first boot -- see the credentials seeding service below for why.
, credentialsDir ? null
, vcpu ? 4
, mem ? 4096
  # Consumed by modules/microvm-host.nix for the socket proxy, not by the guest.
  # Overridable because 2200+ is a range ad-hoc relays land on -- a stale
  # `socat TCP-LISTEN:2201` once stopped a VM from starting.
, hostSshPort ? (2200 + id)
  # Consumed by modules/microvm-host.nix (host-side firewall), not by the
  # guest; accepted here so the registry can pass it through.
, access ? { }
  # Per-VM host state that must outlive the VM (SSH host keys, volumes).
  # Root-owned now that systemd owns the VM lifecycle.
, stateDir ? "/var/lib/agent-vms/${name}"
  # Must match modules/microvm-host.nix.
, subnet ? "10.42.0"
, extraModules ? [ ]
}:

let
  outerLib = nixpkgs.lib;
  hexId = outerLib.toLower (outerLib.fixedWidthString 2 "0" (outerLib.toHexString id));
in
nixpkgs.lib.nixosSystem {
  inherit system;
  specialArgs = { inherit inputs; };
  modules = [
    inputs.microvm.nixosModules.microvm
    inputs.home-manager.nixosModules.home-manager
    ../modules/base.nix
  ] ++ commonModules ++ [

    ({ config, lib, pkgs, ... }: {
      networking.hostName = "agent-${name}";

      microvm = {
        hypervisor = "cloud-hypervisor";
        inherit vcpu mem;

        # TAP rather than user-mode: every packet now crosses the host bridge,
        # which is the only place egress can be logged or filtered. The device
        # name is what modules/microvm-host.nix matches on to attach it.
        # No forwardPorts here -- qemu.nix asserts it only works with user-mode
        # networking, so reachability comes from the host-side socket proxy.
        interfaces = [{
          type = "tap";
          id = "vm-${name}";
          mac = "02:00:00:00:00:${hexId}";
        }];

        # Lets cloud-hypervisor report readiness back over systemd-notify, so
        # `systemctl start microvm@agent-<name>` blocks until the guest is
        # actually up rather than just until the process launched.
        # CIDs 0-2 are reserved (hypervisor / loopback / host).
        vsock.cid = 100 + id;

        shares = [
          # The load-bearing share: the guest reads the host's store, so
          # importing all of home/common.nix costs no extra disk or build
          # time. Naming /nix/store as a source also flips microvm.storeOnDisk
          # to false automatically, so no store image is built.
          {
            source = "/nix/store";
            mountPoint = "/nix/.ro-store";
            tag = "ro-store";
            proto = "virtiofs";
          }
          # SSH host keys must outlive the VM. Without this the ephemeral root
          # regenerates them every boot and VS Code Remote-SSH refuses to
          # connect with REMOTE HOST IDENTIFICATION HAS CHANGED.
          {
            source = "${stateDir}/ssh-host-keys";
            mountPoint = "/etc/ssh/host-keys";
            tag = "ssh-keys";
            proto = "virtiofs";
          }
        ]
        ++ lib.optional (workspace != null) {
          source = workspace;
          mountPoint = workspace;
          tag = "workspace";
          proto = "virtiofs";
        }
        ++ lib.optional (credentialsDir != null) {
          source = credentialsDir;
          mountPoint = "/run/agent-credentials-src";
          tag = "credentials";
          proto = "virtiofs";
          readOnly = true;
        };

        # Root is a tmpfs, so the VM is ephemeral by construction: only the
        # shares above and the volume below survive a shutdown. Add a /var or
        # /home volume here if a project needs real persistence.
        # Image paths are deliberately RELATIVE. microvm@.service runs as
        # User=microvm with WorkingDirectory=/var/lib/microvms/<vm>, a
        # directory microvm.nix creates owned by microvm:kvm. Absolute paths
        # into our own root-owned state directory failed with
        # "touch: cannot touch '...store-overlay.img': Permission denied".
        writableStoreOverlay = "/nix/.rw-store";
        volumes = [
          {
            image = "store-overlay.img";
            mountPoint = "/nix/.rw-store";
            size = 4096;
          }
        ]
        # A real block device, not a share, so the agent's config dir has
        # normal uid/gid semantics and survives reboots. See below.
        ++ lib.optional (credentialsDir != null) {
          image = "agent-config.img";
          mountPoint = "/var/lib/agent-config";
          size = 512;
        }
        # Persistent home for a repo cloned inside the VM. Without this the
        # clone lives on the tmpfs root and is lost on every shutdown.
        ++ lib.optional (workspaceVolumeSize != null) {
          image = "workspace.img";
          mountPoint = workspaceMountPoint;
          size = workspaceVolumeSize;
        };
      };

      # Static addressing on the bridge. networking.useNetworkd is safe here --
      # unlike on the WSL host, nothing else manages this guest's interfaces.
      networking.useNetworkd = true;
      networking.useDHCP = false;
      systemd.network.networks."10-lan" = {
        matchConfig.Name = "en* eth*";
        address = [ "${subnet}.${toString id}/24" ];
        gateway = [ "${subnet}.1" ];
        # The host's resolver, so every lookup the agent makes is logged.
        dns = [ "${subnet}.1" ];
      };

      # Close an observability hole: systemd-resolved ships with fallback
      # servers (1.1.1.1, 8.8.8.8). If the host resolver were ever unavailable
      # the sandbox would quietly resolve via Cloudflare/Google instead, and
      # nothing would appear in the host's query log. The host resolver must be
      # the only way out.
      # An empty *string*, not an empty list: a list produces no directive at
      # all, leaving resolved's compiled-in defaults active. systemd treats a
      # bare `FallbackDNS=` as "reset the list to empty".
      services.resolved.settings.Resolve.FallbackDNS = "";

      # A volume is a bare block device; give the agent ownership of its work
      # directory once it is mounted.
      systemd.tmpfiles.rules = lib.mkIf (workspaceVolumeSize != null) [
        "d ${workspaceMountPoint} 0700 nixos users -"
      ];

      # Pin the host key into the persistent share (see above).
      services.openssh.hostKeys = [{
        path = "/etc/ssh/host-keys/ssh_host_ed25519_key";
        type = "ed25519";
      }];

      # base.nix supplies the authorized keys; the user itself has to be
      # declared here since there is no NixOS-WSL module in a guest.
      users.users.nixos = {
        isNormalUser = true;
        extraGroups = [ "wheel" ];
      };
      # The VM boundary is the security control, not the sudo prompt -- this is
      # what lets the agent run unattended inside the sandbox.
      security.sudo.wheelNeedsPassword = false;

      home-manager = {
        useGlobalPkgs = true;
        useUserPackages = true;
        extraSpecialArgs = { inherit inputs; };
        users.nixos = ../home/common.nix;
      };

      # Credentials are staged, not used in place. A 9p share squashes
      # ownership to 0:0 in the guest while keeping the host's mode bits, so a
      # 0700 host directory is root-only inside the VM and a 0600 file is
      # unreadable to the agent -- making it usable in place would mean marking
      # every secret world-readable. Instead the share is mounted read-only as
      # a source and copied once into the volume above, which is a real block
      # device with normal ownership. Writes (OAuth refresh) then work and
      # persist. To re-seed from the host, delete agent-config.img.
      systemd.services.agent-credentials-init = lib.mkIf (credentialsDir != null) {
        description = "Seed agent credentials from the host share";
        wantedBy = [ "multi-user.target" ];
        before = [ "systemd-user-sessions.service" ];
        unitConfig.RequiresMountsFor = [ "/var/lib/agent-config" "/run/agent-credentials-src" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          # Sentinel rather than an emptiness test: a fresh ext4 volume always
          # contains lost+found.
          if [ ! -e /var/lib/agent-config/.seeded ]; then
            cp -aT /run/agent-credentials-src /var/lib/agent-config
            touch /var/lib/agent-config/.seeded
          fi
          chown -R nixos:users /var/lib/agent-config
          chmod 700 /var/lib/agent-config
        '';
      };

      # Stapelberg's approach: point the agent at a credentials directory
      # rather than baking secrets into the image.
      environment.sessionVariables = lib.mkIf (credentialsDir != null) {
        CLAUDE_CONFIG_DIR = "/var/lib/agent-config";
      };

      # Without this systemd tries to unmount /nix/store during shutdown and
      # hangs. Workaround from Stapelberg's write-up.
      systemd.mounts = [{
        what = "store";
        where = "/nix/store";
        overrideStrategy = "asDropin";
        unitConfig.DefaultDependencies = false;
      }];
      systemd.settings.Manager.DefaultTimeoutStopSec = "5s";
    })
  ] ++ extraModules;
}
