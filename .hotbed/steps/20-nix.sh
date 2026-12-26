#!/usr/bin/env bash
set -eo pipefail

# Nix for the flake's packages (kernel kit, sysroots, images), used by the workspace's own user without a daemon,
# and what an incremental kernel build outside Nix needs (scripts/kernel-kit-dev.sh). Linux only: the store is /nix.
[ "$(uname -s)" = "Linux" ] || exit 0

MISSING=()
for pkg in nix-bin flex bison bc rsync; do
  dpkg -s "$pkg" >/dev/null 2>&1 || MISSING+=("$pkg")
done
if [ "${#MISSING[@]}" -gt 0 ]; then
  sudo apt-get update -qq
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${MISSING[@]}"
fi

sudo mkdir -p /etc/nix
printf '%s\n' 'experimental-features = nix-command flakes' 'sandbox = false' 'max-jobs = 4' 'cores = 0' 'build-users-group =' |
  sudo tee /etc/nix/nix.conf >/dev/null
[ -w /nix/store ] && [ "$(stat -c %U /nix/store)" = "$(id -un)" ] || sudo chown -R "$(id -un)" /nix
# Without this, every command would look for the daemon.
sudo tee /etc/profile.d/nix-single-user.sh >/dev/null <<<'export NIX_REMOTE='
NIX_REMOTE= nix --version
