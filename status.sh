# shellcheck shell=bash
# 환경별 배포 현황. poll.sh 가 source 함
# 1) 첫 환경이 아닌(stg, prd) 배포중 메시지에 다른 앱의 같은 환경 현황을 붙임. 함께 올려야 할 앱을 배포 직전에 보게 함
# 2) 채널에 현황판 메시지 하나를 두고, 배포가 시작되거나 끝나면 그 메시지를 chat.update 로 다시 그림
#    결과 메시지와 달리 고쳐서 쓰는 이유: 현황판은 채널에 고정해 두고 보는 메시지라 알림과 안 읽음 표시가 필요 없음
#    고정은 사람이 채널에서 한 번 함. 봇이 고정하려면 pins:write 스코프가 더 필요해 넣지 않음
#
# 현황은 태그로 판정함. 맥이 꺼진 동안 끝난 배포도 다음 폴링에 반영되게 하려는 것
#   태그만으로는 배포중이거나 실패, 취소로 남은 태그를 가를 수 없어 이 폴러가 본 실행의 기록(running, failed)을 함께 봄
#   배포자와 시각은 태그에 없어 이 폴러가 알린 배포만 기록(board.json)에서 붙임
#
# 호출 전에 정해 두는 값
#   REPO REPO_NAME ENV_NAME TAG RUN_ID STATE_ROOT DRY_RUN log() ghq() slack() mesc() button()
#   config.sh 의 REPOS ENVIRONMENTS TAG_SUFFIX_PATTERN SLACK_CHANNEL WORKFLOW_FILE GITHUB_EMOJI RUNNING_EMOJI STATUS_BOARD STATUS_BOARD_TITLE

COLOR_BOARD="#1264A3"
# 배포중 표시를 믿는 시간(초). 결과를 끝내 처리하지 못한 실행이 현황판에 배포중으로 영영 남지 않게 함
BOARD_RUNNING_TTL=21600

board_file() { printf '%s/board.json' "$STATE_ROOT"; }

# 환경의 가장 최근 태그. 태그가 없으면 빈 값, 조회 실패면 1
latest_env_tag() { # <owner/repo> <환경>
  local refs
  refs=$(ghq "repos/$1/git/matching-refs/tags/$2-" --paginate --jq '.[].ref | sub("^refs/tags/"; "")') || return 1
  printf '%s\n' "$refs" | grep -E "^$2-${TAG_SUFFIX_PATTERN}\$" | sort -V | tail -1 || true
}

# base 태그에 없고 head 태그에만 있는 커밋 수. 조회 실패면 빈 값
ahead_count() { # <owner/repo> <base 태그> <head 태그>
  ghq "repos/$1/compare/$2...$3" --jq '.ahead_by' || true
}

# ENVIRONMENTS 에서 이 환경 앞 환경. 첫 환경이거나 목록에 없으면 빈 값
prev_env() { # <환경>
  local i
  for (( i = 1; i < ${#ENVIRONMENTS[@]}; i++ )); do
    if [ "${ENVIRONMENTS[$i]}" = "$1" ]; then printf '%s' "${ENVIRONMENTS[$((i - 1))]}"; return 0; fi
  done
}

# 서울 기준 "오늘", "어제", "N일 전". 시각 표시를 켜면 오늘만 "오늘 10:44"
rel_day() { # <epoch> [time]
  local day today diff
  day=$(TZ=Asia/Seoul date -r "$1" +%Y%m%d)
  today=$(TZ=Asia/Seoul date +%Y%m%d)
  diff=$(( ( $(TZ=Asia/Seoul date -j -f %Y%m%d%H%M "${today}1200" +%s) - $(TZ=Asia/Seoul date -j -f %Y%m%d%H%M "${day}1200" +%s) + 43200 ) / 86400 ))
  case "$diff" in
    0) if [ "${2:-}" = time ]; then printf '오늘 %s' "$(TZ=Asia/Seoul date -r "$1" +%H:%M)"; else printf '오늘'; fi ;;
    1) printf '어제' ;;
    *) printf '%s일 전' "$diff" ;;
  esac
}

# 현황판 기록에서 이 저장소, 환경의 항목(JSON). 없으면 {}
board_record() { # <owner/repo> <환경>
  jq -c --arg r "$1" --arg e "$2" '.apps[$r][$e] // {}' "$(board_file)" 2>/dev/null || echo '{}'
}

