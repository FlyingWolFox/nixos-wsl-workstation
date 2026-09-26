# KDE Plasma 6 on the WSL host, delivered over RDP.
#
# Why RDP and not WSLg: WSLg's Weston is a 2021 fork that offers neither
# wp_single_pixel_buffer_manager_v1 nor linux-dmabuf, and KWin's nested
# Wayland backend refuses to start without them (KWin 6.6.6,
# src/backends/wayland/wayland_display.cpp). KWin's X11-windowed backend does
# run on WSLg's Xwayland, but WSLg cannot scale that window. So KWin renders to
# an in-memory virtual output instead and krdpserver streams it; connect from
# Windows with `mstsc /v:localhost:3390`.
#
# There is no seat, VT or display manager here. `plasma-rdp` starts the session
# by hand via startplasma-wayland; Plasma then brings up its own systemd user
# units, including plasma-kwin_wayland.service, which the drop-in below points
# at the virtual backend.
#
# Rendering: KWin composites with llvmpipe. WSL exposes /dev/dxg but no GPU
# DRM node; KWin still needs *a* DRM device to offer OpenGL compositing, and
# its screencast (which krdp relies on) refuses software compositing, so the
# kernel's vgem module provides a virtual one. Mesa's d3d12 driver (the
# Windows GPU through /dev/dxg) cannot back that GBM/vgem path, but it does
# pass eglinfo/glxinfo as an ordinary Wayland client, so the launcher can hand
# it to applications (gpuApps below, off by default) while KWin and krdp stay
# pinned to llvmpipe. It needs
# /run/opengl-driver/lib on the library path to find libd3d12.so (nothing on
# NixOS-WSL puts it there); wsl.useWindowsDriver in configuration.nix links
# the Windows libraries in.
#
# Host-only: the agent VMs have no use for a desktop.
{ config, lib, pkgs, ... }:

let
  # Geometry of the virtual monitor krdp asks KWin for, in pixels at scale 1.
  # Every stage (llvmpipe compositing, colour conversion, x264, decoding)
  # costs in proportion to this. 1536x960 shown full screen on a 1920x1200
  # panel looks like 125% scaling and costs 36% less than native. Measured
  # with a continuously updating screen: 1536x960 ~16 fps, 1280x800 ~19 fps
  # (the rest of the frame time is fixed per-frame overhead, see the KWin
  # drop-in below), so smaller buys little and looks soft.
  #
  # Do not change the display scale inside the session: krdp maps pointer
  # coordinates assuming scale 1, so any other scale offsets every click. And
  # asking KWin for a scale here does not work either: it multiplies the pixel
  # size instead (1920x1200@1.25 produced a 2400x1500 output at scale 1).
  width = 1536;
  height = 960;
  # Not 3389: that port belongs to the Windows RDP service, and mstsc refuses
  # localhost on it anyway.
  rdpPort = 3390;
  user = config.wsl.defaultUser;
  # Mesa's d3d12 driver for applications (see the header). Off: a real Qt
  # client (plasmashell) lost the device during EGL setup ("D3D12: Removing
  # Device") and fell back to software, although eglinfo/glxinfo pass. Flip
  # to true to try again after a Windows GPU driver update.
  gpuApps = false;
