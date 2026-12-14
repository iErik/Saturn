{
  lib,
  stdenvNoCC,
  makeWrapper,
  writeText,
  noto-fonts-color-emoji,
  pleamar,
  saturnctl,
  pinboard,
  python3,
  wl-clipboard,
  cliphist,
  libqalculate,
  xdg-terminal-exec,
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
  bash,
  src,
  # An absolute path to a Saturn checkout (a string, so Nix never copies it).
  # When set, the wrappers run the scenes from it, so edits apply live, and a
  # saturnctl built in it (`make` in saturnctl/) comes first on PATH.
  devCheckout ? null,
}:

assert devCheckout == null || (builtins.isString devCheckout && lib.hasPrefix "/" devCheckout);

let
  # Snap's OCR runs tesseract without `-l`, so English is all it needs; the
  # default package bundles every language. Override `tesseract` for more.
  tesseractEng = tesseract.override { enableLanguages = [ "eng" ]; };

  # Everything the Shell runs besides its own programs; the devShell uses it too.
  runtimeTools = [
    pleamar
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
    # The Launcher: qalc for calculations, and xdg-terminal-exec, through
    # which pleamar launches apps that run in a terminal.
    libqalculate
    xdg-terminal-exec
  ];

  runtimePrefixPath =
    lib.optionalString (devCheckout != null) "${devCheckout}/saturnctl/build:"
    + lib.makeBinPath ([ saturnctl ] ++ runtimeTools ++ [ pinboard ]);

  # Suffixed: a user's own awww (whose client must match the running daemon)
  # or matugen takes precedence.
  runtimeSuffixTools = [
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

  runtimeSuffixPath = lib.makeBinPath runtimeSuffixTools;

  # Fonts the scenes ask for by family without bundling them: Noto Color
  # Emoji for the emoji selector. The wrappers point fontconfig at this file,
  # which keeps the system's configuration and adds their folders, so the
  # Shell finds them whatever the system has installed.
  fonts = [ noto-fonts-color-emoji ];
  fontsConf = writeText "saturn-fonts.conf" ''
    <?xml version="1.0"?>
    <!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd">
    <fontconfig>
      <include ignore_missing="yes">/etc/fonts/fonts.conf</include>
    ${lib.concatMapStrings (f: "  <dir>${f}/share/fonts</dir>\n") fonts}</fontconfig>
  '';
in
stdenvNoCC.mkDerivation {
  pname = if devCheckout == null then "saturn-shell" else "saturn-shell-dev";
  version = "0.1.0";

  # A dev build reads nothing from the source.
  src = if devCheckout == null then src else null;
  dontUnpack = devCheckout != null;

  nativeBuildInputs = [ makeWrapper ];

  dontBuild = true;

  installPhase = ''
    runHook preInstall

    mkdir -p "$out/bin"
  ''
  + (
    if devCheckout == null then
      ''
        share="$out/share/saturn/shells/pleamar"
        mkdir -p "$share"
        cp -r . "$share/"
        find "$share" -name '__pycache__' -type d -exec rm -rf {} +
        chmod +x "$share"/scripts/*.sh "$share"/scripts/*.py 2>/dev/null || true
      ''
    else
      ''
        share="${devCheckout}/shells/pleamar"
      ''
  )
  + ''

    makeWrapper "${lib.getExe pleamar}" "$out/bin/saturn-shell" \
      --add-flags "--scene $share/saturn.plm --no-hud" \
      --prefix PATH : "${runtimePrefixPath}" \
      --suffix PATH : "${runtimeSuffixPath}" \
      --set FONTCONFIG_FILE "${fontsConf}"

    makeWrapper "${lib.getExe pleamar}" "$out/bin/saturn-settings" \
      --add-flags "--scene $share/settings.plm --answer-as saturn-settings --no-hud" \
      --prefix PATH : "${runtimePrefixPath}" \
      --suffix PATH : "${runtimeSuffixPath}" \
      --set FONTCONFIG_FILE "${fontsConf}"

    # Through sh: makeWrapper checks its target exists, and a devCheckout is
    # out of the build's reach.
    makeWrapper "${lib.getExe' bash "sh"}" "$out/bin/saturn-snap" \
      --add-flags "$share/scripts/snap.sh" \
      --prefix PATH : "${runtimePrefixPath}" \
      --suffix PATH : "${runtimeSuffixPath}"

    # What Saturn's key bindings run (Saturn Settings, Keybindings).
    makeWrapper "${lib.getExe' bash "sh"}" "$out/bin/saturn-shortcut" \
      --add-flags "$share/scripts/shortcut.sh" \
      --prefix PATH : "${runtimePrefixPath}" \
      --suffix PATH : "${runtimeSuffixPath}"

    runHook postInstall
  '';

  # The awww the shell bundles, so the Home Manager module can run the
  # matching awww-daemon.
  passthru = {
    inherit awww fonts fontsConf;
    runtimeTools = runtimeTools ++ runtimeSuffixTools;
  };

  meta = with lib; {
    description = "Saturn Pleamar desktop shell (Control Bar, Control Center, Toolbar, Settings, Snap)";
    license = licenses.mit;
    platforms = platforms.linux;
    mainProgram = "saturn-shell";
  };
}
