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
  headroom in kpipewire itself before hardware encode is needed. kpipewire's
  VA-API encoder only takes dmabufs (encoder.cpp filterFrame); Mesa's d3d12
  encoder reports failures as 0-byte segments without an error (debug build
  shows the reason); Mesa main has two likely fixes (!42990, !43042).
- **Applications on the GPU (`gpuApps`).** Status 2026-10-03 (details, patches
  and logs on branch `gpu-apps-experiments`, `experiments/gpu-apps/`):
  stencil writes remove the device (Intel bug, also on drivers .9033 and .9150, 2026-11-07); skipping
  redundant stencil clears in Mesa fixes most apps; Mesa must be built
  without LLVM (Intel's guest shader compiler bundles LLVM 14, Firefox
  crashed in Mesa's LLVM 21); threaded contexts corrupt rendering and
  remove the device with several GL contexts per process (also unmodified
  Mesa), `GALLIUM_THREAD=0` avoids it (2-3x llvmpipe). Next:
  1. ~~Package it~~ done 2026-10-03: `pkgs/mesa-d3d12.nix` (no LLVM, d3d12 +
     dzn, patches in `modules/patches/mesa-d3d12-*.patch`), `gpu-run` uses it
     with `GALLIUM_THREAD=0`, clear elide and the guard in block mode. Left:
     Firefox profile `gfx.webrender.all = true` and a Firefox run through the
     packaged build (ds-repro in all guard modes and Qt Quick checked
     2026-10-03: guard aborts/blocks, 340/340 stencil clears elided at 60
     fps, no device loss); then decide on `gpuApps` for the session. The test
     switches build as `nix build .#mesa-d3d12-experiments`
     (`GPU_RUN_MESA=<path> gpu-run ...`).
     Firefox 156 through the packaged gpu-run, 2026-11-08
     (~/rdp-work/firefox: ffgpu.sh, autoscroll.sh + scroll.html, attrib.py):
     WebRender and WebGL on D3D12, no guard hits, no LiveKernelEvent; but
     scrolling was worse than llvmpipe (touchpad: ~17 vs ~30 fps; a
     self-scrolling page: 35 vs 59 fps). Cause: WebRender's quad vertices
     have a 2-byte stride, d3d12 needs 4-byte vertex alignment, so u_vbuf
     translated them per draw and read the static index and vertex buffers
     back from GPU-only memory: two flush-and-waits per draw, 36 per frame,
     ~21 ms. Fixed by mesa-d3d12-buffer-shadow.patch (CPU copy of small
     static vertex/index buffers): 59.4 fps, 1 flush-and-wait per frame (the
     swap); the user: correct, much smoother, close to llvmpipe. Left per
     frame: the swap's full readback (~6 ms; Mesa presents through drisw +
     wl_shm since KWin offers no dmabuf) and checkerboarding on very fast
     flicks. Checked on the new build: aquarium 30k fish 12-20 fps (2-3 on
     llvmpipe), hubtown and Maps clean (Maps 2D only), YouTube works (it
     stalled without an audio server: fixed with WSLg's PulseAudio), 15 min
     soak without device loss, guard hits or LiveKernelEvent. Decision with
     the user: Firefox as a per-app GPU app (`firefoxGpu`), `gpuApps` stays
     off (stencil-based rendering is wrong, per-frame readback, unknown apps
     risk a TDR and a Windows freeze). Found on the way: Firefox has no shader cache
     (WEBRENDER_SHADER_CACHE off, Mesa's disk cache covers PSOs).
  2. ~~KWin on the LLVM-free Mesa~~ done 2026-11-07: kwinStart probes and
     runs KWin on mesaGpu (mesaGpuEnv "block", shared with gpu-run); the
     llvmpipe fallback stays (system Mesa when the probe fails).
  3. Optional: hunt the second threaded race (texture/upload side) so
     threaded mode (2x faster) becomes usable.
  4. Chromium: check GPU rasterization in `--block` mode visually; its GPU
     process crashes on Wayland in its own Vulkan code
     (ExternalVkImageBackingFactory), X11 works.
  5. Google Maps shows no 3D/tilt/rotation on this GPU; compare with
     Firefox on Windows to see whether it's Maps' GPU detection.
  6. Later ideas (notes on the branch): patch Intel's guest UMD to force its
     HiZ/depth-compression AIL workarounds (`intel-umd-ail-notes.txt`), or
     API remoting through a VMM (`vmm-proxy-rendering.md`).
- **Upstream reports (drafts in `~/gpu-apps-tests/`, copies on the branch).**
  microsoft/WSL#12634 comment (`wsl-12634-comment.md`, stencil finding, driver
  .9033 and .9150 included); Mesa issue (`mesa-issue-draft.md`) with
  `d3d12-atomic-state-mask.patch` (needs a portable atomic); optional Mesa MR
  for the stencil-clear skip; microsoft/wslg issue (`wslg-weston-crash-draft.md`,
  logs in `wslg-crash/`).
- ~~**Screencast delivers half the compositor rate.**~~ Fixed 2026-10-03:
  31 -> ~57 encoded fps with a 60 fps client (KWin output a clean 60 Hz).
  Causes: kpipewire dropped frames 16 ms apart (whole-ms pts against 16.67 ms;
  `kpipewire-frame-time-tolerance.patch`, krdp only); KWin paced from the end
  of each recording, read back synchronously on its main thread (missing
  vblanks) and repeated pts across vblanks (`kwin-screencast-memfd.patch`).
  Measuring CPU: guest % varies 2x between identical runs (vCPUs land on P
  or E cores, no PMU in the VM): compare A/B runs interleaved, per frame.
  KWin painted the scene twice per frame (output plus screencast) until
  2026-11-08 (kwin-skip-output-paint.patch, see the slide hitch entry).
- **No shader cache on d3d12** (2026-11-07). Mesa's d3d12 driver has no
  disk cache (st/mesa caches nothing, no GL program binaries, Qt's cache stays
  empty), the WSL D3D12 runtime has application shader caches disabled, and
  Intel's driver cache is unreachable. Every Qt Quick scene recompiles through
  Intel's igc/LLVM-14: KWin's Overview spends ~0.5 s on its first frame and
  skips its 200 ms animation; the Thumbnail Grid switcher took ~250 ms to
  appear (Compact/Sidebar ~120 ms, also KSvg lookups over 86 XDG data dirs).
  Probe (~/rdp-work/psocache, NOTES.md there): GetCachedBlob/CachedPSO works on
  driver .9150, PSO creation 3-7 ms -> <0.1 ms, main-thread compiler time -85%.
  Done 2026-11-07: mesa-d3d12-pso-cache.patch (Mesa disk cache per adapter
  and driver version, cached graphics/compute PSOs, D3D12_PSO_CACHE_DEBUG=1);
  glmark2 17.8 ms -> 1.2 ms of PSO creation, KWin's first Overview frame
  ~0.4 s -> <50 ms. Overview still had no animation: /etc/xdg/kdeglobals sets
  AnimationDurationFactor=0 (plasma-rdp.nix, from the llvmpipe/H.264 days).
- ~~**Full-screen animations at ~50 fps**~~ fixed 2026-11-07:
  krdp-shm-single-copy.patch + kpipewire-raw-frame-sink.patch (one copy
  PipeWire buffer -> two shared buffers, ~1 ms per full frame, presents
  16-17 ms apart, krdp ~0.17 s CPU for four full-screen animations). The
  "cold start" (first animations after a connect) is closed, see the slide
  hitch entry. History: (2026-11-07). KWin renders a clean
  60 Hz (perf CSV), its screencast never lacked a buffer nor waited on a
  readback (instrumented plugin, ~/rdp-work/kwin-screencast-instr.patch),
  but krdp presents full-screen frames every 19-20 ms: per 9 MB frame
  kpipewire copies memfd -> packet (main thread), then the video thread
  copies packet -> rect buffers (sendRawUpdate) and rects -> section with
  alpha set (SharedWindow::present, a per-pixel `| 0xff000000` loop), then
  waits ~3 ms for msrdc's ack. perf: memmove 47%, present 33% of krdp.
  50 fps on a 60 Hz panel judders. Fix: one copy memfd -> section
  (maybe plain memcpy if KWin sends opaque BGRA), and two shared buffers so
  the ack overlaps the next copy. Separately, the first animations after a
  connect start with 55-61 ms gaps. Also: restarting plasma-rdp-server alone
  now crashes krdp on connect (KWin refuses zkde_screencast to it); restart
  the whole session instead.
- **Desktop-switch slide hitch** (2026-11-08). Every slide (blur on or
  off) has one long KWin frame early on (24-46 ms render, 80-130 ms in), krdp
  then sees a 40-80 ms gap; the rest runs at 60 fps. KWin's main thread is
  mostly blocked, not busy: off-CPU stacks end in
  D3DKMTWaitForSynchronizationObjectFromCpu, d3d12_transfer_map ->
  d3d12_reset_batch -> d3d12_fence_finish and d3d12_flush_cmdlist_and_wait
  (Mesa d3d12 waits for the GPU on uploads/readbacks). Triggers at slide
  start: full texture uploads of the windows coming into view
  (st_TexSubImage via staging + blit), Breeze shadows regenerated on the CPU
  (BoxShadowRenderer), the screencast readback. Levers: KWin renders every
  frame twice (output + screencast), render once and blit; Mesa d3d12
  transfers without the synchronous waits; threaded context (known to
  corrupt with several contexts). 2026-11-08, perf sched: the waits are
  mostly host round trips (every D3DKMT call is a VM bus message): budget
  queries per batch were the largest part, fixed by
  mesa-d3d12-memory-info-cache.patch (host waits per 6 slides 1042 -> ~550
  ms, longest stall 28 -> ~10 ms, krdp gaps >25 ms per slide 5-9 -> 1-4).
  Allocation churn fixed 2026-11-08 by mesa-d3d12-placed-textures.patch
  (textures placed in pooled heaps; ~/rdp-work/alloc, uprobes on
  libgallium found the callers): of ~530 textures per 6 slides, ~300 were
  KWin's blur reallocating its 5 offscreen textures per pass (output and
  screencast) every frame while the floating panel animates its blur region
  (slides between a desktop with a maximized window and an empty one),
  ~150 st/mesa's temporary textures for blit-based TexSubImage (d3d12 sets
  PIPE_TEXTURE_TRANSFER_BLIT; BGRA uploads into RGBA8, e.g. the panel's
  1920x71 surface every frame), ~80 shadow textures. Placed resources cost
  no host call (~/rdp-work/placed probe). Host waits per 6 slides 558/585 ->
  370/358 ms, allocation calls ~530 -> ~35 each, krdp gaps >25 ms per slide
  2.3 -> 1.8 avg, largest 49-119 -> 36-78 ms; no LiveKernelEvent. Left:
  real fence waits (~280 ms, the time partly moved there) and the double
  render. Double render fixed 2026-11-08 (kwin-skip-output-paint.patch,
  KWIN_SKIP_OUTPUT_PAINT=1 on the KWin unit; ~/rdp-work/render2): the
  virtual output keeps its frame cycle but is not painted, the screencast
  is the only render and records once per presented output frame (without
  that lock, recordings repeated or skipped animation times: 41 repeats in
  six slides, visible stutter at an even rate). Uprobes on composite and
  ScreenCastStream::record, SlideEffect::prePaintScreen's presentTime per
  pass (render2/pacing.sh). Quiet host, six slides: screencast frames one
  vblank apart 88% -> 93%, skipped vblanks 25-28 -> 14-16, host waits 339
  -> 252 ms, main thread composite+screencast ~1640 -> ~1250 ms. Left: the
  start of each slide (the user sees it stutter; the first screencast
  frames pay texture uploads of windows sliding into view, blur buffers,
  shadows: up to ~47 ms) and fence waits (~150-200 ms). Slide starts,
  2026-11-08 (~/rdp-work/slidestart: analyze.py, startsplit.py; uprobes on
  d3d12_fence_finish and, since stacks do not unwind through libd3d12core,
  entry/return probes on Mesa functions to attribute each host call by
  time): half of all host wait time fell in the first 200 ms of each slide.
  Fixed in mesa-d3d12-host-round-trips.patch and
  mesa-st-texsubimage-discard.patch: blit-based TexSubImage mapped its
  fresh temporary texture without DISCARD, so d3d12 read it back and waited
  for the GPU to go idle on every upload (~200 ms per six slide starts);
  every submission armed a fence event (SetEventOnCompletion, ~650 host calls
  per six slides); the buffer cache dropped staging buffers after ~1 s
  (re-created at each slide start); the budget was read every 100 ms. KWin
  main thread host waits per six slides: ~250 -> 6-11 ms. Still ~1 krdp gap
  >25 ms per slide (largest 20-37 ms): not host waits any more. Parked
  2026-11-08, the user finds slides and maximizes "nice and smooth". If
  picked up: first check why whole windows are re-uploaded when a slide
  brings them into view (updateShmTexture 1920x1114/1920x1199 per slide:
  KWin dropping textures of hidden windows, or clients repainting when they
  become visible?); only then CPU work in the first frame (9 MB uploads,
  blur, shadows) and GPU time. Tool: ~/rdp-work/slide-measure.sh (perf sched record +
  timehist, KRDP_SHM_TRACE for krdp gaps).
  Cold start checked 2026-11-08 (~/rdp-work/coldstart: cold-test.sh,
  analyze.py): not PSO compiles. With an empty Mesa cache KWin compiles 12
  PSOs (5-15 ms each), 3 at session start and the rest within 0.6 s of the
  first frame of a connect, none during animations; a reconnect in a running
  session compiles none. Warm, empty, early (animations right after a connect)
  and reconnect runs all look alike: at most one 52-57 ms gap in the first
  minimize, then clean; slides 40-110 ms as above in every case. So it's the
  same long KWin frame at animation start as the slide hitch, not a separate
  problem. Also seen: the first write into each of krdp's two shared buffers
  takes 35-86 ms (first touch of the section pages; the first two frames
  of every connect only; could prefault at creation).
