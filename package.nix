{
  lib,
  stdenvNoCC,
  fetchurl,
  unzip,
  makeWrapper,
  dotnetCorePackages,
  nix-update-script,
}:

stdenvNoCC.mkDerivation (finalAttrs: {
  pname = "tmodloader-server";
  version = "2026.10.3.1";

  src = fetchurl {
    url = "https://github.com/tModLoader/tModLoader/releases/download/v${finalAttrs.version}/tModLoader.zip";
    hash = "sha256-3qnCjQFZl+L29CIvKREs9i1FbTvhg7CIQh7wC/MP19Q=";
  };

  nativeBuildInputs = [
    unzip
    makeWrapper
  ];

  sourceRoot = ".";

  dontBuild = true;
  dontStrip = true;

  installPhase = ''
    runHook preInstall

    install -d "$out/share/tmodloader"
    cp -r . "$out/share/tmodloader/"

    # tModLoader derives its log directory from the install directory and offers no
    # flag to move it, so the store path needs a mount point the service can bind
    # a writable directory over.
    install -d "$out/share/tmodloader/tModLoader-Logs"

    # start-*.sh route through LaunchUtils/ScriptCaller.sh, which downloads its own
    # .NET into the install directory at runtime. The wrapper below is the only
    # supported entry point.
    chmod -x "$out/share/tmodloader"/start-*.sh

    makeWrapper ${lib.getExe' dotnetCorePackages.runtime_8_0 "dotnet"} "$out/bin/tmodloader-server" \
      --add-flags "$out/share/tmodloader/tModLoader.dll -server" \
      --chdir "$out/share/tmodloader" \
      --set DOTNET_CLI_TELEMETRY_OPTOUT 1 \
      --set DOTNET_NOLOGO 1

    runHook postInstall
  '';

  passthru.updateScript = nix-update-script {
    extraArgs = [
      "--url"
      "https://github.com/tModLoader/tModLoader"
      "--version-regex"
      "^v(.*)$"
    ];
  };

  meta = {
    description = "Dedicated server for tModLoader, a mod loader for Terraria";
    homepage = "https://www.tmodloader.net/";
    changelog = "https://github.com/tModLoader/tModLoader/releases/tag/v${finalAttrs.version}";
    license = lib.licenses.mit;
    sourceProvenance = [ lib.sourceTypes.binaryBytecode ];
    platforms = [ "x86_64-linux" ];
    mainProgram = "tmodloader-server";
  };
})
