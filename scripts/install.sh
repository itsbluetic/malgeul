#!/bin/bash
# Release 빌드 → 고정 인증서로 재서명 → /Applications 교체 → 실행
# 같은 인증서로 서명하면 재빌드해도 손쉬운 사용 권한이 유지된다.
#   MALGEUL_SIGN_IDENTITY: 서명 인증서 이름/해시 (기본: 키체인의 첫 "Apple Development" 인증서)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DERIVED="$ROOT/build/DerivedData"
APP="$DERIVED/Build/Products/Release/Malgeul.app"
DEST="/Applications/Malgeul.app"

IDENTITY="${MALGEUL_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development/ {print $2; exit}')}"
if [ -z "$IDENTITY" ]; then
    echo "⚠ Apple Development 인증서가 없어 ad-hoc 서명합니다 (재빌드마다 권한 재허용 필요)" >&2
    IDENTITY="-"
fi

echo "▶ 빌드"
xcodebuild -project "$ROOT/Malgeul.xcodeproj" -scheme Malgeul -configuration Release \
    -derivedDataPath "$DERIVED" build -quiet

echo "▶ 서명: $IDENTITY"
codesign --force --sign "$IDENTITY" --entitlements "$ROOT/Sources/Malgeul.entitlements" "$APP"
codesign --verify --strict "$APP"

echo "▶ 설치: $DEST"
pkill -x Malgeul 2>/dev/null && sleep 1 || true
rm -rf "$DEST"
cp -R "$APP" "$DEST"

# 설치된 앱의 Soniox 모델을 기록 (scripts/check-soniox-model.py가 읽음). 실패해도 설치는 계속한다.
record_model() {
    local model stamp_dir="$HOME/.config/voice-recorder" tmp
    if ! model="$(/usr/bin/python3 "$ROOT/scripts/check-soniox-model.py" --print-repo-model)"; then
        rm -f "$stamp_dir/installed_model"  # 오래된 값을 믿지 않도록 지운다
        return 1
    fi
    mkdir -p "$stamp_dir" || return 1
    tmp="$(mktemp "$stamp_dir/installed_model.XXXXXX")" || return 1
    printf '%s\n' "$model" > "$tmp" && mv "$tmp" "$stamp_dir/installed_model" || { rm -f "$tmp"; return 1; }
    echo "▶ 설치 모델 기록: $model → $stamp_dir/installed_model"
}
record_model || echo "⚠ 설치 모델 기록에 실패했습니다 (설치는 계속)" >&2

open "$DEST"
echo "✓ 완료"
