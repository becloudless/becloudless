{ fetchFromGitHub, stdenvNoCC, ... }: stdenvNoCC.mkDerivation {
    pname = "orangepi-firmware";
    version = "2024.01.24";
    dontBuild = true;
    dontFixup = true;
    compressFirmware = false;

    src = fetchFromGitHub {
        owner = "orangepi-xunlong";
        repo = "firmware";
        # renovate-digest: depName=orangepi-xunlong/firmware branch=master
        rev = "dc163b0ed2e0272d9ee31977a0e0a04884f0ae61";
        hash = "sha256-mltaup92LTGbuCXeGTMdoFloX3vZRbaUFVbh6lwveFs=";
    };

    installPhase = ''
        runHook preInstall

        mkdir -p $out/lib/firmware
        cp -a * $out/lib/firmware/

        runHook postInstall
    '';
}
