# shellcheck shell=bash
# 배포 Slack 메시지 만들기와 보내기. poll.sh 가 source 함
# 실행 위치와 무관하게 짜 둠: 나중에 앱 저장소 Actions 로 옮길 때 같은 함수를 부르면 됨
#
# 호출 전에 정해 두는 값
#   REPO(owner/repo) REPO_NAME RUN_ID ENV_NAME TAG(없으면 빈 값) ACTOR FINISHED_AT(끝난 시각 epoch, post_finish 만) SLACK_TOKEN DRY_RUN log()
#   config.sh 의 SLACK_CHANNEL WORKFLOW_FILE ENVIRONMENTS RELEASE_ENV TAG_WARN_ENVS TAG_SUFFIX_PATTERN ISSUE_BROWSE_URL GITHUB_EMOJI RUNNING_EMOJI
#   DD_RUM_SERVICES DD_RUM_ENV DD_SITE CELEBRATE_ENV CELEBRATE_EMOJI

COLOR_RUNNING="#ECB22E"
COLOR_SUCCESS="#2EB67D"
COLOR_FAILURE="#E01E5A"
COLOR_CANCELLED="#9E9E9E"

repo_url() { printf 'https://github.com/%s' "$REPO"; }
run_url() { printf '%s/actions/runs/%s' "$(repo_url)" "$RUN_ID"; }
# 배포 버튼은 배포 워크플로 실행 화면 링크. 누른 사람이 그대로 배포자가 되어 워크플로의 권한 판정이 그대로 동작
deploy_url() { printf '%s/actions/workflows/%s' "$(repo_url)" "$WORKFLOW_FILE"; }

in_list() { # <값> <목록...>
  local v="$1" x
  shift
  for x in "$@"; do [ "$x" = "$v" ] && return 0; done
  return 1
}

