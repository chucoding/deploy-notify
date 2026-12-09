#!/bin/bash
# GitHub Actions 배포 워크플로 실행을 읽어 Slack 메시지 하나로 알리는 폴러
# 앱 저장소의 Actions 시간을 쓰지 않으려고 맥에서 돎. launchd 가 1분마다 실행 (install.sh)
# 실행 하나마다 "배포중" 메시지를 올리고, 끝나면 그 메시지를 지우고 결과를 새로 게시. Release 환경 성공이면 GitHub Release 와 스레드 요약
# 폴링 끝에 시작되거나 끝난 배포가 있으면 채널 현황판을 다시 그림 (status.sh)
# 수동 실행: ./poll.sh   (DRY_RUN=1 이면 Slack 과 Release 를 건드리지 않고 로그에 payload 만 남김)
#
# 실행 하나의 환경과 태그는 실행 API 에 없어 잡 로그에서 읽음 (형식은 config.sh 의 LOG_* 값)
#   첫 잡 env 덤프의 "RAW_ENV: <환경>", 태그 잡이 태그를 만들면 "생성: <태그> (<sha>)"
# Deployments 기록(environment, log_url)으로 찾지 않는 이유: 배포 잡이 시작돼야 생겨서
#   태그 잡(권한 확인, 앞 환경 태그 확인)에서 실패한 실행은 환경을 알 수 없음
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ ! -f "$ROOT/config.sh" ]; then
  echo "config.sh 가 없습니다. cp config.example.sh config.sh 로 만들고 값을 채우세요" >&2
  exit 1
fi
source "$ROOT/config.sh"
source "$ROOT/notify.sh"
source "$ROOT/deploy-window.sh"
source "$ROOT/status.sh"

# launchd 는 로그인 셸 PATH 를 받지 않음
export PATH="/opt/homebrew/bin:$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

# gh 호출마다 시간 제한을 둠. 맥이 잠든 사이 끊긴 연결에서 gh 가 응답을 영영 기다리면
# 그 폴링이 끝나지 않고, launchd 는 앞 실행이 끝나야 다음 실행을 띄워 폴링 전체가 멈춤 (2026-12-01 37시간)
# macOS 에 timeout 명령이 없어 perl 로 감쌈. gh 를 자식으로 띄우고 시간이 지나면 TERM, 2초 뒤에도 남으면 KILL
# alarm 뒤 exec 로 gh 에 SIGALRM 을 맡기던 방식은 Go 런타임이 SIGALRM 을 잡아 무시해 듣지 않았음 (2026-12-03 4시간 41분 멈춤)
# 시간 초과는 124, 신호로 끝나면 128+신호 번호로 실패를 돌려줌
GH_TIMEOUT="${GH_TIMEOUT:-60}"
# 명령을 시간 제한을 두고 실행. 현황판 이미지를 그리는 Chrome 도 같은 이유로 이것으로 감쌈
run_timeout() { # <초> <명령> [인자...]
  perl -e '
    my $t = shift;
    my $pid = fork;
    die "fork: $!" unless defined $pid;
    if ($pid == 0) { exec @ARGV or exit 127 }
    local $SIG{ALRM} = sub { kill "TERM", $pid; sleep 2; kill "KILL", $pid; waitpid($pid, 0); exit 124 };
    alarm $t;
    waitpid($pid, 0);
    alarm 0;
    exit($? & 127 ? 128 + ($? & 127) : $? >> 8);
  ' "$@"
}
gh() {
  run_timeout "$GH_TIMEOUT" gh "$@"
}

# config.sh 에서 빠진 값의 기본값. 빈 배열도 선언해 둬야 bash 3.2 의 set -u 에서 길이를 셀 수 있음
for v in REPOS ENVIRONMENTS TAG_WARN_ENVS DD_RUM_SERVICES; do
  eval "[ -n \"\${$v+x}\" ] || $v=()"
