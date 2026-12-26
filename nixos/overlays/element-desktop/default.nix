# TODO: Remove once nixpkgs ships element >= 1.12.35.
# element-desktop/element-web 1.12.33 embed Element Call 0.26.1, which cannot use
# the native MatrixRTC transports of tuwunel (needs Element Call >= 0.28.1).
{ ... }:
final: prev:
let
  # renovate: datasource=github-releases depName=element-hq/element-web extractVersion=^v(?<version>.+)$
  version = "1.12.36";
  src = final.fetchFromGitHub {
    owner = "element-hq";
    repo = "element-web";
    tag = "v${version}";
    hash = "sha256-SnZjhi7gXH+e8uI2DIKjLw7qwJN3vVailJSMU3hqxck=";
  };
  pnpmDeps = final.fetchPnpmDeps {
    pname = "element";
    inherit version src;
    pnpm = final.pnpm_11;
    fetcherVersion = 4;
    hash = "sha256-+vDpUucpvUcg8GeCwSccEQFIX1TVfwXBU/L/O+6Y5wA=";
  };
in
{
  element-web-unwrapped = prev.element-web-unwrapped.overrideAttrs (old: {
    inherit version src pnpmDeps;

    # Element Call is now a regular npm dependency, do not overwrite it with the
    # component built from a pinned git revision.
    buildPhase = ''
      runHook preBuild

      cd apps/web

      export VERSION=${version}
      faketty pnpm run build

      runHook postBuild
    '';
  });

  element-desktop = prev.element-desktop.overrideAttrs (old: {
    inherit version src pnpmDeps;
  });
}