# ENVIRONMENTS 에서 이 환경 다음 환경. 마지막이거나 목록에 없으면 빈 값
next_env() { # <환경>
  local i
  for (( i = 0; i < ${#ENVIRONMENTS[@]} - 1; i++ )); do
    if [ "${ENVIRONMENTS[$i]}" = "$1" ]; then printf '%s' "${ENVIRONMENTS[$((i + 1))]}"; return 0; fi
  done
}

# Slack mrkdwn 제어 문자(&, <, >) 이스케이프
mesc() {
  jq -rn --arg s "$1" '$s | gsub("&"; "&amp;") | gsub("<"; "&lt;") | gsub(">"; "&gt;")'
}

# 조회 전용 gh api. 실패하면 오류 본문을 버리고 빈 값으로 실패해 메시지에 섞이지 않게 함
ghq() {
  local out
  out=$(gh api "$@" 2>/dev/null) || return 1
  printf '%s' "$out"
}

# GitHub 프로필 이름. 비었거나 조회 실패면 로그인
user_name() {
  local name
  name=$(ghq "users/$1" --jq '.name // ""' || true)
  printf '%s' "${name:-$1}"
}

# 직전 태그. Release 환경은 직전 성공 배포 = 가장 최근 Release(Release 는 그 환경 성공 때만 만듦)
# Release 가 없거나 다른 환경이면 같은 환경 태그 중 이번 태그 바로 앞. 실패한 배포의 태그일 수 있음
prev_tag() {
  local prev=""
  [ -n "$TAG" ] || return 0
  if [ -n "$RELEASE_ENV" ] && [ "$ENV_NAME" = "$RELEASE_ENV" ]; then
    prev=$(
      {
        ghq "repos/$REPO/releases?per_page=30" \
          --jq ".[] | select(.draft | not) | .tag_name | select(startswith(\"$RELEASE_ENV-\"))" || true
        echo
        echo "$TAG"
      } | grep -E "^${RELEASE_ENV}-${TAG_SUFFIX_PATTERN}\$" | sort -V -u \
        | awk -v cur="$TAG" '$0 == cur { exit } { last = $0 } END { print last }'
    )
  fi
  if [ -z "$prev" ]; then
    prev=$(
      {
        ghq "repos/$REPO/git/matching-refs/tags/${ENV_NAME}-" --paginate \
          --jq '.[].ref | sub("^refs/tags/"; "")' || true
        echo
        echo "$TAG"
      } | grep -E "^${ENV_NAME}-${TAG_SUFFIX_PATTERN}\$" | sort -V -u \
        | awk -v cur="$TAG" '$0 == cur { exit } { last = $0 } END { print last }'
    )
  fi
  printf '%s' "$prev"
}

# "직전 <태그> 대비 PR N건 (기능 a, 수정 b)". squash 커밋 첫 줄의 (#번호)로 셈. 직전 태그가 없으면 빈 값
change_line() { # <직전 태그>
  local prev="$1" stats total feat fix detail=""
  [ -n "$prev" ] && [ -n "$TAG" ] || return 0
  stats=$(ghq "repos/$REPO/compare/$prev...$TAG" --jq '
    [.commits[].commit.message | split("\n")[0] | select(test("\\(#[0-9]+\\)$"))] as $s
    | [($s | length),
       ($s | map(select(test("^feat"))) | length),
       ($s | map(select(test("^(fix|hotfix)"))) | length)]
    | @tsv' || true)
  if ! printf '%s' "$stats" | grep -Eq $'^[0-9]+\t[0-9]+\t[0-9]+$'; then
    printf '직전 %s 대비' "$prev"
    return 0
  fi
  IFS=$'\t' read -r total feat fix <<< "$stats"
  if [ "$feat" -gt 0 ] || [ "$fix" -gt 0 ]; then detail=" (기능 $feat, 수정 $fix)"; fi
  printf '직전 %s 대비 PR %s건%s' "$prev" "$total" "$detail"
}

button() { # <문구> <주소> [primary]
  jq -nc --arg t "$1" --arg u "$2" --arg s "${3:-}" \
    '{type: "button", text: {type: "plain_text", text: $t, emoji: true}, url: $u}
     + (if $s != "" then {style: $s} else {} end)'
}

field() { # <제목> <값(이스케이프 전)>
  jq -nc --arg k "$1" --arg v "$(mesc "$2")" '{type: "mrkdwn", text: ("*" + $k + "*\n" + $v)}'
}

# DD_RUM_SERVICES 에서 이 저장소의 RUM service. 없으면 빈 값
rum_service() {
  local e
  for e in ${DD_RUM_SERVICES[@]+"${DD_RUM_SERVICES[@]}"}; do
    if [ "${e%%=*}" = "$REPO" ]; then printf '%s' "${e#*=}"; return 0; fi
  done
}

# 이 버전의 Datadog RUM 탐색기 주소. 배포가 끝난 뒤 24시간, service 와 version(배포 태그)으로 거름
# 지표를 폴러가 집계해 올리지 않는 이유: 배포 직후는 새 버전 세션이 거의 없고, 다음 날 오전 집계도 표본이 작아
# 직전 버전과 차이를 가르기 어려웠음. 새 에러는 Datadog Error Tracking 모니터가 실시간으로 알리는 편이 빠름
# 링크라 Datadog 키가 필요 없음. RUM service 가 없거나 DD_RUM_ENV 가 아니면 빈 값
datadog_url() {
  local svc from_ms web
  svc=$(rum_service)
  [ -n "$svc" ] && [ -n "$TAG" ] && [ -n "${FINISHED_AT:-}" ] && [ "$ENV_NAME" = "$DD_RUM_ENV" ] || return 0
  # datadoghq.com 처럼 점이 하나면 app. 을 붙이고, us3.datadoghq.com 같은 리전 주소는 그대로
  case "$DD_SITE" in
    *.*.*) web="https://$DD_SITE" ;;
    *) web="https://app.$DD_SITE" ;;
  esac
  from_ms=$(( FINISHED_AT * 1000 ))
  jq -rn --arg web "$web" --arg q "service:$svc version:$TAG" --arg f "$from_ms" --arg t "$(( from_ms + 86400000 ))" \
    '$web + "/rum/sessions?query=" + ($q | @uri) + "&from_ts=" + $f + "&to_ts=" + $t + "&live=false"'
}

# 배포 페이지 링크 버튼. 실행이 아니라 이동이므로 primary 없이 아웃라인으로 두고 GitHub 아이콘을 붙임
deploy_button() { # <문구>
  button "${GITHUB_EMOJI:+$GITHUB_EMOJI }$1" "$(deploy_url)"
}

# Slack Web API 호출. 토큰은 curl 인자(argv)에 남기지 않도록 설정(stdin)으로 넘김
# HTTP 200 에 ok:false 가 오므로 .ok 로 판정. 응답 JSON 을 출력. 드라이런이면 payload 만 남기고 가짜 ts 를 돌려줌
slack() { # <메서드> <payload 파일>
  local res
  if [ "${DRY_RUN:-0}" = "1" ]; then
    log "[dry-run] Slack $1: $(jq -c . "$2")"
    printf '{"ok":true,"ts":"dry-%s"}' "$(date +%s)"
    return 0
  fi
  res=$(printf 'header = "Authorization: Bearer %s"\n' "$SLACK_TOKEN" \
    | curl -sS -m 30 -K - -X POST "https://slack.com/api/$1" \
        -H 'Content-Type: application/json; charset=utf-8' --data-binary "@$2")
  if [ "$(jq -r '.ok' <<< "$res" 2>/dev/null)" != true ]; then
    log "Slack $1 실패: $(jq -r '.error // "unknown"' <<< "$res" 2>/dev/null || echo "$res")"
    return 1
  fi
  printf '%s' "$res"
}

# 본문 메시지 payload (chat.postMessage 용). 결과도 고치지 않고 새로 게시하므로 ts 를 받지 않음
message_payload() { # <color> <제목> <요약 mrkdwn> <fields JSON> <context> <경고 mrkdwn> <buttons JSON>
  jq -n --arg channel "$SLACK_CHANNEL" --arg color "$1" --arg title "$2" --arg summary "$3" \
    --argjson fields "$4" --arg context "$5" --arg warn "$6" --argjson buttons "$7" '
    def esc: gsub("&"; "&amp;") | gsub("<"; "&lt;") | gsub(">"; "&gt;");
    {
      channel: $channel,
      attachments: [{
        color: $color,
        fallback: $title,
        blocks: (
          [{type: "section", text: {type: "mrkdwn", text: ("*" + ($title | esc) + "*")}}]
          + (if $summary != "" then [{type: "section", text: {type: "mrkdwn", text: $summary}}] else [] end)
          + [{type: "section", fields: $fields}]
          + (if $context != "" then [{type: "context", elements: [{type: "mrkdwn", text: ($context | esc)}]}] else [] end)
          + (if $warn != "" then [{type: "section", text: {type: "mrkdwn", text: $warn}}] else [] end)
          + (if ($buttons | length) > 0 then [{type: "actions", elements: $buttons}] else [] end)
        )
      }]
    }'
}

# "배포중" 메시지 게시. 게시한 ts 를 출력
post_start() { # <시작 시각 HH:MM>
  local actor prev line fields buttons payload res
  actor=$(user_name "$ACTOR")
  prev=$(prev_tag)
  line=$(change_line "$prev")
  fields=$(jq -sc . <(field 배포자 "$actor") <(field 태그 "${TAG:-배포 후 생성}"))
  buttons=$(
    {
      button "실행 로그" "$(run_url)"
      if [ -n "$prev" ]; then button "변경 비교" "$(repo_url)/compare/$prev...$TAG"; fi
    } | jq -sc .
  )
  payload=$(mktemp)
  message_payload "$COLOR_RUNNING" "${RUNNING_EMOJI:-🟡} [$REPO_NAME] $ENV_NAME 배포중" "" "$fields" \
    "${line:+$line · }시작 $1" "" "$buttons" > "$payload"
  res=$(slack chat.postMessage "$payload") || { rm -f "$payload"; return 1; }
  rm -f "$payload"
  jq -r '.ts' <<< "$res"
}

# TAG_WARN_ENVS 환경의 실패, 취소 안내. 다음 환경 배포가 이 환경 태그로 사전 확인을 하면,
# 태그가 남은 채로 같은 커밋의 다음 환경 배포가 확인을 통과함
# 태그가 없으면(배포 성공 뒤에만 태그를 만드는 워크플로, 태그 생성 전 실패) 내지 않음
tag_warning() {
  local next
  [ -n "$TAG" ] && [ "${#TAG_WARN_ENVS[@]}" -gt 0 ] && in_list "$ENV_NAME" "${TAG_WARN_ENVS[@]}" || return 0
  next=$(next_env "$ENV_NAME")
  printf '%s\n```git push origin :refs/tags/%s```' \
    ":warning: 이 $ENV_NAME 태그가 남아 있으면 같은 커밋의 ${next:-다음} 배포가 $ENV_NAME 확인을 통과해요. 다시 배포하기 전에 지워 주세요." "$TAG"
}

# 결과 메시지를 새로 게시. 게시한 ts 를 출력. "배포중" 메시지는 호출한 쪽이 delete_message 로 지움
# chat.update 로 고치면 Slack 이 알림도 안 읽음 표시도 띄우지 않아 배포가 끝난 것을 모름
# 새로 올리고 앞 메시지를 지우면 배포 한 건당 메시지 하나는 그대로이고, 메시지는 완료 시각 위치로 내려옴
post_finish() { # <결과 success|failure|cancelled> <소요 분> <실패 단계> <Release 주소>
  local result="$1" minutes="$2" step="$3" release_url="$4"
  local actor prev line title summary="" warn="" color fields buttons payload res next dd_url
  actor=$(user_name "$ACTOR")
  prev=$(prev_tag)
  line=$(change_line "$prev")
  case "$result" in
    success)
      color="$COLOR_SUCCESS"
      title="$(success_icon) [$REPO_NAME] $ENV_NAME 배포 완료${minutes:+ (${minutes}분)}"
      fields=$(jq -sc . <(field 배포자 "$actor") <(field 태그 "${TAG:--}"))
      dd_url=$(datadog_url)
      buttons=$(
        {
          if [ -n "$release_url" ]; then button "릴리즈 노트" "$release_url" primary; fi
          if [ -n "$dd_url" ]; then button "Datadog RUM" "$dd_url"; fi
          button "실행 로그" "$(run_url)"
          if [ -n "$prev" ]; then button "변경 비교" "$(repo_url)/compare/$prev...$TAG"; fi
          next=$(next_env "$ENV_NAME")
          if [ -n "$next" ]; then deploy_button "$next 배포하러 가기"; fi
        } | jq -sc .
      )
      ;;
    cancelled)
      color="$COLOR_CANCELLED"
      title="⚪ [$REPO_NAME] $ENV_NAME 배포 취소"
      summary="$(mesc "$actor")님의 배포가 취소됐어요.${minutes:+ (${minutes}분)}"
      warn=$(tag_warning)
      fields=$(jq -sc . <(field 태그 "${TAG:--}"))
      buttons=$({ button "실행 로그" "$(run_url)"; deploy_button "다시 배포하러 가기"; } | jq -sc .)
      line=""
      ;;
    *)
      color="$COLOR_FAILURE"
      title="🔴 [$REPO_NAME] $ENV_NAME 배포 실패"
      if [ -n "$step" ]; then
        summary="$(mesc "$actor")님의 배포가 *$(mesc "$step")* 단계에서 실패했어요.${minutes:+ (${minutes}분)}"
      else
        summary="$(mesc "$actor")님의 배포가 실패했어요.${minutes:+ (${minutes}분)}"
      fi
      warn=$(tag_warning)
      fields=$(jq -sc . <(field 태그 "${TAG:--}"))
      buttons=$({ button "실패 로그" "$(run_url)"; deploy_button "다시 배포하러 가기"; } | jq -sc .)
      line=""
      ;;
  esac
  payload=$(mktemp)
  message_payload "$color" "$title" "$summary" "$fields" "$line" "$warn" "$buttons" > "$payload"
  res=$(slack chat.postMessage "$payload") || { rm -f "$payload"; return 1; }
  rm -f "$payload"
  jq -r '.ts' <<< "$res"
}

