# shellcheck shell=bash disable=SC2034
# deploy-notify 설정 예시. config.sh 로 복사해 값을 채움 (config.sh 는 git 에서 제외)
#   cp config.example.sh config.sh

# 알릴 저장소 (owner/repo). gh 로그인 계정이 Actions 실행과 잡 로그를 읽을 수 있어야 함
REPOS=(
  your-org/web-app
  your-org/admin-app
)

# 메시지를 올릴 Slack 채널 id (채널 정보 맨 아래의 C 로 시작하는 값). 봇을 채널에 초대해 둬야 함
SLACK_CHANNEL="C0123456789"

# 봇 토큰(xoxb-)을 넣어 둔 macOS 키체인 항목 이름 (계정은 $USER)
# 환경변수 SLACK_TOKEN 이 있으면 키체인 대신 그 값을 씀
KEYCHAIN_SERVICE="deploy-notify-slack"

# 배포 워크플로 파일 이름과, 태그를 만드는 잡 이름
WORKFLOW_FILE="tag.yml"
TAG_JOB_NAME="tag"

# 배포 환경 순서. 성공 메시지에 다음 환경의 배포 버튼을 붙임 (qa 성공이면 stg 배포 버튼)
ENVIRONMENTS=(qa stg prd)
# 이 환경이 성공하면 GitHub Release 를 만들고 메시지 스레드에 요약을 닮. 비우면 Release 를 만들지 않음
RELEASE_ENV="prd"
# 실패, 취소 때 태그 삭제 안내를 붙일 환경
# 다음 환경 배포가 이 환경의 태그가 있는지로 사전 확인을 하는 워크플로에서 씀. 비우면 안내 없음
TAG_WARN_ENVS=(stg)

# 잡 로그에서 읽는 줄. 워크플로가 이 형식으로 찍어야 함 (README 의 「워크플로 계약」)
#   첫 잡:   "<LOG_ENV_KEY>: <환경>"
#   태그 잡: "<LOG_TAG_PREFIX> <태그> (<커밋 sha>)"
LOG_ENV_KEY="RAW_ENV"
LOG_TAG_PREFIX="생성:"
# 태그는 "<환경>-<접미>" 형식. 접미의 정규식(ERE). 직전 태그를 찾을 때 이 형식의 태그만 봄
TAG_SUFFIX_PATTERN="[0-9]{8}-[0-9]{2,}"

# 배포하러 가기 버튼 앞에 붙일 Slack 이모지. 기본 이모지에 GitHub 가 없어 워크스페이스에 커스텀 이모지로 등록해 둬야 함
# 등록하지 않았으면 비워 둠(비우면 아이콘 없이 문구만 보임)
GITHUB_EMOJI=":github:"

# 배포중 메시지 제목 앞 아이콘. 워크스페이스에 커스텀 이모지(:loading2: 등)로 등록해 둬야 함
# 등록하지 않았으면 비워 둠(비우면 🟡)
RUNNING_EMOJI=":loading2:"

# 이 환경 성공 메시지는 🟢 대신 이 이모지를 제목에 담
# 이름만 적음(콜론 없이). tada 는 기본 이모지 🎉(한국어 Slack 에서 :짠:)
# 둘 중 하나를 비우면 축하 없이 🟢
CELEBRATE_ENV="prd"
CELEBRATE_EMOJI="tada"

# 릴리즈 요약에서 PR 제목의 이슈 키(ABC-123)를 링크할 주소. 비우면 링크하지 않음
# 예: https://your-domain.atlassian.net/browse
ISSUE_BROWSE_URL=""

# 열린 PR 최신 커밋에 붙일 commit status 이름. 비우면 붙이지 않음
# FROM 환경 태그가 가장 최근 커밋에 UNTIL 환경 태그가 아직 없으면 pending(확인 중), 그 커밋에 UNTIL 태그가 생기면 success(배포 창 열림)
# 필수 검사로 두지 않는 한 머지를 막지 않음. gh 계정에 대상 저장소 쓰기 권한(statuses)이 필요함
DEPLOY_WINDOW_CONTEXT="deploy-window"
DEPLOY_WINDOW_FROM="stg"
DEPLOY_WINDOW_UNTIL="prd"

# DD_RUM_ENV(기본 prd) 완료 메시지에 그 버전의 Datadog RUM 탐색기 버튼을 붙일 저장소. "<owner/repo>=<RUM service>"
# 앱이 RUM 을 version=<배포 태그> 로 보내야 함. 링크만 만들므로 Datadog 키는 필요 없음. 비우면 버튼 없음
DD_RUM_SERVICES=(
  # your-org/web-app=web-app
)
DD_RUM_ENV="prd"
# Datadog 사이트. US1 이면 datadoghq.com, 그 밖에는 us3.datadoghq.com, datadoghq.eu, ap1.datadoghq.com 등
DD_SITE="datadoghq.com"

# 채널에 앱과 환경별 최신 태그를 모은 현황판 메시지를 두고 배포가 시작되거나 끝날 때 고침. 0 이면 올리지 않음
# 처음 올라간 현황판은 채널에서 직접 고정해 둠
STATUS_BOARD="1"
STATUS_BOARD_TITLE="환경별 배포 현황"
# 현황판을 최근 BOARD_DAYS 일 태그 그림으로 올림. 앱마다 한 줄에 배포한 날짜의 점과 환경 태그 깃발을 그림
# hotfix 브랜치에서 찍은 태그(BOARD_MAIN_BRANCH 에 없는 커밋의 태그)는 갈라져 나온 주황 줄에 그림
# Google Chrome 과 Slack 앱의 files:write 스코프가 필요함. 0 이거나 그림을 만들거나 올리지 못하면 글 현황판
STATUS_BOARD_IMAGE="1"
BOARD_DAYS="7"
BOARD_CHROME="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
BOARD_MAIN_BRANCH="main"

# 처음 본 실행이 이 시간(분)보다 전에 끝났으면 알리지 않음. 맥이 꺼져 있던 동안 끝난 배포가 한꺼번에 올라오지 않게 함
STALE_MINUTES="${STALE_MINUTES:-15}"
# 실행 목록을 저장소마다 최근 몇 개까지 볼지
RUNS_PER_REPO="${RUNS_PER_REPO:-10}"
