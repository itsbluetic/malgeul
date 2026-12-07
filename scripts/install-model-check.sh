#!/bin/bash
# Soniox 모델 월간 점검 launchd 작업 설치/제거.
# 주의: 알림이 중복되지 않도록 Mac mini 한 대에서만 설치할 것.
# 사용: ./scripts/install-model-check.sh [--uninstall]
set -euo pipefail

LABEL="com.anmen.malgeul.soniox-model-check"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$REPO_ROOT/scripts/check-soniox-model.py"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/malgeul-model-check.log"
DOMAIN="gui/$(id -u)"

usage() {
  echo "사용법: $0 [--uninstall]" >&2
  exit 2
}
if [[ $# -gt 1 || ( $# -eq 1 && "$1" != "--uninstall" ) ]]; then
  usage
fi

if [[ "${1:-}" == "--uninstall" ]]; then
  # 로드 여부를 launchctl print 종료 코드로 구분한다 (113 = 서비스 없음).
  set +e
  PRINT_OUT="$(launchctl print "$DOMAIN/$LABEL" 2>&1)"
  PRINT_RC=$?
  set -e
  if [[ $PRINT_RC -eq 0 ]]; then
    if ! launchctl bootout "$DOMAIN/$LABEL"; then
      echo "오류: launchd 작업 해제에 실패했습니다. plist는 그대로 둡니다." >&2
      exit 1
    fi
    echo "launchd 작업 해제 완료"
  elif [[ $PRINT_RC -eq 113 ]]; then
    echo "launchd에 로드돼 있지 않음 (해제 생략)"
  else
    echo "오류: launchctl print 실패 (종료 코드 $PRINT_RC): $PRINT_OUT" >&2
    echo "plist를 지우지 않고 중단합니다." >&2
    exit 1
  fi
  rm -f "$PLIST"
  echo "제거 완료: $PLIST 삭제"
  exit 0
fi

if [[ ! -r "$SCRIPT" ]]; then
  echo "오류: 점검 스크립트를 읽을 수 없습니다: $SCRIPT" >&2
  exit 1
fi

mkdir -p "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
TMP_PLIST="$(mktemp "${TMPDIR:-/tmp}/malgeul-model-check.XXXXXX")"
trap 'rm -f "$TMP_PLIST"' EXIT

/usr/bin/python3 -c '
import plistlib, sys
label, script, log, out = sys.argv[1:5]
d = {
    "Label": label,
    "ProgramArguments": ["/usr/bin/python3", script],
    "StartCalendarInterval": {"Day": 1, "Hour": 10, "Minute": 0},
    "StandardOutPath": log,
    "StandardErrorPath": log,
    "RunAtLoad": False,
}
with open(out, "wb") as f:
    plistlib.dump(d, f)
' "$LABEL" "$SCRIPT" "$LOG" "$TMP_PLIST"

plutil -lint "$TMP_PLIST"

# 재설치 대비: 기존 plist 백업
BACKUP=""
if [[ -f "$PLIST" ]]; then
  BACKUP="$(mktemp "${TMPDIR:-/tmp}/malgeul-model-check-backup.XXXXXX")"
  cp "$PLIST" "$BACKUP"
fi
mv "$TMP_PLIST" "$PLIST"
trap - EXIT

launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
if ! launchctl bootstrap "$DOMAIN" "$PLIST"; then
  echo "오류: launchctl bootstrap 실패 (plist: $PLIST)" >&2
  if [[ -n "$BACKUP" ]]; then
    cp "$BACKUP" "$PLIST"
    launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
    if launchctl bootstrap "$DOMAIN" "$PLIST"; then
      echo "이전 설정을 복원해 다시 로드했습니다." >&2
    else
      echo "이전 설정 복원 후 로드도 실패했습니다. 수동 확인이 필요합니다: $PLIST" >&2
    fi
  else
    echo "이전 설정이 없어 복원하지 못했습니다." >&2
  fi
  rm -f "$BACKUP"
  exit 1
fi
[[ -n "$BACKUP" ]] && rm -f "$BACKUP"
echo "설치 완료: 매월 1일 10:00에 $SCRIPT 실행"
echo "plist: $PLIST"
echo "로그: $LOG"
echo "지금 바로 시험하려면: launchctl kickstart $DOMAIN/$LABEL"
