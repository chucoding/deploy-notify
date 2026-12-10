# shellcheck shell=bash
# 환경별 배포 현황. poll.sh 가 source 함
# 1) 첫 환경이 아닌(stg, prd) 배포중 메시지에 다른 앱의 같은 환경 현황을 붙임. 함께 올려야 할 앱을 배포 직전에 보게 함
# 2) 채널에 현황판 메시지 하나를 두고, 배포가 시작되거나 끝나면 그 메시지를 chat.update 로 다시 그림
#    최근 BOARD_DAYS 일 태그를 앱마다 한 줄로 그린 PNG(board.html 을 headless Chrome 으로 찍음)와 그 위 글 몇 줄로 보여 줌
#    Chrome 렌더나 Slack 업로드가 안 되면 앱과 환경별 최신 태그 칸을 모은 글 현황판으로 그림
#    결과 메시지와 달리 고쳐서 쓰는 이유: 현황판은 채널에 고정해 두고 보는 메시지라 알림과 안 읽음 표시가 필요 없음
#    고정은 사람이 채널에서 한 번 함. 봇이 고정하려면 pins:write 스코프가 더 필요해 넣지 않음
#
# 현황은 태그로 판정함. 맥이 꺼진 동안 끝난 배포도 다음 폴링에 반영되게 하려는 것
#   태그만으로는 배포중이거나 실패, 취소로 남은 태그를 가를 수 없어 이 폴러가 본 실행의 기록(running, failed)을 함께 봄
#   배포자와 시각은 태그에 없어 이 폴러가 알린 배포만 기록(board.json)에서 붙임
#
# 호출 전에 정해 두는 값
#   REPO REPO_NAME ENV_NAME TAG RUN_ID ROOT STATE_ROOT DRY_RUN SLACK_TOKEN log() ghq() slack() mesc() button() run_timeout()
#   config.sh 의 REPOS ENVIRONMENTS TAG_SUFFIX_PATTERN SLACK_CHANNEL WORKFLOW_FILE GITHUB_EMOJI RUNNING_EMOJI STATUS_BOARD STATUS_BOARD_TITLE
#   STATUS_BOARD_IMAGE BOARD_DAYS BOARD_CHROME BOARD_RENDER_TIMEOUT BOARD_MAIN_BRANCH

COLOR_BOARD="#1264A3"
# 핫픽스 판정 조회를 태그마다 몇 번까지 다시 할지. 넘으면 그 태그는 main 태그로 그림
BOARD_HOTFIX_TRIES=5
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

# 저장소의 태그 전체. 한 줄에 "이름<TAB>커밋 sha". 조회 실패면 1
# 앱 저장소 태그는 lightweight 라 ref 의 sha 가 곧 커밋 sha
repo_tags() { # <owner/repo>
  ghq "repos/$1/git/matching-refs/tags" --paginate --jq '.[] | [(.ref | sub("^refs/tags/"; "")), .object.sha] | @tsv'
}

# 태그 목록에서 환경의 가장 최근 태그. 없으면 빈 값
latest_in() { # <repo_tags 출력> <환경>
  cut -f1 <<< "$1" | grep -E "^$2-${TAG_SUFFIX_PATTERN}\$" | sort -V | tail -1 || true
}

# 핫픽스 판정. 태그 커밋이 BOARD_MAIN_BRANCH 에 없으면(hotfix 브랜치에서 찍은 태그) 핫픽스
# {hf, base(분기한 커밋), base_date(그 커밋 날짜 YYYYMMDD), label(브랜치 이름)} 출력. 조회 실패면 1
# hotfix 브랜치를 main 에 머지하면 이 판정은 사라지므로 board_sync 가 결과를 기록에 남겨 다시 묻지 않음. 이미 머지된 뒤면 hotfix_merged_info 로 판정
# 브랜치 이름은 태그에 없어 그 커밋을 끝으로 둔 hotfix/* 브랜치에서 찾음(배포 워크플로가 main 과 hotfix/* 만 받음). 브랜치가 지워졌거나 더 나아갔으면 빈 값
# 결과는 기록에 남아 다시 묻지 않으므로 브랜치 조회가 실패하면 빈 이름으로 굳히지 않고 판정 전체를 실패로 돌림
hotfix_info() { # <owner/repo> <태그> <커밋 sha>
  local row ahead base at label
  row=$(ghq "repos/$1/compare/$BOARD_MAIN_BRANCH...$2" \
    --jq '[.ahead_by, .merge_base_commit.sha, .merge_base_commit.commit.committer.date] | @tsv') || return 1
  IFS=$'\t' read -r ahead base at <<< "$row"
  case "$ahead" in ''|*[!0-9]*) return 1 ;; esac
  if [ "$ahead" = 0 ]; then hotfix_merged_info "$1" "$3"; return; fi
  label=$(ghq "repos/$1/commits/$3/branches-where-head" \
    --jq '[.[].name | select(startswith("hotfix/"))][0] // ""') || return 1
  TZ=Asia/Seoul jq -nc --arg base "$base" --arg at "$at" --arg label "$label" \
    '{hf: true, base: $base, base_date: ($at | fromdateiso8601 | strflocaltime("%Y%m%d")), label: $label}'
}

