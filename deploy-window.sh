# shellcheck shell=bash
# 열린 PR 의 머지 박스에 배포 창 상태(commit status)를 붙임. poll.sh 가 source 함
# 리뷰봇의 머지 주의 문구는 리뷰한 시점에만 붙어, 리뷰 뒤에 stg 가 시작된 PR 은 머지하는 사람에게 경고가 없음
# 필수 검사가 아니라 머지를 막지 않음. 리뷰봇 승인 판정은 check-runs 만 봐서 이 상태와 섞이지 않음
#
# 확인 기간 판정은 태그로 함. 가장 최근 <FROM>-* 태그 커밋에 <UNTIL>-* 태그가 아직 없으면 확인 중
#   배포 워크플로가 <UNTIL>(prd) 을 <FROM>(stg) 태그가 붙은 커밋에만 허용하므로, 그 커밋에 prd 태그가 생기면 창이 닫힘
#   client, admin 의 tag.yml 은 배포 잡 전에 태그를 만들어 prd 배포 시작 때 닫힘. prd 배포가 실패해도 태그를 지우지 않으면 닫힌 채로 남음
#   실행 기록이 아니라 태그로 보는 이유: 맥이 꺼진 동안 prd 가 끝나도 다음 폴링에 pending 이 풀려야 함
#
# 게시는 (커밋, 상태, 태그) 가 바뀔 때만 함. GitHub 는 커밋과 context 조합당 상태를 1000개까지만 받아 매 폴링 게시는 하루를 못 버팀
#
# 호출 전에 정해 두는 값
#   REPO REPO_NAME STATE_DIR DRY_RUN log() re_escape()
#   config.sh 의 DEPLOY_WINDOW_CONTEXT DEPLOY_WINDOW_FROM DEPLOY_WINDOW_UNTIL TAG_SUFFIX_PATTERN

# 태그 이름 접두로 찾은 태그마다 "<이름>\t<커밋 sha>". 조회 실패면 1
# annotated 태그는 object 가 태그 객체라 한 번 더 따라가 커밋을 얻음
dw_tags() { # <접두>
  local rows name sha type
  rows=$(gh api --paginate "repos/$REPO/git/matching-refs/tags/$1-" \
    --jq '.[] | [(.ref | sub("^refs/tags/"; "")), .object.sha, .object.type] | @tsv' 2>/dev/null) || return 1
  while IFS=$'\t' read -r name sha type; do
    [ -n "$name" ] || continue
    if [ "$type" = tag ]; then
      sha=$(gh api "repos/$REPO/git/tags/$sha" --jq '.object.sha' 2>/dev/null) || return 1
    fi
    printf '%s\t%s\n' "$name" "$sha"
  done <<< "$rows"
}

# 확인 중이면 그 태그 이름, 아니면 빈 값. 조회 실패면 1
dw_open_tag() {
  local from until latest sha
  from=$(dw_tags "$DEPLOY_WINDOW_FROM") || return 1
  latest=$(printf '%s\n' "$from" | grep -E "^$(re_escape "$DEPLOY_WINDOW_FROM")-$TAG_SUFFIX_PATTERN"$'\t' | sort -V | tail -1)
  [ -n "$latest" ] || return 0
  sha="${latest#*$'\t'}"
  until=$(dw_tags "$DEPLOY_WINDOW_UNTIL") || return 1
  # grep -q 는 찾자마자 끝나 pipefail 에서 앞 명령의 SIGPIPE 로 "없음"이 될 수 있어 끝까지 읽음
  printf '%s\n' "$until" | cut -f2 | grep -Fx -- "$sha" > /dev/null && return 0
  printf '%s' "${latest%%$'\t'*}"
}

# 기본 브랜치로 머지될 열린 PR 의 최신 커밋. 조회 실패면 1
dw_heads() {
  local base
  base=$(gh api "repos/$REPO" --jq '.default_branch' 2>/dev/null) || return 1
  gh api --paginate "repos/$REPO/pulls?state=open&base=$base&per_page=100" --jq '.[].head.sha' 2>/dev/null
}

