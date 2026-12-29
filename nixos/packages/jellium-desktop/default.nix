{
  lib,
  fetchFromGitHub,
  rustPlatform,
  stdenv,
  symlinkJoin,
  pkg-config,
  wrapGAppsHook4,

  # Needed at runtime by CEF
  libGL,
  cef-binary,

  # Dependencies
  ffmpeg,
  mpv-unwrapped,
  libxkbcommon,
  libxcb,
}:
let
  mpvPrefix = symlinkJoin {
    name = "mpv-external-prefix";
    paths = [
      (lib.getDev mpv-unwrapped)
      (lib.getLib mpv-unwrapped)
    ];
  };

  # Jellyfin expects CEF in a certain layout.
  # Cf the Stremio package for the same issue.
  # Can't symlinkJoin here though because CEF uses the realpaths to determine icudtl.dat path
  # Trivial compilation and should stay correctly linked.
  # There's likely a Rust issue that is the reason why for the fixup.
  cef = stdenv.mkDerivation (finalAttrs: {
    name = "cef-for-jellyfin";
    dontUnpack = true;
    installPhase = ''
      mkdir -p $out
      cp -r ${cef-binary}/Release/* $out/
      cp -r ${cef-binary}/Resources/* $out/
    '';
  });
in
rustPlatform.buildRustPackage (finalAttrs: {
  pname = "jellium-desktop";
  version = "3.0.0-unstable-2026-06-21";

  src = fetchFromGitHub {
    owner = "andrewrabert";
    repo = "jellium-desktop";
    # renovate-digest: depName=andrewrabert/jellium-desktop branch=main
    rev = "f1c05fde646d9a091ecc47552a4b527958719acc";
    hash = "sha256-KatFwFuCrcUm1+A9Msi98Yem6JAQR2OmXHCZtCdhPC4=";
  };

  # Fixes some Cargo.lock issues
  cargoRoot = "src";
  cargoHash = "sha256-GqSk6ZjY34esHGBmaY7sbFjQI6q9e4J3Qu87tFEW6O0=";
  cargoLock = {
    # Fixes some other Cargo.lock issues
    lockFile = "${finalAttrs.src}/src/Cargo.lock";
    outputHashes = {
      "wl-proxy-0.1.2" = "sha256-8NMNPhBSW2gLXc9bwyg2kmHb12XIaV6b4PjM62xLldQ=";
    };
  };

  strictDeps = true;

  # the nightly-only `fetch_update` rename is a deprecation error under the `-D warnings` of the build
  env.RUSTFLAGS = "-A deprecated";

  nativeBuildInputs = [
    wrapGAppsHook4
    rustPlatform.bindgenHook # fixes clang issues
    pkg-config
  ];

  buildInputs = [
    libxcb
    libxkbcommon
    ffmpeg
  ];

  buildPhase = ''
    runHook preBuild
    cargo xtask build \
      --cef-path ${cef} \
      --external-mpv ${mpvPrefix} \
      --out build/
  '';

  installPhase = ''
    runHook preInstall

    install -Dm755 \
      build/jellyfin-desktop \
      $out/bin/jellyfin-desktop

    install -Dm644 \
      resources/linux/org.jellyfin.JellyfinDesktop.desktop \
      $out/share/applications/org.jellyfin.JellyfinDesktop.desktop
    install -Dm644 \
      resources/linux/org.jellyfin.JellyfinDesktop.metainfo.xml \
      $out/share/metainfo/org.jellyfin.JellyfinDesktop.metainfo.xml
    install -Dm644 \
      resources/linux/org.jellyfin.JellyfinDesktop.svg \
      $out/share/icons/hicolor/scalable/apps/org.jellyfin.JellyfinDesktop.svg

    runHook postInstall
  '';

  preFixup = ''
    gappsWrapperArgs+=(
      --prefix LD_LIBRARY_PATH : "${lib.makeLibraryPath [ libGL ]}" \
    )
  '';

  doCheck = false;

  meta = {
    description = "Jellyfin desktop client";
    homepage = "https://github.com/andrewrabert/jellium-desktop";
    license = lib.licenses.gpl2Only;
    mainProgram = "jellyfin-desktop";
    platforms = [ "x86_64-linux" ];
  };
})