# 성공 제목 아이콘. CELEBRATE_ENV(기본 prd)만 CELEBRATE_EMOJI(기본 tada, 한국어 Slack 에서 :짠:)로 축하하고 나머지는 🟢
# qa 는 하루에도 여러 번 돌아 모든 성공에 붙이면 축하가 흔해짐
success_icon() {
  if [ -n "$CELEBRATE_ENV" ] && [ -n "$CELEBRATE_EMOJI" ] && [ "$ENV_NAME" = "$CELEBRATE_ENV" ]; then
    printf ':%s:' "$CELEBRATE_EMOJI"
  else
    printf '🟢'
  fi
}

# CELEBRATE_ENV 성공 메시지에 봇이 CELEBRATE_EMOJI 리액션을 먼저 달아 둠. 팀원이 한 번 눌러 축하에 참여하기 쉽게 함
# 스코프 reactions:write 가 필요함. 이미 단 리액션(already_reacted)도 성공으로 봄
add_celebrate_reaction() { # <ts>
  local payload res
  [ -n "$CELEBRATE_ENV" ] && [ -n "$CELEBRATE_EMOJI" ] && [ "$ENV_NAME" = "$CELEBRATE_ENV" ] || return 0
  payload=$(mktemp)
  jq -n --arg channel "$SLACK_CHANNEL" --arg ts "$1" --arg name "$CELEBRATE_EMOJI" \
    '{channel: $channel, timestamp: $ts, name: $name}' > "$payload"
  if [ "${DRY_RUN:-0}" = "1" ]; then
    log "[dry-run] Slack reactions.add: $(jq -c . "$payload")"; rm -f "$payload"; return 0
  fi
  res=$(printf 'header = "Authorization: Bearer %s"\n' "$SLACK_TOKEN" \
    | curl -sS -m 30 -K - -X POST "https://slack.com/api/reactions.add" \
        -H 'Content-Type: application/json; charset=utf-8' --data-binary "@$payload")
  rm -f "$payload"
  case "$(jq -r 'if .ok then "ok" else .error end' <<< "$res" 2>/dev/null)" in
    ok|already_reacted) return 0 ;;
    *) log "Slack reactions.add 실패: $(jq -r '.error // "unknown"' <<< "$res" 2>/dev/null || echo "$res")"; return 1 ;;
  esac
}

