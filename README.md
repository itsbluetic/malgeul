# Malgeul (말글)

말이 글이 된다 — macOS 메뉴바에 상주하는 음성인식 앱.

단축키 한 번으로 녹음 → 전사 → 클립보드 복사 → 자동 붙여넣기. Swift 네이티브로 가볍고 빠릅니다.

## 주요 기능

- **글로벌 단축키** — 어떤 앱에서든 `⌃⌥`(Control+Option)를 눌렀다 떼서 녹음 시작/종료
- **자동 붙여넣기** — 전사 완료 즉시 현재 포커스된 앱에 `⌘V` 시뮬레이션
- **한국어/영어 전환** — `⌥L`로 전사 언어 즉시 전환
- **메뉴바 상주** — Dock에 안 보이고, 메뉴바 아이콘(🎤KR)으로만 동작
- **전사 히스토리** — 최근 10개 전사 결과를 메뉴에서 바로 복사
- **사운드 피드백** — 녹음 시작/종료/완료/오류 시 소리 알림
- **끊겨도 녹음 유지** — 녹음 중 네트워크가 끊기거나, 보낸 ping에 8초 넘게 답이 없거나, 전사 처리가 10초 넘게 멈추면 녹음은 계속하고(메뉴바 🔴↻) Soniox에 다시 연결해 처음부터 녹음한 오디오를 모두 보낸 뒤 실시간 전송을 이어갑니다. 멈춘 뒤에도 연결이 안 되거나 Soniox가 일시적 오류(503 등 5xx, 408, 429)를 내면 녹음을 `~/Library/Application Support/Malgeul/pending/`에 WAV로 저장하고(📡) 10초마다 최대 15분 동안 다시 전사를 시도합니다. 성공하면 전사를 같은 이름의 `.txt`로 저장한 뒤 WAV를 지우고, 자동 붙여넣기 없이 히스토리에 넣고 알립니다(클립보드는 녹음 중이거나 붙여넣기 직후 1초 안이면 그게 끝난 뒤에 쓰고, 그 사이 새 전사가 나오면 복사하지 않음 — `.txt`는 남음). 인식된 텍스트가 없거나, 끝내 실패하거나, Soniox 인증 오류(401/403, 재시도·일괄 폴백 안 함)면 파일은 남겨 두고 위치를 알려 줍니다(앱을 껐다 켜면 남은 파일을 다시 시도하지 않음)

## 단축키

| 단축키 | 기능 |
|--------|------|
| `⌃⌥` | 녹음 시작/종료 (함께 눌렀다 뗄 때 동작, 다른 키와 조합하면 무시) |
| `⌥L` | 언어 전환 (한국어 ↔ English) |
| `Esc` | 녹음 취소 |

단축키는 메뉴바 > 환경설정에서 변경할 수 있습니다 (`⌥S`, `⌃S` 등 키 조합도 선택 가능). 단축키 입력은 현재 앱으로 전달되지 않습니다.

## 요구 사항

- macOS 14.0+ (Sonoma)
- Apple Silicon 또는 Intel Mac
- [Soniox](https://soniox.com/) API 키 (기본 전사 엔진, 연결이 끊겼을 때의 재연결·대체 전사에도 사용)
- [Gemini](https://aistudio.google.com/) API 키 (선택, `gemini-3.5-transcribe-live` 엔진을 쓸 때)

## 빌드

[XcodeGen](https://github.com/yonaskolb/XcodeGen)으로 프로젝트를 관리합니다.

```bash
# XcodeGen 설치 (처음 한 번)
brew install xcodegen

# 프로젝트 생성 & 빌드
xcodegen generate
open Malgeul.xcodeproj
```

Xcode에서 `⌘R`로 빌드 & 실행하면 메뉴바에 🎤 아이콘이 나타납니다.

`/Applications`에 설치하려면:

```bash
./scripts/install.sh
```

키체인의 Apple Development 인증서로 서명하므로 재빌드해도 접근성 권한이 유지됩니다 (인증서가 없으면 ad-hoc 서명 — 재설치마다 권한 재허용 필요). 다른 인증서는 `MALGEUL_SIGN_IDENTITY`로 지정할 수 있습니다.

## 설정

첫 실행 시 `~/.config/voice-recorder/config.json`이 자동 생성됩니다.

```json
{
  "auto_paste": true,
  "lang_hotkey": "alt+l",
  "language": "ko",
  "record_hotkey": "ctrl+alt",
  "soniox_api_key": "YOUR_SONIOX_KEY",
  "gemini_api_key": "",
  "sound_feedback": true,
  "stt_engine": "gemini"
}
```

- `stt_engine`: 실시간 전사 엔진. `"soniox"`(기본) 또는 `"gemini"`. 메뉴바 > 환경설정 > 전사 엔진에서도 바꿀 수 있습니다 (다음 녹음부터 적용).
- `gemini_api_key`: 비어 있으면 `~/.config/gemini_api_key` 파일 내용을 읽어 씁니다.
- `soniox_api_key`: Soniox 엔진에 씁니다. Gemini 키가 없으면 Soniox 실시간 전사로 대신하고, 실시간 전사가 실패·지연되면 녹음한 오디오를 Soniox로 한 번에 다시 전사합니다(녹음 길이와 비슷한 시간이 걸리며, 그동안 메뉴바에 진행률과 남은 시간이 표시됩니다).
- `gemini_shadow_until` (선택): `"2026-12-11T00:00:00+09:00"` 같은 ISO-8601 시각. 그 시각 전까지 Soniox로 녹음할 때 Gemini Live에도 같은 오디오를 보내 성공·실패와 걸린 시간만 `/tmp/malgeul.log`에 `shadow` 줄로 남깁니다(전사 결과·메뉴바·알림에는 영향 없음). 시각대(`Z` 또는 `+09:00`)까지 쓴 형식만 받으며, 없거나 형식이 틀리거나(날짜만 쓴 값, 없는 날짜 포함) 지난 시각이면 꺼집니다. 앱 실행 시 읽으므로 바꾼 뒤 앱을 다시 켜야 합니다.

## 권한

첫 실행 시 macOS가 다음 권한을 요청합니다:

- **마이크** — 음성 녹음
- **접근성** (손쉬운 사용) — 글로벌 단축키 + 자동 붙여넣기

시스템 설정 > 개인정보 보호 및 보안에서 Malgeul을 허용해주세요.

## 크레딧

Inspired by [칼퇴왕김과장](https://www.youtube.com/watch?v=qwS0lBADIug)의 맥북 음성인식 영상과 [borinomi/mlx-whisper](https://github.com/borinomi/mlx-whisper).

## 만든 사람

[@itsbluetic](https://www.threads.com/@itsbluetic)

## 라이선스

[MIT](LICENSE)
