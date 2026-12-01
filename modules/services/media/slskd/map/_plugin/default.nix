{
  lib,
  stdenvNoCC,
  fetchPnpmDeps,
  nodejs,
  pnpm,
  pnpmConfigHook,
  gnutar,
  gzip,
}:
stdenvNoCC.mkDerivation (finalAttrs: {
  pname = "perses-map-panel";
  version = "0.1.0";

  src = lib.cleanSourceWith {
    src = ./.;
    filter = path: type: let
      name = baseNameOf path;
    in
      !(lib.elem name ["node_modules" "dist"])
      && !(lib.hasSuffix ".tar.gz" name);
  };

  pnpmDeps = fetchPnpmDeps {
    inherit (finalAttrs) pname version src;
    inherit pnpm;
    hash = "sha256-D/l1fYy1rkH5+mEiPGOl87D0wirfwNIZubkPL64voCU=";
    fetcherVersion = 5;
  };

  nativeBuildInputs = [nodejs pnpm pnpmConfigHook gnutar gzip];

  buildPhase = ''
    runHook preBuild
    pnpm type-check
    pnpm build
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    staging="$TMPDIR/PersesMapPanel"
    mkdir -p "$staging" "$out"
    cp -r dist/. "$staging/"
    cp -r schemas cue.mod "$staging/"
    cp package.json README.md LICENSE "$staging/"
    tar --sort=name --mtime='@1' --owner=0 --group=0 --numeric-owner \
      -C "$staging" -czf "$out/PersesMapPanel-${finalAttrs.version}.tar.gz" .
    runHook postInstall
  '';

  meta = {
    description = "OpenStreetMap-based world map panel for Perses";
    license = lib.licenses.asl20;
    platforms = lib.platforms.all;
  };
})