# 봇이 올린 메시지 삭제. 자기 메시지는 chat:write 만으로 지울 수 있음
delete_message() { # <ts>
  local payload rc=0
  payload=$(mktemp)
  jq -n --arg channel "$SLACK_CHANNEL" --arg ts "$1" '{channel: $channel, ts: $ts}' > "$payload"
  slack chat.delete "$payload" > /dev/null || rc=1
  rm -f "$payload"
  return $rc
}

# Release 환경 성공 시 직전 성공 태그부터 GitHub Release 생성. 이미 있으면 그대로 씀. 주소를 출력
create_release() {
  local prev url args
  if url=$(gh release view "$TAG" -R "$REPO" --json url --jq '.url' 2>/dev/null); then
    printf '%s' "$url"; return 0
  fi
  prev=$(prev_tag)
  if [ "${DRY_RUN:-0}" = "1" ]; then
    log "[dry-run] Release 생성: $REPO $TAG (직전 ${prev:-없음})"
    printf '%s/releases/tag/%s' "$(repo_url)" "$TAG"; return 0
  fi
  args=(release create "$TAG" -R "$REPO" --title "$TAG" --verify-tag --generate-notes)
  if [ -n "$prev" ]; then args+=(--notes-start-tag "$prev"); fi
  gh "${args[@]}"
}

