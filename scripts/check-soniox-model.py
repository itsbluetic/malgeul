#!/usr/bin/python3
"""Soniox 실시간 STT 모델 월간 점검.

- 앱이 쓰는 모델(Sources/SonioxService.swift)과 Soniox 모델 목록·문서를 비교해
  새 모델 출시 / 모델 종료 예정 / 모델 삭제를 감지하면 Discord DM으로 알린다.
- /usr/bin/python3 (3.9) 표준 라이브러리만 사용한다.
- --dry-run: Discord로 보내지 않고 메시지만 stdout에 출력한다.
종료 코드: 0 정상, 1 점검 실패(알림은 시도), 2 Discord 전송 실패.
"""
import argparse
import html
import json
import re
import signal
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request
from datetime import datetime
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
SWIFT_FILE = REPO_ROOT / "Sources" / "SonioxService.swift"
SONIOX_CONFIG = Path.home() / ".config" / "voice-recorder" / "config.json"
DISCORD_DIR = Path.home() / ".claude" / "channels" / "discord"
INSTALLED_STAMP = Path.home() / ".config" / "voice-recorder" / "installed_model"
MODELS_URL = "https://api.soniox.com/v1/models"
DOCS_URL = "https://soniox.com/docs/stt/models"
MODEL_UA = "malgeul-model-check/1.0"
DISCORD_UA = "DiscordBot (malgeul-model-check, 1.0)"
DISCORD_API = "https://discord.com/api/v10"
MAX_LEN = 1800
DEADLINE_SEC = 120
SECRETS = []  # 로드한 API 키·봇 토큰. 로그/DM으로 나가는 문자열에서 가려낸다.


class CheckError(Exception):
    """점검 중 알려진 실패."""


class DeadlineExceeded(BaseException):
    """전체 제한 시간 초과. 어떤 except Exception에도 잡히지 않고 곧장 실패 처리로 간다."""


def scrub(text):
    for secret in SECRETS:
        if secret:
            text = text.replace(secret, "***")
    return text


def check_secret(value, what):
    """공백·제어문자가 섞인 값은 거부한다 (오류 문구에 값을 넣지 않는다)."""
    if not value or any(ch.isspace() or ord(ch) < 32 or ord(ch) == 127 for ch in value):
        raise CheckError("%s이(가) 비었거나 공백·제어문자를 포함함" % what)
    SECRETS.append(value)
    return value


# --- HTTP ------------------------------------------------------------------

