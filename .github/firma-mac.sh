#!/bin/bash
# MBStudio91 - firma Developer ID, notarizzazione Apple e installer .pkg per Mac.
# Si lancia dalla cartella che contiene i file compilati:
#   bash .github/firma-mac.sh NOME ID_BASE VERSIONE bundle1 [bundle2 ...]
# es. bash .github/firma-mac.sh BellaVoce fun.mbstudio91.bellavoce 0.1.12 VST3/BellaVoce.vst3 AU/BellaVoce.component Standalone/BellaVoce.app
# Facoltativo: FIRMA_ENTITLEMENTS="chiave1 chiave2" aggiunge altre entitlements alle .app
#   (es. per app .NET o Electron: com.apple.security.cs.allow-jit com.apple.security.cs.allow-unsigned-executable-memory com.apple.security.cs.disable-library-validation)
# Servono le variabili (dai secret del repo): MACOS_CERT_P12, MACOS_CERT_PASSWORD, APPLE_ID, APPLE_TEAM_ID, APPLE_APP_PASSWORD
# Risultato: i bundle firmati e con il ticket Apple attaccato, e NOME-mac.pkg (firmato e notarizzato) nella cartella corrente.
# I .vst3 vanno in /Library/Audio/Plug-Ins/VST3, i .component in .../Components, i .clap in .../CLAP, le .app in /Applications.
set -euo pipefail

NOME="$1"; ID_BASE="$2"; VERSIONE="$3"; shift 3
BUNDLE=("$@")
[ ${#BUNDLE[@]} -gt 0 ] || { echo "::error::nessun file da firmare"; exit 1; }
for v in MACOS_CERT_P12 MACOS_CERT_PASSWORD APPLE_ID APPLE_TEAM_ID APPLE_APP_PASSWORD; do
  [ -n "${!v:-}" ] || { echo "::error::manca il secret $v"; exit 1; }
done
T="${RUNNER_TEMP:-$(mktemp -d)}/firma-mac"
rm -rf "$T"; mkdir -p "$T"

# ---------- portachiavi temporaneo ----------
KC="$T/firma.keychain-db"
KCPW="$(uuidgen)"
VECCHI="$(security list-keychains -d user | tr -d '"')"
pulisci () { security list-keychains -d user -s $VECCHI >/dev/null 2>&1 || true; security delete-keychain "$KC" >/dev/null 2>&1 || true; rm -rf "$T"; }
trap pulisci EXIT
echo "$MACOS_CERT_P12" | base64 --decode > "$T/cert.p12"
curl -sSL -o "$T/DeveloperIDG2CA.cer" https://www.apple.com/certificateauthority/DeveloperIDG2CA.cer
security create-keychain -p "$KCPW" "$KC"
security set-keychain-settings -lut 21600 "$KC"
security unlock-keychain -p "$KCPW" "$KC"
security import "$T/cert.p12" -P "$MACOS_CERT_PASSWORD" -A -f pkcs12 -k "$KC"
security import "$T/DeveloperIDG2CA.cer" -k "$KC" >/dev/null 2>&1 || true
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KCPW" "$KC" >/dev/null
security list-keychains -d user -s "$KC" $VECCHI
rm -f "$T/cert.p12"
APP_ID="$(security find-identity -v -p codesigning "$KC" | grep 'Developer ID Application' | head -1 | sed -E 's/.*"(.*)"/\1/')"
INST_ID="$(security find-identity -v "$KC" | grep 'Developer ID Installer' | head -1 | sed -E 's/.*"(.*)"/\1/')"
if [ -z "$APP_ID" ] || [ -z "$INST_ID" ]; then
  echo "::error::nel .p12 non trovo Developer ID Application e Developer ID Installer"; exit 1
fi
echo "Firma con: $APP_ID"

# ---------- firma ----------
# entitlements dell'app autonoma: solo l'ingresso audio. Niente get-task-allow (debug), che Apple rifiuta.
ENT="$T/app.entitlements"
cat > "$ENT" <<'XML'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>com.apple.security.device.audio-input</key><true/>
</dict></plist>
XML
for K in ${FIRMA_ENTITLEMENTS:-}; do /usr/libexec/PlistBuddy -c "Add :$K bool true" "$ENT"; done
plutil -lint "$ENT"

firma () { codesign --force --options runtime --timestamp --keychain "$KC" --sign "$APP_ID" "$@"; }

for B in "${BUNDLE[@]}"; do
  [ -e "$B" ] || { echo "::error::non trovo $B"; exit 1; }
  if [ -d "$B/Contents" ]; then
    PRINC="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$B/Contents/Info.plist" 2>/dev/null || true)"
    # 1) file eseguibili interni (dylib, helper, librerie python ecc.), escluso l'eseguibile principale
    while IFS= read -r -d '' F; do
      [ "$F" = "$B/Contents/MacOS/$PRINC" ] && continue
      if grep -q "Mach-O" <<< "$(file -b "$F")"; then firma "$F"; fi
    done < <(find "$B/Contents" -type f -print0)
    # 2) bundle interni (framework, plugin, app di aiuto), dal piu' profondo
    find "$B/Contents" -mindepth 1 -type d \( -name '*.framework' -o -name '*.bundle' -o -name '*.app' -o -name '*.xpc' -o -name '*.appex' -o -name '*.plugin' \) \
      | awk -F/ '{print NF"\t"$0}' | sort -rn | cut -f2- \
      | while IFS= read -r N; do firma "$N"; done
  fi
  case "$B" in
    *.app) firma --entitlements "$ENT" "$B" ;;
    *)     firma "$B" ;;
  esac
  codesign --verify --strict --verbose=2 "$B"
  if grep -q get-task-allow <<< "$(codesign -d --entitlements - "$B" 2>/dev/null)"; then
    echo "::error::$B ha ancora get-task-allow"; exit 1
  fi
