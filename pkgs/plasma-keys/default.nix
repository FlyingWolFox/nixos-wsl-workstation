# plasma-keys.exe, the Windows-side keyboard helper for plasma-rdp's RemoteApp
# mode (see plasma-keys.c). Cross-compiled with MinGW.
{ pkgsCross }:
pkgsCross.mingwW64.stdenv.mkDerivation {
  pname = "plasma-keys";
  version = "1";
  src = ./.;
  dontConfigure = true;
  buildPhase = ''
    $CC -O2 -Wall -mwindows -o plasma-keys.exe plasma-keys.c -luser32 -lws2_32
  '';
  installPhase = "install -Dm755 plasma-keys.exe $out/bin/plasma-keys.exe";
}
