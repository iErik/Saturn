{
  lib,
  stdenv,
  odin,
  src,
}:

stdenv.mkDerivation {
  pname = "saturnctl";
  version = "0.1.0";

  inherit src;

  nativeBuildInputs = [ odin ];

  buildPhase = ''
    runHook preBuild
    mkdir -p build
    odin build . -out:build/saturnctl -vet -strict-style -warnings-as-errors -o:speed
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    install -Dm755 build/saturnctl "$out/bin/saturnctl"
    runHook postInstall
  '';

  meta = with lib; {
    description = "Compositor-agnostic Wayland control daemon and CLI for Saturn";
    license = licenses.mit;
    platforms = platforms.linux;
    mainProgram = "saturnctl";
  };
}
