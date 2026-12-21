#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

missing=()
for package in libmpc3 libmpfr6; do
  if ! dpkg-query -W -f='${db:Status-Status}\n' "$package" 2>/dev/null | grep -qx installed; then
    missing+=("$package")
  fi
done

if (( ${#missing[@]} == 0 )); then
  echo "RISC-V toolchain runtime libraries are already installed."
  exit 0
fi

# Use only the Ubuntu 24.04 runner's archive and security mirrors. An
# unrelated third-party repository can otherwise break every simulation.
sources=/etc/apt/sources.list.d/ubuntu.sources
if [[ ! -s "$sources" ]]; then
  echo "Missing Ubuntu package sources at $sources" >&2
  exit 1
fi
options=(
  -o "Dir::Etc::sourcelist=$sources"
  -o Dir::Etc::sourceparts=-
  -o Acquire::Retries=3
)
sudo apt-get "${options[@]}" update -qq --no-list-cleanup --error-on=any
sudo apt-get "${options[@]}" install -qq -y --no-install-recommends "${missing[@]}"
