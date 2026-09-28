# TODO

## Plasma over RDP (modules/plasma-rdp.nix)

- **Hardware video encode.** Mesa's d3d12 VA-API driver initialises on the
  DRM display types once told its name
  (`LIBVA_DRIVER_NAME=d3d12 LIBVA_DRIVERS_PATH=/run/opengl-driver/lib/dri`
  plus `LD_LIBRARY_PATH`), offers H.264/HEVC encode entrypoints and runs
  ffmpeg's `h264_vaapi` at ~170 fps for 1536x960, but every coded buffer
  comes back with 0 bytes and status 0 (Intel 32.0.101.8860 media UMD
  `libigd12dxva64.so`, Mesa 26.1.8). Untested: an older Mesa, `hevc_vaapi`
  with other rate-control modes, newer Intel drivers. Even when it works,
  kpipewire's VA-API encoder only takes dmabuf frames, so it also needs a
  memfd upload path. The CPU pipeline (BGRA -> rgbSwapped -> swscale ->
  x264 veryfast) is at ~30 fps with the GPU compositing; ffmpeg alone does
  the same conversion at 250-340 fps and x264 at ~80 fps, so there is
  headroom in kpipewire itself before hardware encode is needed.
- **Applications on the GPU (`gpuApps`): stencil writes remove the device.**
  On this machine the first GPU write to a stencil buffer removes the D3D12
  device (Windows TDR, LiveKernelEvent 141), often followed by a 5-15
  minute host hang. Depth writes are fine (D16; D24S8 with only depth
  written; vkcube on dzn). Reproducer `experiments/gpu-apps/ds-repro.c` on
  branch `gpu-apps-experiments`, modes clear/noclear/dsdepth/dsstencil/
  d24/depth. Same on Intel drivers .8860 and .8991, WSL 2.7.10, 2.7.14 and
  2.9.13. Upstream: microsoft/WSL#12634. Next (2026-09-28):
  1. `ds-repro d24` (DEPTH_COMPONENT24, backed by D24S8 in Mesa d3d12).
  2. Mesa workaround in the dev tree: skip stencil clears while nothing
     has written stencil since the last clear (most apps clear stencil
     every frame without using it); retest `clear`, then the Qt
     QOpenGLWidget test and the trace replay.
  3. Real apps with `gpu-run` (Qt Quick, a browser) to see how many never
     write stencil.
  Always run with hold (`DS_REPRO_HOLD=1`, or `hold-on-exit.so` preloaded)
  and only let a failed process exit after Windows has recovered.
- **Screencast delivers half the compositor rate.** With a 60 fps client
  KWin runs at a clean 60 Hz (per-frame CSV) but the encoder receives ~32
  frames/s, whether krdp asks for 60 or 120 (tried: removing krdp's 0.5
  saturation factor, no change, patch dropped). Something in KWin's
  `ScreenCastStream` pacing or buffer hand-off skips every other frame;
  `KWIN_LOG_PERFORMANCE_DATA=1` plus the kpipewire frame statistics are the
  tools. Related: KWin still paints the scene twice per frame (output plus
  screencast); cheap on the GPU (2-5 ms).
- **Direct connection instead of the localhost relay.** mstsc cannot reach
  the WSL address (Ubuntu's firewalld drops it, see the README section on
  the shared network namespace). Measurements say the relay is not the
  bottleneck today (RTT ~1 ms, no backlog).
- **Upstream.** Report to KDE: krdp virtual-monitor streams never record
  their size (patches/krdp-virtual-monitor-stream-size.patch), the
  frame-ack suspend handling (patches/krdp-suspended-frame-ack.patch), and
  KWin's virtual backend needing a non-dmabuf render target
  (patches/kwin-virtual-texture-layer.patch). To Mesa: the device-select
  Vulkan layer segfaults in its Wayland default-device lookup on a
  compositor without dmabuf support (hit through zink when GLX falls back).