dw_post() { # <sha> <pending|success> <설명> [주소]
  local args=(-X POST "repos/$REPO/statuses/$1" -f "state=$2" -f "context=$DEPLOY_WINDOW_CONTEXT" -f "description=$3")
  [ -n "${4:-}" ] && args+=(-f "target_url=$4")
  if [ "$DRY_RUN" = "1" ]; then
    log "DRY_RUN $REPO_NAME deploy-window ${1:0:7} $2: $3"
    return 0
  fi
  gh api "${args[@]}" > /dev/null 2>&1
}

sync_deploy_window() {
  local f="$STATE_DIR/deploy-window.json" tag heads sha rec desc url keep='[]'
  [ -n "${DEPLOY_WINDOW_CONTEXT:-}" ] || return 0
  [ -f "$f" ] || echo '{}' > "$f"

  if ! tag=$(dw_open_tag); then
    log "$REPO_NAME 배포 창 태그 조회 실패. 이번 폴링은 상태를 바꾸지 않음"
    return 0
  fi
  # 창이 닫혔고 풀어 줄 pending 도 없으면 PR 을 조회하지 않음
  if [ -z "$tag" ] && ! jq -e 'any(.[]; .state == "pending")' "$f" > /dev/null 2>&1; then
    return 0
  fi
  if ! heads=$(dw_heads); then
    log "$REPO_NAME 열린 PR 조회 실패. 이번 폴링은 deploy-window 를 건너뜀"
    return 0
  fi

  while read -r sha; do
    [ -n "$sha" ] || continue
    rec=$(jq -r --arg s "$sha" '.[$s] // {} | "\(.state // "")\t\(.tag // "")"' "$f")
    if [ -n "$tag" ]; then
      [ "$rec" = "pending"$'\t'"$tag" ] && { keep=$(jq -c --arg s "$sha" '. + [$s]' <<< "$keep"); continue; }
      desc="$tag 확인 중, 머지하면 다음 $DEPLOY_WINDOW_FROM 태그에 함께 실림"
      url="https://github.com/$REPO/tree/$tag"
      if dw_post "$sha" pending "$desc" "$url"; then
        st_set_obj "$f" "$sha" pending "$tag"
        keep=$(jq -c --arg s "$sha" '. + [$s]' <<< "$keep")
        log "$REPO_NAME deploy-window ${sha:0:7} pending ($tag)"
      else
        log "$REPO_NAME deploy-window ${sha:0:7} pending 게시 실패. 다음 폴링에 다시 시도"
      fi
    else
      [ "${rec%%$'\t'*}" = pending ] || continue
      if dw_post "$sha" success "배포 창 열림"; then
        st_set_obj "$f" "$sha" success ""
        log "$REPO_NAME deploy-window ${sha:0:7} success"
      else
        # 실패한 커밋은 pending 기록을 남겨 다음 폴링에 다시 풂
        keep=$(jq -c --arg s "$sha" '. + [$s]' <<< "$keep")
        log "$REPO_NAME deploy-window ${sha:0:7} success 게시 실패. 다음 폴링에 다시 시도"
      fi
    fi
  done <<< "$heads"

  # 지금 pending 으로 지켜야 하는 커밋만 남김. 닫힌 PR 이나 새 커밋에 밀린 커밋, 풀어 준 커밋은 지움
  local tmp
  tmp=$(mktemp)
  jq --argjson keep "$keep" 'with_entries(select(.key as $k | $keep | index($k)))' "$f" > "$tmp" && mv "$tmp" "$f"
}

st_set_obj() { # <파일> <sha> <state> <tag>
  local tmp
  tmp=$(mktemp)
  jq --arg k "$2" --arg s "$3" --arg t "$4" '.[$k] = {state: $s, tag: $t}' "$1" > "$tmp" && mv "$tmp" "$1"
}
