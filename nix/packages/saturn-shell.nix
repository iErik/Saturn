{
  lib,
  stdenvNoCC,
  makeWrapper,
  pleamar,
  saturnctl,
  python3,
  wl-clipboard,
  cliphist,
  grim,
  imagemagick,
  libnotify,
  jq,
  coreutils,
  util-linux,
  fontconfig,
  xdg-utils,
  glib,
  pciutils,
  src,
}:

let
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
  ];

  runtimeSuffixPath = lib.makeBinPath [
    coreutils
    util-linux
    fontconfig
    xdg-utils
    glib
    pciutils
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

  meta = with lib; {
    description = "Saturn Pleamar desktop shell (Control Bar, Control Center, Toolbar, Settings, Snap)";
    license = licenses.mit;
    platforms = platforms.linux;
    mainProgram = "saturn-shell";
  };
}