- ~~**/mnt/wslg-shm gone after boot**~~ fixed 2026-11-08: WSL's init
  unmounts it together with /mnt/c when it remounts its drives (4 minutes
  after boot, likely the Windows login; dmesg then shows `RemountVirtioFs
  ... connect port 50004 failed 110`) and never puts it back. Seen on two
  boots in a row. `wslg-shm-keeper.service` waits for the unmount
  (`findmnt --poll=umount --first-only`) and starts the mount unit again
  (~5 s).
- **Zero-copy GPU app frames (idea, 2026-11-08).** KWin offers no dmabuf
  formats (d3d12's "dmabufs" are D3D12 shared-handle fds: no GBM/vgem import,
  no format queries), so GPU apps present through drisw + wl_shm: per frame
  Mesa reads the whole back buffer back at swap (Firefox: ~6 ms, waits for
  the GPU), copies it into the wl_shm buffer, and KWin uploads it again (up
  to ~9 MB when everything changed). Firefox and KWin both run on mesa-d3d12
  in the same VM: Mesa's Wayland WSI could export the back buffer as a
  shared-handle fd through linux-dmabuf (private modifier or a small private
  protocol) and KWin's d3d12 import it (resource_from_handle), so KWin
  composites straight from the app's buffer. Unknowns: whether dxgkrnl lets
  a shared handle cross processes this way, format advertising to KWin
  (EGL dma-buf import queries), synchronisation (fences across processes),
  and what Xwayland/GLX clients do. Research project; the largest remaining
  per-frame cost for GPU apps after mesa-d3d12-buffer-shadow.patch.
