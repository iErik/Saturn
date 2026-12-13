{
  lib,
  stdenvNoCC,
  makeWrapper,
  pleamar,
  python3,
  wl-clipboard,
  ffmpeg,
  imagemagick,
  coreutils,
  util-linux,
  pinboardSrc,
  rimLightShader,
  commonScrollbar,
  commonGlassSurface,
}:

let
  runtimePrefixPath = lib.makeBinPath [
    pleamar
    python3
    wl-clipboard
    ffmpeg
    imagemagick
  ];

  runtimeSuffixPath = lib.makeBinPath [
    coreutils
    util-linux
  ];
in
stdenvNoCC.mkDerivation {
  pname = "pinboard";
  version = "0.1.0";

  src = pinboardSrc;

  nativeBuildInputs = [ makeWrapper ];

  dontBuild = true;

  installPhase = ''
    runHook preInstall

    app_dir="$out/share/saturn/apps/pinboard"
    shader_dir="$out/share/saturn/shells/pleamar/shaders"
    common_dir="$out/share/saturn/shells/pleamar/common"
    mkdir -p "$app_dir" "$shader_dir" "$common_dir" "$out/bin" \
      "$out/share/applications" \
      "$out/share/icons/hicolor/scalable/apps" \
      "$out/share/mime/packages"

    cp -r . "$app_dir/"
    find "$app_dir" -name '__pycache__' -type d -exec rm -rf {} +
    chmod +x "$app_dir"/scripts/*.sh "$app_dir"/scripts/*.py 2>/dev/null || true

    # Preserve relative references (`../../shells/pleamar/{shaders,common}/...`)
    cp "${rimLightShader}" "$shader_dir/rim_light.wgsl"
    cp "${commonScrollbar}" "$common_dir/scrollbar.plm"
    cp "${commonGlassSurface}" "$common_dir/glass_surface.plm"

    makeWrapper "$app_dir/scripts/open.sh" "$out/bin/pinboard" \
      --prefix PATH : "${runtimePrefixPath}" \
      --suffix PATH : "${runtimeSuffixPath}"

    install -Dm644 "$app_dir/icons/saturn.pinboard.svg" \
      "$out/share/icons/hicolor/scalable/apps/saturn.pinboard.svg"

    install -Dm644 "$app_dir/desktop/saturn-pinboard-mime.xml" \
      "$out/share/mime/packages/saturn-pinboard.xml"

    cat > "$out/share/applications/saturn.pinboard.desktop" <<EOF
    [Desktop Entry]
    Type=Application
    Name=Pinboard
    Comment=Infinite-canvas reference image board
    Exec=$out/bin/pinboard %f
    Icon=saturn.pinboard
    Terminal=false
    Categories=Graphics;Utility;
    MimeType=application/x-pinboard;
    StartupWMClass=saturn.pinboard
    EOF

    runHook postInstall
  '';

  meta = with lib; {
    description = "Infinite-canvas reference image and video board built with Pleamar";
    license = licenses.mit;
    platforms = platforms.linux;
    mainProgram = "pinboard";
  };
}
