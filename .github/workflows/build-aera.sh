#!/usr/bin/env bash
# AERA recovery build for tapas, meant to run inside an SSH session on a GitHub runner.
# Usage: ./build-aera.sh [all|sync|tree|build]   (default: all)
# Safe to re-run: the source is synced once, the tree is refreshed every time.

# Run inside tmux so the build survives a dropped SSH connection.
# Reconnect later with: tmux attach -t build
if [ -z "$TMUX" ] && [ -z "$AERA_IN_TMUX" ]; then
  command -v tmux >/dev/null || { sudo apt-get update -qq && sudo apt-get install -y tmux; }
  export AERA_IN_TMUX=1
  exec tmux new-session -A -s build "bash '$0' $*; echo; echo 'Script finished. Press Enter for a shell.'; exec bash"
fi

TREE_REPO="https://github.com/ansh-m14x/android-recovery-tapas.git"
TREE_BRANCH="aera"
MANIFEST="https://github.com/AERA-Recovery/android_manifest.git"
MANIFEST_BRANCH="aera-16.0"
WORK=/mnt/work
SRC=$WORK/aera
TREE=$WORK/tree

export GOGC=40
export GOMEMLIMIT=2GiB
export ALLOW_MISSING_DEPENDENCIES=true

prepare() {
  [ -f "$WORK/.prepared" ] && return 0
  echo "== Freeing disk and installing tools =="
  sudo rm -rf /usr/share/dotnet /usr/local/lib/android /opt/ghc \
    /opt/hostedtoolcache /usr/local/share/boost /usr/share/swift
  sudo docker image prune -af >/dev/null 2>&1
  sudo mkdir -p "$WORK" && sudo chown "$USER" "$WORK"
  if ! swapon --show | grep -q swapfile; then
    sudo fallocate -l 16G /mnt/swapfile && sudo chmod 600 /mnt/swapfile \
      && sudo mkswap /mnt/swapfile && sudo swapon /mnt/swapfile
  fi
  sudo apt-get update
  sudo apt-get install -y bc bison flex build-essential curl git-core \
    gnupg zip unzip zlib1g-dev libncurses-dev libssl-dev libxml2-utils \
    xsltproc fontconfig rsync python3 python-is-python3 \
    gcc-multilib g++-multilib lib32z1-dev lz4 || return 1
  sudo curl -fsSL https://storage.googleapis.com/git-repo-downloads/repo -o /usr/local/bin/repo
  sudo chmod a+x /usr/local/bin/repo
  git config --global user.name "builder"
  git config --global user.email "builder@users.noreply.github.com"
  git config --global color.ui false
  touch "$WORK/.prepared"
  df -h "$WORK"
}

sync_source() {
  if [ -f "$SRC/.synced" ]; then
    echo "== Source already synced, skipping =="
    return 0
  fi
  echo "== Syncing AERA source =="
  mkdir -p "$SRC" && cd "$SRC" || return 1
  repo init --depth=1 -u "$MANIFEST" -b "$MANIFEST_BRANCH" || return 1
  repo sync -c --force-sync --no-clone-bundle --no-tags -j120 || return 1
  rm -rf .repo cts platform_testing developers pdk
  # Needed by the tapas bootctrl module (missing from AERA's minimal source)
  mkdir -p "$SRC/hardware/qcom-caf"
  git clone --depth=1 -b lineage-23.0-caf \
    https://github.com/LineageOS/android_hardware_qcom_bootctrl \
    "$SRC/hardware/qcom-caf/bootctrl" || return 1
  touch "$SRC/.synced"
  df -h "$WORK"
}

add_tree() {
  echo "== Updating device tree from $TREE_BRANCH =="
  if [ -d "$TREE/.git" ]; then
    git -C "$TREE" fetch origin "$TREE_BRANCH" && git -C "$TREE" reset --hard "origin/$TREE_BRANCH" || return 1
  else
    git clone -b "$TREE_BRANCH" "$TREE_REPO" "$TREE" || return 1
  fi

  DEVICE=$(basename "$(ls "$TREE"/twrp_*.mk | head -n1)" .mk)
  DEVICE=${DEVICE#twrp_}
  DPATH=$(sed -n 's/^DEVICE_PATH *:\{0,1\}= *//p' "$TREE/BoardConfig.mk" | head -n1)
  DPATH=${DPATH:-device/xiaomi/$DEVICE}
  DEST="$SRC/$DPATH"
  mkdir -p "$DEST"
  rsync -a --delete --exclude .git --exclude .github "$TREE/" "$DEST/"
  find "$DEST" -name '*.xz' -exec xz -d {} \;

  if [ ! -f "$DEST/aera_$DEVICE.mk" ]; then
    printf 'AERA_SCREEN_H := 2400\n' > "$DEST/aera_$DEVICE.mk"
    TARGET="$DEST/device.mk"
    [ -f "$TARGET" ] || TARGET="$DEST/twrp_$DEVICE.mk"
    printf '\n$(call inherit-product, %s/aera_%s.mk)\n' "$DPATH" "$DEVICE" >> "$TARGET"
  fi
  echo "$DEVICE" > "$WORK/.device"
  echo "Device: $DEVICE  Path: $DPATH"
}

build() {
  DEVICE=$(cat "$WORK/.device") || return 1
  cd "$SRC" || return 1
  export AERA_BUILD_DEVICE=$DEVICE
  source build/envsetup.sh
  lunch twrp_${DEVICE}-bp2a-eng || { echo "lunch failed"; return 1; }
  m adbd recoveryimage -j2 || { echo "build failed"; return 1; }
  OUT=$SRC/out/target/product/$DEVICE
  mkdir -p ~/out && cp -v "$OUT"/recovery.img "$OUT"/*.zip ~/out/ 2>/dev/null
  echo "== Done. Image: ~/out/recovery.img =="
}

case "${1:-all}" in
  sync)  prepare && sync_source ;;
  tree)  add_tree ;;
  build) add_tree && build ;;
  all)   prepare && sync_source && add_tree && build ;;
  *)     echo "Usage: $0 [all|sync|tree|build]"; exit 1 ;;
esac