- **Own WSL kernel for udmabuf (idea, 2026-11-10).** The stock kernel
  (6.18.33.2-microsoft-standard-WSL2) has `# CONFIG_UDMABUF is not set` and
  `# CONFIG_DMABUF_HEAPS is not set` (/proc/config.gz), so there is no way to
  wrap shared memory (e.g. a `wslg` DAX section) in a dmabuf; only vgem
  buffers. Needed by the VA-API proxy (Firefox/Chromium want dmabuf export)
  and any zero-copy frame path through the shared sections. Route: build the
  Microsoft WSL2-Linux-Kernel config with those two options and point
  `.wslconfig` `[wsl2] kernel=` at it. Costs: applies to every distro
  (Ubuntu too), and WSL updates no longer bring kernel fixes (dxgkrnl, the
  virtiofs remount) until it is rebuilt. Only when one of those projects
  needs it, and not during measuring runs. Changing the system distro
  (`systemDistro=`) instead gains little: Plasma uses only its PulseAudio,
  and /init (the drive remount) ships with WSL, not with it.
- ~~**Touchscreen as touch**~~ done 2026-11-09 (krdp-touch-input.patch):
  msrdc in RemoteApp mode answers the RDPEI input channel (protocol 3.0, 10
  contacts) and sends real contacts; krdp turns them into KWin fake-input
  touch. Checked: taps, one-finger scroll and flick and pinch in Firefox,
  long press (Plasma's edit mode on the desktop, Dolphin selection mode),
  window drags, no offset. Classic Qt widget apps (Kate) select on drag:
  app behaviour. Left: pen (RDPEI pen events arrive, not forwarded).
- **Touchpad scrolling over RDP** (2026-11-08/09, Firefox and Kate alike).
  RDP has no touchpad protocol: msrdc sends wheel events in 1/120 notch
  units (KRDP_WHEEL_TRACE=1 logs them). Slow movement = a stream of 2-3
  unit events, which krdp rounded to whole degrees, i.e. 0: fixed by
  krdp-wheel-precision.patch (slow scrolling works). Flicks: Windows'
  inertia keeps sending an event every 20 ms after the lift, but the RDP
  wheel field is 9 bits, so msrdc clamps each to +-255: a constant-speed
  plateau while the real value is above the cap, then only the tail of
  the deceleration; longer flicks glide longer, not faster, and repeated
  flicks do not add up. The data is lost inside msrdc. 2026-11-09: a
  low-level mouse hook sees the full deltas (up to ~2500 per event, every
  16 ms; slow scrolling 2-6); plasma-keys.exe now sends wheel events over
  the Plasma window through the keys side channel (records 0xFFFF/0xFFFE,
  int16 delta) and swallows msrdc's copy (krdp-side-channel-wheel.patch).
  The user: "slightly better, not right yet", to compare with touchpad
  scrolling in native Windows apps. Trace of that test:
  ~/rdp-work/tmp-2026-11-09/wheel-side-test.txt. Bigger alternative: raw
  touchpad contacts on Windows plus a KWin patch for finger-source axis
  events, so Plasma/apps do their own kinetic scrolling.
- **krdp sometimes hangs on stop** (2026-10-05): after a RemoteApp session
  whose msrdc was killed, systemd killed krdp after its stop timeout and the
  unit stayed failed, so the next Plasma session had no krdp. Fixed by
  reading, 2026-11-08 (krdp-teardown-deadlocks.patch): three cycles that
  could block forever. SharedWindow::close() held its mutex while gfxredir's
  Close() joined the channel thread (ack callback takes the mutex);
  clipboard callbacks went to the main thread with BlockingQueuedConnection
  while, on SIGTERM, the main thread joins the session thread, which joins
  the cliprdr thread; the SIGTERM handler called QCoreApplication::exit()
  inside the signal handler (now KSignalHandler). Not reproduced, before or
  after: ~/rdp-work/robust/stress.sh (msrdc force-killed mid-animation,
  reconnect, SIGTERM with a client connected; gdb stacks if stuck) ran 24
  kills + 6 stops on the old build and 12 + 4 on the new one, all clean,
  stops 0.2-0.45 s. msrdc reconnect into a running session works (36/36).
  Sleep/resume (2026-11-08, laptop slept then hibernated): msrdc logs off
  before sleep, krdp closes cleanly, the VM pauses, plasma-rdp-connect
  afterwards works. ~/rdp-work/robust/sleepwatch.sh logs state across it.
- ~~**Shift stuck after Shift+Meta+Down**~~ fixed 2026-11-08
  (krdp-release-held-keys.patch, plasma-keys.c). Shift pressed before Meta
  went through msrdc, its release to the next Windows window after the
  minimize; KWin tracks keys per fake-input device and drops releases of
  keys a device does not hold, and krdp neither released keys nor destroyed
  a connection's device (fake-input v4), so taps and reconnects could not
  clear it (wev showed `depressed: Shift`). Now krdp releases a session's
  held keys on close, on the client's Synchronize event, on RAIL
  deactivate and on keys-helper disconnect, and destroys its fake-input
  device (v5); plasma-keys releases untaken modifiers before the minimize
  and its taken keys on exit. Checked with wev (`-f wl_keyboard`, modifiers
  on focus) after Shift+Meta+Down and after msrdc killed with Shift held.
- **Own paravirtualized GPU via API remoting (idea, 2026-10-05).** With the
  shared-memory sections working, forward Vulkan (and GL through Zink) to a
  Windows process instead of using Intel's Linux D3D12 user driver (the
  stencil bug lives there). Candidates: Mesa's Venus guest driver (has a
  vtest transport: socket + shared memory, no virtio needed) or gfxstream
  (its host already runs on Windows for the Android emulator), a host
  service on Intel's mature Windows Vulkan/D3D12 driver, commands over
  hvsocket, buffers in WSL sections that D3D12 can map as heaps
  (OpenExistingHeapFromFileMapping). Presenting: KWin composites through the
  same path and the result goes to the RemoteApp window without a readback.
  Research project (weeks for a prototype, months to be dependable); the
  VA-API proxy below is the smaller first step on the same plumbing.
