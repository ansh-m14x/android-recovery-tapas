#!/usr/bin/env bash
# AERA recovery build for tapas on your own server (work folder: ~/build-here/aera-work).
# Usage: ./build-aera.sh [all|sync|tree|build]   (default: all)
# Safe to re-run: the source is synced once, the tree is refreshed every time.

# Run inside tmux so the build survives a dropped SSH connection.
# Reconnect later with: tmux attach -t build
if [ -z "$TMUX" ] && [ -z "$AERA_IN_TMUX" ]; then
  command -v tmux >/dev/null || { sudo apt-get update -qq && sudo apt-get install -y tmux; }
  export AERA_IN_TMUX=1
  if command -v tmux >/dev/null; then
    exec tmux new-session -A -s build "bash '$0' $*; echo; echo 'Script finished. Press Enter for a shell.'; exec bash"
  fi
  echo "tmux not available: a dropped SSH connection will stop the build."
fi

TREE_REPO="https://github.com/ansh-m14x/android-recovery-tapas.git"
TREE_BRANCH="aera"
MANIFEST="https://github.com/AERA-Recovery/android_manifest.git"
MANIFEST_BRANCH="aera-16.0"
WORK=${WORK:-$HOME/build-here/aera-work}
export PATH="$HOME/.local/bin:$PATH"
SRC=$WORK/aera
TREE=$WORK/tree

export ALLOW_MISSING_DEPENDENCIES=true

# Optional notifications. Set these in your session BEFORE running (never commit them):
#   export MAIL_USER="you@gmail.com" MAIL_PASS="gmail-app-password" MAIL_TO="you@gmail.com"
#   export NTFY_TOPIC="some-long-random-topic"   (then subscribe to it in the ntfy app)
notify() {
  local subject="$1" body="$2"
  if [ -n "$MAIL_USER" ] && [ -n "$MAIL_PASS" ] && [ -n "$MAIL_TO" ]; then
    printf 'From: AERA Builder <%s>\nTo: %s\nSubject: %s\n\n%s\n' \
      "$MAIL_USER" "$MAIL_TO" "$subject" "$body" > /tmp/mail.txt
    curl -s --ssl-reqd --url "smtps://smtp.gmail.com:465" \
      --user "$MAIL_USER:$MAIL_PASS" --mail-from "$MAIL_USER" \
      --mail-rcpt "$MAIL_TO" -T /tmp/mail.txt >/dev/null
  fi
  if [ -n "$NTFY_TOPIC" ]; then
    printf '%s\n' "$body" | curl -s -H "Title: $subject" -d @- "https://ntfy.sh/$NTFY_TOPIC" >/dev/null
  fi
}

fail_report() {
  local log="$SRC/out/error.log"
  notify "AERA build FAILED ($1)" "$(tail -n 60 "$log" 2>/dev/null || echo 'No error.log found')"
}

# Pixeldrain: the key is asked for (hidden) at the start of every build,
# kept only in memory, and unset right after the upload.
ask_key() {
  PIXELDRAIN_KEY=""
  read -r -s -p "Pixeldrain API key (Enter to skip upload): " PIXELDRAIN_KEY
  echo
}

pd_upload() {
  [ -n "$PIXELDRAIN_KEY" ] || { echo "Pixeldrain upload skipped."; return 0; }
  local f resp id
  for f in "$OUT"/AERA-*.img "$OUT"/AERA-*.zip; do
    [ -f "$f" ] || continue
    resp=$(curl -s -T "$f" -u ":$PIXELDRAIN_KEY" "https://pixeldrain.com/api/file/$(basename "$f")")
    id=$(echo "$resp" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
    if [ -n "$id" ]; then
      echo "Uploaded $(basename "$f"): https://pixeldrain.com/u/$id"
      PD_LINKS="$PD_LINKS https://pixeldrain.com/u/$id"
    else
      echo "Upload failed for $(basename "$f"): $resp"
    fi
  done
  unset PIXELDRAIN_KEY resp
}

prepare() {
  [ -f "$WORK/.prepared" ] && return 0
  echo "== Installing tools =="
  mkdir -p "$WORK" || return 1
  if [ -z "$SKIP_APT" ]; then
    # Only install what is missing, and NEVER remove or replace packages
    # (this keeps your own gcc). Set SKIP_APT=1 to skip package installs entirely.
    PKGS="bc bison flex build-essential curl git-core gnupg zip unzip zlib1g-dev
      libncurses-dev libssl-dev libxml2-utils xsltproc fontconfig rsync python3
      python-is-python3 lib32z1-dev lz4"
    MISSING=""
    for p in $PKGS; do dpkg -s "$p" >/dev/null 2>&1 || MISSING="$MISSING $p"; done
    if [ -n "$MISSING" ]; then
      if sudo -v; then
        sudo apt-get update
        sudo apt-get install -y --no-remove $MISSING || return 1
      else
        echo "No sudo. Ask the server admin to install:$MISSING"
      fi
    fi
  fi
  mkdir -p "$HOME/.local/bin"
  curl -fsSL https://storage.googleapis.com/git-repo-downloads/repo -o "$HOME/.local/bin/repo" || return 1
  chmod a+x "$HOME/.local/bin/repo"
  # keep your own git identity if you already have one
  git config --global user.name >/dev/null || git config --global user.name "builder"
  git config --global user.email >/dev/null || git config --global user.email "builder@users.noreply.github.com"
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
  repo sync -c --force-sync --no-clone-bundle --no-tags -j4 || return 1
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
  ask_key
  cd "$SRC" || return 1
  # ccache breaks inside the build sandbox: it is switched off below, and any output
  # generated while it was still enabled (one time only)
  if [ ! -f "$SRC/.ccache_off" ]; then
    rm -rf "$SRC/out"
    touch "$SRC/.ccache_off"
  fi
  export AERA_BUILD_DEVICE=$DEVICE
  source build/envsetup.sh
  lunch twrp_${DEVICE}-bp2a-eng || { echo "lunch failed"; fail_report lunch; return 1; }
  # envsetup/vendorsetup turn ccache on with /mnt/ccache (read-only in the sandbox),
  # so switch it off AFTER lunch
  export USE_CCACHE=0
  export CCACHE_DISABLE=1
  unset CCACHE_EXEC CC_WRAPPER CXX_WRAPPER
  m adbd recoveryimage -j$(nproc) || { echo "build failed"; fail_report build; return 1; }
  OUT=$SRC/out/target/product/$DEVICE
  mkdir -p ~/out && cp -v "$OUT"/recovery.img "$OUT"/*.zip ~/out/ 2>/dev/null
  pd_upload
  echo "== Done. Image: ~/out/recovery.img =="
  notify "AERA build SUCCESS" "Image: ~/out/recovery.img $PD_LINKS"
}

case "${1:-all}" in
  sync)  prepare && sync_source ;;
  tree)  add_tree ;;
  build) add_tree && build ;;
  all)   prepare && sync_source && add_tree && build ;;
  *)     echo "Usage: $0 [all|sync|tree|build]"; exit 1 ;;
esac

