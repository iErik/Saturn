{
  lib,
  stdenvNoCC,
  makeWrapper,
  pleamar,
  saturnctl,
  pinboard,
  python3,
  wl-clipboard,
  cliphist,
  grim,
  imagemagick,
  libnotify,
  jq,
  ddcutil,
  tesseract,
  ffmpeg,
  gawk,
  awww,
  matugen,
  coreutils,
  util-linux,
  fontconfig,
  xdg-utils,
  glib,
  pciutils,
  src,
}:

let
  # Snap's OCR runs tesseract without `-l`, so English is all it needs; the
  # default package bundles every language. Override `tesseract` for more.
  tesseractEng = tesseract.override { enableLanguages = [ "eng" ]; };

  runtimePrefixPath = lib.makeBinPath [
    pleamar
    saturnctl
    python3
    wl-clipboard
    cliphist
    grim
    imagemagick
    libnotify
    jq
    ddcutil
    tesseractEng
    ffmpeg
    pinboard
  ];

  # Suffixed: a user's own awww (whose client must match the running daemon)
  # or matugen takes precedence.
  runtimeSuffixPath = lib.makeBinPath [
    coreutils
    gawk
    util-linux
    fontconfig
    xdg-utils
    glib
    pciutils
    awww
    matugen
  ];
in
stdenvNoCC.mkDerivation {
  pname = "saturn-shell";
  version = "0.1.0";

  inherit src;

  nativeBuildInputs = [ makeWrapper ];

  dontBuild = true;

  installPhase = ''
    runHook preInstall

    share="$out/share/saturn/shells/pleamar"
    mkdir -p "$share" "$out/bin"
    cp -r . "$share/"
    find "$share" -name '__pycache__' -type d -exec rm -rf {} +
    chmod +x "$share"/scripts/*.sh "$share"/scripts/*.py 2>/dev/null || true

    makeWrapper "${lib.getExe pleamar}" "$out/bin/saturn-shell" \
      --add-flags "--scene $share/saturn.plm --no-hud" \
      --prefix PATH : "${runtimePrefixPath}" \
      --suffix PATH : "${runtimeSuffixPath}"

    makeWrapper "${lib.getExe pleamar}" "$out/bin/saturn-settings" \
      --add-flags "--scene $share/settings.plm --answer-as saturn-settings --no-hud" \
      --prefix PATH : "${runtimePrefixPath}" \
      --suffix PATH : "${runtimeSuffixPath}"

    makeWrapper "$share/scripts/snap.sh" "$out/bin/saturn-snap" \
      --prefix PATH : "${runtimePrefixPath}" \
      --suffix PATH : "${runtimeSuffixPath}"

    runHook postInstall
  '';

  # The awww the shell bundles, so the Home Manager module can run the
  # matching awww-daemon.
  passthru = { inherit awww; };

  meta = with lib; {
    description = "Saturn Pleamar desktop shell (Control Bar, Control Center, Toolbar, Settings, Snap)";
    license = licenses.mit;
    platforms = platforms.linux;
    mainProgram = "saturn-shell";
  };
}
