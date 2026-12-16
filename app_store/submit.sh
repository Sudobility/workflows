#!/bin/bash
# Submit app to Apple App Store.
#
# Reads version from package.json, checks against live App Store version,
# uploads build + metadata, and optionally screenshots.
#
# Usage:
#   submit.sh [options]
#
# Options:
#   --platforms <list>   Comma-separated platforms: apple,google,microsoft (default: apple).
#   --screenshots        Upload composed store screenshots.
#   --screenshots-only   Upload ONLY screenshots: skip build/binary AND metadata.
#                        (Apple: true screenshots-only. Google/Microsoft have no
#                        screenshots-only mode, so they fall back to metadata +
#                        screenshots with no binary.)
#   --subscriptions      Upload subscription name/description localizations.
#   --metadata-only      Skip build/upload binary, only update metadata (and screenshots if --screenshots).
#   --skip-build         Skip build step (assume IPA exists).
#   --dry-run            Print actions without executing.

set -eo pipefail

source "${WORKFLOWS_DIR:-$(dirname "$0")}/_helpers.sh"
require_jq

# ── CLI parsing ──────────────────────────────────────────────────────────────

PLATFORMS=("apple")
UPLOAD_SCREENSHOTS=false
UPLOAD_SUBSCRIPTIONS=false
METADATA_ONLY=false
SCREENSHOTS_ONLY=false
SKIP_BUILD=false
DRY_RUN=false

while [ $# -gt 0 ]; do
  case "$1" in
    --platforms)      IFS=',' read -ra PLATFORMS <<< "$2"; shift 2 ;;
    --screenshots)    UPLOAD_SCREENSHOTS=true; shift ;;
    --screenshots-only) SCREENSHOTS_ONLY=true; shift ;;
    --subscriptions)  UPLOAD_SUBSCRIPTIONS=true; shift ;;
    --metadata-only)  METADATA_ONLY=true; shift ;;
    --skip-build)     SKIP_BUILD=true; shift ;;
    --dry-run)        DRY_RUN=true; shift ;;
    -*)               echo "Unknown option: $1"; exit 1 ;;
    *)                echo "Unexpected argument: $1"; exit 1 ;;
  esac
done

# Screenshots-only implies: upload screenshots, and skip the build/binary step
# (METADATA_ONLY gates that skip for every platform). The Apple path additionally
# skips metadata via --screenshots-only passed to submit_apple.py below.
if [ "$SCREENSHOTS_ONLY" = true ]; then
  UPLOAD_SCREENSHOTS=true
  METADATA_ONLY=true
fi

# ── Helpers ──────────────────────────────────────────────────────────────────

# Print the first .ipa under a directory, or nothing. A directory that does not
# exist yet (no release build has ever run) is not an error: with `set -e` and
# `pipefail`, a bare `find` on it aborted the whole script without a message.
find_ipa() {
  [ -d "$1" ] || return 0
  find "$1" -name "*.ipa" 2>/dev/null | head -1 || true
}

# ── Load env ─────────────────────────────────────────────────────────────────

ENV_FILE="$APP_STORE_DIR/.env"
if [ ! -f "$ENV_FILE" ]; then
  echo "Error: $ENV_FILE not found. Copy .env.example to .env and fill in credentials."
  exit 1
fi
source "$ENV_FILE"

# ── Read app version ─────────────────────────────────────────────────────────

if [ "$PROJECT_TYPE" = "native" ]; then
  FULL_VERSION=$(jq -r '.metadata.version // "1.0"' "$APP_STORE_DIR/info.json")
else
  FULL_VERSION=$(jq -r '.version' "$PROJECT_DIR/package.json")
fi
# The version as written, all three parts. It used to be cut to major.minor,
# so 1.8.2 was refused as the 1.8 already on sale, and a 1.1.1 draft was
# asked to rename itself to a 1.1 that had been used.
PACKAGE_VERSION="$FULL_VERSION"
echo "App version: $PACKAGE_VERSION"

# ── Process platforms ────────────────────────────────────────────────────────