# 현황판 기록을 바꾸고 다시 그릴 표시(dirty)를 남김. 그리기는 폴링 끝의 board_sync 가 한 번만 함
board_edit() { # <jq 식> [jq 인자...]
  local f tmp
  f=$(board_file)
  tmp=$(mktemp)
  if { [ -f "$f" ] && cat "$f" || echo '{}'; } | jq "${@:2}" "($1) | .dirty = true" > "$tmp"; then
    mv "$tmp" "$f"
  else
    rm -f "$tmp"
    log "현황판 기록($f) 갱신 실패. 다음 폴링의 board_sync 가 기록을 확인함"
  fi
}

# 현황판을 다시 그리라는 표시만 남김. 알림 없이 건너뛴 실행(늦게 본 실행 등)도 태그가 바뀌었을 수 있음
board_touch() {
  [ "$STATUS_BOARD" = 1 ] || return 0
  board_edit '.'
}

# 배포 시작을 기록
board_start() { # <배포자 이름>
  [ "$STATUS_BOARD" = 1 ] || return 0
  board_edit '.apps[$r][$e].running = {tag: $t, actor: $a, run: $run, since: ($now | tonumber)}' \
    --arg r "$REPO" --arg e "$ENV_NAME" --arg t "$TAG" --arg a "$1" --arg run "$RUN_ID" --arg now "$(date +%s)"
}