done
[ "${#REPOS[@]}" -gt 0 ] && [ -n "${SLACK_CHANNEL:-}" ] || { echo "config.sh 에 REPOS 와 SLACK_CHANNEL 을 채우세요" >&2; exit 1; }
[ "${#ENVIRONMENTS[@]}" -gt 0 ] || ENVIRONMENTS=(qa stg prd)
KEYCHAIN_SERVICE="${KEYCHAIN_SERVICE:-deploy-notify-slack}"
WORKFLOW_FILE="${WORKFLOW_FILE:-tag.yml}"
TAG_JOB_NAME="${TAG_JOB_NAME:-tag}"
RELEASE_ENV="${RELEASE_ENV-prd}"
LOG_ENV_KEY="${LOG_ENV_KEY:-RAW_ENV}"
# 커스텀 이모지가 없는 워크스페이스에서 글자로 찍히지 않게 기본은 아이콘 없음
GITHUB_EMOJI="${GITHUB_EMOJI:-}"
# 배포중 아이콘. 비우면 notify.sh 가 🟡 를 씀
RUNNING_EMOJI="${RUNNING_EMOJI:-}"
# 이 환경 성공은 🟢 대신 이 이모지로 제목을 담. 이름만(콜론 없이). 비우면 축하 없음
CELEBRATE_ENV="${CELEBRATE_ENV-prd}"
CELEBRATE_EMOJI="${CELEBRATE_EMOJI-tada}"
LOG_TAG_PREFIX="${LOG_TAG_PREFIX:-생성:}"
DEFAULT_TAG_SUFFIX='[0-9]{8}-[0-9]{2,}'
TAG_SUFFIX_PATTERN="${TAG_SUFFIX_PATTERN:-$DEFAULT_TAG_SUFFIX}"
ISSUE_BROWSE_URL="${ISSUE_BROWSE_URL:-}"
# 비우면 머지 박스 상태를 붙이지 않음. 열린 PR 전체에 보이는 동작이라 설정에서 켤 때만 돎
DEPLOY_WINDOW_CONTEXT="${DEPLOY_WINDOW_CONTEXT:-}"
DEPLOY_WINDOW_FROM="${DEPLOY_WINDOW_FROM:-stg}"
DEPLOY_WINDOW_UNTIL="${DEPLOY_WINDOW_UNTIL:-prd}"
# 완료 메시지의 Datadog RUM 버튼. DD_RUM_SERVICES(owner/repo=RUM service)에 없는 저장소는 버튼 없음
DD_RUM_ENV="${DD_RUM_ENV:-prd}"
DD_SITE="${DD_SITE:-datadoghq.com}"
# 채널의 환경별 배포 현황판. 0 이면 올리지 않음
STATUS_BOARD="${STATUS_BOARD:-1}"
STATUS_BOARD_TITLE="${STATUS_BOARD_TITLE:-환경별 배포 현황}"
# 현황판을 최근 BOARD_DAYS 일 태그 그림(PNG)으로 올림. 0 이거나 Chrome 렌더, 업로드가 실패하면 글 현황판
# 그림을 올리려면 Slack 앱에 files:write 스코프가 있어야 함
STATUS_BOARD_IMAGE="${STATUS_BOARD_IMAGE:-1}"
BOARD_DAYS="${BOARD_DAYS:-7}"
# 가로축을 (BOARD_DAYS - 1) 칸으로 나누므로 2 이상 정수만 받음
case "$BOARD_DAYS" in ''|*[!0-9]*) BOARD_DAYS=7 ;; esac
BOARD_DAYS=$((10#$BOARD_DAYS))   # 08 같은 앞자리 0 을 8진수로 읽지 않게 10진수로 맞춤
[ "$BOARD_DAYS" -ge 2 ] || BOARD_DAYS=7
BOARD_CHROME="${BOARD_CHROME:-/Applications/Google Chrome.app/Contents/MacOS/Google Chrome}"
BOARD_RENDER_TIMEOUT="${BOARD_RENDER_TIMEOUT:-60}"
# 핫픽스 판정 기준 브랜치. 태그 커밋이 이 브랜치에 없으면 hotfix 브랜치에서 찍은 태그로 봄
BOARD_MAIN_BRANCH="${BOARD_MAIN_BRANCH:-main}"
DRY_RUN="${DRY_RUN:-0}"
STALE_MINUTES="${STALE_MINUTES:-15}"
RUNS_PER_REPO="${RUNS_PER_REPO:-10}"
LOG_DIR="$ROOT/logs"
STATE_ROOT="$ROOT/state"
# 드라이런 상태가 실제 폴링의 "이미 알림" 판정에 섞이지 않게 분리
[ "$DRY_RUN" = "1" ] && STATE_ROOT="$ROOT/state-dryrun"
mkdir -p "$STATE_ROOT" "$LOG_DIR"

log() {
  printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG_DIR/deploy-notify.log"
  printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*" >&2
}

# 잠금 폴더를 차지하면 0, 살아 있는 다른 프로세스가 쥐고 있으면 1. 주인이 죽은 잠금은 치우고 차지함
# 폴더를 만든 직후 pid 를 쓰기 전에는 pid 가 비어 있으므로 잠깐은 쥐고 있는 것으로 봄
# 다만 그 사이에 주인이 죽으면 pid 가 영영 비므로, 만든 지 30초가 지나도 비어 있으면 죽은 잠금으로 봄
claim_dir() { # <폴더>
  local pid
  if ! mkdir "$1" 2>/dev/null; then
    pid="$(cat "$1/pid" 2>/dev/null)"
    if [ -n "$pid" ]; then
      kill -0 "$pid" 2>/dev/null && return 1
    elif [ $(( $(date +%s) - $(stat -f %m "$1" 2>/dev/null || date +%s) )) -lt 30 ]; then
      return 1
    fi
    rm -rf "$1"
    mkdir "$1" 2>/dev/null || return 1
  fi
  echo $$ > "$1/pid"
}

# 1분 주기라 앞 폴링이 길어지면 겹칠 수 있음. 겹치면 같은 실행에 메시지가 두 번 올라가므로 하나만 돎
LOCK="$ROOT/.lock"
claim_dir "$LOCK" || exit 0
trap 'rm -rf "$LOCK"' EXIT

if [ "$DRY_RUN" = "1" ]; then
  SLACK_TOKEN="dry-run"
elif [ -z "${SLACK_TOKEN:-}" ]; then
  # 항목은 있는데 값이 빈 경우(숨김 입력을 못 받는 셸에서 등록)도 없는 것으로 봄
  SLACK_TOKEN="$(security find-generic-password -a "$USER" -s "$KEYCHAIN_SERVICE" -w 2>/dev/null)"
  if [ -z "$SLACK_TOKEN" ]; then
    log "Slack 토큰을 키체인($KEYCHAIN_SERVICE)에서 찾지 못해 이번 폴링 생략"
    exit 0
  fi
fi

# 정규식 특수문자를 글자 그대로 맞추게 이스케이프 (sed -E 용)
re_escape() { printf '%s' "$1" | sed -E 's/[][\\.^$*+?(){}|/]/\\&/g'; }

iso_epoch() { jq -rn --arg t "$1" '$t | fromdateiso8601'; }

# 상태 파일 읽기와 쓰기. 실행 하나(재실행이면 시도 하나)마다 JSON 하나
st_get() { jq -r --arg k "$2" '.[$k] // ""' "$1" 2>/dev/null; }
st_set() { # <파일> <키> <값>
  local tmp
  tmp=$(mktemp)
  { [ -f "$1" ] && cat "$1" || echo '{}'; } | jq --arg k "$2" --arg v "$3" '.[$k] = $v' > "$tmp" && mv "$tmp" "$1"
}
# 여러 키를 한 번에 기록. 사이에 끊겨 일부 키만 남는 상태가 생기지 않게 파일을 한 번만 바꿈
st_merge() { # <파일> <JSON 객체>
  local tmp
  tmp=$(mktemp)
  { [ -f "$1" ] && cat "$1" || echo '{}'; } | jq --argjson o "$2" '. + $o' > "$tmp" && mv "$tmp" "$1"
}

job_log() { # <job id>
  gh api --allow-escape-sequences "repos/$REPO/actions/jobs/$1/logs" 2>/dev/null | sed -E 's/\x1b\[[0-9;]*m//g'
}

# 첫 잡 로그에서 환경을 읽어 상태에 고정. 잡이 아직 안 끝났으면 다음 폴링에 다시 봄
# 로그 조회가 실패(시간 제한 포함)하면 2. 환경이 없는 실행(1)과 갈라 알림을 영구히 버리지 않게 함
resolve_meta() { # <상태 파일> <jobs JSON>
  local f="$1" jobs="$2" first status jid text env
  first=$(jq -c '[.jobs[] | select(.started_at != null)] | sort_by(.started_at) | .[0] // empty' <<< "$jobs")
  [ -n "$first" ] || return 1
  status=$(jq -r '.status' <<< "$first")
  [ "$status" = completed ] || return 1
  jid=$(jq -r '.id' <<< "$first")
  text=$(job_log "$jid") || return 2
  env=$(printf '%s\n' "$text" | sed -nE "s/^[^ ]+ +$(re_escape "$LOG_ENV_KEY"): *([A-Za-z0-9_-]+) *\$/\\1/p" | head -1)
  in_list "$env" "${ENVIRONMENTS[@]}" || return 1
  st_set "$f" env "$env"
}

# 태그 잡 로그의 "<LOG_TAG_PREFIX> <태그> (<sha>)" 에서 태그를 읽어 상태에 고정. 성공한 태그 잡이 없으면 다음 폴링에 다시 봄
# 로그 조회가 실패하면 2. 태그 없이 결과를 게시하거나 Release 를 건너뛰지 않게 다음 폴링에 다시 봄
resolve_tag() { # <상태 파일> <jobs JSON>
  local f="$1" jobs="$2" jid text tag
  jid=$(jq -r --arg name "$TAG_JOB_NAME" '[.jobs[] | select(.name == $name and .status == "completed" and .conclusion == "success")][0].id // empty' <<< "$jobs")
  [ -n "$jid" ] || return 1
  text=$(job_log "$jid") || return 2
  tag=$(printf '%s\n' "$text" \
    | sed -nE "s/^[^ ]+ $(re_escape "$LOG_TAG_PREFIX") ([A-Za-z0-9_-]+-$TAG_SUFFIX_PATTERN) \\([0-9a-f]{7,}\\).*\$/\\1/p" | head -1)
  [ -n "$tag" ] || return 1
  st_set "$f" tag "$tag"
}

# 실패한 첫 스텝 이름. 스텝이 없는 실패(잡 타임아웃 등)는 잡 이름
failed_step() { # <jobs JSON>
  jq -r '[.jobs[] | select(.conclusion == "failure")
          | ([(.steps // [])[] | select(.conclusion == "failure") | .name][0] // .name)][0] // ""' <<< "$1"
}

load_vars() { # <상태 파일>
  ENV_NAME=$(st_get "$1" env)
  TAG=$(st_get "$1" tag)
}

handle_run() { # <id> <attempt> <status> <conclusion> <actor> <started_at> <updated_at>
  local id="$1" attempt="$2" status="$3" conclusion="$4" started="$6" updated="$7"
  local f="$STATE_DIR/$id-$attempt.json" jobs ts result minutes step release_url now
  RUN_ID="$id"; ACTOR="$5"
  [ "$(st_get "$f" "done")" = 1 ] && return 0
  now=$(date +%s)

  if [ ! -f "$f" ]; then
    if [ "$status" = completed ] && [ $(( now - $(iso_epoch "$updated") )) -gt $(( STALE_MINUTES * 60 )) ]; then
      st_set "$f" "done" 1; st_set "$f" skipped stale
      board_touch
      log "$REPO_NAME 실행 $id-$attempt 은 $updated 에 끝나 알리지 않음"
      return 0
    fi
    echo '{}' > "$f"
  fi

  jobs=$(gh api "repos/$REPO/actions/runs/$id/attempts/$attempt/jobs?per_page=50" 2>/dev/null) || return 0

  local rc=0
  [ -n "$(st_get "$f" env)" ] || resolve_meta "$f" "$jobs" || rc=$?
  # 로그 조회 실패는 다음 폴링에 다시 봄. 실행이 끝난 지 STALE_MINUTES 가 지나도 못 받으면 매분 재시도하지 않고 접음
  if [ "$rc" = 2 ]; then
    if [ "$status" = completed ] && [ $(( now - $(iso_epoch "$updated") )) -gt $(( STALE_MINUTES * 60 )) ]; then
      st_set "$f" "done" 1; st_set "$f" skipped log-unavailable
      board_touch
      log "$REPO_NAME 실행 $id-$attempt 잡 로그를 끝내 받지 못해 알리지 않음"
    else
      log "$REPO_NAME 실행 $id-$attempt 잡 로그 조회 실패. 다음 폴링에 다시 봄"
    fi
    return 0
  fi
  if [ "$rc" != 0 ]; then
    if [ "$status" = completed ]; then
      st_set "$f" "done" 1; st_set "$f" skipped no-env
      board_touch
      log "$REPO_NAME 실행 $id-$attempt 환경을 로그에서 찾지 못해 알리지 않음"
    fi
    return 0
  fi
  rc=0
  [ -n "$(st_get "$f" tag)" ] || resolve_tag "$f" "$jobs" || rc=$?
  # 태그 로그도 STALE_MINUTES 가 지나면 태그 없이 진행함 (결과 메시지는 올리되 Release 는 건너뜀)
  if [ "$rc" = 2 ]; then
    if [ "$status" != completed ] || [ $(( now - $(iso_epoch "$updated") )) -le $(( STALE_MINUTES * 60 )) ]; then
      log "$REPO_NAME 실행 $id-$attempt 태그 잡 로그 조회 실패. 다음 폴링에 다시 봄"
      return 0
    fi
    log "$REPO_NAME 실행 $id-$attempt 태그 잡 로그를 끝내 받지 못해 태그 없이 진행"
  fi
  load_vars "$f"

  ts=$(st_get "$f" ts)
  if [ -z "$ts" ] && [ "$status" != completed ]; then
    ts=$(post_start "$(TZ=Asia/Seoul date -r "$(iso_epoch "$started")" +%H:%M)") || return 0
    st_set "$f" ts "$ts"
    log "$REPO_NAME $ENV_NAME 배포중 게시 ($id-$attempt, ts $ts)"
    board_start "$(user_name "$ACTOR")"
    return 0
  fi
  [ "$status" = completed ] || return 0

  case "$conclusion" in
    success|cancelled) result="$conclusion" ;;
    *) result=failure ;;
  esac
  minutes=$(( ( $(iso_epoch "$updated") - $(iso_epoch "$started") + 59 ) / 60 ))
  FINISHED_AT=$(iso_epoch "$updated")
  step=""
  [ "$result" = failure ] && step=$(failed_step "$jobs")

  release_url=$(st_get "$f" release_url)
  if [ "$result" = success ] && [ -n "$RELEASE_ENV" ] && [ "$ENV_NAME" = "$RELEASE_ENV" ] && [ -n "$TAG" ] && [ -z "$release_url" ]; then
    if release_url=$(create_release); then
      st_set "$f" release_url "$release_url"
      log "$REPO_NAME Release: $release_url"
    else
      log "$REPO_NAME $TAG Release 생성 실패. 결과 메시지는 Release 없이 게시"
      release_url=""
    fi
  fi

  if [ -z "$(st_get "$f" finished)" ]; then
    local new_ts
    new_ts=$(post_finish "$result" "$minutes" "$step" "$release_url") || return 0
    # 결과 ts, 지울 배포중 ts, finished 를 게시 직후 한 번에 기록. 삭제 단계가 실패하거나 끊겨도 결과를 다시 올리지 않음
    # 게시 응답과 이 기록 사이(로컬 파일 쓰기 한 번)에 끊기는 경우만 남음. chat.update 처럼 같은 메시지를 고치는 방식이 아니라 막을 수 없음
    st_merge "$f" "$(jq -nc --arg ts "$new_ts" --arg run "$ts" '{ts: $ts, running_ts: $run, finished: "1"}')"
    ts="$new_ts"
    log "$REPO_NAME $ENV_NAME 결과 게시 ($result, $id-$attempt)"
    board_finish "$result" "$(user_name "$ACTOR")"
  fi

  # 배포중 메시지 삭제. 실패하면 남은 단계는 진행하고 done 을 미뤄 다음 폴링에 다시 지움. 5번 실패하면 접음
  local running_ts tries
  running_ts=$(st_get "$f" running_ts)
  if [ -n "$running_ts" ]; then
    if delete_message "$running_ts"; then
      st_set "$f" running_ts ""
      running_ts=""
    else
      tries=$(st_get "$f" delete_tries)
      tries=$(( ${tries:-0} + 1 ))
      st_set "$f" delete_tries "$tries"
      if [ "$tries" -ge 5 ]; then
        log "$REPO_NAME 배포중 메시지($running_ts) 삭제를 5번 실패해 접음. 채널에서 직접 지워 주세요"
        st_set "$f" running_ts ""
        running_ts=""
      fi
    fi
  fi

  if [ -n "$release_url" ] && [ -z "$(st_get "$f" thread)" ]; then
    if post_release_thread "$ts" "$release_url"; then
      st_set "$f" thread 1
    else
      log "$REPO_NAME $TAG 릴리즈 요약 스레드 게시 실패. 다음 폴링에 다시 시도"
      return 0
    fi
  fi
  [ -z "$running_ts" ] || return 0
  st_set "$f" "done" 1
}

for r in "${REPOS[@]}"; do
  REPO="$r"
  REPO_NAME="${REPO#*/}"
  # 소유자가 달라도 저장소 이름이 겹치지 않게 owner__repo 로 나눔
  STATE_DIR="$STATE_ROOT/${REPO//\//__}"
  mkdir -p "$STATE_DIR"
  # 실행 알림과 따로 태그로 판정하므로, 실행 목록 조회 실패나 기준선 기록과 무관하게 먼저 돎
  sync_deploy_window
  runs=$(gh api "repos/$REPO/actions/workflows/$WORKFLOW_FILE/runs?per_page=$RUNS_PER_REPO" \
    --jq '.workflow_runs[] | [.id, .run_attempt, .status, .conclusion, .triggering_actor.login, .run_started_at, .updated_at] | map(. // "" | tostring) | join("\u001f")' 2>/dev/null) \
    || { log "$REPO 실행 목록 조회 실패"; continue; }

  # 이 저장소를 처음 볼 때는 지금 있는 실행을 모두 본 것으로 남김. 지난 배포가 알림으로 올라가거나
  # 지난 Release 환경 성공에 Release 가 만들어지지 않게 하려는 기준선
  # 드라이런 검증에서 지난 실행을 다시 보려면 DN_SKIP_BASELINE=1
  if [ ! -f "$STATE_DIR/.baseline" ] && [ "${DN_SKIP_BASELINE:-0}" != "1" ]; then
    while IFS=$'\x1f' read -r id attempt _; do
      [ -n "$id" ] || continue
      echo '{"done":"1","skipped":"baseline"}' > "$STATE_DIR/$id-$attempt.json"
    done <<< "$runs"
    date +%s > "$STATE_DIR/.baseline"
    log "$REPO 기준선 기록. 지금 이후의 실행부터 알림"
    continue
  fi

  # 오래된 실행부터 처리해 같은 환경 배포가 순서대로 올라가게 함
  # 구분자는 \x1f. 탭은 IFS 공백 문자라 연속된 탭이 하나로 합쳐져, 진행 중 실행처럼 conclusion 이 빈 줄에서
  # 뒤 필드가 한 칸씩 당겨짐(배포자 자리에 시작 시각이 들어감, 2026-12-03)
  while IFS=$'\x1f' read -r id attempt status conclusion actor started updated; do
    [ -n "$id" ] || continue
    handle_run "$id" "$attempt" "$status" "$conclusion" "$actor" "$started" "$updated"
  done < <(printf '%s\n' "$runs" | tail -r)
done

# 이번 폴링에 시작되거나 끝난 배포가 있으면 현황판을 한 번 다시 그림
board_sync

# 30일 지난 상태 파일 정리. 현황판 기록은 배포가 뜸해도 메시지 ts 를 잃지 않게 남김
find "$STATE_ROOT" -name '*.json' ! -name board.json -mtime +30 -delete 2>/dev/null
exit 0
