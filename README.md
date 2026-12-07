# deploy-notify

GitHub Actions 배포 워크플로의 실행을 읽어 Slack 채널에 알리는 맥용 폴러입니다.

앱 저장소에 알림 잡을 넣으면 배포할 때마다 Actions 시간이 듭니다. 이 폴러는 맥에서 1분마다 GitHub API를 읽어 알리므로 앱 저장소의 CI를 쓰지 않습니다.

## 알림 형태

- 배포 한 건당 메시지는 하나입니다. 실행이 시작되면 `🟡 배포중` 메시지를 올리고(`RUNNING_EMOJI`에 `:loading2:` 같은 커스텀 이모지를 넣으면 🟡 대신 그 아이콘), 끝나면 결과 메시지를 새로 올리고 `배포중` 메시지를 지웁니다. 메시지를 고치기만 하면 Slack이 알림과 안 읽음 표시를 띄우지 않아 배포가 끝난 줄 모르기 때문입니다. 결과 메시지는 채널에서 완료 시각 위치에 보입니다. 봇은 자기가 올린 메시지를 `chat:write`만으로 지울 수 있어 스코프를 더하지 않습니다.
- `CELEBRATE_ENV`(기본 `prd`) 성공은 제목 아이콘을 🟢 대신 `CELEBRATE_EMOJI`(기본 `tada`, 🎉, 한국어 Slack에서 `:짠:`)로 달고, 봇이 그 메시지에 같은 이모지 리액션을 먼저 붙입니다. 팀원이 리액션을 한 번 눌러 축하에 참여할 수 있습니다. qa는 하루에도 여러 번 돌아 모든 성공에 붙이면 흔해지므로 prd만 축하합니다. 리액션에는 Slack 앱 스코프 `reactions:write`가 필요하고, 없으면 리액션만 빠지고 나머지 알림은 그대로입니다.

  | 결과 | 메시지 |
  |------|------|
  | 성공 | `🟢 배포 완료 (N분)`(`CELEBRATE_ENV` 환경은 🟢 대신 `CELEBRATE_EMOJI` 아이콘과 리액션). 배포자, 태그, 직전 태그 대비 PR 건수, 다음 환경 배포 버튼 |
  | 실패 | `🔴 배포 실패`. 실패한 단계 이름, 다시 배포 버튼 |
  | 취소 | `⚪ 배포 취소`. 다시 배포 버튼 |

- 배포자는 GitHub 프로필 이름으로 보여 줍니다. Slack 계정과 매핑하지 않습니다.
- `RELEASE_ENV`(기본 `prd`) 환경의 배포가 성공하면 직전 성공 태그부터 GitHub Release를 만들고, 메시지 스레드에 기능, 수정, 기타로 나눈 릴리즈 요약을 답니다.
- `TAG_WARN_ENVS`(기본 `stg`) 환경의 배포가 실패하거나 취소되면, 남은 태그를 지우는 명령을 함께 보여 줍니다. 다음 환경 배포가 앞 환경 태그로 사전 확인을 하는 워크플로에서 쓰는 안내입니다.

## Datadog RUM 버튼

`DD_RUM_SERVICES`에 `<owner/repo>=<RUM service>`로 적은 저장소는 `DD_RUM_ENV`(기본 `prd`) 완료 메시지에 `Datadog RUM` 버튼을 붙입니다. 그 버전(`service`, `version=<배포 태그>`)의 RUM 탐색기를 배포가 끝난 뒤 24시간 범위로 엽니다.

- 링크만 만들므로 Datadog 키가 필요 없습니다. 앱이 RUM SDK `init`에 `service`와 `version: <배포 태그>`를 넣어 보내야 합니다.
- 지표를 폴러가 집계해 스레드에 올리지 않습니다. 업무 시간에 쓰는 서비스는 오후 배포 직후에 새 버전 세션이 거의 없고(실측 15분 동안 1건), 다음 날 오전까지 모아도 세션 수백 건이라 에러 세션 한두 건이 에러율을 크게 흔들어 직전 버전과의 차이를 가르기 어려웠습니다.
- 새 에러는 Datadog Error Tracking 모니터의 `New Issue` 조건으로 Slack에 바로 알리는 편이 빠릅니다. 버전 간 비교는 Datadog RUM Deployment Tracking 화면에서 봅니다.

## 머지 박스의 배포 창 상태

`DEPLOY_WINDOW_CONTEXT`(예시 `deploy-window`)를 채우면, 기본 브랜치로 향하는 열린 PR의 최신 커밋에 commit status를 붙입니다. 리뷰봇의 머지 주의 문구는 리뷰한 시점에만 붙어서, 리뷰를 받은 뒤 stg가 시작된 PR은 머지하는 사람에게 경고가 보이지 않기 때문입니다.

