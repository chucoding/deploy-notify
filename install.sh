#!/bin/bash
# poll.sh 를 launchd 에 1분 주기로 등록. 맥에 로그인해 있는 동안 돎
#   ./install.sh            등록 (이미 있으면 다시 등록)
#   ./install.sh uninstall  해제
# launchd 이름을 바꾸려면 LAUNCHD_LABEL=<이름> ./install.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LABEL="${LAUNCHD_LABEL:-local.deploy-notify}"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
DOMAIN="gui/$(id -u)"

# plist 에 넣을 경로의 XML 특수문자 이스케이프
xml() { printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }

case "${1:-install}" in
  install)
    if [ ! -f "$ROOT/config.sh" ]; then
      echo "config.sh 가 없습니다. cp config.example.sh config.sh 로 만들고 값을 채우세요" >&2
      exit 1
    fi
    mkdir -p "$ROOT/logs" "$(dirname "$PLIST")"
    cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$(xml "$LABEL")</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>$(xml "$ROOT/poll.sh")</string>
  </array>
  <key>StartInterval</key>
  <integer>60</integer>
  <key>RunAtLoad</key>
  <true/>
  <key>StandardOutPath</key>
  <string>$(xml "$ROOT/logs/launchd.out")</string>
  <key>StandardErrorPath</key>
  <string>$(xml "$ROOT/logs/launchd.err")</string>
</dict>
</plist>
EOF
    launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
    launchctl bootstrap "$DOMAIN" "$PLIST"
    echo "등록함: $LABEL ($PLIST). 기록은 $ROOT/logs/deploy-notify.log"
    ;;
  uninstall)
    launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
    rm -f "$PLIST"
    echo "해제함: $LABEL"
    ;;
  *)
    echo "사용법: $0 [install|uninstall]" >&2
    exit 1
    ;;
esac
