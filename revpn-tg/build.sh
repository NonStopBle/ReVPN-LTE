#!/usr/bin/env bash
# Build revpn-seal for the modem (static armhf) and this PC (x86_64).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
mkdir -p bin
arm-linux-gnueabihf-gcc -Os -Wall -static -s -o bin/revpn-seal-armhf  revpn-seal.c vendor/monocypher.c
cc                      -O2 -Wall -s         -o bin/revpn-seal-x86_64 revpn-seal.c vendor/monocypher.c
ls -la bin