# Release 환경 완료 메시지 스레드에 GitHub Release 를 줄인 요약. 이슈 키 링크는 ISSUE_BROWSE_URL 이 있을 때만
post_release_thread() { # <부모 ts> <Release 주소>
  local body users u names="" payload
  if [ "${DRY_RUN:-0}" = "1" ] && ! gh release view "$TAG" -R "$REPO" >/dev/null 2>&1; then
    body=""
  else
    body=$(gh api "repos/$REPO/releases/tags/$TAG" --jq '.body // ""') || return 1
  fi
  users=$(printf '%s\n' "$body" | sed -nE 's/^\* .* by @([A-Za-z0-9-]+(\[bot\])?) in https:.*$/\1/p' | sort -u)
  for u in $users; do names+="${names:+, }$(user_name "$u")"; done
  payload=$(mktemp)
  jq -n --arg channel "$SLACK_CHANNEL" --arg ts "$1" --arg tag "$TAG" --arg body "$body" --arg url "$2" \
    --arg issue "${ISSUE_BROWSE_URL:-}" --arg contributors "$names" '
    def esc: gsub("&"; "&amp;") | gsub("<"; "&lt;") | gsub(">"; "&gt;");
    def cut: if length > 70 then .[0:70] + "…" else . end;
    def section($head; $list):
      if ($list | length) == 0 then []
      else [{type: "section", text: {type: "mrkdwn", text: (
        $head + "\n" + ($list[0:8] | join("\n"))
        + (if ($list | length) > 8 then "\n• 그 밖에 \(($list | length) - 8)건 (전체 목록은 GitHub Release)" else "" end)
      )}}]
      end;
    [ $body | split("\n")[]
      | capture("^\\* (?<title>.+) by @(?<user>\\S+) in (?<url>https://\\S+/pull/(?<num>[0-9]+))$")? ] as $prs
    | [ $prs[]
        | . + ((.title | capture("^(?<type>[a-z]+)(\\((?<scope>[^)]*)\\))?!?: *(?<msg>.+)$")?)
               // {type: "", scope: "", msg: .title})
        | . + {key: ([((.scope // "") + " " + .title) | match("[A-Z][A-Z0-9]+-[0-9]+").string][0])}
        | . + {line: ("• " + (.msg | cut | esc) + " <" + .url + "|#" + .num + ">"
                      + (if .key and $issue != "" then " <" + $issue + "/" + .key + "|" + .key + ">" else "" end))} ] as $items
    | {
        channel: $channel,
        thread_ts: $ts,
        text: ($tag + " 릴리즈 노트"),
        unfurl_links: false,
        blocks: (
          [{type: "section", text: {type: "mrkdwn", text: (":memo: *" + $tag + " 릴리즈 노트*"
            + (if ($items | length) == 0 then "\n변경된 PR이 없어요." else "" end))}}]
          + section(":sparkles: *기능*"; [$items[] | select(.type == "feat") | .line])
          + section(":bug: *수정*"; [$items[] | select(.type == "fix" or .type == "hotfix") | .line])
          + section(":wrench: *기타*"; [$items[] | select(.type != "feat" and .type != "fix" and .type != "hotfix") | .line])
          + (if $contributors != "" then [{type: "context", elements: [{type: "mrkdwn", text: ("기여: " + ($contributors | esc))}]}] else [] end)
          + [{type: "actions", elements: [{type: "button", text: {type: "plain_text", text: "GitHub Release 열기"}, url: $url}]}]
        )
      }' > "$payload"
  slack chat.postMessage "$payload" > /dev/null || { rm -f "$payload"; return 1; }
  rm -f "$payload"
}
