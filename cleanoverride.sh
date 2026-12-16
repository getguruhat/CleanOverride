#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
if [ -w "/Applications" ] || [ ! -e "/Applications" ]; then
  APP_BUNDLE="/Applications/CleanOverride.app"
else
  APP_BUNDLE="${HOME}/Applications/CleanOverride.app"
fi
APP_BIN="${APP_BUNDLE}/Contents/MacOS/cleanoverride"

resolve_sign_identity() {
  if [ -n "${CODESIGN_IDENTITY:-}" ]; then
    echo "$CODESIGN_IDENTITY"
    return 0
  fi
  local id=""
  id="$(/usr/bin/security find-identity -v -p codesigning 2>/dev/null \
    | /usr/bin/awk -F'"' '/Developer ID Application:/ { print $2; exit }')"
  if [ -z "$id" ]; then
    id="$(/usr/bin/security find-identity -v -p codesigning 2>/dev/null \
      | /usr/bin/awk -F'"' '/Apple Development:/ { print $2; exit }')"
  fi
  echo "${id:--}"
}

ensure_installed() {
  if [ ! -x "${ROOT_DIR}/build/cleanoverride" ]; then
    echo "==> Building CleanOverride..."
    /usr/bin/make -C "$ROOT_DIR" build
  fi

  local stage_dir
  stage_dir="$(/usr/bin/mktemp -d /tmp/cleanoverride-stage.XXXXXX)"
  trap 'rm -rf "'"$stage_dir"'"' RETURN

  mkdir -p "${stage_dir}/CleanOverride.app/Contents/MacOS"
  cp "${ROOT_DIR}/Info.plist" "${stage_dir}/CleanOverride.app/Contents/Info.plist"
  mkdir -p "${stage_dir}/CleanOverride.app/Contents/Resources"
  cp "${ROOT_DIR}/assets/AppIcon.icns" "${stage_dir}/CleanOverride.app/Contents/Resources/AppIcon.icns"
  cp "${ROOT_DIR}/build/cleanoverride" "${stage_dir}/CleanOverride.app/Contents/MacOS/cleanoverride"
  chmod 0755 "${stage_dir}/CleanOverride.app/Contents/MacOS/cleanoverride"

  local sign_id
  sign_id="$(resolve_sign_identity)"
  echo "==> Signing ${APP_BUNDLE} (${sign_id})..."
  case "$sign_id" in
    "Developer ID Application:"*)
      /usr/bin/codesign --force --deep --options runtime --timestamp --sign "$sign_id" "${stage_dir}/CleanOverride.app"
      ;;
    "-")
      /usr/bin/codesign --force --deep --sign - "${stage_dir}/CleanOverride.app"
      ;;
    *)
      /usr/bin/codesign --force --deep --options runtime --sign "$sign_id" "${stage_dir}/CleanOverride.app"
      ;;
  esac

  mkdir -p "$(dirname "$APP_BUNDLE")"
  if [ -x "$APP_BIN" ]; then
    "$APP_BIN" uninstall >/dev/null 2>&1 || true
  fi
  rm -rf "$APP_BUNDLE"
  /usr/bin/ditto "${stage_dir}/CleanOverride.app" "$APP_BUNDLE"

  local target_dir=""
  for candidate in /opt/homebrew/bin /usr/local/bin "${HOME}/.local/bin"; do
    if [ -d "$candidate" ] && [ -w "$candidate" ]; then
      target_dir="$candidate"
      break
    fi
  done
  if [ -z "$target_dir" ]; then
    target_dir="${HOME}/.local/bin"
    mkdir -p "$target_dir"
  fi
  ln -sf "$APP_BIN" "${target_dir}/cleanoverride"
}

cmd="${1:-enable}"
if [ "$#" -gt 0 ]; then
  shift
fi

case "$cmd" in
  enable)
    ensure_installed
    "$APP_BIN" enable "$@"
    ;;
  disable)
    if [ -x "$APP_BIN" ]; then
      "$APP_BIN" disable
    elif [ -x "${ROOT_DIR}/build/cleanoverride" ]; then
      "${ROOT_DIR}/build/cleanoverride" disable
    else
      echo "CleanOverride is not built or installed."
      exit 1
    fi
    ;;
  status)
    if [ -x "$APP_BIN" ]; then
      "$APP_BIN" status "$@"
    elif [ -x "${ROOT_DIR}/build/cleanoverride" ]; then
      "${ROOT_DIR}/build/cleanoverride" status "$@"
    else
      echo "CleanOverride is not built or installed."
    fi
    ;;
  uninstall)
    for bundle in /Applications/CleanOverride.app "${HOME}/Applications/CleanOverride.app"; do
      if [ -x "${bundle}/Contents/MacOS/cleanoverride" ]; then
        "${bundle}/Contents/MacOS/cleanoverride" disable || true
      fi
      if [ -d "$bundle" ]; then
        rm -rf "$bundle"
        echo "Removed ${bundle}"
      fi
    done
    for link in /opt/homebrew/bin/cleanoverride /usr/local/bin/cleanoverride "${HOME}/.local/bin/cleanoverride"; do
      if [ -L "$link" ]; then
        case "$(readlink "$link")" in
          */CleanOverride.app/Contents/MacOS/cleanoverride)
            rm -f "$link"
            echo "Removed ${link}"
            ;;
        esac
      fi
    done
    echo "CleanOverride uninstalled."
    ;;
  *)
    echo "Usage: $0 [enable [DAEMON_OPTS...] | disable | status | uninstall]" >&2
    exit 2
    ;;
esac