done

# ---------- notarizzazione ----------
notarizza () { # $1 file da inviare
  local OUT STATO ID
  OUT="$(xcrun notarytool submit "$1" --apple-id "$APPLE_ID" --team-id "$APPLE_TEAM_ID" --password "$APPLE_APP_PASSWORD" --wait --timeout 45m --output-format json)"
  echo "$OUT"
  STATO="$(echo "$OUT" | jq -r .status)"; ID="$(echo "$OUT" | jq -r .id)"
  if [ "$STATO" != "Accepted" ]; then
    [ "$ID" != "null" ] && xcrun notarytool log "$ID" --apple-id "$APPLE_ID" --team-id "$APPLE_TEAM_ID" --password "$APPLE_APP_PASSWORD" || true
    echo "::error::Apple non ha accettato la notarizzazione di $1: $STATO"; exit 1
  fi
}

mkdir -p "$T/notar"
for B in "${BUNDLE[@]}"; do ditto "$B" "$T/notar/$(basename "$B")"; done
ditto -c -k --keepParent "$T/notar" "$T/notar.zip"
notarizza "$T/notar.zip"
for B in "${BUNDLE[@]}"; do
  if [ -d "$B" ]; then xcrun stapler staple "$B" || echo "::warning::ticket non attaccato a $B (si verifica online)"; fi
done

# ---------- installer .pkg ----------
PKGS=()
n=0
for B in "${BUNDLE[@]}"; do
  case "$B" in
    *.vst3)      DEST="/Library/Audio/Plug-Ins/VST3";       TIPO=vst3 ;;
    *.component) DEST="/Library/Audio/Plug-Ins/Components"; TIPO=au ;;
    *.clap)      DEST="/Library/Audio/Plug-Ins/CLAP";       TIPO=clap ;;
    *.app)       DEST="/Applications";                      TIPO=app ;;
    *) echo "::warning::$B non va nell'installer (tipo sconosciuto)"; continue ;;
  esac
  n=$((n+1))
  S="$T/stage/$n"; mkdir -p "$S"
  ditto "$B" "$S/$(basename "$B")"
  pkgbuild --analyze --root "$S" "$T/c$n.plist"
  plutil -replace 0.BundleIsRelocatable -bool NO "$T/c$n.plist" 2>/dev/null || true
  pkgbuild --root "$S" --component-plist "$T/c$n.plist" --install-location "$DEST" \
    --identifier "$ID_BASE.$TIPO.$n" --version "$VERSIONE" "$T/p$n.pkg"
  PKGS+=(--package "$T/p$n.pkg")
done
if [ $n -gt 0 ]; then
  PKG="$NOME-mac.pkg"
  productbuild --identifier "$ID_BASE" --version "$VERSIONE" "${PKGS[@]}" \
    --sign "$INST_ID" --keychain "$KC" --timestamp "$PKG"
  pkgutil --check-signature "$PKG"
  notarizza "$PKG"
  xcrun stapler staple "$PKG"
  spctl --assess --type install --verbose "$PKG"
  echo "Pronto: $(pwd)/$PKG"
fi
