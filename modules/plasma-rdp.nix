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
# Rendering: KWin composites on the Windows GPU through Mesa's d3d12 driver
# (/dev/dxg, GPU paravirtualization), with llvmpipe as the automatic fallback.
# WSL exposes no GPU DRM node; KWin still needs *a* DRM device to offer OpenGL
# compositing, and its screencast (which krdp relies on) refuses software
# compositing, so the kernel's vgem module provides a virtual one. KWin's
# virtual backend then wants to render into GBM buffers imported as dmabufs,
# which the d3d12 driver cannot do (its "dmabufs" are D3D12 shared handles),
# so kwinGpu below carries a small patch: when no dmabuf swapchain is
# available the virtual output is rendered into a plain GL texture. The
# screencast repaints the scene into its own framebuffer anyway. Measured on
# the same 44 s procedure (client connected, 30 s of a continuously changing
# window): llvmpipe 427 encoded frames, d3d12 875, and KWin's CPU use dropped
# from ~340% to ~40%.
#
# Two things stood in the way and are handled here:
# - The d3d12 driver dlopens libd3d12.so/libdxcore.so by name and only
#   LD_LIBRARY_PATH=/run/opengl-driver/lib makes them visible (nothing on
#   NixOS-WSL puts them on a default path; wsl.useWindowsDriver in
#   wsl-host.nix links them in). Plasma runs kwin_wayland through a
#   NixOS security wrapper (cap_sys_nice) that scrubs that variable, so the
#   KWin unit puts the patched package ahead of /run/wrappers/bin. Cost:
#   KWin cannot raise its thread priority. (An rpath-patched Mesa copy was
#   tried instead: patchelf 0.15 and 0.18 both produce a libEGL_mesa that
#   crashes in the loader's relocation; nixpkgs glibc has no ld.so.cache.)
# - Inside the session, GLX clients on Xwayland crash: DRI3 hands them the vgem
#   render node, the fallback probes zink, and Mesa's Vulkan device-select
#   layer segfaults on this compositor. LIBGL_KOPPER_DISABLE=1 in the session
#   environment skips zink and lands on llvmpipe; Wayland clients were fine.
#
# Applications stay on llvmpipe (gpuApps below): on this machine any GPU
# write to a stencil buffer removes the D3D12 device, see the note there.
# KWin's compositing never uses stencil, but its own Qt Quick windows clear
# it, so KWin runs on mesaGpu, which skips or drops stencil writes.
#
# Host-only: the agent VMs have no use for a desktop.
{ config, lib, pkgs, pkgsUnstable, utils, ... }:

