<!-- Parent: ../AGENTS.md -->
<!-- Generated: 2026-10-20 | Updated: 2026-10-20 -->

# Sources

## Purpose
Malgeul 앱의 모든 Swift 소스와 번들 메타데이터. 단일 앱 타깃(`Malgeul`)으로 컴파일된다.

## Key Files
| File | Description |
|------|-------------|
| `MalgeulApp.swift` | `@main` SwiftUI `App` 진입점, `AppDelegate` 연결 |
| `AppDelegate.swift` | 실행 시 `StatusBarController` 생성 |
| `StatusBarController.swift` | 메뉴바 아이콘·메뉴 구성, 녹음 토글/취소, 전사→클립보드→`⌘V` 시뮬레이션(`simulatePaste`), 히스토리(최근 10개), 알림 — 앱의 오케스트레이터. 녹음 중 주 세션이 실패하거나, 보낸 ping/전송이 8초간 응답 없거나(`stalled`), 10초 넘게 밀린 오디오의 처리가 10초간 멈추면(`stalled_processing`, `cancelIfStale`) 녹음을 멈추지 않고 새 `SonioxStreamingSession`으로 재연결(0/0.5/1/2초 백오프, 🔴↻, 녹음 전체 재전송, 첫 서버 프레임이 와야 재연결 완료). 402는 💸로 중단, 401/403은 재연결을 멈추고 녹음은 계속. 멈춘 뒤 밀린 처리·일괄 폴백은 진행률 애니메이션(토큰으로 구분), 응답 없는 대체 세션은 끝 신호를 실제로 보낸 뒤 3초(전송 하나가 8초 멈춰도) 지나면 세션 큐에서 스스로 취소(`abandonIfNoFirstFrame`)하고 일괄 폴백. 일괄 폴백이 연결 오류·일시적 서버 오류(`StreamingError.isTransient`: 408/429/5xx)면 WAV(시각+UUID 파일명)를 `~/Library/Application Support/Malgeul/pending/`에 저장하고 10초마다 15분까지 재시도(📡, 결과는 붙여넣기 없이 히스토리·알림, 성공 시 `<같은 이름>.txt`를 먼저 저장하고 WAV 삭제, 클립보드는 녹음 중·⌘V 예약~게시 후 1초(`pastesInFlight` 카운터) 동안 큐에 미뤘다가 쓰고 새 일반 결과가 나오면 버림, 빈 결과면 파일 유지). 녹음 중 또는 `finish()`에서 인증 거부(또는 402)를 받으면 일괄 폴백 없이 WAV 저장(402는 💸) |
| `HotkeyManager.swift` | `CGEvent.tapCreate` 기반 글로벌 단축키 (실패 시 listen-only tap 폴백), `"alt+s"`·수정키 전용 `"ctrl+alt"`(뗄 때 토글) 파싱, 매칭 키 입력은 삼킴, 접근성 권한 체크. 로그 `/tmp/malgeul.log` |
| `AudioRecorder.swift` | `AVAudioEngine` 입력 탭 → 16kHz mono Int16 PCM 변환, `onAudioChunk`로 스트리밍 + 폴백용 전체 누적. `switchChunkSink`는 누적분 재전송과 수신처 교체를 탭과 같은 잠금 안에서 해 청크 누락·중복이 없게 함. `wavFileData`(16kHz mono s16 WAV) |
| `SonioxService.swift` | `SonioxStreamingSession`: 녹음 시작 시 WebSocket 연결, 100ms 단위 순차 실시간 전송, 종료 시 `""` → final 토큰 수집. 녹음 중 4초마다 ping(보낸 시각부터 pong까지 추적), 실패가 아닌 첫 서버 프레임에 `onFirstServerFrame`, `cancelIfStale`로 연결·처리 정지를 세션 큐에서 원자적으로 판단·취소, 처리 위치(`end_ms`/`total_audio_proc_ms`)는 `observeProgress`, `finish()` 시간 제한은 밀린 오디오(전송 중 프레임 포함)만큼 늘어남. 401/403은 `authRejected`. 보낼 프레임 큐는 O(1), 재전송분은 1초 프레임. 실패 시 폴백용 일괄 `transcribe(audioData:onProgress:)` 유지 |
| `TranscriptionEngine.swift` | `STTEngine`(gemini/soniox) 선택값과 엔진 공통 녹음 세션 프로토콜 `TranscriptionStreamingSession`(start/append/finish/cancel/onFailure/onLog). `onFailure`는 녹음 중 실패 알림(컨트롤러가 재연결) |
| `GeminiLiveSession.swift` | Gemini Live(`gemini-3.5-transcribe-live`) 실시간 전사. setup → `setupComplete` 뒤 오디오 → `audioStreamEnd`, 끝 신호 뒤 완료 플래그(`generationComplete`) + 0.3초 유예 또는 짧은 무응답으로 완료, 발화가 감지됐는데 확정 전사가 없으면 실패. 녹음 중 실패는 `onFailure`로 알려 곧바로 Soniox 세션(녹음 전체 재전송)으로 전환, `finish()`에서의 실패는 Soniox 일괄 폴백(메뉴바 진행률 표시). Soniox 녹음 옆 섀도 세션(`gemini_shadow_until`)으로도 쓰이며 그땐 결과를 로그에만 남김 |
| `ConfigManager.swift` | `AppConfig`(Codable, snake_case 키) 로드/저장, `~/.config/voice-recorder/config.json` |
| `SoundManager.swift` | 시스템 사운드(Tink/Pop/Glass/Funk/Basso) 피드백 |
| `Info.plist` | `LSUIElement=true`(Dock 숨김), 마이크·AppleEvents 사용 설명 |
| `Malgeul.entitlements` | 현재 비어 있음 (샌드박스 미사용 — CGEvent tap·붙여넣기에 필요) |

## For AI Agents

### Working In This Directory
- 새 파일을 추가하면 `project.yml`의 `sources: - Sources`로 자동 포함되지만 `xcodegen generate` 재실행이 필요.
- 오디오 포맷(16kHz/mono/s16le)은 `AudioRecorder`와 `SonioxService` config가 반드시 일치해야 함.
- `AppConfig` 필드 추가 시 `CodingKeys`(snake_case)와 기본값 처리(`load()`)를 함께 갱신 — 기존 사용자 config.json 하위호환 유지.
- 샌드박스 entitlements를 켜면 글로벌 단축키·자동 붙여넣기가 동작하지 않음.
- UI/메뉴 조작은 메인 스레드에서 (`transcribeAndPaste`는 async).

### Testing Requirements
- 단위 테스트 없음. 변경 후 빌드 + 수동 시나리오(녹음/취소/언어 전환/자동 붙여넣기 on·off/히스토리 복사) 확인.

### Common Patterns
- `final class` + 단일 책임, `StatusBarController`가 각 매니저를 소유·조율.
- 에러는 `LocalizedError` enum(`RecorderError` 등)으로 한국어 메시지 제공.

## Dependencies

### Internal
- `StatusBarController` → `ConfigManager`, `HotkeyManager`, `AudioRecorder`, `GeminiLiveSession`·`SonioxStreamingSession`(`TranscriptionStreamingSession`), `SonioxService`(일괄 폴백), `SoundManager`

### External
- AppKit, SwiftUI, AVFoundation, CoreGraphics, UserNotifications, Foundation(URLSessionWebSocketTask)

<!-- MANUAL: -->