- **VA-API proxy to Windows (idea, 2026-10-04).** Since d3d12 video is broken
  on this machine (see GPU encode in the RDP plan), forward VA-API to Windows
  instead: a libva backend driver in Linux (template: nvidia-vaapi-driver)
  talking over hvsocket to a Windows service that decodes with D3D11
  video/DXVA (the mature path of Intel's Windows driver) and encodes with
  QuickSync (oneVPL) or the Media Foundation encoders. VA passes parsed
  picture/slice parameters that map nearly 1:1 to DXVA structures
  (reference: ffmpeg's dxva2_*.c, Mesa's d3d12 video). Decoded frames back to
  Linux: 186 MB/s at 1080p60 fits hvsocket (2.2 GB/s); better, the
  section-backed `wslg` virtiofs device (DAX) could share frame memory
  directly, the same plumbing as the encoder-free RDP path. mpv/ffmpeg
  (vaapi-copy) would work; Firefox/Chromium want dmabuf export + EGL import,
  and this kernel has no udmabuf or dma-heap (only vgem buffers): open
  question. QSV only through what VA can express. Estimate: weeks for an
  H.264/HEVC decode prototype. Do after the uncompressed RDP path (shares
  the hvsocket/shared-memory work).
- **RDP plan (agreed 2026-10-03).** CPU matters as much as fps:
  1. screencast rate (done, above); 2. kpipewire's copies (done 2026-10-04,
  `kpipewire-memfd-bgra.patch`: krdp CPU per frame -29%; x264 itself is only
  ~20-30% of krdp, the rest was conversion, copies, allocation); 2b. krdp's
  requested frame rate (done, `krdp-frame-rate-estimate.patch`: stale
  estimates, RTT term and a 0.5 factor held Windows clients at 23.5 fps; now
  ~60 fps with mstsc and msrdc at ~22% host CPU); 3. hvsocket transport (msrdc over vsock, `wslg_desktop.rdp`
  shows a non-RAIL session over hvsocket works; socat bridge first) and a
  vsock bandwidth test (decides whether uncompressed frames are viable).
  Done 2026-10-04: works, same fps and CPU as TCP for H.264, RTT 1 ms
  instead of ~37 ms. Recipe: `socat VSOCK-LISTEN:3390,fork,reuseaddr
  TCP:127.0.0.1:3390`; `msrdc.exe /wslg /v:<WSL2_VM_ID from
  /mnt/wslg/weston.log> /hvsocketserviceid:00000D3E-FACB-11E6-BD58-64006A7986D3
  <file.rdp>` (without /wslg it ignores the hvsocket and times out); the
  .rdp needs `hvsocketenabled:i:1`, `enablecredsspsupport:i:1`, username and
  a DPAPI `password 51:b:` (PowerShell ConvertFrom-SecureString). Bandwidth
  WSL -> Windows process: hvsocket ~2.2 GB/s, TCP via the localhost relay
  ~124 MB/s; uncompressed 1536x960@60 is ~340 MB/s, so encoder-free frames
  are viable over hvsocket only. Next: krdp listening on AF_VSOCK itself, a
  launcher for msrdc (VM ID changes per boot), and the uncompressed/planar
  GFX codec over hvsocket. Uncompressed prototype v1 (2026-10-04,
  ~/rdp-work/uncompressed/NOTES.md): full frames work (~59 fps, lossless,
  local client) but cost krdp as much CPU as H.264 (~6 copies of 340 MB/s);
  v2 (damage rects + shadow buffer in krdp, same notes): msrdc over hvsocket
  ~59 fps with krdp at 34% vCPU / host 15% (H.264: 91% / 22%); full-screen
  motion ~45 fps at about H.264's cost. Productionised 2026-10-04: krdp
  listens on vsock 3390 itself, vsock clients get uncompressed, TCP clients
  H.264; `plasma-rdp-connect` starts msrdc. Copy reduction done 2026-10-04
  (`krdp-vsock-fewer-copies.patch`, `kpipewire-raw-pooled-packets.patch`,
  `freerdp-dvc-large-pdus.patch`, `kwin-screencast-memfd-damage-copy.patch`,
  glibc tunables on the krdp unit; tools in ~/rdp-work/copies, README there):
  full-screen motion krdp ~100% -> ~50% of a vCPU at 6-11 -> 20-24 frames/s
  actually delivered; a small animation 18% -> 9%; KWin 13-15% -> 11%. Found
  on the way: FreeRDP's channel queue was unbounded, so frames piled up when
  msrdc was slower than the screen (earlier full-screen "45 fps" was the
  queued rate); msrdc's single decode thread was the limit at ~60-100 MB/s
  with 1600-byte PDUs, ~140-230 MB/s with 16256-byte ones. Open:
  - Full-screen motion is client-bound (~15-24 fps at 9 MB/frame). Next
    lever is no RDP for pixels: shared memory. Probe done 2026-10-04
    (~/rdp-work/shm/NOTES.md): the `wslg` virtiofs DAX device gives sections
    both sides map at RAM speed (Linux writes a full frame in 0.4 ms, Windows
    reads it in 0.7 ms, plain OpenFileMapping on Windows). Prototype of
    msrdc's RAIL + gfxredir route (as WSLg does; ~/rdp-work/shm/proto):
    full-frame 1920x1200 at 50-57 fps, msrdc 18% of one core, host 8%
    (uncompressed RDP: 15-24 fps, decode thread pegged, host ~25%). Being
    integrated into krdp (RAIL session, the desktop as one window):
    krdp-vsock-shared-window.patch, plasma-rdp-connect's default since
    2026-10-04. Full-screen motion 40-49 fps (glxgears' own limit) at krdp
    23% / host 16%; small animation 57-59 fps at 7%. Checked by the user:
    smooth large drags, low lag, sharp with Windows display scaling, Plasma cursor
    shapes, minimize/restore like any borderless app (Meta+Down). Clipboard
    fixed 2026-10-04 (krdp-plasma-clipboard.patch: never wired in --plasma
    mode). Keys: Windows keeps Meta, Alt+Tab, Alt+F4 in RemoteApp mode
    (keyboardhook:i:1 does not help); plasma-keys.exe (pkgs/plasma-keys)
    takes them while the window has focus and sends them to krdp
    (krdp-keys-side-channel.patch); Meta+Shift+Down minimizes; it also
    brings the window to the front at start. Open: sleep/resume and msrdc
    reconnect untested; Windows Defender may one day dislike an unsigned
    keyboard hook. Fixed 2026-11-07: plasma-keys.exe waits 10 minutes for the
    first window (msrdc's security prompt) and a new helper takes over from a
    running one (quit event), so a stale one can no longer swallow the start;
    plasma-rdp-connect refuses when krdp is not listening.
  - ~~KWin's own Qt Quick windows~~ fixed 2026-11-07: KWin on mesaGpu
    (stencil clear skipped) plus kwin-qpa-texture-readback.patch; the
    Alt+Tab switcher appears and selects the highlighted window, no TDR on
    driver .9150. OSDs and snap outlines not checked yet. History: they
    never appeared on d3d12: "QRhiGles2: Failed to make context
    current" / "Failed to create RHI". The QPA plugin renders internal
    windows into GBM dmabufs imported as textures, which d3d12 cannot import
    (same as the virtual output, kwin-virtual-texture-layer.patch). Without
    the popup the switcher also selects "one tab ahead" of the highlighted
    window. Tried 2026-10-05 (~/rdp-work/kwin-qpa): render internal windows
    into a plain texture read back into shm buffers. It renders, and Qt
    Quick's stencil clear on the depth-stencil FBO removed the D3D12 device
    (TDR, Windows recovered). Next attempt only with the user's go: an FBO
    without stencil (Qt Quick then clips with scissor only), or KWin's
    internal windows rendered by llvmpipe/QPainter instead of d3d12. Possible next: KWin
    writing straight into the shared buffer (skip krdp's copy), two
    buffers to write while msrdc reads. Lossless codecs, checked 2026-10-04: all decode
    on the CPU in msrdc (hardware only for H.264/AV1). FreeRDP encodes only
    Planar (ClearCodec and ZGFX compression are stubs); Planar tested
    (~/rdp-work/copies/patches/krdp-planar-experiment.patch): huge ratio on
    gears, but FreeRDP's encoder takes 136 ms per full frame on one thread
    (~15 ms/MB vs ~3 uncompressed), so fps halved (13 -> 5 full screen,
    15 -> 8.5 small). Only worth it with a fast (SIMD, threaded) encoder.
  - Left in krdp: FreeRDP's GFX server still copies each PDU into a fresh
    stream and again for ZGFX segmentation (~8% of krdp), and the channel
    write copies into 16 KB pieces; a FreeRDP patch could build the PDU once.
  - Excess damage: in one long-running session every animation frame
    reported the whole visible desktop as damaged (4-6 MB/frame for a 300x300
    window; plasmashell was not committing, no KWin effects loaded; scale
    100% vs 125% made no difference). Gone after a session restart; in the
    fresh session about 1 frame in 3 of a 300x300 gears window still carried
    a region from the window's top-left to the screen's bottom-right corner. Watch for
    it (`raw rect` debug lines in ~/rdp-work/copies' stats build) and find
    which item repaints if it comes back.

  4. GPU encode, investigated 2026-10-04 (driver .9033; unchanged on .9150 2026-11-07, Mesa 26.1.8; tools,
  debug patch and notes in ~/rdp-work/vaapi): VA-API needs
  `GALLIUM_DRIVER=d3d12` to initialise on the vgem node. Three separate
  problems: (a) the encoder runs and writes the bitstream, but Intel's WSL
  driver never performs ResolveEncoderOutputMetadata (old and new API, same
  or separate queue): the resolved metadata stays all zeros, which Mesa
  reports as a 0-byte frame. The raw hardware metadata has the end offset of
  the bitstream in qword 7 (verified on 10 frames), a workaround with an
  Intel-private layout. (b) NV12 transfers into/out of VA surfaces (ffmpeg
  hwupload/hwdownload) corrupt luma at every size tried (chroma partly
  exact), so the encoder input is wrong and decoded frames are grey; unknown
  whether a GPU-side input (e.g. from KWin's GL texture) is affected.
  (c) hevc_vaapi hangs forever (fence never signals, no TDR); av1 trips an
  ffmpeg assertion; (d) H.264 *decode* returns macroblock garbage too, so
  hardware decode for applications does not work either. Also: kpipewire's
  VA-API encoder takes dmabufs only. Full notes and an upstream report draft:
  ~/rdp-work/vaapi/NOTES.md, bug-report-draft.md. 5. presentation without
  encoding (shared memory via WSL's section-backed virtiofs device, Windows-side
  viewer). xrdp rejected (X11 only, llvmpipe, still CPU x264). Note: krdp's
  x264 is already ultrafast + zerolatency, not veryfast.
- **RDP is now the bottleneck (2026-10-03 comparison; since 2026-10-04 we
  are at ~60 fps vs Hyper-V's 37-40, this entry is history).** A live Kubuntu in a
  Hyper-V VM (llvmpipe, VMConnect basic session: the Windows host
  captures the synthetic framebuffer and encodes, transport over the VM bus)
  feels smoother; PresentMon on the client: YouTube 37-40 fps there, against
  our ~29-32 fps encoded (KWin 60 Hz, screencast ~32 fps, CPU x264). Same
  llvmpipe speed (aquarium 30k fish 2-3 fps). Measure both with PresentMon on
  the client process (`mstsc.exe`, or `msrdc.exe` under `vmconnect.exe`).
  Leads: the encoder pipeline (screencast half rate, colour conversion, x264,
  VA-API below), and the transport: WSLg starts its client as
  `msrdc.exe /wslg /silent /v:<VM-ID> /hvsocketserviceid:<GUID>` (seen in
  /mnt/wslg/stderr.log), i.e. msrdc can reach a service inside the WSL VM over
  a Hyper-V socket; if krdp/FreeRDP could listen on AF_VSOCK, no TCP relay.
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
- **Small things noticed along the way.** `at-spi2-registryd` processes pile up,
  one per Plasma session; `sudo nixos-rebuild` on a dirty tree can leave
  root-owned objects in `.git/objects` (blocks commits; `sudo chown -R
  nixos:users .git/objects/<dir>`); other distros' udev may use gids other
  than Ubuntu's 44/992; WSL 2.9 pre-release kernels
  have no DRM and `systemd-binfmt` fails there; the vendor's support tool failed to
  start/update on Windows after the GPU crashes (reboot the PC if Windows
  acts up after a freeze).

## Windows bridge (WINDOWS-BRIDGE.md)

- Design written 2026-10-03: restart warning and preshutdown save, toast
  forwarding, Windows windows raised over mstsc, SSO by routing logins to the
  Windows browsers, S0ix resume handling, vmmem throttling/affinity. Nothing
  built; prototypes wait until the RDP CPU measurements are done. Start with
  the experiments list at the end of the file.
