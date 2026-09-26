# TODO

## Plasma over RDP (modules/plasma-rdp.nix)

- **KWin: hand the screencast the frame it already rendered.** For every
  frame KWin 6.6 paints the scene twice, once for the (invisible) virtual
  output and once into the screencast buffer, then reads it back through the
  CPU (`OutputScreenCastSource::render` re-paints via its own scene view).
  `VirtualEglLayer::texture()` already exposes the rendered frame, so a patch
  could blit that into the stream buffer instead. Expected: roughly half the
  per-frame work, ~16 -> ~25 fps at 1536x960. Watch out for the cursor: the
  rendered frame contains it, while the stream sends it as metadata, so it
  would show twice unless the cursor is hidden on the output or excluded from
  the blit. Cost: a KWin rebuild (about an hour on this machine).
- **Hardware acceleration.** Mesa's d3d12 driver works in eglinfo/glxinfo
  (`LD_LIBRARY_PATH=/run/opengl-driver/lib GALLIUM_DRIVER=d3d12`), but:
  it cannot back KWin's GBM-over-vgem path; a real Qt client (plasmashell)
  lost the device during EGL setup and the Windows driver reset (screen
  blanked); the d3d12 VA-API driver fails to initialise on every device
  node (`vainfo`, driver init failed, no detail). `gpuApps` in the module
  is the switch for the application side. Retry after Intel driver updates.
- **Direct connection instead of the localhost relay.** mstsc cannot reach
  the WSL address (Ubuntu's firewalld drops it, see the README section on
  the shared network namespace). Measurements say the relay is not the
  bottleneck today (RTT ~1 ms, no backlog).
- **Upstream.** Report to KDE: krdp virtual-monitor streams never record
  their size (patches/krdp-virtual-monitor-stream-size.patch) and the
  frame-ack suspend handling (patches/krdp-suspended-frame-ack.patch).
  Both are local patches on 6.6.6; 6.7 carries the two upstream ones.
