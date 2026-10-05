# WslNotifyd: an org.freedesktop.Notifications server that shows Linux
# notifications as Windows toasts. Two halves: the Linux daemon (D-Bus side)
# and WslNotifydWin.exe, which it starts through WSL interop and talks to over
# gRPC. Its runner copies WslNotifydWin into %TEMP%\WslNotifydWin and only
# replaces that copy when the hash differs, so the hash below is the upstream
# short commit, the same one an install.sh build of this commit uses (the
# Ubuntu distro has one): both distros then share one Windows copy instead of
# deleting it under each other.
#
# Regenerate the NuGet lock files after changing rev:
#   nix build .#wslnotifyd.fetch-deps && ./result pkgs/wslnotifyd/deps.json
#   nix build .#wslnotifyd.passthru.win.fetch-deps && ./result pkgs/wslnotifyd/deps-win.json
{
  lib,
  buildDotnetModule,
  dotnetCorePackages,
  fetchFromGitHub,
  gtk3,
  glib,
  gdk-pixbuf,
  pango,
  cairo,
  at-spi2-core,
  bash,
  coreutils,
  glibc,
  gnused,
}:

let
  rev = "2de45206a6005346dc07d391e3e0907646b6a294";
  hash = builtins.substring 0 7 rev;
  version = "0-unstable-2025-03-16";
  src = fetchFromGitHub {
    owner = "ultrabig";
    repo = "WslNotifyd";
    inherit rev;
    hash = "sha256-4TYCTjt/ZbmoBKizyM/OCgYpKw1xE1uacnP49zIpZsU=";
  };
  dotnet-sdk = dotnetCorePackages.sdk_8_0;

  win = buildDotnetModule {
    pname = "wslnotifyd-win";
    inherit version src dotnet-sdk;
    projectFile = "WslNotifydWin/WslNotifydWin.csproj";
    nugetDeps = ./deps-win.json;
    runtimeId = "win-x64";
    selfContainedBuild = true;
    executables = [ ];
    # Windows binaries: nothing to patch or strip.
    dontFixup = true;
  };
in
buildDotnetModule {
  pname = "wslnotifyd";
  inherit version src dotnet-sdk;
  projectFile = "WslNotifyd/WslNotifyd.csproj";
  nugetDeps = ./deps.json;
  dotnet-runtime = dotnetCorePackages.aspnetcore_8_0;
  dotnetFlags = [ "-p:CustomGitHash=${hash}" ];
  # GtkSharp looks up icon themes for notification icons; it dlopens each
  # of these libraries by name, not only gtk3.
  runtimeDeps = [ gtk3 glib gdk-pixbuf pango cairo at-spi2-core ];
  executables = [ "WslNotifyd" ];

  # Program.cs runs WslNotifydWin/scripts/runner-release.sh next to its own
  # executable; the scripts need cmd.exe (interop), wslpath, iconv, cp, sed.
  postInstall = ''
    cp -r ${win}/lib/wslnotifyd-win $out/lib/wslnotifyd/WslNotifydWin
    chmod -R u+w $out/lib/wslnotifyd/WslNotifydWin
    cp -r WslNotifydWin/scripts $out/lib/wslnotifyd/WslNotifydWin/scripts
    chmod +x $out/lib/wslnotifyd/WslNotifydWin/scripts/*.sh
    patchShebangs $out/lib/wslnotifyd/WslNotifydWin/scripts
    # The copy comes from the read-only store; without this the runner
    # cannot write __hash__ into it, nor replace it next time.
    sed -i 's|^\( *\)cp -r "\''${copy_src}" "\''${dst}"$|&\n\1chmod -R u+w "\''${dst}"|' \
      $out/lib/wslnotifyd/WslNotifydWin/scripts/runner.sh
    grep -q 'chmod -R u+w' $out/lib/wslnotifyd/WslNotifydWin/scripts/runner.sh
    for s in $out/lib/wslnotifyd/WslNotifydWin/scripts/*.sh; do
      sed -i '2i export PATH=${lib.makeBinPath [ coreutils glibc.bin gnused ]}:/bin:$PATH' "$s"
    done
  '';
  nativeBuildInputs = [ bash ];

  passthru = { inherit win; };

  meta = {
    description = "Desktop notifications from WSL as Windows toasts";
    homepage = "https://github.com/ultrabig/WslNotifyd";
    license = lib.licenses.mit;
    mainProgram = "WslNotifyd";
    platforms = [ "x86_64-linux" ];
  };
}
