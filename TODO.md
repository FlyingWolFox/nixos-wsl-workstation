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
- **Applications on the GPU (`gpuApps`): blocked on Intel/Microsoft.** On
  this machine the first GPU write to any depth/stencil buffer removes the
  D3D12 device (Windows TDR, LiveKernelEvent 141), often followed by a
  5-15 minute host hang. Isolated on 2026-09-27 to a ~90-line C program
  (`experiments/gpu-apps/ds-repro.c` on branch `gpu-apps-experiments`): one
  GLES2 context, FBO with colour + D24S8, clear depth/stencil. Attached but
  never written is fine; clearing by ClearDepthStencilView (with or without
  rects) or by a draw, D32F instead of D24S8, resources created resident,
  the legacy creation path, typed formats with DENY_SHADER_RESOURCE: all
  still lose the device. Same on Intel drivers 32.0.101.8860 and .8991 (the
  newer one recovers from the TDR faster). Intel's guest UMD has per-app
  workarounds for exactly this area (AilDisableHiZSelectively,
  AilDisableDepthCompressionSelectively). Upstream: microsoft/WSL#12634.
  To test a future WSL or driver: `DS_REPRO_HOLD=1 GALLIUM_DRIVER=d3d12
  LD_LIBRARY_PATH=/run/opengl-driver/lib ./ds-repro`, and only kill a held
  process once Windows has recovered. The branch also has the Mesa patches
  (atomic state masks, submission/residency trace log, experiment
  switches), the incremental Mesa build scripts and the notes.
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