# 이미 BOARD_MAIN_BRANCH 에 머지된 hotfix 브랜치의 태그 판정. 머지 전에 판정하지 못했을 때(폴러를 처음 켰거나 기록이 지워짐) 씀
# 태그 커밋을 들여온 PR 이 hotfix/* 에서 main 으로 머지한 PR 이고 그 커밋이 PR 커밋 목록에 있으면 핫픽스
# 머지 커밋, squash 커밋, 리베이스 머지로 main 에 새로 만든 커밋에 찍은 태그는 PR 커밋 목록에 없어 main 태그로 봄
# 이 조회가 실패하면 compare 실패와 같이 판정 실패로 돌려 BOARD_HOTFIX_TRIES 번까지 다시 물음
# 분기한 커밋은 PR 첫 커밋의 부모. 브랜치 안에서 main 을 병합했으면 merge base 는 그 시점으로 옮겨지므로 쓰지 않음
# {hf, base, base_date, label, merged(머지한 날 YYYYMMDD)} 또는 {hf:false} 출력. 조회 실패면 1
hotfix_merged_info() { # <owner/repo> <커밋 sha>
  local pr num label merged commits base at
  pr=$(ghq "repos/$1/commits/$2/pulls") || return 1
  IFS=$'\t' read -r num label merged < <(jq -r --arg base "$BOARD_MAIN_BRANCH" --arg sha "$2" '
    [.[] | select(.base.ref == $base and .merged_at != null and (.head.ref | startswith("hotfix/")) and .merge_commit_sha != $sha)]
    | first // empty | [.number, .head.ref, .merged_at] | @tsv' <<< "$pr")
  if [ -z "${num:-}" ]; then echo '{"hf":false}'; return 0; fi
  commits=$(ghq "repos/$1/pulls/$num/commits" --paginate --jq '.[] | [.sha, (.parents[0].sha // "")] | @tsv') || return 1
  if ! cut -f1 <<< "$commits" | grep -qx "$2"; then echo '{"hf":false}'; return 0; fi
  base=$(head -1 <<< "$commits" | cut -f2)
  [ -n "$base" ] || return 1
  at=$(ghq "repos/$1/commits/$base" --jq '.commit.committer.date') || return 1
  TZ=Asia/Seoul jq -nc --arg base "$base" --arg at "$at" --arg label "$label" --arg merged "$merged" \
    '{hf: true, base: $base, label: $label,
      base_date: ($at | fromdateiso8601 | strflocaltime("%Y%m%d")), merged: ($merged | fromdateiso8601 | strflocaltime("%Y%m%d"))}'
}

# 핫픽스 브랜치가 BOARD_MAIN_BRANCH 에 머지된 날. 머지했으면 {at: YYYYMMDD}, 아직이면 {}, 조회 실패면 1
# 머지는 PR 로 한다고 보고 PR 의 merged_at 을 씀. squash 머지면 태그 커밋이 main 에 없어 커밋으로는 PR 을 못 찾으므로 브랜치 이름으로 먼저 찾음
# 브랜치 이름을 모르면 커밋에 연결된 PR 로 찾음(머지 커밋 방식일 때만 찾힘)
hotfix_merge() { # <owner/repo> <브랜치 이름 또는 빈 값> <태그 커밋 sha>
  local prs at
  if [ -n "$2" ]; then
    prs=$(ghq "repos/$1/pulls" -X GET -f state=closed -f base="$BOARD_MAIN_BRANCH" -f head="${1%%/*}:$2") || return 1
  else
    prs=$(ghq "repos/$1/commits/$3/pulls") || return 1
  fi
  at=$(jq -r --arg base "$BOARD_MAIN_BRANCH" \
    '[.[] | select(.base.ref == $base) | .merged_at | select(. != null)] | max // ""' <<< "$prs") || return 1
  if [ -z "$at" ]; then echo '{}'; return 0; fi
  TZ=Asia/Seoul jq -nc --arg at "$at" '{at: ($at | fromdateiso8601 | strflocaltime("%Y%m%d"))}'
}

