#!/bin/zsh
# Builds Magic Screen for Windows on Intel/AMD and on ARM, each as one file, next to this script.
set -e
cd "${0:A:h}"
export DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1
[ $# -gt 0 ] || set -- win-x64 win-arm64
for r in "$@"; do
  dotnet publish App -c Release -r $r --self-contained -p:PublishSingleFile=true -p:IncludeNativeLibrariesForSelfExtract=true -p:EnableCompressionInSingleFile=true -p:DebugType=none -o "Magic Screen ($r)" -v quiet
  rm -f "Magic Screen ($r)"/*.pdb; ls -la "Magic Screen ($r)"
done