| 때 | 상태 | 문구 |
|------|------|------|
| stg 확인 기간 | `pending` | `stg-20261202-01 확인 중, 머지하면 다음 stg 태그에 함께 실림` |
| prd 태그가 생긴 뒤 | `success` | `배포 창 열림` |

- 확인 기간은 태그로 판정합니다. 가장 최근 `DEPLOY_WINDOW_FROM`(기본 `stg`) 태그의 커밋에 `DEPLOY_WINDOW_UNTIL`(기본 `prd`) 태그가 아직 없으면 확인 중입니다. 배포 워크플로가 prd를 stg 태그가 붙은 커밋에만 허용한다는 전제입니다. 실행 기록이 아니라 태그로 보므로 맥이 꺼진 동안 prd가 끝나도 다음 폴링에서 풀립니다.
- 배포 잡보다 먼저 태그를 만드는 워크플로(client, admin의 `tag.yml`)에서는 prd 배포가 시작될 때 풀립니다. prd 배포가 실패했는데 태그를 지우지 않으면 풀린 채로 남습니다.
- 확인 기간에 새로 push된 커밋에도 다음 폴링(1분 안)에 상태를 붙입니다.
- 커밋, 상태, 태그가 바뀔 때만 게시합니다. GitHub는 커밋과 context 조합마다 상태를 1000개까지만 받기 때문입니다.
- `success`는 확인 기간에 `pending`을 붙였던 커밋에만 붙입니다. 확인 기간이 아닐 때 연 PR에는 상태가 없습니다.
- 필수 검사(branch protection, ruleset)로 등록하지 않는 한 머지를 막지 않습니다. stg 배포가 실패했는데 태그를 지우지 않으면 확인 기간이 계속 열린 것으로 보입니다.
- `gh` 계정에 대상 저장소 쓰기 권한이 있어야 합니다. 비우면 이 기능은 돌지 않습니다.

## 워크플로 계약

실행 API에는 배포 환경과 만든 태그가 없어서 잡 로그에서 읽습니다. 배포 워크플로가 아래 줄을 로그에 찍어야 합니다. 키 이름과 태그 형식은 `config.sh`에서 바꿀 수 있습니다.

| 어디서 | 로그 줄 | 설정 |
|------|------|------|
| 실행에서 가장 먼저 시작한 잡 | `RAW_ENV: <환경>` | `LOG_ENV_KEY` |
| 태그를 만드는 잡(`tag`) | `생성: <환경>-<접미> (<커밋 sha>)` | `TAG_JOB_NAME`, `LOG_TAG_PREFIX`, `TAG_SUFFIX_PATTERN` |

- 첫 줄은 잡의 `env:`에 `RAW_ENV`를 두면 Actions가 스텝 시작 때 찍는 환경변수 덤프로 충족됩니다.
- 태그 접미는 기본 `YYYYMMDD-NN` 형식(`prd-20260101-01`)입니다.
- 환경을 읽지 못한 실행은 알리지 않고 넘어갑니다.

Deployments API(environment)로 환경을 찾지 않는 이유가 있습니다. 배포 잡이 시작돼야 기록이 생겨서, 그 앞 잡(권한 확인, 앞 환경 태그 확인)에서 실패한 실행은 환경을 알 수 없기 때문입니다.

## 준비물

- macOS (`launchd`, 키체인, BSD `stat`과 `tail -r`을 씀)
- `gh` 로그인. 대상 저장소의 Actions 실행과 잡 로그를 읽을 수 있어야 하고, Release를 만들려면 쓰기 권한도 필요합니다.
- `jq`, `curl`
- Slack 봇 토큰(`xoxb-`). 스코프는 `chat:write`, 축하 리액션을 쓰면 `reactions:write`도

## 설치