# 현황판 이미지의 앱 하나(board.html 의 BOARD.apps 항목)와 이미지 위에 붙일 글 줄(notes)
# line: main 의 태그, branches: 핫픽스 브랜치마다 태그 묶음(merged: main 에 머지한 날, 아직이면 null), prev: 지금 태그가 BOARD_DAYS 보다 오래된 환경
# 날짜는 태그 이름(<환경>-YYYYMMDD-NN)에서 읽음. 이 형식이 아닌 태그는 그리지 않음
board_app() { # <owner/repo> <태그 JSON 배열> <기록 JSON> <환경별 최신 태그 JSON> <핫픽스 기록 JSON> <오늘 YYYYMMDD> <머지 기록 JSON>
  jq -nc --arg name "${1#*/}" --argjson tags "$2" --argjson recs "$3" --argjson latest "$4" --argjson hf "$5" --argjson mg "$7" \
    --arg today "$6" --argjson days "$BOARD_DAYS" --argjson envs "$(printf '%s\n' "${ENVIRONMENTS[@]}" | jq -R . | jq -sc .)" \
    --argjson now "$(date +%s)" --argjson ttl "$BOARD_RUNNING_TTL" --arg running "${RUNNING_EMOJI:-🟡}" --arg mainb "$BOARD_MAIN_BRANCH" '
    def esc: gsub("&"; "&amp;") | gsub("<"; "&lt;") | gsub(">"; "&gt;");
    # 20261399 같은 날짜가 아닌 숫자는 null 로 두고 그리지 않음. 태그 하나 때문에 현황판 전체가 멈추지 않게 함
    def ymd: try (strptime("%Y%m%d") | mktime) catch null;
    def ago($date): ($date | ymd) as $t | if $t == null then null else ((($today | ymd) - $t) / 86400 | floor) end;
    def active: .running and ($now - (.running.since // 0)) < $ttl;
    def parse: . as $x | ($x.t | capture("^(?<e>.+)-(?<date>[0-9]{8})-(?<n>[0-9]+)$")) as $c
      | $x + {e: $c.e, date: $c.date, n: ($c.n | tonumber)};
    # 같은 날, 같은 환경은 마지막 번호 하나만
    def dedupe: group_by([.d, .e]) | map(max_by(.n // 0));
    def flag: {e, d, n, st, t};
    def short: if (.t // "") != "" then "`" + (.t | esc) + "`" else .e end;

    [$tags[] | parse | select(.e as $e | any($envs[]; . == $e)) | .d = ago(.date) | select(.d != null and .d >= 0 and .d < $days)
      | . as $t | ($recs[$t.e] // {}) as $r
      | if ($r | active) and $r.running.tag == $t.t then .st = "running"
        elif $r.failed.tag == $t.t then .st = $r.failed.result else . end
      | .hf = ($hf[$t.t] // {hf: false})] as $win
    | ($win | map(.t)) as $names
    # 태그 잡이 아직 태그를 만들지 않은 배포중은 오늘 점에 붙임
    | [$envs[] as $e | ($recs[$e] // {}) | select(active and ((.running.tag // "") as $rt | any($names[]; . == $rt) | not))
        | {e: $e, d: 0, t: (.running.tag // ""), st: "running", hf: {hf: false},
           n: (((.running.tag // "") | capture("-(?<n>[0-9]+)$") | .n | tonumber) // null)}] as $extra
    | {
        name: $name,
        line: (($win + $extra) | map(select(.hf.hf | not)) | dedupe | map(flag)),
        branches: ($win | map(select(.hf.hf)) | group_by(.hf.base) | map(. as $g | {
          # 분기한 커밋에 찍힌 태그가 기간 안에 있으면 그 점에서, 없으면 커밋 날짜에서, 그것도 기간 밖이면 줄 왼쪽 끝에서 갈라짐
          from: (([$win[] | select(.sha == $g[0].hf.base) | .d] | max)
                 // (ago($g[0].hf.base_date) | if . != null and . >= 0 and . < $days then . else null end)),
          label: (([$g[] | .hf.label | select(. != "")] | last) // "hotfix"),
          # main 에 머지한 날. 마지막 핫픽스 태그보다 앞서면(머지 뒤 같은 브랜치에서 또 찍음) 아직 머지 전으로 봄
          merged: (([$mg[$g[0].hf.base].at, ($g[].hf.merged)] | map(select(. != null)) | max) as $at | if $at == null then null else ago($at) end
                   | if . != null and . >= 0 and . <= ([$g[].d] | min) then . else null end),
          tags: ($g | dedupe | map(flag))
        })),
        prev: [$envs[] as $e | select(any($win[]; .e == $e) | not) | ($latest[$e] // "") | select(. != "")
          | . as $t | (({t: $t} | parse | {e, n, t, date: ((.date[4:6] | tonumber | tostring) + "/" + .date[6:8])}) // {e: $e, t: $t, date: $t})]
      }
    | .notes = (
        [(.line + [.branches[].tags[]])[] | select(.st == "running")
          | "\($running) *\($name | esc)* \(short) 배포중"
            + ((($recs[.e] // {}).running.actor // "") | if . != "" then " (\(esc))" else "" end)]
        + [(.line + [.branches[].tags[]])[] | select(.st == "failure" or .st == "cancelled")
          | ":red_circle: *\($name | esc)* \(short) 배포 \(if .st == "failure" then "실패" else "취소" end)"]
        + [.branches[] | ":fire: *\($name | esc)* `\(.label | esc)`에서 \(.tags | sort_by(-.d) | map(short) | join(", "))"
          + (if .merged != null then ", \($mainb | esc) 머지" else "" end)])'
}

# 점 하나에 쌓을 수 있는 깃발 줄 수. 환경 수만큼이되 최소 3
board_rows() {
  local n=${#ENVIRONMENTS[@]}
  echo $(( n > 3 ? n : 3 ))
}

# board.html 의 높이 식과 맞춤. 앱마다 본줄, 핫픽스 브랜치마다 같은 높이(깃발 줄 수 × 24 + 44)를 더함
board_height() { # <앱 JSON 배열>
  jq -r --argjson h "$(( $(board_rows) * 24 + 44 ))" '16 + (map($h + (.branches | length) * $h) | add // 0) + 44' <<< "$1"
}

# board.html 로 현황판 PNG 를 만듦. Chrome 이 없거나 실패, 시간 초과면 1
# 잠든 맥에서 멈춘 자식 프로세스가 폴링 전체를 막은 적이 있어 gh 와 같이 시간 제한을 둠
board_render() { # <앱 JSON 배열> <오늘 YYYYMMDD> <png 경로>
  local dir rc
  if [ ! -x "$BOARD_CHROME" ]; then
    log "Chrome($BOARD_CHROME)이 없어 현황판을 글로 그림"
    return 1
  fi
  dir=$(mktemp -d)
  if ! cp "$ROOT/board.html" "$dir/board.html"; then
    rm -rf "$dir"
    log "현황판 그리기 틀($ROOT/board.html)이 없어 글로 그림"
    return 1
  fi
  # data.js 가 없으면 board.html 이 예시 데이터를 그리므로 만들지 못하면 그리지 않음
  if ! jq -nc --argjson apps "$1" --arg today "$2" --argjson days "$BOARD_DAYS" --argjson rows "$(board_rows)" --arg main "$BOARD_MAIN_BRANCH" \
       '"window.BOARD = " + ({today: $today, days: $days, rows: $rows, main: $main, apps: $apps} | tojson) + ";"' -r > "$dir/data.js" \
     || [ ! -s "$dir/data.js" ]; then
    rm -rf "$dir"
    log "현황판 그림 데이터를 쓰지 못해 글로 그림"
    return 1
  fi
  rm -f "$3"
  run_timeout "$BOARD_RENDER_TIMEOUT" "$BOARD_CHROME" --headless=new --disable-gpu --hide-scrollbars \
    --no-first-run --no-default-browser-check --force-device-scale-factor=2 --user-data-dir="$dir/profile" \
    --window-size="1280,$(board_height "$1")" --screenshot="$3" "file://$dir/board.html" > /dev/null 2>&1
  rc=$?
  rm -rf "$dir"
  if [ "$rc" != 0 ] || [ ! -s "$3" ]; then
    log "현황판 이미지 렌더 실패(종료 코드 $rc). 글로 그림"
    return 1
  fi
}

# 폼 인자로 부르는 Slack Web API. 파일 업로드 메서드는 JSON 본문을 받지 않음. 나머지는 slack() 과 같음
slack_form() { # <메서드> [curl 인자...]
  local res
  SLACK_ERROR=""
  if [ "${DRY_RUN:-0}" = "1" ]; then
    log "[dry-run] Slack $1"
    printf '{"ok":true,"file_id":"F-dry-%s","upload_url":""}' "$(date +%s)"
    return 0
  fi
  res=$(printf 'header = "Authorization: Bearer %s"\n' "$SLACK_TOKEN" \
    | curl -sS -m 30 -K - -X POST "https://slack.com/api/$1" "${@:2}")
  if [ "$(jq -r '.ok' <<< "$res" 2>/dev/null)" != true ]; then
    SLACK_ERROR=$(jq -r '.error // "unknown"' <<< "$res" 2>/dev/null || echo unknown)
    log "Slack $1 실패: $SLACK_ERROR"
    board_upload_err "$SLACK_ERROR"
    return 1
  fi
  printf '%s' "$res"
}

# 연결 실패(빈 코드)나 Slack 쪽 일시 오류면 0. 이때는 글로 내리지 않고 다음 폴링에 그림으로 다시 그림
board_transient() { # <Slack 오류 코드>
  case "$1" in
    ''|unknown|ratelimited|internal_error|fatal_error|service_unavailable|request_timeout) return 0 ;;
  esac
  return 1
}

# 서브셸로 부르는 board_upload 와 그 안의 slack_form 이 오류 코드를 BOARD_ERR_FILE 에 남김
board_upload_err() { # <Slack 오류 코드>
  [ -n "${BOARD_ERR_FILE:-}" ] && printf '%s' "$1" > "$BOARD_ERR_FILE"
  return 0
}

# PNG 를 채널에 공유하지 않고 올려 파일 id 를 출력. 메시지의 image 블록(slack_file)이 이 id 로 그림을 가리킴
# files:write 스코프가 없으면(앱을 다시 설치하기 전) 실패하고 현황판은 글로 그림
board_upload() { # <png 경로>
  local res url id
  res=$(slack_form files.getUploadURLExternal --data-urlencode "filename=deploy-board.png" \
    --data-urlencode "length=$(stat -f %z "$1")") || return 1
  url=$(jq -r '.upload_url // ""' <<< "$res")
  id=$(jq -r '.file_id // ""' <<< "$res")
  [ -n "$id" ] || return 1
  if [ "${DRY_RUN:-0}" != "1" ] && ! curl -sS -f -m 60 -o /dev/null -F "file=@$1" "$url"; then
    log "현황판 이미지 업로드 실패"
    board_upload_err ""
    return 1
  fi
  slack_form files.completeUploadExternal \
    --data-urlencode "files=$(jq -nc --arg id "$id" --arg t "$STATUS_BOARD_TITLE" '[{id: $id, title: $t}]')" > /dev/null \
    || return 1
  printf '%s' "$id"
}

# 지난 현황판 그림을 지움. 실패해도 현황판에는 영향이 없어 로그만 남김
board_delete_file() { # <파일 id>
  [ -n "$1" ] || return 0
  slack_form files.delete --data-urlencode "file=$1" > /dev/null || true
}

# 글 현황판 payload. 이미지 현황판을 그리지 못할 때도 씀
# 이미지 현황판이던 메시지를 chat.update 로 고칠 때만 빈 blocks 를 넣어 그림을 지움. 글 현황판끼리는 전과 같은 payload
board_text_payload() { # <기존 ts> <앱별 section 블록 JSON 배열> <앞 현황판 그림 파일 id>
  jq -n --arg channel "$SLACK_CHANNEL" --arg ts "$1" --arg color "$COLOR_BOARD" \
    --arg title "$STATUS_BOARD_TITLE" --arg clock "$(board_clock)" --argjson sections "$2" --arg was_image "$3" '
    {
      channel: $channel,
      text: $title,
      attachments: [{
        color: $color,
        fallback: $title,
        blocks: ([{type: "section", text: {type: "mrkdwn", text: (":pushpin: *" + $title + "*  마지막 갱신 " + $clock)}}] + $sections)
      }]
    } + (if $ts != "" then {ts: $ts} else {} end)
      + (if $ts != "" and $was_image != "" then {blocks: []} else {} end)'
}

# 현황판을 다시 그림. 기록에 dirty 가 있을 때, 이미지 현황판이면 서울 날짜가 바뀌었을 때도 돎
# 이미지에 "오늘"과 최근 BOARD_DAYS 일을 그리므로 배포가 없는 날에도 하루에 한 번 다시 그려야 함
# 조회나 게시가 실패하면 dirty 를 남겨 다음 폴링에 다시 그림
# 글 현황판의 확인 대상 환경은 마지막 앞 환경(stg). 마지막 환경(prd)에 아직 없는 커밋이 있으면 경고
# 이미지 현황판은 Chrome 렌더나 업로드가 실패하면 글 현황판으로 그림
board_sync() {
  [ "$STATUS_BOARD" = 1 ] || return 0
  local f r e i n tsv tag rec ahead next nbase nrec fields sections='[]' payload res ts check="" last=""
  local today image="$STATUS_BOARD_IMAGE" hf apps='[]' notes=() tjson recs latest name t sha info app png file="" old_file
  local retry=0 envs_json recovered="" err
  f=$(board_file)
  if [ ! -f "$f" ] || ! jq -e 'type == "object"' "$f" > /dev/null 2>&1; then
    # 기록이 깨지면 dirty 판정도 못 해 현황판이 조용히 멈춤. 메시지 ts 를 잃으므로 새로 올리고 다시 고정해야 함
    # 지난 그림 파일 id 는 글자로 찾아 남겨, 다음 갱신이 그 그림을 지우게 함
    if [ -f "$f" ]; then
      log "현황판 기록($f)이 깨져 새로 만듦. 새 현황판이 올라가면 채널에 다시 고정해 주세요"
      recovered=$(grep -oE '"file"[[:space:]]*:[[:space:]]*"F[A-Z0-9]+"' "$f" | grep -oE 'F[A-Z0-9]+' | tail -1 || true)
    fi
    jq -n --arg file "$recovered" '{dirty: true} + (if $file != "" then {file: $file} else {} end)' > "$f"
  fi
  # 결과를 끝내 처리하지 못한 실행의 배포중 표시는 BOARD_RUNNING_TTL 이 지나면 지우고 다시 그림
  if jq -e --argjson now "$(date +%s)" --argjson ttl "$BOARD_RUNNING_TTL" \
       'any(.apps[]?[]?; .running and ($now - (.running.since // 0)) >= $ttl)' "$f" > /dev/null 2>&1; then
    board_edit '.apps |= map_values(map_values(if .running and ($now - (.running.since // 0)) >= $ttl then del(.running) else . end))' \
      --argjson now "$(date +%s)" --argjson ttl "$BOARD_RUNNING_TTL"
  fi
  today=$(TZ=Asia/Seoul date +%Y%m%d)
  if [ "$(jq -r '.dirty // false' "$f")" != true ]; then
    [ "$image" = 1 ] && [ "$(jq -r '.drawn_day // ""' "$f")" != "$today" ] || return 0
  fi
  n=${#ENVIRONMENTS[@]}
  if [ "$n" -ge 2 ]; then check="${ENVIRONMENTS[$((n - 2))]}"; last="${ENVIRONMENTS[$((n - 1))]}"; fi
  hf=$(jq -c '.hotfix // {}' "$f")
  mg=$(jq -c '.hotfix_merged // {}' "$f")
  envs_json=$(printf '%s\n' "${ENVIRONMENTS[@]}" | jq -R . | jq -sc .)

  for r in "${REPOS[@]}"; do
    fields='[]'
    name="${r#*/}"
    if ! tsv=$(repo_tags "$r"); then
      log "$r 태그 조회 실패. 현황판은 다음 폴링에 다시 그림"
      return 0
    fi
    local tags=()
    for (( i = 0; i < n; i++ )); do tags+=("$(latest_in "$tsv" "${ENVIRONMENTS[$i]}")"); done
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
        # 글 현황판처럼 배포중이거나 실패, 취소로 남은 태그에는 경고를 붙이지 않음
        if [ -n "$ahead" ] && [ "$ahead" != 0 ] && [ -z "$(tag_state "$(board_record "$r" "$e")" "$tag")" ]; then
          notes+=(":warning: *$(mesc "$name")* \`$(mesc "$tag")\`가 ${last}보다 ${ahead}커밋 앞")
        fi
      fi
      rec=$(board_record "$r" "$e")
      fields=$(jq -c --argjson c "$(board_cell "$e" "$tag" "$rec" "$ahead" "$next")" '. + [$c]' <<< "$fields")
    done
    sections=$(jq -c --arg name "$name" --argjson fields "$fields" \
      '. + [{type: "section", text: {type: "mrkdwn", text: ("*" + $name + "*")}, fields: $fields}]' <<< "$sections")

    [ "$image" = 1 ] || continue
    tjson=$(jq -Rnc '[inputs | select(. != "") | split("\t") | {t: .[0], sha: .[1]}]' <<< "$tsv")
    # 기간 안 태그 중 핫픽스 판정이 없는 것만 물음. 실패하면 이번에는 main 태그로 그리고 다음에 다시 물음
    while IFS=$'\t' read -r t sha; do
      [ -n "$t" ] || continue
      if info=$(hotfix_info "$r" "$t" "$sha"); then
        hf=$(jq -c --arg r "$r" --arg t "$t" --argjson i "$info" '.[$r][$t] = $i' <<< "$hf")
      else
        # 실패 횟수를 남겨 BOARD_HOTFIX_TRIES 번까지만 다시 그림. 계속 실패하면 main 태그로 둠
        hf=$(jq -c --arg r "$r" --arg t "$t" '.[$r][$t] = {fail: ((.[$r][$t].fail // 0) + 1)}' <<< "$hf")
        if [ "$(jq -r --arg r "$r" --arg t "$t" '.[$r][$t].fail' <<< "$hf")" -lt "$BOARD_HOTFIX_TRIES" ]; then
          log "$r $t 핫픽스 판정 조회 실패. 다음 폴링에 다시 그림"
          retry=1
        else
          log "$r $t 핫픽스 판정 조회가 ${BOARD_HOTFIX_TRIES}번 실패해 main 태그로 둠"
        fi
      fi
    done < <(jq -r --argjson hf "$hf" --arg r "$r" --arg today "$today" --argjson days "$BOARD_DAYS" --argjson envs "$envs_json" --argjson tries "$BOARD_HOTFIX_TRIES" '
        def ymd: try (strptime("%Y%m%d") | mktime) catch null;
        .[] | select((($hf[$r] // {})[.t]) as $c | $c == null or (($c.fail // $tries) < $tries))
        | (.t | capture("^(?<e>.+)-(?<d>[0-9]{8})-[0-9]+$")) as $c
        | select(any($envs[]; . == $c.e))
        | ($c.d | ymd) as $at | select($at != null)
        | select(((($today | ymd) - $at) / 86400) as $ago | $ago >= 0 and $ago < $days)
        | [.t, .sha] | @tsv' <<< "$tjson")
    # 기간 안 핫픽스 브랜치(분기한 커밋으로 묶음) 중 머지를 아직 못 봤거나 아는 머지가 마지막 핫픽스 태그보다 앞선 것만 물음
    # 같은 브랜치는 하루 한 번만 물음(checked). 실패하면 이번에는 머지 전으로 그림
    # 머지만으로는 현황판을 다시 그리지 않으므로 머지 표시는 다음 배포나 날짜가 바뀔 때 다시 그릴 때 나타남
    # 브랜치 이름은 빈 값일 수 있어 마지막 필드로 둠. 탭은 IFS 공백 문자라 가운데 빈 필드는 합쳐져 사라짐
    while IFS=$'\t' read -r base sha label; do
      [ -n "$base" ] || continue
      if info=$(hotfix_merge "$r" "$label" "$sha"); then
        mg=$(jq -c --arg r "$r" --arg b "$base" --arg today "$today" --argjson i "$info" \
          '.[$r][$b] = ((.[$r][$b] // {}) + $i + {checked: $today})' <<< "$mg")
      else
        log "$r $label 핫픽스 머지 조회 실패. 머지 전으로 그림"
      fi
    done < <(jq -r --argjson hf "$(jq -c --arg r "$r" '.[$r] // {}' <<< "$hf")" --argjson mg "$(jq -c --arg r "$r" '.[$r] // {}' <<< "$mg")" \
        --arg today "$today" --argjson days "$BOARD_DAYS" '
        def ymd: try (strptime("%Y%m%d") | mktime) catch null;
        [.[] | (.t | capture("-(?<d>[0-9]{8})-(?<n>[0-9]+)$")) as $c
          | ($c.d | ymd) as $at | select($at != null)
          | select(((($today | ymd) - $at) / 86400) as $ago | $ago >= 0 and $ago < $days)
          | . + {d: $c.d, n: ($c.n | tonumber), hf: ($hf[.t] // {})} | select(.hf.hf == true)]
        # 아는 머지 날짜가 없거나 마지막 핫픽스 태그보다 앞서면(머지 뒤 같은 브랜치에서 또 찍음) 다시 물음
        | group_by(.hf.base)[]
        | select(([$mg[.[0].hf.base].at, (.[].hf.merged)] | map(select(. != null)) | max) as $known
                 | ($known == null or $known < ([.[].d] | max)) and $mg[.[0].hf.base].checked != $today)
        | (max_by([.d, .n])) as $last
        | [$last.hf.base, $last.sha, (([.[].hf.label | select(. != "")] | last) // "")] | @tsv' <<< "$tjson")
    recs=$(jq -c --arg r "$r" '.apps[$r] // {}' "$f")
    latest='{}'
    for (( i = 0; i < n; i++ )); do
      latest=$(jq -c --arg e "${ENVIRONMENTS[$i]}" --arg t "${tags[$i]}" '.[$e] = $t' <<< "$latest")
    done
    if ! app=$(board_app "$r" "$tjson" "$recs" "$latest" "$(jq -c --arg r "$r" '.[$r] // {}' <<< "$hf")" "$today" \
         "$(jq -c --arg r "$r" '.[$r] // {}' <<< "$mg")"); then
      log "$r 현황판 이미지 데이터 만들기 실패. 글로 그림"
      image=0
      continue
    fi
    while IFS= read -r t; do notes+=("$t"); done < <(jq -r '.notes[]' <<< "$app")
    apps=$(jq -c --argjson a "$app" '. + [$a | del(.notes)]' <<< "$apps")
  done

  # 핫픽스 판정은 게시 결과와 무관하게 바로 남김. 게시가 실패해 일찍 끝나도 폴링마다 compare 를 다시 부르지 않게 함
  # board_edit 는 dirty 를 켜므로 쓰지 않고 직접 기록. 그리는 기간의 두 배(최소 14일) 안 태그만 남김
  res=$(mktemp)
  jq --arg today "$today" --argjson hf "$hf" --argjson mg "$mg" --argjson keep "$(( BOARD_DAYS * 2 > 14 ? BOARD_DAYS * 2 : 14 ))" '
    def ymd: try (strptime("%Y%m%d") | mktime) catch null;
    .hotfix = ($hf | map_values(with_entries(select(
        ((.key | capture("-(?<d>[0-9]{8})-[0-9]+$").d) // "" | ymd) as $at
        | $at != null and (($today | ymd) - $at) / 86400 < $keep))))
    # 머지 기록은 남은 핫픽스 판정이 가리키는 분기 커밋 것만 남김
    | .hotfix as $kept
    | .hotfix_merged = ($mg | with_entries(.key as $r
        | .value |= with_entries(select(.key as $b | any(($kept[$r] // {})[]; .base == $b))))
        | with_entries(select(.value != {})))' \
    "$f" > "$res" && mv "$res" "$f" || rm -f "$res"
  ts=$(jq -r '.ts // ""' "$f")
  old_file=$(jq -r '.file // ""' "$f")
  png="$STATE_ROOT/board.png"
  payload=$(mktemp)
  if [ "$image" = 1 ] && board_render "$apps" "$today" "$png"; then
    # 업로드가 연결 실패나 일시 오류로 막히면 글로 내리지 않고 다음 폴링에 다시 그림
    # 서브셸이라 SLACK_ERROR 가 남지 않아 오류 코드는 파일로 받음
    if ! file=$(BOARD_ERR_FILE="$png.err" board_upload "$png"); then
      err=$(cat "$png.err" 2>/dev/null || true)
      rm -f "$png.err"
      if board_transient "$err"; then rm -f "$payload"; return 0; fi
      file=""
    fi
    rm -f "$png.err"
  fi
  if [ -n "$file" ]; then
    [ "${#notes[@]}" -gt 0 ] || notes=(":large_green_circle: 배포중이거나 실패한 배포 없음")
    jq -n --arg channel "$SLACK_CHANNEL" --arg ts "$ts" --arg title "$STATUS_BOARD_TITLE" --arg clock "$(board_clock)" \
      --arg notes "$(printf '%s\n' "${notes[@]}")" --arg file "$file" --argjson days "$BOARD_DAYS" '
      {
        channel: $channel,
        text: $title,
        blocks: [
          {type: "section", text: {type: "mrkdwn", text: (":pushpin: *" + $title + "*  마지막 갱신 " + $clock + "\n" + ($notes | rtrimstr("\n")))}},
          {type: "image", slack_file: {id: $file}, alt_text: ($title + " 최근 \($days)일 배포 태그")}
        ],
        attachments: []
      } + (if $ts != "" then {ts: $ts} else {} end)' > "$payload"
    # Slack 이 그림 메시지를 거절하면 올린 파일을 지우고 글 현황판으로 다시 보냄. 그대로 두면 폴링마다 렌더와 업로드를 되풀이함
    # 연결 실패나 일시 오류면 글로 내리지 않고 다음 폴링에 그림으로 다시 그림
    if ! board_send "$payload" "$ts"; then
      # board_delete_file 이 SLACK_ERROR 를 덮어쓰므로 먼저 받아 둠
      err="${SLACK_ERROR:-}"
      board_delete_file "$file"
      file=""
      if board_transient "$err"; then
        rm -f "$payload"
        return 0
      fi
      log "현황판 그림 메시지를 보내지 못해(${err:-unknown}) 글로 그림"
      board_text_payload "$ts" "$sections" "$old_file" > "$payload"
      if ! board_send "$payload" "$ts"; then rm -f "$payload"; return 0; fi
    fi
  else
    board_text_payload "$ts" "$sections" "$old_file" > "$payload"
    if ! board_send "$payload" "$ts"; then rm -f "$payload"; return 0; fi
  fi
  rm -f "$payload"
  [ "$old_file" != "$file" ] && board_delete_file "$old_file"
  # 핫픽스 판정 조회가 실패했으면 dirty 를 남겨 다음 폴링에 다시 묻고 그림
  res=$(mktemp)
  jq --arg ts "$BOARD_TS" --arg today "$today" --arg file "$file" --argjson retry "$retry" '
    .ts = $ts | .dirty = ($retry == 1) | .drawn_day = $today
    | (if $file != "" then .file = $file else del(.file) end)' \
    "$f" > "$res" && mv "$res" "$f"
}

# 현황판 payload 를 chat.update 나 chat.postMessage 로 보내고 메시지 ts 를 BOARD_TS 에 남김
# 방금 올린 그림을 Slack 이 아직 처리하지 못하면 image 블록이 거절될 수 있어 잠시 뒤 두 번까지 다시 보냄
board_send() { # <payload 파일> <기존 ts>
  local payload="$1" ts="$2" res try
  res=$(mktemp)
  BOARD_TS=""
  if [ -n "$ts" ]; then
    for try in 1 2 3; do
      slack chat.update "$payload" > "$res" && { BOARD_TS="$ts"; rm -f "$res"; return 0; }
      [ "${SLACK_ERROR:-}" = invalid_blocks ] && [ "$try" -lt 3 ] && sleep 3 && continue
      break
    done
    if [ "${SLACK_ERROR:-}" != message_not_found ]; then
      rm -f "$res"
      return 1
    fi
    log "현황판 메시지($ts)가 지워져 새로 올림. 채널에 다시 고정해 주세요"
  fi
  jq 'del(.ts) | with_entries(select(.value != []))' "$payload" > "$res" && mv "$res" "$payload"
  res=$(mktemp)
  for try in 1 2 3; do
    if slack chat.postMessage "$payload" > "$res"; then
      BOARD_TS=$(jq -r '.ts' "$res")
      rm -f "$res"
      log "현황판 게시 (ts $BOARD_TS). 채널에 고정해 주세요"
      return 0
    fi
    [ "${SLACK_ERROR:-}" = invalid_blocks ] && [ "$try" -lt 3 ] && sleep 3 && continue
    break
  done
  rm -f "$res"
  return 1
}
