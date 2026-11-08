# Mesa for applications on the Windows GPU (modules/plasma-rdp.nix, gpu-run):
# d3d12 (GL) and dzn (Vulkan) only, built without LLVM, with the stencil
# workaround and a shader/pipeline state cache. Not a system Mesa: gpu-run puts it ahead of /run/opengl-driver
# per process.
#
# Without LLVM because Intel's guest shader compiler (libigc.so, loaded by the
# D3D12 UMD) bundles LLVM 14, and Mesa's LLVM in the same process collides
# with it (Firefox crashed in LLVM 21 symbols called from igc). That also
# means no llvmpipe, softpipe, rusticl, zink or video codecs here.
#
# experiments = true adds the test switches from the stencil hunt
# (mesa-d3d12-experiment-switches.patch); `nix build .#mesa-d3d12-experiments`.
# A Mesa update that breaks any of the patches fails the build here.
{ lib, mesa, experiments ? false }:

(mesa.override {
  galliumDrivers = [ "d3d12" ];
  vulkanDrivers = [ "microsoft-experimental" ]; # dzn
  vulkanLayers = [ ];
}).overrideAttrs (old: {
  pname = "mesa-d3d12" + lib.optionalString experiments "-experiments";

  patches = (old.patches or [ ]) ++ [
    ../modules/patches/mesa-d3d12-atomic-state-mask.patch
    ../modules/patches/mesa-d3d12-tracelog.patch
    ../modules/patches/mesa-d3d12-stencil-workaround.patch
    # Disk cache and cached pipeline states: nothing else caches compiled
    # shaders under WSL (see the patch header).
    ../modules/patches/mesa-d3d12-pso-cache.patch
    # Budget queries are host round trips under WSL; at most every 100 ms.
    ../modules/patches/mesa-d3d12-memory-info-cache.patch
    # Textures placed in pooled heaps: committed ones cost host round trips.
    ../modules/patches/mesa-d3d12-placed-textures.patch
    # Fence events armed lazily, longer buffer cache, rarer budget reads.
    ../modules/patches/mesa-d3d12-host-round-trips.patch
    # The fresh upload texture is discarded on map (d3d12 read it back and
    # waited for the GPU to go idle on every BGRA upload).
    ../modules/patches/mesa-st-texsubimage-discard.patch
    # CPU copy of small static vertex/index buffers: u_vbuf's per-draw reads
    # (WebRender's 2-byte vertex stride) no longer flush and wait.
    ../modules/patches/mesa-d3d12-buffer-shadow.patch
  ] ++ lib.optional experiments ../modules/patches/mesa-d3d12-experiment-switches.patch;

  # Later -D options override nixpkgs' earlier ones (same set the dev tree
  # in gpu-apps-experiments was built and tested with).
  mesonFlags = old.mesonFlags ++ [
    (lib.mesonEnable "llvm" false)
    (lib.mesonEnable "shared-llvm" false)
    (lib.mesonBool "draw-use-llvm" false)
    (lib.mesonBool "amd-use-llvm" false)
    (lib.mesonBool "gallium-rusticl" false)
    (lib.mesonBool "install-mesa-clc" false)
    (lib.mesonOption "tools" "")
    (lib.mesonBool "teflon" false)
    (lib.mesonOption "video-codecs" "")
  ];

  # Outputs nixpkgs fills from parts this build does not have.
  postInstall = old.postInstall + ''
    mkdir -p $cross_tools $spirv2dxil
  '';
  postFixup = builtins.replaceStrings [ " $opencl/lib/libRusticlOpenCL.so" ] [ "" ] old.postFixup;
})