1. Slack 앱을 만듭니다. [api.slack.com/apps](https://api.slack.com/apps)에서 `Create New App` → `From a manifest`를 고르고 `slack-app-manifest.yml`을 붙여 넣습니다. 워크스페이스에 설치한 뒤 `Bot User OAuth Token`을 복사하고, 알릴 채널에 봇을 초대합니다.
2. 봇 토큰을 키체인에 넣습니다. `-w` 뒤에 값을 쓰지 않으면 입력을 묻습니다. 숨김 입력을 받지 못하는 셸(에디터나 에이전트의 명령 실행 창)에서는 빈 값이 저장되므로 일반 터미널에서 실행하세요.

   ```bash
   security add-generic-password -a "$USER" -s deploy-notify-slack -w
   ```

3. 설정을 만듭니다.

   ```bash
   cp config.example.sh config.sh
   # REPOS, SLACK_CHANNEL 을 채우고 나머지는 워크플로에 맞게 고침
   ```

4. 게시 없이 확인합니다. payload가 `logs/deploy-notify.log`에 남습니다.

   ```bash
   # 지난 실행까지 다시 보기
   DRY_RUN=1 DN_SKIP_BASELINE=1 STALE_MINUTES=100000 ./poll.sh
   ```

5. launchd에 등록합니다. 1분마다 돌고, 해제는 `./install.sh uninstall`입니다.

   ```bash
   ./install.sh
   ```

## 봇 이름 바꾸기

메시지에 보이는 봇 이름은 Slack 앱 설정에서 정합니다. `notify.sh`는 게시할 때 `username`을 넘기지 않으므로 코드나 `config.sh`를 고칠 필요가 없습니다.

1. [api.slack.com/apps](https://api.slack.com/apps)에서 앱을 엽니다.
2. `App Home` → `Your App's Presence in Slack`에서 `Edit`를 눌러 `Display Name (Bot Name)`을 바꿉니다. 한글도 됩니다(예: `홈닷 프론트 배포봇`). `Default username`은 영문 소문자, 숫자, `-`, `_`, `.`만 받으므로 그대로 둬도 됩니다.
3. 채널에 보이는 앱 이름까지 바꾸려면 `Basic Information` → `Display Information`의 `App name`을 고칩니다.
4. 바로 반영되지 않으면 `Install App`에서 다시 설치합니다. 토큰은 바뀌지 않으므로 키체인 값은 그대로 둡니다.

이미 올라간 메시지도 Slack이 현재 이름으로 보여 주므로 따로 손볼 것은 없습니다. `slack-app-manifest.yml`의 이름은 새 앱을 만들 때만 쓰이는 예시입니다.

## 동작 메모

- **기준선**: 저장소를 처음 볼 때 이미 있는 실행을 모두 본 것으로 남깁니다(`state/<owner>__<repo>/.baseline`). 지난 배포가 알림으로 올라가거나 지난 성공에 Release가 만들어지지 않게 하려는 것입니다.
- **늦게 본 실행**: 처음 본 실행이 `STALE_MINUTES`(기본 15분)보다 전에 끝났으면 알리지 않습니다. 맥이 꺼져 있던 동안 끝난 배포가 한꺼번에 올라오지 않게 하려는 것입니다.
- **상태**: 실행마다(재실행이면 시도마다) `state/` 아래 JSON 하나에 메시지 ts와 진행 단계를 남겨, 폴링이 겹치거나 중간에 끊겨도 메시지를 두 번 올리지 않습니다. 결과를 게시하면 새 ts와 지울 `배포중` ts를 먼저 기록하고 그다음에 지웁니다. 삭제가 실패하면 결과는 다시 올리지 않고 다음 폴링에 삭제만 다시 시도하며, 5번 실패하면 로그를 남기고 접습니다. 30일 지난 상태 파일은 지웁니다.
- **시간 제한**: `gh` 호출은 `GH_TIMEOUT`(기본 60초)이 지나면 끊습니다. Slack 호출은 `curl -m 30`입니다. 맥이 잠든 사이 끊긴 연결에서 호출 하나가 끝나지 않으면, launchd가 다음 실행을 띄우지 않아 폴링 전체가 멈추기 때문입니다.
- **토큰**: Slack 토큰은 키체인에서 읽고 `curl` 인자가 아닌 표준 입력으로 넘깁니다. 환경변수 `SLACK_TOKEN`이 있으면 그 값을 씁니다.
- **메시지 함수**: `notify.sh`는 실행 위치와 무관하게 짜 두었습니다. 나중에 앱 저장소의 Actions로 옮기더라도 같은 함수를 부르면 됩니다.

## 파일

| 경로 | 내용 |
|------|------|
| `poll.sh` | 폴러. 실행 목록을 읽고 실행마다 알림 단계를 진행 |
| `notify.sh` | Slack 메시지 만들기와 보내기, Release 생성 |
| `deploy-window.sh` | 열린 PR의 머지 박스에 배포 창 상태 붙이기 |
| `config.example.sh` | 설정 예시. `config.sh`로 복사해 씀 |
| `install.sh` | launchd 등록과 해제 |
| `slack-app-manifest.yml` | Slack 앱 manifest |
| `logs/deploy-notify.log` | 폴러 기록 |