for platform in "${PLATFORMS[@]}"; do
  case "$platform" in
    apple)
      echo ""
      echo "══════════════════════════════════════════════════════════════"
      echo "  APPLE APP STORE"
      echo "══════════════════════════════════════════════════════════════"
      echo ""

      # Apple credentials. The project .env may set them, but any value left
      # unset or stubbed is filled from the shared developer key store
      # (~/.develop/.keys, same convention as localize.sh) so the secrets live in
      # one place outside every repo. The private key likewise comes from
      # ~/.develop/apple.p8, falling back to a project-local key if present.
      # dev_key NAME [ALIAS...] — first matching value from the dev key stores.
      dev_key() {
        local f name line
        for f in "$HOME/.develop/.keys" "$HOME/.keys" "$HOME/.keys.txt"; do
          [ -f "$f" ] || continue
          for name in "$@"; do
            line=$(grep -h "^$name=" "$f" 2>/dev/null | head -1 || true)
            if [ -n "$line" ]; then printf '%s' "${line#*=}"; return 0; fi
          done
        done
        return 0
      }
      if [ -z "${APPLE_API_KEY_ID:-}" ] || [ "${APPLE_API_KEY_ID:-}" = "STUB" ]; then
        _v="$(dev_key APPLE_API_KEY_ID APPSTORE_CONNECT_KEY_ID)"; [ -n "$_v" ] && APPLE_API_KEY_ID="$_v"
      fi
      if [ -z "${APPLE_API_ISSUER_ID:-}" ] || [ "${APPLE_API_ISSUER_ID:-}" = "STUB" ]; then
        _v="$(dev_key APPLE_API_ISSUER_ID APPSTORE_CONNECT_ISSUER_ID)"; [ -n "$_v" ] && APPLE_API_ISSUER_ID="$_v"
      fi

      if [ -z "$APPLE_API_KEY_ID" ] || [ "$APPLE_API_KEY_ID" = "STUB" ] \
         || [ -z "$APPLE_API_ISSUER_ID" ] || [ "$APPLE_API_ISSUER_ID" = "STUB" ]; then
        echo "Error: APPLE_API_KEY_ID and APPLE_API_ISSUER_ID must be set in .env or ~/.develop/.keys"
        exit 1
      fi

      APPLE_KEY_FILE="$HOME/.develop/apple.p8"
      if [ ! -s "$APPLE_KEY_FILE" ] && [ -s "$APP_STORE_DIR/.keys/apple.p8" ]; then
        APPLE_KEY_FILE="$APP_STORE_DIR/.keys/apple.p8"
      fi
      if [ ! -s "$APPLE_KEY_FILE" ]; then
        echo "Error: Apple API key not found (looked in ~/.develop/apple.p8 and $APP_STORE_DIR/.keys/apple.p8)"
        echo "Download from App Store Connect > Users and Access > Integrations > App Store Connect API"
        exit 1
      fi

      # Get bundle ID from info.json
      BUNDLE_ID=$(jq -r '.app.bundleId' "$APP_STORE_DIR/info.json")

      # Step 1: Check version against App Store
      echo "Checking App Store version..."
      LIVE_VERSION=$(python3 "$SCRIPT_DIR/submit_apple.py" \
        --action check-version \
        --key-id "$APPLE_API_KEY_ID" \
        --issuer-id "$APPLE_API_ISSUER_ID" \
        --key-file "$APPLE_KEY_FILE" \
        --bundle-id "$BUNDLE_ID" \
        --package-version "$PACKAGE_VERSION")

      if [ "$LIVE_VERSION" = "VERSION_EXISTS" ]; then
        echo "Error: Version $PACKAGE_VERSION is already released on the App Store."
        exit 1
      elif [ "$LIVE_VERSION" = "VERSION_OLDER" ]; then
        echo "Error: Package version $PACKAGE_VERSION is older than or equal to the live version."
        exit 1
      fi
      echo "Version check passed. Proceeding with $PACKAGE_VERSION."

      if [ "$METADATA_ONLY" = false ]; then
        # Step 2: Build if needed
        IPA_DIR="$APP_STORE_DIR/builds/release/ipa"
        IPA_FILE=$(find_ipa "$IPA_DIR")
        IOS_APP_NAME=$(jq -r '.build.ios.appName // "App"' "$APP_STORE_DIR/info.json")
        IOS_ARCHIVE="$APP_STORE_DIR/builds/release/${IOS_APP_NAME}.xcarchive"
        EXPORT_OPTIONS="$APP_STORE_DIR/ExportOptions.plist"

        if [ -z "$IPA_FILE" ]; then
          # Try exporting from existing archive first
          if [ -d "$IOS_ARCHIVE" ] && [ -f "$EXPORT_OPTIONS" ]; then
            echo "Archive exists but no IPA. Exporting..."
            if [ "$DRY_RUN" = true ]; then
              echo "  [dry-run] Would run xcodebuild -exportArchive"
            else
              rm -rf "$IPA_DIR"
              mkdir -p "$IPA_DIR"
              xcodebuild -exportArchive \
                -archivePath "$IOS_ARCHIVE" \
                -exportPath "$IPA_DIR" \
                -exportOptionsPlist "$EXPORT_OPTIONS" \
                -quiet
              IPA_FILE=$(find_ipa "$IPA_DIR")
            fi
          fi

          # If still no IPA, build from scratch
          if [ -z "$IPA_FILE" ]; then
            if [ "$SKIP_BUILD" = true ]; then
              echo "Error: No IPA found in $IPA_DIR and --skip-build was specified."
              exit 1
            fi
            echo "No IPA found. Building..."
            if [ "$DRY_RUN" = true ]; then
              echo "  [dry-run] Would run build.sh --force"
            else
              "$SCRIPT_DIR/build.sh" --platform ios --force
              IPA_FILE=$(find_ipa "$IPA_DIR")
              if [ -z "$IPA_FILE" ]; then
                echo "Error: Build completed but no IPA found in $IPA_DIR"
                exit 1
              fi
            fi
          fi
        fi
        echo "IPA: $IPA_FILE"

        # Ensure altool can find the API key
        ALTOOL_KEY_DIR="$HOME/.private_keys"
        mkdir -p "$ALTOOL_KEY_DIR"
        ALTOOL_KEY_FILE="$ALTOOL_KEY_DIR/AuthKey_${APPLE_API_KEY_ID}.p8"
        if [ ! -f "$ALTOOL_KEY_FILE" ]; then
          ln -s "$(cd "$(dirname "$APPLE_KEY_FILE")" && pwd)/$(basename "$APPLE_KEY_FILE")" "$ALTOOL_KEY_FILE"
          echo "Linked API key for altool: $ALTOOL_KEY_FILE"
        fi

        # Step 3: Upload build
        if [ "$DRY_RUN" = true ]; then
          echo "  [dry-run] Would upload IPA via xcrun altool"
        else
          echo "Uploading build..."
          xcrun altool --upload-app \
            -f "$IPA_FILE" \
            -t ios \
            --apiKey "$APPLE_API_KEY_ID" \
            --apiIssuer "$APPLE_API_ISSUER_ID"
          echo "Build uploaded. Waiting for processing..."
        fi
      else
        echo "Skipping build/upload (--metadata-only)."
      fi

      # Step 4: Create version + upload metadata
      SCREENSHOTS_FLAG=""
      [ "$UPLOAD_SCREENSHOTS" = true ] && SCREENSHOTS_FLAG="--screenshots"
      SUBSCRIPTIONS_FLAG=""
      [ "$UPLOAD_SUBSCRIPTIONS" = true ] && SUBSCRIPTIONS_FLAG="--subscriptions"
      SCREENSHOTS_ONLY_FLAG=""
      [ "$SCREENSHOTS_ONLY" = true ] && SCREENSHOTS_ONLY_FLAG="--screenshots-only"

      if [ "$DRY_RUN" = true ]; then
        if [ "$SCREENSHOTS_ONLY" = true ]; then
          echo "  [dry-run] Would upload screenshots only (no build, no metadata)"
        else
          echo "  [dry-run] Would create version and upload metadata"
          [ "$UPLOAD_SCREENSHOTS" = true ] && echo "  [dry-run] Would upload screenshots"
        fi
        [ "$UPLOAD_SUBSCRIPTIONS" = true ] && echo "  [dry-run] Would upload subscription localizations"
      else
        python3 "$SCRIPT_DIR/submit_apple.py" \
          --action submit \
          --key-id "$APPLE_API_KEY_ID" \
          --issuer-id "$APPLE_API_ISSUER_ID" \
          --key-file "$APPLE_KEY_FILE" \
          --bundle-id "$BUNDLE_ID" \
          --package-version "$PACKAGE_VERSION" \
          --app-store-dir "$APP_STORE_DIR" \
          $SCREENSHOTS_FLAG \
          $SCREENSHOTS_ONLY_FLAG \
          $SUBSCRIPTIONS_FLAG
      fi

      echo ""
      echo "Apple submission complete. Version $PACKAGE_VERSION is now a draft on App Store Connect."
      ;;

    google)
      echo ""
      echo "══════════════════════════════════════════════════════════════"
      echo "  GOOGLE PLAY STORE"
      echo "══════════════════════════════════════════════════════════════"
      echo ""

      # Google Play service-account key — one shared key for every project in the
      # same developer account. Prefer the shared ~/.develop/google-play.json;
      # fall back to a per-project app_store/.keys/google-play.json (e.g. CI writes
      # the key there from a secret).
      if [ -f "$HOME/.develop/google-play.json" ]; then
        GOOGLE_KEY_FILE="$HOME/.develop/google-play.json"
      else
        GOOGLE_KEY_FILE="$APP_STORE_DIR/.keys/google-play.json"
      fi
      if [ ! -f "$GOOGLE_KEY_FILE" ]; then
        echo "Error: Google Play service account key not found."
        echo "Expected ~/.develop/google-play.json (local) or $APP_STORE_DIR/.keys/google-play.json (CI)."
        echo "Download from Google Cloud Console > IAM > Service Accounts > Keys"
        exit 1
      fi

      PACKAGE_NAME=$(jq -r '.app.packageName' "$APP_STORE_DIR/info.json")

      GOOGLE_FLAGS=""
      [ "$UPLOAD_SCREENSHOTS" = true ] && GOOGLE_FLAGS="$GOOGLE_FLAGS --screenshots"
      [ "$UPLOAD_SUBSCRIPTIONS" = true ] && GOOGLE_FLAGS="$GOOGLE_FLAGS --subscriptions"
      [ "$METADATA_ONLY" = true ] && GOOGLE_FLAGS="$GOOGLE_FLAGS --metadata-only"

      if [ "$DRY_RUN" = true ]; then
        echo "  [dry-run] Would submit to Google Play"
        [ "$METADATA_ONLY" = true ] && echo "  [dry-run] Metadata only (no AAB upload)"
        [ "$UPLOAD_SCREENSHOTS" = true ] && echo "  [dry-run] Would upload screenshots"
        [ "$UPLOAD_SUBSCRIPTIONS" = true ] && echo "  [dry-run] Would upload subscription listings"
      else
        python3 "$SCRIPT_DIR/submit_google.py" \
          --action submit \
          --service-account-key "$GOOGLE_KEY_FILE" \
          --package-name "$PACKAGE_NAME" \
          --package-version "$PACKAGE_VERSION" \
          --app-store-dir "$APP_STORE_DIR" \
          $GOOGLE_FLAGS
      fi

      echo ""
      echo "Google Play submission complete."
      ;;

    microsoft)
      echo ""
      echo "══════════════════════════════════════════════════════════════"
      echo "  MICROSOFT STORE"
      echo "══════════════════════════════════════════════════════════════"
      echo ""

      # Validate Microsoft Partner Center credentials
      if [ -z "$MS_TENANT_ID" ] || [ -z "$MS_CLIENT_ID" ] || [ -z "$MS_CLIENT_SECRET" ] || [ -z "$MS_SELLER_APP_ID" ]; then
        echo "Error: MS_TENANT_ID, MS_CLIENT_ID, MS_CLIENT_SECRET and MS_SELLER_APP_ID must be set in .env"
        echo "Create an Azure AD app registration and associate it in Partner Center > Account settings > User management."
        exit 1
      fi

      MS_FLAGS=()
      [ "$UPLOAD_SCREENSHOTS" = true ] && MS_FLAGS+=(--screenshots)
      [ "$METADATA_ONLY" = true ] && MS_FLAGS+=(--metadata-only)

      # The MSIX/MSIXUPLOAD is produced by build_windows.ps1 on a Windows host
      # and placed in builds/release/. If none is present we can still push
      # metadata (--metadata-only is implied when no package exists).
      MS_PACKAGE=""
      if [ "$METADATA_ONLY" = false ]; then
        MS_PACKAGE=$(find "$APP_STORE_DIR/builds/release" \( -name "*.msixupload" -o -name "*.msix" -o -name "*.appxupload" \) 2>/dev/null | head -1 || true)
        if [ -z "$MS_PACKAGE" ]; then
          echo "No MSIX package found in builds/release — submitting metadata only."
          echo "  (Build one on a Windows PC: appstore build --platform windows)"
          MS_FLAGS+=(--metadata-only)
        else
          echo "Package: $MS_PACKAGE"
          MS_FLAGS+=(--package "$MS_PACKAGE")
        fi
      fi

      if [ "$DRY_RUN" = true ]; then
        echo "  [dry-run] Would submit to Microsoft Store"
        [ -n "$MS_PACKAGE" ] && echo "  [dry-run] Would upload $MS_PACKAGE"
        [ "$UPLOAD_SCREENSHOTS" = true ] && echo "  [dry-run] Would upload screenshots"
      else
        python3 "$SCRIPT_DIR/submit_microsoft.py" \
          --action submit \
          --tenant-id "$MS_TENANT_ID" \
          --client-id "$MS_CLIENT_ID" \
          --client-secret "$MS_CLIENT_SECRET" \
          --app-id "$MS_SELLER_APP_ID" \
          --package-version "$PACKAGE_VERSION" \
          --app-store-dir "$APP_STORE_DIR" \
          "${MS_FLAGS[@]}"
      fi

      echo ""
      echo "Microsoft Store submission complete."
      ;;

    *)
      echo "Unknown platform: $platform"
      exit 1
      ;;
  esac
done

echo ""
echo "Done."