let
  # Geometry of the virtual monitor krdp asks KWin for, in pixels: the
  # client's screen size, so msrdc full screen shows it 1:1 (sharp).
  # Until 2026-10-04 this was 1536x960 stretched by the client (blurry), to
  # keep H.264's cost down; the uncompressed vsock path costs in proportion to
  # what changes instead, so native size is cheap there. H.264 clients (mstsc
  # over TCP) pay ~56% more per frame.
  width = 1920;
  height = 1200;
  # Initial Plasma scale of the RDP monitor: the krdp unit's loop sets it only
  # when KWin has no saved setting for that monitor yet, so a scale chosen
  # later in System Settings (e.g. 110%) stays. krdp follows whatever the
  # scale is (krdp-pointer-live-geometry.patch). Do not ask for a scale in
  # --virtual-monitor: KWin turns WxH@S into a W*S x H*S pixel output at
  # scale 1.
  rdpScale = 1.25;
  # Not 3389: that port belongs to the Windows RDP service, and mstsc refuses
  # localhost on it anyway.
  rdpPort = 3390;
  # krdp also listens on this AF_VSOCK port. Windows reaches it as the Hyper-V
  # socket service <port in hex>-FACB-11E6-BD58-64006A7986D3 of the WSL VM
  # (plasma-rdp-connect starts msrdc on it). Clients there get uncompressed
  # video: hvsocket carries ~2.2 GB/s to a Windows process against ~124 MB/s
  # through WSL's localhost TCP relay, and krdp then only copies the changed
  # rectangles instead of encoding H.264 (krdp-vsock-uncompressed.patch:
  # ~34% of a vCPU against ~91% for a 60 fps window). Clients in RemoteApp
  # mode (plasma-rdp-connect's default) get shared memory instead, see
  # sharedMemoryDir.
  rdpVsockPort = 3390;
  rdpVsockService = lib.toUpper (lib.fixedWidthString 8 "0" (lib.toHexString rdpVsockPort)) + "-FACB-11E6-BD58-64006A7986D3";
  # WSL's `wslg` virtiofs device (DAX): files created here are Windows
  # sections (WSL\<VM-ID>\wslg\{GUID}) that both sides map. WSLg's Weston
  # uses it to show Linux windows without copying pixels through RDP; krdp
  # does the same for the whole desktop (krdp-vsock-shared-window.patch,
  # plasma-rdp-connect's default mode).
  sharedMemoryDir = "/mnt/wslg-shm";
  # In RemoteApp mode Windows keeps Meta, Alt+Tab, Alt+F4 & co. for itself.
  # plasma-keys.exe (pkgs/plasma-keys, started by plasma-rdp-connect) takes
  # them while the desktop window has focus and sends them to krdp on this
  # vsock port (krdp-keys-side-channel.patch). Meta+Shift+Down minimizes the
  # window (Meta+Down is Plasma's then).
  rdpKeysPort = 3392;
  rdpKeysService = lib.toUpper (lib.fixedWidthString 8 "0" (lib.toHexString rdpKeysPort)) + "-FACB-11E6-BD58-64006A7986D3";
  plasmaKeys = pkgs.callPackage ../pkgs/plasma-keys { };
  user = config.wsl.defaultUser;
  # Mesa's d3d12 driver for applications. Off, and broken on this machine:
  # the first GPU write to a stencil buffer (clear or draw, D24S8 or D32F_S8)
  # removes the D3D12 device, i.e. a GPU hang and TDR on Windows
  # (LiveKernelEvent 141 in WER). Depth-only writes are fine (D16, or D24S8
  # with only depth written). Found 2026-09-27/28 on Intel graphics,
  # drivers 32.0.101.8860 and .8991, WSL 2.7.10/2.7.14/2.9.13, D3D12
  # runtime 1.611.1 (branch gpu-apps-experiments has the reproducer,
  # patches and notes; upstream: microsoft/WSL#12634). Many apps clear
  # stencil every frame (QOpenGLWidget does). Worse, the Windows host often
  # hangs for 5-15 minutes afterwards, especially when the process exits
  # while the TDR is being handled.
  gpuApps = false;
  # Mesa for gpu-run and KWin: d3d12 + dzn without LLVM, with the stencil
  # workaround (pkgs/mesa-d3d12.nix). KWin falls back to the system Mesa
  # (llvmpipe) when the d3d12 probe fails.
  mesaGpu = pkgs.callPackage ../pkgs/mesa-d3d12.nix { };
  # The environment that puts a process on mesaGpu (gpu-run, KWin):
  # libglvnd's EGL vendor file, libgbm's backend, and this Mesa first on
  # LD_LIBRARY_PATH (libEGL_mesa resolves libgallium through it before its
  # own runpath; /run/opengl-driver/lib has libd3d12.so and the system Mesa).
  # Redundant stencil clears are skipped and every remaining stencil write is
  # dropped (guard "block") or exits the program ("abort"): see gpuApps for
  # what a stencil write does here. GALLIUM_THREAD=0: threaded contexts
  # corrupt textures and remove the device with several GL contexts per
  # process.
  mesaGpuEnv = guard: ''
    export GALLIUM_DRIVER=d3d12 GALLIUM_THREAD=0
    export D3D12_STENCIL_CLEAR_ELIDE=1 D3D12_STENCIL_GUARD=${guard}
    export __EGL_VENDOR_LIBRARY_FILENAMES=${mesaGpu}/share/glvnd/egl_vendor.d/50_mesa.json
    export GBM_BACKENDS_PATH=${mesaGpu}/lib/gbm
    export LD_LIBRARY_PATH=${mesaGpu}/lib:/run/opengl-driver/lib:${pkgs.libglvnd}/lib''${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}
  '';
  # Firefox as a per-app GPU app (2026-11-08; gpuApps stays off): its
  # launcher puts it on mesaGpu in block mode when the Windows GPU is there
  # (/dev/dxg), plain llvmpipe otherwise. Firefox blocklists this driver and
  # would fall back to software WebRender, so the autoconfig forces
  # WebRender, compositing and WebGL on, only when MOZ_GPU_RUN is set
  # (defaults: about:config still wins). Checked with
  # mesa-d3d12-buffer-shadow.patch: scrolling ~60 fps like llvmpipe, WebGL
  # 4-6x llvmpipe, 15 min soak without device loss; stencil-based rendering
  # (Google Maps 3D) comes out wrong. ~/rdp-work/firefox has the tools.
  #
  # From unstable, which gets Firefox releases first: a profile copied from
  # another Firefox opens only in the same or a newer version. The d3d12
  # Mesa stays on stable and runs fine inside it (newer glibc and libdrm
  # are backward compatible). On WSLg it runs on Wayland (checked with
  # MOZ_ENABLE_WAYLAND=1: two windows, menus, dropdowns and dialogs work).
  firefoxGpu =
    let
      ff = pkgsUnstable.wrapFirefox pkgsUnstable.firefox-unwrapped {
        extraPrefs = ''
          if (getenv("MOZ_GPU_RUN")) {
            defaultPref("gfx.webrender.all", true);
            defaultPref("layers.acceleration.force-enabled", true);
            defaultPref("webgl.force-enabled", true);
          }
        '';
      };
    in
    pkgs.symlinkJoin {
      name = "firefox-gpu-${ff.version}";
      paths = [ ff ];
      postBuild = ''
        rm $out/bin/firefox
        cat > $out/bin/firefox <<'EOF'
        #!${pkgs.runtimeShell}
        if [ -e /dev/dxg ]; then
          export MOZ_GPU_RUN=1
          ${mesaGpuEnv "block"}
        fi
        exec ${ff}/bin/firefox "$@"
        EOF
        chmod +x $out/bin/firefox
      '';
    };
  # KWin with the texture-backed virtual output layer (see the header). A
  # separate package rather than an overlay on kdePackages.kwin, so nothing
  # else in Plasma is rebuilt; only kwin_wayland runs from it.
  kwinGpu = pkgs.kdePackages.kwin.overrideAttrs (old: {
    patches = (old.patches or [ ]) ++ [
      ./patches/kwin-virtual-texture-layer.patch
      # memfd screencasts (all we have on d3d12) delivered ~31 of 60 frames:
      # pacing from the end of each recording, a synchronous readback on the
      # main thread, repeated timestamps. See the patch header.
      ./patches/kwin-screencast-memfd.patch
      # Copy only the damage since a memfd was last filled, not ~9 MB.
      ./patches/kwin-screencast-memfd-damage-copy.patch
      # KWin's own Qt Quick windows (Alt+Tab switcher, OSDs) render into a
      # texture read back into shm instead of GBM dmabufs d3d12 cannot import.
      # Qt Quick clears stencil on their FBO: safe only on mesaGpu (kwinStart).
      ./patches/kwin-qpa-texture-readback.patch
      # The virtual output is only ever seen through the screencast, which
      # paints the scene itself: KWIN_SKIP_OUTPUT_PAINT (KWin unit) skips
      # painting the output, which rendered every frame a second time, and
      # records the screencast once per output frame (animation pacing).
      ./patches/kwin-skip-output-paint.patch
    ];
  });
  # Xwayland passes X11 windows to KWin in shared memory (-shm, no glamor).
  # Glamor renders window contents into GBM buffers and needs KWin to take
  # them as dmabufs, which KWin on d3d12 cannot (its linux-dmabuf global is
  # empty): every GL-drawn X11 window failed with "Error getting buffer"
  # (xwl_window_attach_buffer) and never showed content, on the system Mesa
  # as on mesaGpu (2026-11-07; glxgears 0-3 frames/s, with -shm ~58). X11
  # apps render on llvmpipe anyway. KWin starts Xwayland by name from PATH.
  xwaylandShm = pkgs.writeShellScriptBin "Xwayland" ''
    unset __EGL_VENDOR_LIBRARY_FILENAMES GBM_BACKENDS_PATH GALLIUM_THREAD D3D12_STENCIL_CLEAR_ELIDE D3D12_STENCIL_GUARD
    exec ${pkgs.xwayland}/bin/Xwayland "$@" -shm
  '';
  # Probe the Windows GPU once, then start KWin on it (mesaGpu) or on
  # llvmpipe (system Mesa). The probe is eglinfo on Mesa's surfaceless
  # platform with mesaGpu's d3d12 driver, which fails cleanly when
  # libd3d12.so or the adapter is missing. KWin's compositing never writes
  # stencil; its own Qt Quick windows (Alt+Tab switcher, OSDs) clear it,
  # which the workaround skips or drops.
  kwinStart = pkgs.writeShellScript "kwin-wayland-gpu-start" ''
    if (${mesaGpuEnv "block"}
        ${pkgs.mesa-demos}/bin/eglinfo -B -p surfaceless 2>/dev/null) \
       | grep -q 'renderer: D3D12'; then
      ${mesaGpuEnv "block"}
    else
      echo "kwin-wayland-gpu-start: d3d12 probe failed, compositing on llvmpipe" >&2
      export GALLIUM_DRIVER=llvmpipe
    fi
    exec ${lib.getBin kwinGpu}/bin/kwin_wayland_wrapper "$@"
  '';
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
          # krdp alone gets a patched kpipewire (swapped in its inputs, so the
          # rest of Plasma keeps the shared library): frame timestamps are
          # whole milliseconds, and frames 16 ms apart were dropped as too
          # early for a 16.67 ms frame time; and a cheaper path from memfd
          # frames to x264.
          krdp = kprev.krdp.overrideAttrs (old: let
            kpipewire = kprev.kpipewire.overrideAttrs (o: {
              patches = (o.patches or [ ]) ++ [
                ./patches/kpipewire-frame-time-tolerance.patch
                # Half of krdp's CPU went to copies, allocations and a slow
                # swscale path around x264 (see the patch header).
                ./patches/kpipewire-memfd-bgra.patch
                # Raw changed rectangles for the uncompressed vsock path.
                ./patches/kpipewire-raw-frames.patch
                # ...handed on without a second copy or a fresh allocation.
                ./patches/kpipewire-raw-pooled-packets.patch
                # ...or straight to krdp's shared window (RemoteApp), no packet.
                ./patches/kpipewire-raw-frame-sink.patch
              ];
            });
            # And its own FreeRDP: dynamic channel PDUs as large as the client
            # allows (16256 instead of 1600 bytes for msrdc and mstsc).
            freerdp = pkgs.freerdp.overrideAttrs (o: {
              patches = (o.patches or [ ]) ++ [ ./patches/freerdp-dvc-large-pdus.patch ];
              # Graphics redirection (shared-memory windows), off by default.
              cmakeFlags = (o.cmakeFlags or [ ]) ++ [ "-DCHANNEL_GFXREDIR=ON" "-DCHANNEL_GFXREDIR_SERVER=ON" ];
            });
            swap = map (d: if d == kprev.kpipewire then kpipewire
              else if d == pkgs.freerdp then freerdp else d);
          in {
            buildInputs = swap (old.buildInputs or [ ]);
            propagatedBuildInputs = swap (old.propagatedBuildInputs or [ ]);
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
              # Local: the requested frame rate kept stale estimates, scaled
              # with RTT and was halved; Windows clients got 23.5 fps.
              ./patches/krdp-frame-rate-estimate.patch
              # Local: also listen on vsock; vsock clients (msrdc over a
              # Hyper-V socket) get uncompressed video instead of H.264.
              ./patches/krdp-vsock-uncompressed.patch
              # Local: clicks follow the monitor's live geometry, so any Plasma
              # scale on it works (was: offset for every scale but 100%).
              ./patches/krdp-pointer-live-geometry.patch
              # Local: batched transport writes, flow control and fewer copies
              # on the uncompressed path (see the patch header).
              ./patches/krdp-vsock-fewer-copies.patch
              # Local: RemoteApp clients on vsock get the desktop as one
              # window presented from shared memory, nothing encoded.
              ./patches/krdp-vsock-shared-window.patch
              # Local: the clipboard was never shared in --plasma mode.
              ./patches/krdp-plasma-clipboard.patch
              # Local: keys Windows keeps in RemoteApp mode, from plasma-keys.exe.
              ./patches/krdp-keys-side-channel.patch
              # Local: RemoteApp frames copied once, PipeWire buffer -> shared
              # window, into two buffers (full-screen motion was ~50 fps).
              ./patches/krdp-shm-single-copy.patch
              # Local: no deadlocks when a connection closes or krdp stops
              # (krdp hung on stop until systemd killed it).
              ./patches/krdp-teardown-deadlocks.patch
              # Local: keys held when a connection ends or msrdc loses focus
              # are released (Shift stayed stuck after Shift+Meta+Down).
              ./patches/krdp-release-held-keys.patch
              # Local: touch from RDP clients (MS-RDPEI) as KWin touch.
              ./patches/krdp-touch-input.patch
              # Local: wheel deltas unrounded (slow touchpad scrolling did nothing).
              ./patches/krdp-wheel-precision.patch
              # Local: unclamped wheel events from plasma-keys.exe (msrdc clamps
              # each to +-255 and cut the top off touchpad flicks).
              ./patches/krdp-side-channel-wheel.patch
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
  # user@.service stays in the default user-<uid>.slice. From 2026-09 to
  # 2026-12-08 it was moved to nixos-user-%i.slice: all WSL2 distros share one
  # cgroup hierarchy, and Ubuntu's systemd owned
  # /user.slice/user-1000.slice/user@1000.service, so ours failed with EBUSY
  # ("Failed to spawn executor: Device or resource busy"). Ubuntu runs with
  # systemd=false since 2026-11-09, so nothing else creates that path now.
  # The rename had to go because systemd derives a peer's owner UID from the
  # user-<uid>.slice name: without it `busctl --user status` has no
  # OwnerUID, rootless runc concludes it is real root, asks the system bus
  # for its container scopes and is denied (modules/dev-host.nix). If a
  # systemd-enabled distro running uid 1000 comes back, the collision returns:
  # whichever distro starts its user manager second gets EBUSY, and that can
  # be NixOS. Changes apply after a distro restart
  # (`wsl -t NixOS`), not on switch.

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
  # When the Ubuntu distro boots, its udev re-applies its rules to every
  # device and the vgem nodes end up 0660 root:44 / root:992 (Ubuntu's video
  # and render gids). Having those gids too keeps access whichever distro's
  # udev ran last.
  users.groups.ubuntu-video.gid = 44;
  users.groups.ubuntu-render.gid = 992;
  users.users.${user}.extraGroups = [ "video" "render" "ubuntu-video" "ubuntu-render" ];

  systemd.user.services.plasma-kwin_wayland = {
    overrideStrategy = "asDropin";
    # NixOS would otherwise add Environment=PATH=<coreutils...> to the drop-in;
    # the PATH is set explicitly below instead.
    path = lib.mkForce [ ];
    environment = {
      # kwin_wayland_wrapper execs `kwin_wayland` and `Xwayland` by name.
      # Plasma installs kwin_wayland as /run/wrappers/bin/kwin_wayland with
      # cap_sys_nice, and NixOS's wrapper program scrubs LD_LIBRARY_PATH from
      # the environment before exec, capability or not. With the patched
      # package first on PATH the wrapper is bypassed and the variable
      # survives. Cost: KWin cannot raise its thread priority.
      PATH = "${lib.getBin kwinGpu}/bin:${xwaylandShm}/bin:/run/wrappers/bin:/etc/profiles/per-user/${user}/bin:/run/current-system/sw/bin";
      # Where libd3d12.so, libd3d12core.so and libdxcore.so live (wsl-lib).
      LD_LIBRARY_PATH = "/run/opengl-driver/lib";
      # GALLIUM_DRIVER is chosen by the ExecStart probe below: "d3d12" when
      # the Windows GPU answers, "llvmpipe" otherwise. (Leaving it unset does
      # not give d3d12 on the GBM path here, and "d3d12" with a failing
      # driver leaves KWin without OpenGL and thus without a screencast.)
      # Check which one is in use with
      #   grep -c d3d12core /proc/$(pgrep -f 'bin/.kwin_wayland' | head -1)/maps
      # The session environment disables zink for clients (header); KWin
      # itself must keep the default so the fallback order above holds.
      LIBGL_KOPPER_DISABLE = "";
      # KWin times every frame with GL timestamp queries to predict how early
      # it must start rendering. On d3d12 those queries are slow and report
      # spans far beyond reality (measured per frame: 6.4 ms rendering,
      # 53 ms predicted), so KWin rendered two vblanks ahead and every other
      # frame slipped a vblank. Without the extension it falls back to CPU
      # timing: 2.2 ms per frame, 15 ms predicted, every frame on its vblank.
      MESA_EXTENSION_OVERRIDE = "-GL_ARB_timer_query -GL_EXT_timer_query -GL_EXT_disjoint_timer_query";
      # Nobody looks at the virtual output; the screencast paints the scene
      # into its own buffer. Skip the second render (kwin-skip-output-paint).
      KWIN_SKIP_OUTPUT_PAINT = "1";
      # llvmpipe rasterizer threads, for the fallback. Measured on this
      # hybrid CPU with a continuously updating 1536x960 screen:
      # 14 threads 14 fps at 700% CPU, 8 threads 15 fps at 600%, 4 threads
      # 16 fps at 340%, 2 threads 11 fps at 190%. The frame is done when the
      # slowest tile is done, so the slowest cores set the pace whatever the count;
      # 4 keeps the fps and frees the rest.
      LP_NUM_THREADS = "4";
    };
    serviceConfig.ExecStart = [
      ""
      "${kwinStart} --xwayland --virtual --width ${toString width} --height ${toString height} --no-lockscreen"
    ];
  };

  # Belt and braces for the above: kscreenlocker must not even try.
  environment.etc."xdg/kscreenlockerrc".text = ''
    [Daemon]
    Autolock=false
    LockOnResume=false
  '';

  # System defaults (overridable per user in ~/.config). Animations are on
  # (since 2026-11-07): KWin composites on the GPU and RemoteApp presents from
  # shared memory, so a burst of frames no longer costs llvmpipe and x264 time
  # (mstsc over TCP still encodes every frame). Blur is on too: measured
  # 2026-11-07 with a 60 fps window behind the panel, +5-15% of a vCPU in
  # KWin and the same frame rate; nothing while the content behind it is
  # still. Translucency (windows see-through while moved) is on as well.
  # Background contrast is unsupported on d3d12 (KWin says so).
  environment.etc."xdg/kwinrc".text = ''
    [Plugins]
    contrastEnabled=false
    translucencyEnabled=true
  '';

  # ---- RDP server ----------------------------------------------------------
  # Started with the Plasma session and stopped with it. --plasma uses KWin's
  # own screencast protocol instead of the portal. --virtual-monitor makes KWin
  # create the output when a client connects and drop it on disconnect; the
  # workspace-stream path (no monitor argument) returns a null stream in krdp
  # 6.6 here, so it is not used. The password is generated on first start and
  # kept in ~/.local/state/krdp/password; it is visible in the process list,
  # which on a single-user WSL box is acceptable.
  # Shared memory with Windows for krdp's RemoteApp mode (sharedMemoryDir).
  # The host side lets any user create files there (mode 1777). nofail: on a
  # WSL without the device, krdp just runs without that mode.
  systemd.mounts = [
    {
      description = "WSL shared memory with Windows (wslg virtiofs, DAX)";
      what = "wslg";
      where = sharedMemoryDir;
      type = "virtiofs";
      options = "nofail";
      wantedBy = [ "multi-user.target" ];
    }
  ];
  # WSL's init takes the mount down with its own drives when it remounts them
  # (a few minutes after boot, likely the Windows login: /mnt/c and this one
  # unmounted together, then "RemountVirtioFs ... connect port 50004 failed"
  # in dmesg) and never puts it back. Wait for the unmount and mount it again.
  # Mappings krdp already holds survive a detached unmount; new sessions need
  # the mount.
  systemd.services.wslg-shm-keeper = {
    description = "Remount ${sharedMemoryDir} after WSL unmounts it";
    wantedBy = [ "multi-user.target" ];
    after = [ "${utils.escapeSystemdPath sharedMemoryDir}.mount" ];
    path = [ pkgs.util-linux pkgs.systemd ];
    script = ''
      unit='${utils.escapeSystemdPath sharedMemoryDir}.mount'
      while true; do
        if mountpoint -q ${sharedMemoryDir}; then
          findmnt --poll=umount --first-only --mountpoint ${sharedMemoryDir} >/dev/null || true
          echo "${sharedMemoryDir} was unmounted"
        fi
        sleep 5
        systemctl start "$unit" || true
        mountpoint -q ${sharedMemoryDir} && echo "${sharedMemoryDir} mounted again" || sleep 25
      done
    '';
    serviceConfig.Restart = "always";
  };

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
      pkgs.util-linux # mountpoint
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
      shm=()
      if mountpoint -q ${sharedMemoryDir}; then shm=(--shared-memory ${sharedMemoryDir}); fi
      krdpserver --plasma --virtual-monitor ${toString width}x${toString height}@1 "''${shm[@]}" \
        --username ${user} --password "$(cat "$dir/password")" \
        --address 127.0.0.1 --port ${toString rdpPort} --vsock-port ${toString rdpVsockPort} \
        --keys-vsock-port ${toString rdpKeysPort} \
        --certificate "$dir/server.crt" --certificate-key "$dir/server.key" &
      pid=$!
      # KWin always keeps its fixed output (Virtual-0), so while a client is
      # connected there would be two screens and the panel would sit on the
      # invisible one. Disable Virtual-0 whenever the RDP monitor is up, and
      # give a new RDP monitor its initial scale (rdpScale, see there). KWin
      # stores the arrangement per output combination, so after the first
      # time it applies the layout itself and this loop finds nothing to do.
      (
        while kill -0 "$pid" 2>/dev/null; do
          outputs=$(kscreen-doctor -j 2>/dev/null) || outputs='{"outputs":[]}'
          if jq -e '[.outputs[] | select(.enabled)] | length > 1 and any(.[]; .name == "Virtual-0")' <<<"$outputs" >/dev/null 2>&1; then
            kscreen-doctor output.Virtual-0.disable >/dev/null 2>&1 || true
          fi
          # Only monitors KWin has no saved setting for (kwinoutputconfig.json,
          # per connector name), so a scale chosen in System Settings stays.
          # By id: kscreen-doctor's output.<name>.<setting> cannot take names
          # with dots.
          saved=$(jq -c '[.[] | select(.name == "outputs") | .data[].connectorName]' "$HOME/.config/kwinoutputconfig.json" 2>/dev/null) || saved='[]'
          for id in $(jq -r --argjson saved "''${saved:-[]}" '.outputs[] | select(.enabled and .name != "Virtual-0" and (.name as $n | $saved | index($n) | not)) | .id' <<<"$outputs" 2>/dev/null); do
            kscreen-doctor output."$id".scale.${toString rdpScale} >/dev/null 2>&1 || true
          done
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
      # The uncompressed path moves frame-sized buffers (MBs) through FreeRDP,
      # which allocates them fresh for every PDU; above glibc's mmap threshold
      # each one was a new mapping, faulted in and zeroed by the kernel (~13%
      # of krdp). Keep them on the heap: krdp CPU per MB -30% (2026-10-04).
      GLIBC_TUNABLES = "glibc.malloc.mmap_threshold=134217728:glibc.malloc.trim_threshold=536870912";
    };
    serviceConfig = {
      Restart = "on-failure";
      RestartSec = 3;
      Slice = "session.slice";
    };
  };

  # TCP on 127.0.0.1 only. Under WSL's mirrored networking Windows' and this
  # side's 127.0.0.1 are shared (through loopback0, trusted in wsl-host.nix),
  # so `mstsc /v:localhost:3390` reaches it and the LAN doesn't. Under NAT
  # the localhost relay arrived on eth0 instead, which needed 0.0.0.0 and an
  # open port. plasma-rdp-connect uses the vsock port either way.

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
        # Another distro's udev (same kernel, same /dev) can re-chown the vgem
        # nodes to its own groups; KWin then silently falls back to QPainter.
        if [ ! -e /dev/dri/card0 ]; then
          echo "plasma-rdp: no /dev/dri/card0, vgem is not loaded (systemctl status vgem)." >&2
          echo "WSL pre-release kernels (2.9.x) are built without DRM at all; use a stable WSL." >&2
          exit 1
        fi
        if [ ! -r /dev/dri/card0 ] || [ ! -w /dev/dri/card0 ]; then
          echo "plasma-rdp: /dev/dri/card0 is not accessible (another distro's udev reset it?)." >&2
          echo "Fix with: sudo chmod 666 /dev/dri/card0 /dev/dri/renderD128" >&2
          exit 1
        fi
        if systemctl --user --quiet is-active plasma-workspace.target; then
          echo "plasma-rdp: a Plasma session is already running." >&2
          exit 1
        fi
        cat <<MSG
        Starting Plasma. Connect from Windows with:

            plasma-rdp-connect   (msrdc over a Hyper-V socket, shared memory, borderless
                                  full screen; --desktop: uncompressed RDP window; from
                                  Windows: wsl.exe -d NixOS plasma-rdp-connect)
            mstsc /v:localhost:${toString rdpPort}   (TCP, H.264)

        user: ${user}
        password: ~/.local/state/krdp/password (created on first start)

        Ctrl-C here, or logging out in Plasma, ends the session.
        MSG
        # WSLg's sockets must not leak into the session: Plasma apps have to
        # talk to our KWin, not to Weston.
        unset DISPLAY WAYLAND_DISPLAY
        # Nor the terminal this was started from: startplasma imports the
        # environment into the user manager, and a Windows Terminal
        # session's variables made every Plasma terminal look like one
        # (shells then send it cwd reports, home/shell.nix).
        unset WT_SESSION WT_PROFILE_ID WSLENV
        systemctl --user unset-environment WT_SESSION WT_PROFILE_ID WSLENV 2>/dev/null || true
        # The same for the user manager, where wslg-environment puts them for
        # the WSLg-side daemons (modules/wslg-desktop.nix). Those daemons go
        # too: plasmashell must own org.freedesktop.Notifications, and a
        # ksecretd started for WSLg would put its prompts there.
        systemctl --user stop wslg-environment.service WslNotifyd.service ksecretd.service 2>/dev/null || true
        # startplasma imports this environment into the systemd user manager,
        # so it reaches every session unit and app. GLX clients on the
        # session's Xwayland would otherwise crash in Mesa's zink probe (see
        # the header); the KWin unit clears this again for itself.
        export LIBGL_KOPPER_DISABLE=1
        # Sound: krdp has no audio channel and pipewire-pulse is masked;
        # WSLg's PulseAudio server plays on Windows. Its RDP audio link
        # stutters at libpulse's default latency (Firefox video stalled
        # waiting for audio, 2026-11-08); 100 ms plays smoothly.
        export PULSE_SERVER=unix:/mnt/wslg/PulseServer PULSE_LATENCY_MSEC=100
        # GPU rendering for applications via Mesa's d3d12 driver. Read the
        # warning at gpuApps before enabling. The krdp unit pins llvmpipe
        # regardless.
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
        # Back to WSLg: a ksecretd started during the session points at its
        # displays; the next request starts it again on WSLg's.
        systemctl --user unset-environment XAUTHORITY PULSE_SERVER PULSE_LATENCY_MSEC 2>/dev/null || true
        systemctl --user stop ksecretd.service 2>/dev/null || true
        systemctl --user start wslg-environment.service 2>/dev/null || true
        echo "plasma-rdp: session ended."
      '';
    })
    # Opens the session in msrdc over a Hyper-V socket (krdp's vsock port, see
    # rdpVsockPort), no TCP relay. Uses the msrdc that ships with WSL. Default:
    # RemoteApp mode as WSLg starts it (/wslg /wslgsharedmemorypath:...):
    # the desktop is one borderless full-screen window presented from shared
    # memory (sharedMemoryDir), nothing encoded. --desktop: a normal RDP
    # session window in full screen (uncompressed video), --windowed: the
    # same in a window. The VM ID changes on every boot and is read from
    # WSLg's log. The .rdp file holds the krdp password as a DPAPI blob for
    # the current Windows user, made by PowerShell (the password never
    # appears on a command line). Windows asks once about the unsigned .rdp
    # file ("don't ask again" sticks).
    (pkgs.writeShellScriptBin "plasma-rdp-connect" ''
      set -eu
      mode=remoteapp
      case "''${1:-}" in
        --desktop) mode=fullscreen ;;
        --windowed) mode=windowed ;;
      esac
      if [ $mode = remoteapp ] && ! mountpoint -q ${sharedMemoryDir}; then
        echo "plasma-rdp-connect: ${sharedMemoryDir} is not mounted, using --desktop" >&2
        mode=fullscreen
      fi
      state="$HOME/.local/state/krdp"
      [ -s "$state/password" ] || { echo "plasma-rdp-connect: no krdp password yet; start plasma-rdp first." >&2; exit 1; }
      # Without krdp, msrdc only shows a window that never connects.
      if ! ${pkgs.iproute2}/bin/ss --vsock -l -n | awk '{print $5}' | grep -qx '\*:${toString rdpVsockPort}'; then
        echo "plasma-rdp-connect: no Plasma session (krdp is not listening); start it with plasma-rdp first." >&2
        exit 1
      fi
      vmid=$(grep -a -oE 'WSL2_VM_ID=[0-9A-Fa-f-]{36}' /mnt/wslg/weston.log 2>/dev/null | tail -1 | cut -d= -f2)
      [ -n "$vmid" ] || { echo "plasma-rdp-connect: no WSL VM ID in /mnt/wslg/weston.log (is WSLg running?)" >&2; exit 1; }
      msrdc="/mnt/c/Program Files/WSL/msrdc.exe"
      powershell=/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe
      [ -x "$msrdc" ] || { echo "plasma-rdp-connect: $msrdc not found" >&2; exit 1; }
      rdp="$state/msrdc-$mode.rdp"
      if [ ! -s "$rdp" ] || [ "$state/password" -nt "$rdp" ] || ! grep -q redirectclipboard "$rdp"; then
        blob=$(cd /mnt/c && KRDP_PW="$(cat "$state/password")" WSLENV=KRDP_PW "$powershell" -NoProfile -Command \
          '$s = ConvertTo-SecureString -String $env:KRDP_PW -AsPlainText -Force; ConvertFrom-SecureString $s' </dev/null | tr -d '\r\n')
        [ -n "$blob" ] || { echo "plasma-rdp-connect: could not encrypt the password with PowerShell" >&2; exit 1; }
        case $mode in
          remoteapp) extra=("remoteapplicationmode:i:1" "remoteapplicationprogram:s:plasma") ;;
          fullscreen) extra=("screen mode id:i:2" "desktopwidth:i:${toString width}" "desktopheight:i:${toString height}" "smart sizing:i:1") ;;
          windowed) extra=("screen mode id:i:1" "desktopwidth:i:${toString width}" "desktopheight:i:${toString height}" "smart sizing:i:1") ;;
        esac
        (umask 077; printf '%s\r\n' "username:s:${user}" "password 51:b:$blob" \
          "hvsocketenabled:i:1" "enablecredsspsupport:i:1" "authentication level:i:0" \
          "prompt for credentials:i:0" "disableconnectionsharing:i:1" "audiomode:i:2" \
          "redirectclipboard:i:1" \
          "''${extra[@]}" > "$rdp")
      fi
      winpath="\\\\wsl.localhost\\''${WSL_DISTRO_NAME:-NixOS}$(printf '%s' "$rdp" | tr / '\\')"
      cd /mnt/c
      shm=()
      [ $mode = remoteapp ] && shm=("/wslgsharedmemorypath:WSL\\$vmid\\wslg")
      setsid "$msrdc" /wslg /v:"$vmid" /hvsocketserviceid:${rdpVsockService} "''${shm[@]}" "$winpath" </dev/null >/dev/null 2>&1 &
      echo "plasma-rdp-connect: msrdc started ($mode, VM $vmid, service ${rdpVsockService})."
      if [ $mode = remoteapp ]; then
        # The keyboard helper (see rdpKeysPort); one per Windows session, it
        # exits when the desktop window is gone. Password via the environment.
        KRDP_PW="$(cat "$state/password")"
        PLASMA_KEYS_PASSWORD="$KRDP_PW" WSLENV=PLASMA_KEYS_PASSWORD \
          setsid ${plasmaKeys}/bin/plasma-keys.exe "$vmid" ${rdpKeysService} </dev/null >/dev/null 2>&1 &
      fi
    '')
    # One application on the Windows GPU (mesaGpu: d3d12 for GL, dzn for
    # Vulkan), leaving the rest of the session on llvmpipe. Redundant stencil
    # clears are skipped, which is enough for Qt Quick, QOpenGLWidget and
    # Firefox's WebRender; every remaining stencil write is stopped before it
    # reaches the GPU (see gpuApps for what one does): dropped by default
    # (stencil-based rendering such as WebGL maps comes out wrong), --abort
    # exits the program instead. GALLIUM_THREAD=0: threaded contexts corrupt
    # textures and remove the device with several GL contexts per process.
    # Vulkan (dzn) has no workaround: only for programs that never write
    # stencil. GPU_RUN_MESA=<mesa> swaps in another build, e.g.
    # `nix build .#mesa-d3d12-experiments`. D3D12_TRACE_LOG=<file> logs
    # every submission and stencil decision.
    (pkgs.writeShellScriptBin "gpu-run" ''
      guard=block
      case "$1" in
        --block) shift ;;
        --abort) guard=abort; shift ;;
      esac
      if [ $# -eq 0 ]; then
        echo "usage: gpu-run [--block|--abort] <command> [args...]" >&2
        exit 2
      fi
      ${mesaGpuEnv "$guard"}
      export VK_DRIVER_FILES=${mesaGpu}/share/vulkan/icd.d/dzn_icd.x86_64.json
      if [ -n "''${GPU_RUN_MESA:-}" ]; then
        export __EGL_VENDOR_LIBRARY_FILENAMES=$GPU_RUN_MESA/share/glvnd/egl_vendor.d/50_mesa.json
        export GBM_BACKENDS_PATH=$GPU_RUN_MESA/lib/gbm
        export VK_DRIVER_FILES=$GPU_RUN_MESA/share/vulkan/icd.d/dzn_icd.x86_64.json
        export LD_LIBRARY_PATH=$GPU_RUN_MESA/lib:$LD_LIBRARY_PATH
      fi
      exec "$@"
    '')
    firefoxGpu
  ];
}