class _NoRedirect(urllib.request.HTTPRedirectHandler):
    """인증 헤더가 다른 곳으로 새지 않도록 모든 리다이렉트를 거부."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        raise CheckError("리다이렉트 거부: %s" % code)

    http_error_308 = urllib.request.HTTPRedirectHandler.http_error_302


class _DocsRedirect(urllib.request.HTTPRedirectHandler):
    """인증 없는 문서 GET 전용: 308까지 따라가되 https 대상만 허용."""

    http_error_308 = urllib.request.HTTPRedirectHandler.http_error_302

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        if not newurl.startswith("https://"):
            raise CheckError("리다이렉트 거부: https 아님 (%s)" % code)
        if code == 308:
            code = 307  # python 3.9는 308을 모르므로 같은 의미의 307로 치환
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def http_json(url, headers, body=None, timeout=20):
    """인증이 필요한 요청: 리다이렉트를 따라가지 않는다."""
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, headers=headers)
    opener = urllib.request.build_opener(_NoRedirect)
    with opener.open(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))


def describe_exc(e):
    if isinstance(e, CheckError):
        return scrub(str(e))
    code = getattr(e, "code", None)
    if code:
        return "%s %s" % (e.__class__.__name__, code)
    msg = scrub(str(e)).replace("\n", " ")[:100]
    return "%s: %s" % (e.__class__.__name__, msg) if msg else e.__class__.__name__


# --- 입력 수집 -------------------------------------------------------------

def read_current_model():
    try:
        text = SWIFT_FILE.read_text(encoding="utf-8")
    except (OSError, ValueError) as e:
        raise CheckError("SonioxService.swift를 읽지 못함: %s" % e.__class__.__name__)
    found = set(re.findall(r'"model":\s*"(stt-rt-[^"]+)"', text))
    if not found:
        raise CheckError("SonioxService.swift에서 모델 이름을 찾지 못함")
    if len(found) > 1:
        raise CheckError("SonioxService.swift의 모델 이름이 서로 다름: %s" % ", ".join(sorted(found)))
    return found.pop()


def read_api_key():
    try:
        cfg = json.loads(SONIOX_CONFIG.read_text(encoding="utf-8"))
    except (OSError, ValueError) as e:
        raise CheckError("Soniox 설정을 읽지 못함 (%s)" % e.__class__.__name__)
    key = cfg.get("soniox_api_key") if isinstance(cfg, dict) else None
    if not isinstance(key, str):
        raise CheckError("Soniox API 키가 없거나 형식이 이상함")
    return check_secret(key.strip(), "Soniox API 키")


def read_installed_model(path=INSTALLED_STAMP):
    """scripts/install.sh가 기록한 설치 모델 파일을 읽는다. (모델 또는 None, 메모 또는 None)."""
    note = "설치된 앱 모델 기록 없음 — scripts/install.sh를 한 번 실행하면 생김"
    try:
        value = Path(path).read_text(encoding="utf-8").strip()
    except (OSError, ValueError):
        return None, note
    if not re.fullmatch(r"stt-rt-[\w.\-]+", value):
        return None, note
    return value, None


def validate_models(data):
    """응답이 {"models": [ {id: str, ...}, ... ]} 형태인지 확인."""
    models = data.get("models") if isinstance(data, dict) else None
    def row_ok(m):
        return (isinstance(m, dict) and isinstance(m.get("id"), str)
                and isinstance(m.get("aliased_model_id"), (str, type(None)))
                and isinstance(m.get("transcription_mode"), (str, type(None))))

    if not isinstance(models, list) or not all(row_ok(m) for m in models):
        raise CheckError("모델 목록 API 응답 형식이 예상과 다름")
    return models


def fetch_models(api_key):
    try:
        data = http_json(MODELS_URL, {"Authorization": "Bearer " + api_key, "User-Agent": MODEL_UA})
    except CheckError:
        raise
    except Exception as e:  # 키가 메시지에 섞이지 않도록 종류만 노출
        raise CheckError("모델 목록 조회 실패 (%s)" % describe_exc(e))
    return validate_models(data)


def fetch_docs_text():
    req = urllib.request.Request(DOCS_URL, headers={"User-Agent": MODEL_UA})
    opener = urllib.request.build_opener(_DocsRedirect)
    with opener.open(req, timeout=20) as resp:
        raw = resp.read().decode("utf-8", errors="replace")
    raw = re.sub(r"(?is)<(script|style)\b.*?</\1>", " ", raw)
    raw = re.sub(r"(?s)<[^>]+>", " ", raw)
    return re.sub(r"\s+", " ", html.unescape(raw)).strip()


# --- 판단 로직 (순수 함수) --------------------------------------------------
# findings 항목은 (긴급 여부, 문구) 튜플.

def model_version(model_id):
    """(major, minor, 접미사). 접미사 ''는 가장 낮게 정렬된다."""
    m = re.match(r"^stt-rt-v(\d+)(?:\.(\d+))?(-.*)?$", model_id)
    return (int(m.group(1)), int(m.group(2) or 0), m.group(3) or "") if m else None


def is_newer(ver, cur):
    """접미사만 다른 스냅샷(v6 대 v6-날짜)은 현재 id에 접미사가 없으면 새 모델로 보지 않는다."""
    if ver[:2] != cur[:2]:
        return ver[:2] > cur[:2]
    return bool(cur[2]) and ver[2] > cur[2]


def is_realtime(m):
    mode = m.get("transcription_mode")
    if mode is None:
        return m["id"].startswith("stt-rt-")
    return mode == "real_time"


def analyze_models(current, models):
    """(findings, 최신 실시간 모델 id 또는 None, 문서 확인 대상 id 체인, 참고 문구 목록)."""
    findings, infos = [], []
    by_id = {m["id"]: m for m in models}

    chain = [current]
    while True:
        entry = by_id.get(chain[-1])
        target = entry.get("aliased_model_id") if entry else None
        if target is None:
            break
        if target in chain:
            findings.append((True, "별칭이 순환함: " + " → ".join(chain + [target])))
            break
        if len(chain) > 5:
            findings.append((True, "별칭 연결이 5단계를 넘음: " + " → ".join(chain)))
            break
        chain.append(target)
    final = chain[-1]
    if len(chain) > 1:
        infos.append("현재 모델 %s은(는) 별칭 → %s" % (current, " → ".join(chain[1:])))

    entry = by_id.get(final)
    if entry is None:
        if final == current:
            findings.append((True, "현재 모델이 목록에서 사라짐 — 앱이 동작하지 않을 수 있음"))
        else:
            findings.append((True, "별칭 대상 %s이(가) 목록에 없음" % final))
    elif entry.get("aliased_model_id") is None and not is_realtime(entry):
        findings.append((True, "%s이(가) 실시간 모델이 아님 (%s)" % (final, entry.get("transcription_mode"))))

    cur_ver = model_version(final)
    newer = []
    latest = None
    latest_ver = None
    for m in models:
        if m.get("aliased_model_id") is not None or not is_realtime(m):
            continue
        ver = model_version(m["id"])
        if ver is None:
            continue
        if latest_ver is None or ver > latest_ver:
            latest, latest_ver = m["id"], ver
        if cur_ver is not None and is_newer(ver, cur_ver):
            newer.append((ver, m["id"]))
    if newer:
        ids = [i for _, i in sorted(newer, reverse=True)]
        findings.append((False, "새 모델 출시: " + ", ".join(ids)))
    return findings, latest, chain, infos


def analyze_docs(doc_ids, docs_text):
    """(findings, 확인 실패 사유 또는 None). 마지막 id가 실제 사용 모델."""
    start = docs_text.find("Current models")
    if start < 0:
        return [], "Current models 구간 없음"
    end = docs_text.find("Aliases", start + 1)
    section = docs_text[start:end] if end >= 0 else docs_text[start:]
    findings = []
    matched_effective = False
    for i, mid in enumerate(doc_ids):
        pattern = (r"(?<![\w-])" + re.escape(mid)
                   + r" Real-time (Active|Deprecated)(?: Will be removed ([A-Z][a-z]+ \d{1,2}, \d{4}))?")
        m = re.search(pattern, section)
        if not m:
            continue
        if i == len(doc_ids) - 1:
            matched_effective = True
        if m.group(1) == "Deprecated":
            findings.append((True, "모델 %s 종료 예정 (%s)" % (mid, m.group(2) or "날짜 미상")))
    if not matched_effective:
        return findings, "현재 모델 행을 찾지 못함"
    return findings, None


def docs_note_text(reason):
    return "문서에서 종료 예정 여부를 확인하지 못함 (%s) — 형식이 바뀌었는지 확인 필요" % reason


def build_message(current, findings, latest, notes, error=None, infos=()):
    ordered = [t for u, t in findings if u] + [t for u, t in findings if not u]
    latest_txt = latest or "없음"
    extra = ["- " + t for t in notes] + ["참고: " + t for t in infos]
    if error:
        lines = ["⚠️ malgeul Soniox 모델 점검 실패: " + error]
        if current:
            lines.append("현재 모델: " + current)
        lines += ["- " + t for t in ordered] + extra
    elif ordered:
        lines = ["🔔 malgeul Soniox 모델 점검: 조치 필요", "현재 모델: " + current]
        lines += ["- " + t for t in ordered] + extra
        lines.append('→ Claude에게 "Soniox 모델 교체해 줘"라고 요청 (SonioxService.swift 모델 이름 2곳 + install.sh)')
    elif notes:
        lines = ["⚠️ malgeul Soniox 모델 점검: 일부 확인 실패",
                 "현재 %s, 최신 실시간 모델 %s (확인된 범위에서 변경 없음)" % (current, latest_txt)] + extra
    else:
        lines = ["✅ malgeul Soniox 모델 점검: 변경 없음 (현재 %s, 최신 실시간 모델 %s)" % (current, latest_txt)] + extra
    return "\n".join(lines)[:MAX_LEN]


# --- Discord ---------------------------------------------------------------

def read_discord_token():
    for line in (DISCORD_DIR / ".env").read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if line.startswith("DISCORD_BOT_TOKEN="):
            token = line.split("=", 1)[1].strip().strip("'\"").strip()
            return check_secret(token, "Discord 봇 토큰")
    raise CheckError("DISCORD_BOT_TOKEN 없음")


def pick_recipient(allow_from):
    if not isinstance(allow_from, list) or len(allow_from) != 1:
        n = len(allow_from) if isinstance(allow_from, list) else 0
        raise CheckError("수신자를 하나로 정할 수 없음 (allowFrom %d명)" % n)
    return str(allow_from[0])


def discord_post(url, headers, body):
    """429는 Retry-After(최대 90초) 후, 5xx·타임아웃은 5초 후 한 번 재시도."""
    for attempt in (0, 1):
        try:
            return http_json(url, headers, body)
        except urllib.error.HTTPError as e:
            if attempt == 1 or not (e.code == 429 or e.code >= 500):
                raise
            wait = 5.0
            if e.code == 429:
                try:
                    wait = min(float(e.headers.get("Retry-After", "1")), 90.0)
                except (TypeError, ValueError):
                    wait = 5.0
            time.sleep(wait)
        except (urllib.error.URLError, socket.timeout, TimeoutError):
            if attempt == 1:
                raise
            time.sleep(5)


def send_discord(message):
    token = read_discord_token()
    try:
        access = json.loads((DISCORD_DIR / "access.json").read_text(encoding="utf-8"))
    except (OSError, ValueError) as e:
        raise CheckError("access.json을 읽지 못함 (%s)" % e.__class__.__name__)
    allow = access.get("allowFrom") if isinstance(access, dict) else None
    recipient = pick_recipient(allow)
    headers = {"Authorization": "Bot " + token, "Content-Type": "application/json", "User-Agent": DISCORD_UA}
    ch = discord_post(DISCORD_API + "/users/@me/channels", headers, {"recipient_id": recipient})
    discord_post("%s/channels/%s/messages" % (DISCORD_API, ch["id"]), headers, {"content": message})


def fallback_text(reason, message):
    """로컬 알림 문구: 긴급 항목(메시지의 "- " 줄)을 먼저, 그다음 실패 사유. 300자까지."""
    bullets = [l[2:] for l in message.split("\n") if l.startswith("- ")]
    head = bullets or message.split("\n")[:1]
    return scrub(" / ".join(head + ["Discord 전송 실패 (%s)" % reason[:50]]))[:300]


def local_notify(text):
    """Discord 실패 시 macOS 알림으로 대체. 텍스트는 argv로 안전하게 전달."""
    try:
        subprocess.run(
            ["/usr/bin/osascript",
             "-e", "on run argv",
             "-e", 'display notification (item 1 of argv) with title "malgeul 모델 점검"',
             "-e", "end run", text],
            timeout=15, check=False)
    except Exception:
        pass


# --- main ------------------------------------------------------------------

def run_check(installed_path=INSTALLED_STAMP, state=None):
    """(메시지, 요약, 실패 여부) 반환. 예기치 않은 예외도 실패 메시지로 바꾼다.

    state: 제한 시간 초과 시 그때까지 모은 current/findings를 꺼내 쓰기 위한 공유 딕셔너리."""
    state = state if state is not None else {}
    state["current"], state["findings"] = None, []
    repo_model = None
    error = None
    try:
        repo_model = read_current_model()
    except Exception as e:
        error = describe_exc(e)

    installed, inst_note = read_installed_model(installed_path)
    current = installed or repo_model
    state["current"] = current
    notes = [inst_note] if inst_note else []

    findings, latest, doc_ids, infos = state["findings"], None, [current], []
    models = None
    if current:
        try:
            models = fetch_models(read_api_key())
        except Exception as e:
            error = error or describe_exc(e)
    if installed and repo_model and installed != repo_model:
        findings.append((True, "설치된 앱(%s)과 저장소(%s) 모델이 다름 — scripts/install.sh로 재설치 필요"
                         % (installed, repo_model)))
    if models is not None:
        f, latest, doc_ids, infos = analyze_models(current, models)
        findings += f

    if current:
        try:
            doc_findings, reason = analyze_docs(doc_ids, fetch_docs_text())
            findings += doc_findings
            if reason:
                notes.append(docs_note_text(reason))
        except Exception as e:
            notes.append(docs_note_text(describe_exc(e)))

    message = build_message(current, findings, latest, notes, error, infos)
    if error:
        summary = "실패: %s" % error
    else:
        summary = "설치 %s, 저장소 %s, 최신 %s, 조치 %d건%s" % (
            installed or "확인불가", repo_model, latest or "없음", len(findings),
            ", 일부 확인 실패" if notes else "")
    return message, summary, error is not None


def _on_alarm(signum, frame):
    raise DeadlineExceeded()


def main():
    parser = argparse.ArgumentParser(description="Soniox 실시간 모델 월간 점검")
    parser.add_argument("--dry-run", action="store_true", help="Discord로 보내지 않고 요약과 메시지만 출력")
    parser.add_argument("--print-repo-model", action="store_true",
                        help="저장소(SonioxService.swift)의 모델 이름만 출력 (install.sh가 사용)")
    args = parser.parse_args()

    if args.print_repo_model:
        try:
            print(read_current_model())
        except CheckError as e:
            print(str(e), file=sys.stderr)
            return 1
        return 0

    state = {"current": None, "findings": []}

    signal.signal(signal.SIGALRM, _on_alarm)
    signal.alarm(DEADLINE_SEC)
    try:
        message, summary, fatal = run_check(INSTALLED_STAMP, state)
    except DeadlineExceeded:
        summary = "실패: 전체 제한 시간(%d초) 초과" % DEADLINE_SEC
        message = build_message(state.get("current"), state.get("findings", []), None, [],
                                "전체 제한 시간(%d초) 초과" % DEADLINE_SEC)
        fatal = True
    except Exception as e:
        summary = "실패: %s" % describe_exc(e)
        message, fatal = "⚠️ malgeul Soniox 모델 점검 실패: " + describe_exc(e), True
    finally:
        signal.alarm(0)
    message, summary = scrub(message), scrub(summary)
    print("%s %s" % (datetime.now().strftime("%Y-%m-%d %H:%M:%S"), summary))
    if args.dry_run:
        print(message)
    else:
        try:
            send_discord(message)
        except Exception as e:
            reason = describe_exc(e)
            print("Discord 전송 실패: %s" % reason, file=sys.stderr)
            print(message)  # launchd 로그에 본문을 남긴다
            local_notify(fallback_text(reason, message))
            return 2
    return 1 if fatal else 0


if __name__ == "__main__":
    sys.exit(main())
