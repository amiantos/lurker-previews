# Copyright (c) 2026 Brad Root
# SPDX-License-Identifier: MPL-2.0

{
  lib,
  buildNpmPackage,
  importNpmLock,
  nodejs,
  makeWrapper,
  ffmpeg-headless,
}:

buildNpmPackage {
  pname = "lurker-previews";
  inherit (lib.importJSON ../package.json) version;
  src = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.unions [
      ../package.json
      ../package-lock.json
      ../server
      ../tsconfig.json
      ../vitest.config.ts
    ];
  };

  inherit nodejs;
  npmDeps = importNpmLock { npmRoot = ../.; };
  npmConfigHook = importNpmLock.npmConfigHook;
  npmFlags = [ "--ignore-scripts" ];
  dontNpmBuild = true;
  nativeBuildInputs = [ makeWrapper ];
  # The poster tests silently skip their video fixtures when ffmpeg is absent.
  nativeCheckInputs = [ ffmpeg-headless ];

  buildPhase = ''
    runHook preBuild
    node_modules/.bin/tsc --noEmit false --noEmitOnError --rootDir . --outDir dist
    find dist -name '*.test.js' -delete
    runHook postBuild
  '';

  doCheck = true;
  # The fetch tests serve their own origins on loopback.
  __darwinAllowLocalNetworking = true;
  checkPhase = ''
    runHook preCheck
    npm test
    runHook postCheck
  '';

  # tsx is a production dependency in a source checkout, so npm prune alone would keep it.
  installPhase = ''
    runHook preInstall
    npm pkg delete dependencies.tsx
    npm pkg set main=server/index.js scripts.start="node server/index.js"
    npm prune --omit=dev --no-save --ignore-scripts
    mkdir -p $out/lib/lurker-previews $out/bin
    cp -r node_modules package.json dist/server $out/lib/lurker-previews/
    makeWrapper ${lib.getExe nodejs} $out/bin/lurker-previews \
      --chdir $out/lib/lurker-previews \
      --add-flags "server/index.js" \
      --prefix PATH : ${lib.makeBinPath [ ffmpeg-headless ]} \
      --set NODE_ENV production
    runHook postInstall
  '';

  doInstallCheck = true;
  # npm can complete without installing the platform-specific sharp binary.
  installCheckPhase = ''
    runHook preInstallCheck
    cd $out/lib/lurker-previews
    ${lib.getExe nodejs} -e "require('sharp')"
    test ! -d node_modules/tsx
    test ! -d node_modules/typescript
    runHook postInstallCheck
  '';

  meta = {
    description = "Isolated link and media preview service for Lurker";
    homepage = "https://github.com/amiantos/lurker-previews";
    license = lib.licenses.mpl20;
    mainProgram = "lurker-previews";
    platforms = [
      "x86_64-linux"
      "aarch64-linux"
      "aarch64-darwin"
    ];
  };
}