in
{
  services.desktopManager.plasma6.enable = true;

  # krdp 6.6 never sends the fake-input "authenticate" request in --plasma
  # mode, so KWin silently drops every injected pointer and key event (the
  # picture works, nothing reacts). Fixed upstream in 6.7; these are the two
  # upstream commits (c6b32c1d, 804eb471), which apply cleanly to 6.6.6.
  nixpkgs.overlays = [
    (_final: prev: {
      kdePackages = prev.kdePackages.overrideScope (
        _kfinal: kprev: {
          krdp = kprev.krdp.overrideAttrs (old: {
            patches = (old.patches or [ ]) ++ [
              ./patches/krdp-fakeinput-authenticate.patch
              ./patches/krdp-plasma-pointer-position.patch
              # Local, not yet upstream: virtual-monitor streams never record
              # their size, so all pointer coordinates scaled to 0,0.
              ./patches/krdp-virtual-monitor-stream-size.patch
              # Local: mstsc suspends frame acknowledgements; 6.6 then derives
              # an ever-growing backlog and requests ~1 fps. Also logs the
              # requested rate at debug level.
              ./patches/krdp-suspended-frame-ack.patch
            ];
          });
        }
      );
    })
  ];

  assertions = [
    {
      assertion = !config.services.displayManager.sddm.enable && !config.services.xserver.enable;
      message = "plasma-rdp: WSL has no seat or VT; keep SDDM and the X server off and start the session with `plasma-rdp`.";
    }
  ];

  # Pulled in by the Plasma module with mkDefault; pointless or noisy on WSL.
  services.power-profiles-daemon.enable = false; # no platform profiles
  services.fwupd.enable = false; # no firmware to update
  programs.kde-pim.enable = false; # akonadi, kmail, kontact

  # ---- systemd user manager ------------------------------------------------
  # All WSL2 distros share one kernel and one cgroup hierarchy. Ubuntu's systemd
  # already owns /user.slice/user-1000.slice/user@1000.service (with child
  # cgroups and controllers enabled), so when this systemd tries to spawn its
  # own user@1000.service into that same path the kernel's no-internal-process
  # rule answers EBUSY ("Failed to spawn executor: Device or resource busy").
  # Without a user manager there is no `systemctl --user`, no session bus and
  # no Plasma. A slice name Ubuntu never uses side-steps the collision.
  # Cost: `loginctl kill-user` no longer reaches the manager.
  # Takes effect after a distro restart (`wsl -t NixOS`), not on switch.
  systemd.services."user@".serviceConfig.Slice = "nixos-user-%i.slice";

  # WSLg publishes its Wayland socket in /mnt/wslg/runtime-dir, but under
  # systemd logind mounts a fresh tmpfs on $XDG_RUNTIME_DIR, hiding it. Link it
  # in so plain Wayland clients work from a WSL shell. KWin's wrapper skips the
  # taken name and uses wayland-1 for the Plasma session.
  systemd.user.tmpfiles.users.${user}.rules = [
    "L+ %t/wayland-0 - - - - /mnt/wslg/runtime-dir/wayland-0"
    "L+ %t/wayland-0.lock - - - - /mnt/wslg/runtime-dir/wayland-0.lock"
  ];

  # ---- /tmp/.X11-unix ------------------------------------------------------
  # WSL bind-mounts its own /tmp/.X11-unix read-only and without the sticky
  # bit, so Xwayland cannot create a socket there and every X11-only Plasma
  # piece (ksmserver, kaccess, the tray proxies) dies at start. Put a proper
  # 1777 tmpfs over it and bind WSLg's X0 back in. NixOS-WSL's own X0 mount
  # unit stays as it is (masking it made every switch unmount the socket); this
  # runs after it and re-binds X0 into the new tmpfs.
  systemd.services.wsl-x11-socket-dir = {
    description = "Writable /tmp/.X11-unix over WSL's read-only one";
    unitConfig = {
      ConditionPathExists = "/mnt/wslg/.X11-unix/X0";
      RequiresMountsFor = "/mnt/wslg/.X11-unix /tmp";
    };
    # WSL's own wslg.service and NixOS-WSL's X0 bind touch the same directory;
    # let them go first, then stack on top. Not tied to local-fs.target:
    # wslg.service runs after tmpfiles, which runs after local-fs, so that
    # made an ordering cycle and systemd dropped this unit at boot. Xwayland
    # only needs the directory once a session starts, which is much later.
    after = [
      "wslg.service"
      "tmp-.X11\\x2dunix-X0.mount"
      "systemd-tmpfiles-setup.service"
    ];
    wantedBy = [ "multi-user.target" ];
    path = [ pkgs.util-linux pkgs.coreutils ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      d=/tmp/.X11-unix
      # Already writable with the sticky bit: nothing to do (re-run on switch).
      if [ -k "$d" ] && [ -w "$d" ]; then exit 0; fi
      # WSL's bind mount here shares a propagation group with /mnt/wslg, so a
      # mount on top of it would also appear over /mnt/wslg/.X11-unix and hide
      # WSLg's real socket. Detach it from the group first.
      mount --make-private "$d"
      mount -t tmpfs -o mode=1777,nosuid,nodev tmpfs "$d"
      touch "$d/X0"
      mount --bind /mnt/wslg/.X11-unix/X0 "$d/X0"
    '';
  };

  # ---- KWin on a virtual output --------------------------------------------
  # plasma-kwin_wayland.service ships in kwin's share/systemd/user and is found
  # through XDG_DATA_DIRS once startplasma has imported the environment and
  # reloaded the user manager. This drop-in only swaps its ExecStart;
  # kwin_wayland_wrapper forwards every argument to kwin_wayland.
  # --no-lockscreen: no seat to unlock from, and a locked RDP session is a
  # dead RDP session.
  # ---- vgem: a DRM device for llvmpipe ------------------------------------
  # KWin's virtual backend only offers OpenGL when libdrm finds a device, and
  # it knows about vgem explicitly (KDE's own CI runs this way). The WSL kernel
  # ships vgem.ko but this NixOS has no kmod in PATH and boot.kernelModules is
  # inert under NixOS-WSL, so load it by hand. /dev is shared between WSL
  # distros and Ubuntu's udev also chowns the nodes (to its own gids), so the
  # permissions are set here rather than via a udev rule that would race it.
  systemd.services.vgem = {
    description = "Virtual DRM device (vgem) for software OpenGL";
    wantedBy = [ "multi-user.target" ];
    unitConfig.ConditionPathExists = "!/dev/dri/card0";
    path = [ pkgs.kmod pkgs.coreutils config.systemd.package ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      modprobe vgem
      udevadm settle --timeout=10 || true
      for i in 1 2 3 4 5; do
        [ -e /dev/dri/renderD128 ] && break
        sleep 1
      done
      chmod 666 /dev/dri/card0 /dev/dri/renderD128
    '';
  };
  users.users.${user}.extraGroups = [ "video" "render" ];

  systemd.user.services.plasma-kwin_wayland = {
    overrideStrategy = "asDropin";
    # NixOS would otherwise add Environment=PATH=<coreutils...> to the drop-in,
    # and the wrapper execs `kwin_wayland` and `Xwayland` by name. Empty here
    # means no PATH line, so the unit inherits the manager's imported PATH.
    path = lib.mkForce [ ];
    # The session environment may select the d3d12 driver for applications;
    # KWin's EGL-on-GBM path over vgem only works with llvmpipe.
    environment.GALLIUM_DRIVER = "llvmpipe";
    # llvmpipe rasterizer threads. Measured on this hybrid CPU with a
    # continuously updating 1536x960 screen: 14 threads 14 fps at 700% CPU,
    # 8 threads 15 fps at 600%, 4 threads 16 fps at 340%, 2 threads 11 fps at
    # 190%. The frame is done when the slowest tile is done, so the slowest cores
    # set the pace whatever the count; 4 keeps the fps and frees the rest.
    environment.LP_NUM_THREADS = "4";
    serviceConfig.ExecStart = [
      ""
      "${lib.getBin pkgs.kdePackages.kwin}/bin/kwin_wayland_wrapper --xwayland --virtual --width ${toString width} --height ${toString height} --no-lockscreen"
    ];
  };

  # Belt and braces for the above: kscreenlocker must not even try.
  environment.etc."xdg/kscreenlockerrc".text = ''
    [Daemon]
    Autolock=false
    LockOnResume=false
  '';

  # System defaults (overridable per user in ~/.config): every blurred or
  # translucent pixel is llvmpipe work, and every animation is a burst of
  # frames through the encoder.
  environment.etc."xdg/kwinrc".text = ''
    [Plugins]
    blurEnabled=false
    contrastEnabled=false
    kwin4_effect_translucencyEnabled=false
    kwin4_effect_squashEnabled=false
    kwin4_effect_scaleEnabled=false
  '';
  environment.etc."xdg/kdeglobals".text = ''
    [KDE]
    AnimationDurationFactor=0
  '';

  # ---- RDP server ----------------------------------------------------------
  # Started with the Plasma session and stopped with it. --plasma uses KWin's
  # own screencast protocol instead of the portal. --virtual-monitor makes KWin
  # create the output when a client connects and drop it on disconnect; the
  # workspace-stream path (no monitor argument) returns a null stream in krdp
  # 6.6 here, so it is not used. The password is generated on first start and
  # kept in ~/.local/state/krdp/password; it is visible in the process list,
  # which on a single-user WSL box is acceptable.
  systemd.user.services.plasma-rdp-server = {
    description = "krdpserver streaming the Plasma session over RDP";
    wantedBy = [ "plasma-workspace.target" ];
    partOf = [ "graphical-session.target" ];
    after = [ "plasma-workspace.target" ];
    path = [
      pkgs.openssl
      pkgs.coreutils
      pkgs.jq
      pkgs.kdePackages.krdp
      pkgs.kdePackages.libkscreen # kscreen-doctor
    ];
    script = ''
      dir="''${XDG_STATE_HOME:-$HOME/.local/state}/krdp"
      mkdir -p "$dir"
      chmod 700 "$dir"
      if [ ! -s "$dir/password" ]; then
        (umask 077; openssl rand -base64 18 | tr -d '\n' > "$dir/password")
        echo "generated a new RDP password in $dir/password"
      fi
      if [ ! -s "$dir/server.crt" ] || [ ! -s "$dir/server.key" ]; then
        (umask 077; openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
          -subj "/CN=nixos-wsl" -keyout "$dir/server.key" -out "$dir/server.crt")
      fi
      krdpserver --plasma --virtual-monitor ${toString width}x${toString height}@1 \
        --username ${user} --password "$(cat "$dir/password")" \
        --address 0.0.0.0 --port ${toString rdpPort} \
        --certificate "$dir/server.crt" --certificate-key "$dir/server.key" &
      pid=$!
      # KWin always keeps its fixed output (Virtual-0), so while a client is
      # connected there would be two screens and the panel would sit on the
      # invisible one. Disable Virtual-0 whenever the RDP monitor is up. KWin
      # stores the arrangement per output combination, so after the first time
      # it applies the layout itself and this loop finds nothing to do.
      (
        while kill -0 "$pid" 2>/dev/null; do
          if kscreen-doctor -j 2>/dev/null \
             | jq -e '[.outputs[] | select(.enabled)] | length > 1 and any(.[]; .name == "Virtual-0")' >/dev/null 2>&1; then
            kscreen-doctor output.Virtual-0.disable >/dev/null 2>&1 || true
          fi
          sleep 3
        done
      ) &
      wait "$pid"
    '';
    # kpipewire probes VA-API first, which loads Mesa's d3d12 video driver:
    # the one that crashed the Windows GPU driver. Keep it to libx264.
    environment = {
      GALLIUM_DRIVER = "llvmpipe";
      LIBVA_DRIVER_NAME = "dummy";
      LIBVA_DRIVERS_PATH = "/nonexistent";
      KPIPEWIRE_FORCE_ENCODER = "libx264";
    };
    serviceConfig = {
      Restart = "on-failure";
      RestartSec = 3;
      Slice = "session.slice";
    };
  };

  # Only Windows can reach this: WSL's NAT forwards localhost from the host and
  # nothing from the LAN. Binding 0.0.0.0 rather than 127.0.0.1 because the
  # localhost relay arrives on eth0, not lo.
  networking.firewall.allowedTCPPorts = [ rdpPort ];

  environment.systemPackages = [
    (pkgs.writeShellApplication {
      name = "plasma-rdp";
      runtimeInputs = [ pkgs.systemd pkgs.kdePackages.plasma-workspace ];
      text = ''
        if ! systemctl --user show-environment >/dev/null 2>&1; then
          echo "plasma-rdp: the systemd user manager is not running." >&2
          echo "If user@$(id -u).service failed with 'Device or resource busy', the slice" >&2
          echo "change in modules/plasma-rdp.nix needs a distro restart: wsl -t NixOS" >&2
          exit 1
        fi
        if systemctl --user --quiet is-active plasma-workspace.target; then
          echo "plasma-rdp: a Plasma session is already running." >&2
          exit 1
        fi
        cat <<MSG
        Starting Plasma. Connect from Windows with:

            mstsc /v:localhost:${toString rdpPort}

        user: ${user}
        password: ~/.local/state/krdp/password (created on first start)

        Ctrl-C here, or logging out in Plasma, ends the session.
        MSG
        # WSLg's sockets must not leak into the session: Plasma apps have to
        # talk to our KWin, not to Weston.
        unset DISPLAY WAYLAND_DISPLAY
        # GPU rendering for applications via Mesa's d3d12 driver (see the
        # header). startplasma imports this environment into the systemd
        # user manager, so it reaches every session unit and app; the KWin
        # and krdp units override GALLIUM_DRIVER back to llvmpipe.
        ${lib.optionalString gpuApps ''
          export GALLIUM_DRIVER=d3d12
          export LD_LIBRARY_PATH=/run/opengl-driver/lib''${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}
        ''}
        # startplasma-wayland only cleans up on SIGTERM; a Ctrl-C would leave
        # the whole session running under systemd. Forward INT as TERM, and
        # stop the targets afterwards whatever happened (that is also what
        # startplasma's own shutdown path does).
        startplasma-wayland &
        pid=$!
        trap 'kill -TERM "$pid" 2>/dev/null' INT TERM
        wait "$pid" || true
        trap - INT TERM
        systemctl --user stop plasma-workspace.target graphical-session.target 2>/dev/null || true
        echo "plasma-rdp: session ended."
      '';
    })
  ];
}
