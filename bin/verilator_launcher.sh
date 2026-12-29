#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Edalize launcher (EDALIZE_LAUNCHER) that keeps the design's internal signals
# private. Edalize passes --public-flat-rw to Verilator for every cocotb run,
# which makes all signals accessible but the model many times slower. The last
# option wins, so it can only be undone at the end of the command line.
# Signals a test does need are listed in a verilator_config file.
set -euo pipefail

if [ "$1" = verilator ]; then
  set -- "$@" --no-public-flat-rw
fi
exec "$@"