# 배포 결과를 기록. 성공이면 그 태그의 배포자와 시각을 남기고, 어떤 결과든 이 실행의 배포중 표시는 지움
# 실패, 취소는 태그가 남을 수 있어(배포 잡 전에 태그를 만드는 워크플로) 그 태그를 failed 로 남겨 최신 배포로 보이지 않게 함
board_finish() { # <결과> <배포자 이름>
  [ "$STATUS_BOARD" = 1 ] || return 0
  board_edit '
    .apps[$r][$e] = ((.apps[$r][$e] // {})
      | if $res == "success" and $t != "" then .tag = $t | .actor = $a | .at = ($at | tonumber) | del(.failed)
        elif $res == "success" and .failed.run == $run then del(.failed)
        elif $res != "success" and $t != "" then .failed = {tag: $t, result: $res, run: $run}
        else . end
      | if .running.run == $run then del(.running) else . end)' \
    --arg r "$REPO" --arg e "$ENV_NAME" --arg t "$TAG" --arg a "$2" --arg run "$RUN_ID" \
    --arg res "$1" --arg at "${FINISHED_AT:-$(date +%s)}"
}

# 기록상 이 태그의 상태. running(배포중), failure|cancelled(남은 태그), 그 밖은 빈 값
# 태그만으로는 진행 중이거나 실패한 배포의 태그를 가를 수 없어 이 폴러가 본 실행의 기록으로 가름
tag_state() { # <기록 JSON> <태그>
  jq -r --arg t "$2" --argjson ttl "$BOARD_RUNNING_TTL" --argjson now "$(date +%s)" '
    if .running and ($now - (.running.since // 0)) < $ttl then "running"
    elif $t != "" and .failed.tag == $t then .failed.result
    else "" end' <<< "$1"
}

# 배포중 메시지에 붙일 다른 앱 현황. {"text": mrkdwn, "buttons": [...]} 를 출력. 붙일 것이 없으면 빈 값
# 다른 앱의 같은 환경 최신 태그와, 앞 환경 최신 태그에만 있는 커밋 수를 보여 줌. 뒤처진 앱은 배포 버튼을 붙임
other_apps_status() {
  local prev r name tag base ahead rec when state lines="" buttons='[]'
  prev=$(prev_env "$ENV_NAME")
  [ -n "$prev" ] && [ "${#REPOS[@]}" -gt 1 ] || return 0
  for r in "${REPOS[@]}"; do
    [ "$r" = "$REPO" ] && continue
    name="${r#*/}"
    if ! tag=$(latest_env_tag "$r" "$ENV_NAME"); then
      lines+=$'\n'"$(mesc "$name")  조회 실패"
      continue
    fi
    base=$(latest_env_tag "$r" "$prev") || base=""
    when=""
    rec=$(board_record "$r" "$ENV_NAME")
    if [ -n "$tag" ] && [ "$(jq -r '.tag // ""' <<< "$rec")" = "$tag" ]; then
      when=" ($(rel_day "$(jq -r '.at' <<< "$rec")" time))"
    fi
    state=""
    case "$(tag_state "$rec" "$tag")" in
      running) state="${RUNNING_EMOJI:-🟡} 배포중" ;;
      failure) state=":warning: 이 태그의 배포 실패" ;;
      cancelled) state=":warning: 이 태그의 배포 취소" ;;
    esac
    if [ -n "$state" ]; then
      :
    elif [ -z "$tag" ]; then
      state=":warning: 아직 $ENV_NAME 배포 없음"
    elif [ -n "$base" ]; then
      ahead=$(ahead_count "$r" "$tag" "$base")
      if [ "$ahead" = 0 ]; then
        state=":white_check_mark: ${prev}와 같음"
      elif [ -n "$ahead" ]; then
        state=":warning: ${prev}에만 있는 커밋 ${ahead}개"
      fi
    fi
    lines+=$'\n'"$(mesc "$name")  \`${tag:--}\`$when  $state"
    if [ "${state#:warning:}" != "$state" ]; then
      buttons=$(jq -c --argjson b "$(button "${GITHUB_EMOJI:+$GITHUB_EMOJI }$name 배포하러 가기" "https://github.com/$r/actions/workflows/$WORKFLOW_FILE")" '. + [$b]' <<< "$buttons")
    fi
  done
  [ -n "$lines" ] || return 0
  jq -nc --arg t "*다른 앱 $ENV_NAME 현황*$lines" --argjson b "$buttons" '{text: $t, buttons: $b}'
}

# "오후 2:14"
board_clock() {
  local h m
  h=$(TZ=Asia/Seoul date +%H); m=$(TZ=Asia/Seoul date +%M)
  h=$((10#$h))
  if [ "$h" -lt 12 ]; then printf '오전 %s:%s' "$(( h == 0 ? 12 : h ))" "$m"; else printf '오후 %s:%s' "$(( h == 12 ? 12 : h - 12 ))" "$m"; fi
}

# 현황판 칸 하나의 mrkdwn
board_cell() { # <환경> <최신 태그> <기록 JSON> <다음 환경 대비 앞선 커밋 수> <다음 환경>
  local env="$1" tag="$2" rec="$3" ahead="$4" next="$5" rtag ractor text state ok
  state=$(tag_state "$rec" "$tag")
  if [ "$state" = running ]; then
    rtag=$(jq -r '.running.tag // ""' <<< "$rec")
    ractor=$(jq -r '.running.actor // ""' <<< "$rec")
    text="${RUNNING_EMOJI:-🟡} $(mesc "${rtag:+$rtag }배포중")"
    [ -n "$ractor" ] && text+=$'\n'"$(mesc "$ractor")"
  elif [ "$state" = failure ] || [ "$state" = cancelled ]; then
    text=":red_circle: $(mesc "$tag") 배포 $([ "$state" = failure ] && echo 실패 || echo 취소)"
    ok=$(jq -r '.tag // ""' <<< "$rec")
    [ -n "$ok" ] && text+=$'\n'"마지막 성공 $(mesc "$ok")"
  else
    text="$(mesc "${tag:--}")"
    if [ -n "$tag" ] && [ "${ahead:-0}" != 0 ] && [ -n "$ahead" ]; then
      text=":warning: $text"$'\n'"${next}보다 ${ahead}커밋 앞"
    elif [ -n "$tag" ] && [ "$(jq -r '.tag // ""' <<< "$rec")" = "$tag" ]; then
      text+=$'\n'"$(mesc "$(jq -r '.actor // ""' <<< "$rec")"), $(rel_day "$(jq -r '.at' <<< "$rec")")"
    fi
  fi
  jq -nc --arg t "*$env*"$'\n'"$text" '{type: "mrkdwn", text: $t}'
}

# 현황판을 다시 그림. 기록에 dirty 가 있을 때만 돎. 조회나 게시가 실패하면 dirty 를 남겨 다음 폴링에 다시 그림
# 확인 대상 환경은 마지막 앞 환경(stg). 마지막 환경(prd)에 아직 없는 커밋이 있으면 경고
board_sync() {
  [ "$STATUS_BOARD" = 1 ] || return 0
  local f r e i n tag rec ahead next nbase nrec fields sections='[]' payload res ts check="" last=""
  f=$(board_file)
  if [ ! -f "$f" ] || ! jq -e 'type == "object"' "$f" > /dev/null 2>&1; then
    # 기록이 깨지면 dirty 판정도 못 해 현황판이 조용히 멈춤. 메시지 ts 를 잃으므로 새로 올리고 다시 고정해야 함
    [ -f "$f" ] && log "현황판 기록($f)이 깨져 새로 만듦. 새 현황판이 올라가면 채널에 다시 고정해 주세요"
    echo '{"dirty": true}' > "$f"
  fi
  # 결과를 끝내 처리하지 못한 실행의 배포중 표시는 BOARD_RUNNING_TTL 이 지나면 지우고 다시 그림
  if jq -e --argjson now "$(date +%s)" --argjson ttl "$BOARD_RUNNING_TTL" \
       'any(.apps[]?[]?; .running and ($now - (.running.since // 0)) >= $ttl)' "$f" > /dev/null 2>&1; then
    board_edit '.apps |= map_values(map_values(if .running and ($now - (.running.since // 0)) >= $ttl then del(.running) else . end))' \
      --argjson now "$(date +%s)" --argjson ttl "$BOARD_RUNNING_TTL"
  fi
  [ "$(jq -r '.dirty // false' "$f")" = true ] || return 0
  n=${#ENVIRONMENTS[@]}
  if [ "$n" -ge 2 ]; then check="${ENVIRONMENTS[$((n - 2))]}"; last="${ENVIRONMENTS[$((n - 1))]}"; fi

  for r in "${REPOS[@]}"; do
    fields='[]'
    local tags=()
    for (( i = 0; i < n; i++ )); do
      if ! tag=$(latest_env_tag "$r" "${ENVIRONMENTS[$i]}"); then
        log "$r 태그 조회 실패. 현황판은 다음 폴링에 다시 그림"
        return 0
      fi
      tags+=("$tag")
    done
    for (( i = 0; i < n; i++ )); do
      e="${ENVIRONMENTS[$i]}"
      tag="${tags[$i]}"
      ahead=""; next=""
      if [ "$e" = "$check" ] && [ -n "$tag" ] && [ -n "${tags[$((n - 1))]}" ]; then
        next="$last"
        # 마지막 환경의 최신 태그가 실패, 취소로 남은 태그면 비교 기준을 마지막 성공 태그로 바꿈
        # 그대로 쓰면 배포되지 않은 커밋이 이미 올라간 것으로 보여 경고가 사라짐
        nbase="${tags[$((n - 1))]}"
        nrec=$(board_record "$r" "$last")
        case "$(tag_state "$nrec" "$nbase")" in
          failure|cancelled) nbase=$(jq -r '.tag // ""' <<< "$nrec") ;;
        esac
        if [ -n "$nbase" ]; then ahead=$(ahead_count "$r" "$nbase" "$tag"); fi
      fi
      rec=$(board_record "$r" "$e")
      fields=$(jq -c --argjson c "$(board_cell "$e" "$tag" "$rec" "$ahead" "$next")" '. + [$c]' <<< "$fields")
    done
    sections=$(jq -c --arg name "${r#*/}" --argjson fields "$fields" \
      '. + [{type: "section", text: {type: "mrkdwn", text: ("*" + $name + "*")}, fields: $fields}]' <<< "$sections")
  done

  ts=$(jq -r '.ts // ""' "$f")
  payload=$(mktemp)
  res=$(mktemp)
  jq -n --arg channel "$SLACK_CHANNEL" --arg ts "$ts" --arg color "$COLOR_BOARD" \
    --arg title "$STATUS_BOARD_TITLE" --arg clock "$(board_clock)" --argjson sections "$sections" '
    {
      channel: $channel,
      text: $title,
      attachments: [{
        color: $color,
        fallback: $title,
        blocks: ([{type: "section", text: {type: "mrkdwn", text: (":pushpin: *" + $title + "*  마지막 갱신 " + $clock)}}] + $sections)
      }]
    } + (if $ts != "" then {ts: $ts} else {} end)' > "$payload"

  # 서브셸 없이 불러 SLACK_ERROR 를 받음. 현황판 메시지가 지워졌으면 새로 올림
  if [ -n "$ts" ] && ! slack chat.update "$payload" > "$res"; then
    if [ "${SLACK_ERROR:-}" != message_not_found ]; then
      rm -f "$payload" "$res"
      return 0
    fi
    log "현황판 메시지($ts)가 지워져 새로 올림. 채널에 다시 고정해 주세요"
    ts=""
    jq 'del(.ts)' "$payload" > "$res" && mv "$res" "$payload"
    res=$(mktemp)
  fi
  if [ -z "$ts" ]; then
    if ! slack chat.postMessage "$payload" > "$res"; then
      rm -f "$payload" "$res"
      return 0
    fi
    ts=$(jq -r '.ts' "$res")
    log "현황판 게시 (ts $ts). 채널에 고정해 주세요"
  fi
  rm -f "$payload" "$res"
  # board_edit 는 dirty 를 켜므로 쓰지 않고 직접 기록
  res=$(mktemp)
  jq --arg ts "$ts" '.ts = $ts | .dirty = false' "$f" > "$res" && mv "$res" "$f"
}
