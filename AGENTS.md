<!-- Generated: 2026-10-20 | Updated: 2026-10-20 -->

# malgeul (말글)

## Purpose
macOS 메뉴바 상주 음성인식 앱. 글로벌 단축키(`⌃⌥`)로 녹음하는 동안 Soniox 실시간 STT(Speech-to-Text, 음성→텍스트) WebSocket으로 스트리밍 전사 → 클립보드 복사 → `⌘V` 시뮬레이션으로 자동 붙여넣기. Swift 네이티브(SwiftUI `App` + AppKit `NSStatusItem`), 외부 의존성 없음.
Python 전신 프로젝트 MySpeak(github.com/itsbluetic/myspeak)의 Swift 재작성판.

## Key Files
| File | Description |
|------|-------------|
| `project.yml` | XcodeGen 스펙 — 타깃·번들 ID(`com.anmen.malgeul`)·macOS 14.0 배포 타깃의 원본 |
| `Malgeul.xcodeproj/` | `xcodegen generate` 산출물 (직접 수정 대신 `project.yml` 수정 후 재생성) |
| `README.md` | 사용자용 기능·단축키·빌드·설정·권한 안내 |
| `LICENSE` | MIT |
| `scripts/install.sh` | Release 빌드 → Apple Development 인증서 재서명 → `/Applications` 교체 → 실행 (접근성 권한 유지), 설치 모델을 `~/.config/voice-recorder/installed_model`에 기록 |
| `scripts/check-soniox-model.py` | Soniox 실시간 모델 월간 점검 — 새 모델 출시·현재 모델 종료 예정/삭제를 감지하면 Discord DM 알림(이상 없으면 "변경 없음"도 DM). `--dry-run`은 전송 없이 요약+메시지만 출력 (`/usr/bin/python3`, 표준 라이브러리만 사용) |
| `scripts/install-model-check.sh` | 위 점검을 launchd로 등록(매월 1일 10시, 로그 `~/Library/Logs/malgeul-model-check.log`). 알림 중복을 막기 위해 Mac mini 한 대에서만 설치, `--uninstall`로 제거 |
| `docs/devlog.md` | 심링크 → Obsidian `P261021_malgeul 음성인식앱/devlog.md` |
| `docs/next-actions.md` | 심링크 → Obsidian `P261021_malgeul 음성인식앱/next-actions.md` |

## Subdirectories
| Directory | Purpose |
|-----------|---------|
| `Sources/` | 앱 전체 Swift 소스·Info.plist·entitlements (see `Sources/AGENTS.md`) |

## For AI Agents

### Working In This Directory
- 파일 추가/삭제·빌드 설정 변경은 `project.yml`에서 하고 `xcodegen generate`로 `.xcodeproj` 재생성.
- 런타임 설정 파일: `~/.config/voice-recorder/config.json` (첫 실행 시 자동 생성, `soniox_api_key` 포함 — 커밋·로그 출력 금지).
- `.omc/`, `.claude/`는 gitignore 대상.

### Testing Requirements
- 테스트 타깃 없음. 검증은 빌드 + 수동 실행:
  - `xcodebuild -project Malgeul.xcodeproj -scheme Malgeul -configuration Debug build`
  - 설치·실행: `./scripts/install.sh` (전사 지연은 로그의 `transcribe ready mode=... elapsed=...ms`로 확인)
  - 실행 후 메뉴바 아이콘 확인 → `⌃⌥` 녹음/전사/붙여넣기, `⌥L` 언어 전환, `Esc` 취소.
- 마이크·접근성(손쉬운 사용) 권한이 필요. ad-hoc 서명으로 재빌드하면 권한이 풀리므로 `scripts/install.sh`(고정 인증서 서명) 사용.
- 새 Mac에서 서명이 막히면: 인증서가 `CSSMERR_TP_NOT_TRUSTED`면 애플 WWDR G3 중간 인증서(`AppleWWDRCAG3.cer`)를 로그인 키체인에 import하고, SSH 등 확인 창을 못 띄우는 터미널에서 `errSecInternalComponent`면 사용자가 `security set-key-partition-list -S apple-tool:,apple:,codesign: -s -t private ~/Library/Keychains/login.keychain-db`를 실행(로그인 비밀번호 입력)한다. 손쉬운 사용은 앱 실행 후 켰다면 앱을 재시작해야 반영된다.
- 맥미니에서 맥북에 설치할 때는 `ssh macbook ./scripts/install.sh`로 돌리면 서명이 `errSecInternalComponent`로 막힌다. 맥북 herdr의 pane에서 실행한다: `ssh macbook 'herdr pane list'`로 malgeul pane을 찾고, `herdr pane split <pane> --direction right`로 새 pane을 만든 뒤 `herdr pane run <새 pane> "cd ~/code/malgeul && git pull && ./scripts/install.sh; echo INSTALL_EXIT=\$?"`를 실행한다. 결과는 `herdr pane read <새 pane>`에서 `INSTALL_EXIT=0`으로 확인한다. 맥북 화면 쪽 세션에서 돌기 때문에 서명이 통과한다(2026-12-11 확인). SSH로 herdr를 부를 때는 `PATH`에 `~/.local/bin`을 넣는다.
- 변경 이유는 `git log`(파일별 `git log -- <경로>`), 코드 밖 결정·조사·실험은 `docs/devlog.md`에서 찾는다.

### Common Patterns
- 각 기능은 `final class` 단일 책임 매니저(Config/Hotkey/Audio/Soniox/Sound)로 분리, `StatusBarController`가 조율.
- 한국어 UI 문자열, `CFBundleDevelopmentRegion = ko`.
- 실시간 전사 중 연결이 끊겨도 녹음을 버리거나 "녹음 끝난 뒤 전체 재전사"로 녹음 길이만큼 기다리게 하지 않는다(재연결해 이어 보내고, 대기가 생기면 진행률을 보여 준다). 엔진 교체는 끊김 실측(로그) 근거가 있을 때만.

## Dependencies

### External
- Gemini Live STT(선택 엔진, 기본은 Soniox) — `wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent`, 모델 `gemini-3.5-transcribe-live`, 키는 `x-goog-api-key` 헤더 (config `gemini_api_key` 또는 `~/.config/gemini_api_key`)
- Soniox real-time STT(기본 엔진) — `wss://stt-rt.soniox.com/transcribe-websocket`, 모델 `stt-rt-v6`
- Apple 프레임워크: AppKit, SwiftUI, AVFoundation, CoreGraphics(CGEvent tap), UserNotifications
- 빌드 도구: XcodeGen ≥ 2.35, Xcode 15+

<!-- MANUAL: -->
