#!/usr/bin/env bash
# felesitas.cloud のデプロイ(アップデート・独自実装の反映)
#
# 対象のCT(aeronavis / 本番)のrootで動かす。CIからは次の形で流す:
#   ssh root@<host> 'bash -s' -- <ref> < felesitas/deploy.sh
# <ref> はフォークのブランチ名・タグ・コミット(既定: felesitas)。
# 2つ目に --backup を付けると、DBの変更が無くても必ずバックアップを取る。
#
# 手順: 事前チェック → DBバックアップ → checkout → bundle → yarn
#       → db:migrate(post-deploy以外) → assets:precompile → 再起動
#       → db:migrate(post-deploy) → 動作確認
# 途中で失敗したら、止まった場所と戻し方を表示して終わる。

set -Eeuo pipefail

REF="${1:-felesitas}"
FORCE_BACKUP="${2:-}"
FORK_URL="https://github.com/BananaGikoH/felesitascloud.git"
FORK_REPO="BananaGikoH/felesitascloud"
APP_USER="mastodon"
APP_DIR="/home/mastodon/live"
DB_NAME="mastodon_production"
BACKUP_DIR="/root"
BACKUP_KEEP=3

STEP="開始"
PREV_SHA=""
MIGRATED=""
BACKUP_FILE=""

log() { printf '\n==> [%s] %s\n' "$(date '+%H:%M:%S')" "$*"; }

# mastodonユーザーで、rbenvのPATHを通して ~/live で実行する
as_app() {
  sudo -u "$APP_USER" -i bash -lc \
    "export PATH=\"\$HOME/.rbenv/shims:\$HOME/.rbenv/bin:\$PATH\" RAILS_ENV=production && cd $APP_DIR && $1"
}

on_error() {
  local code=$?
  echo
  echo "!! 失敗しました(終了コード $code)"
  echo "!! 止まった場所: $STEP"
  if [[ -n "$PREV_SHA" ]]; then
    echo
    echo "戻し方(mastodonユーザーで ~/live にて):"
    echo "  git checkout --detach $PREV_SHA"
    echo "  bundle install && yarn install --immutable"
    echo "  RAILS_ENV=production bundle exec rails assets:precompile"
    echo "そのあとrootで:"
    echo "  systemctl restart mastodon-web mastodon-sidekiq ${STREAMING_UNITS:-mastodon-streaming@4000}"
    if [[ -n "$MIGRATED" ]]; then
      echo
      if [[ -n "$BACKUP_FILE" ]]; then
        echo "※ db:migrate が走ったあとです。DBも戻す場合はバックアップから:"
        echo "  systemctl stop mastodon-web mastodon-sidekiq ${STREAMING_UNITS:-mastodon-streaming@4000}"
        echo "  sudo -u postgres pg_restore --clean --if-exists -d $DB_NAME $BACKUP_FILE"
      else
        echo "※ DBの形の変更が無かったため、今回はバックアップを取っていません(DBは変わっていないはずです)"
      fi
    fi
  fi
  exit "$code"
}
trap on_error ERR

[[ $EUID -eq 0 ]] || { echo "rootで実行してください"; exit 1; }

# ---------------------------------------------------------------
STEP="事前チェック: 取得"
log "$STEP ($REF)"
if ! as_app "git remote get-url felesitas" >/dev/null 2>&1; then
  as_app "git remote add felesitas $FORK_URL"
fi
as_app "git fetch --quiet --tags felesitas"
as_app "git fetch --quiet --tags origin" || true

# ブランチ名ならフォーク側を優先して解決する
SHA="$(as_app "git rev-parse --verify --quiet 'felesitas/$REF^{commit}' || git rev-parse --verify '$REF^{commit}'")"
PREV_SHA="$(as_app "git rev-parse HEAD")"
echo "今: $PREV_SHA"
echo "次: $SHA"

STEP="事前チェック: 作業ツリー"
if [[ -n "$(as_app "git status --porcelain --untracked-files=no")" ]]; then
  echo "~/live に手で変えたファイルがあります。先に片付けてください:"
  as_app "git status --short --untracked-files=no"
  exit 1
fi

STEP="事前チェック: Ruby"
RUBY_VER="$(as_app "git show $SHA:.ruby-version" | tr -d '[:space:]')"
# 「rbenv versions | grep -q」は pipefail のもとで「無い」と誤判定しうるので、実物を直接見る
if as_app "test -x ~/.rbenv/versions/$RUBY_VER/bin/ruby"; then
  echo "Ruby $RUBY_VER: あり"
else
  log "Ruby $RUBY_VER を入れます(数分かかります)"
  as_app "git -C ~/.rbenv/plugins/ruby-build pull --quiet"
  as_app "RUBY_CONFIGURE_OPTS=--with-jemalloc rbenv install $RUBY_VER"
fi

STEP="事前チェック: Node.js"
NODE_NEED="$(as_app "git show $SHA:package.json" | grep -A2 '"engines"' | grep -o '"node": *"[^"]*"' | grep -o '[0-9]\+' | head -1)"
NODE_HAVE="$(node -v | sed 's/^v//; s/\..*//')"
if [[ -n "$NODE_NEED" && "$NODE_HAVE" -lt "$NODE_NEED" ]]; then
  echo "Node.js $NODE_NEED 以上が要ります(今は $NODE_HAVE)。NodeSourceのリポジトリを切り替えてから、もう一度実行してください"
  exit 1
fi
echo "Node.js $NODE_HAVE: OK(要件 >=${NODE_NEED:-?})"
corepack enable

STEP="事前チェック: Redis"
# 必要な版は公式の README(「- **Redis** 7.2+」)から読む
REDIS_NEED="$(as_app "git show $SHA:README.md" | sed -n 's/.*\*\*Redis\*\* \([0-9.]*\)+.*/\1/p')"
REDIS_HAVE="$(redis-cli -h 127.0.0.1 info server 2>/dev/null | tr -d '\r' | sed -n 's/^redis_version://p' || true)"
[[ -n "$REDIS_HAVE" ]] || REDIS_HAVE="$(redis-server --version | sed -n 's/.* v=\([0-9.]*\).*/\1/p')"
if [[ -n "$REDIS_NEED" && -n "$REDIS_HAVE" && "$(printf '%s\n%s\n' "$REDIS_NEED" "$REDIS_HAVE" | sort -V | head -n1)" != "$REDIS_NEED" ]]; then
  echo "Redis $REDIS_NEED 以上が要ります(今は $REDIS_HAVE)。Redisを上げてから、もう一度実行してください"
  exit 1
fi
echo "Redis ${REDIS_HAVE:-?}: OK(要件 >=${REDIS_NEED:-?})"

STEP="事前チェック: 空き容量"
FREE_GB="$(df -BG --output=avail / | tail -1 | tr -dc '0-9')"
echo "空き: ${FREE_GB}GB"
(( FREE_GB >= 5 )) || { echo "空きが5GB未満です"; exit 1; }

STREAMING_UNITS="$(systemctl list-units --plain --no-legend 'mastodon-streaming@*' | awk '{print $1}' | tr '\n' ' ')"
STREAMING_UNITS="${STREAMING_UNITS:-mastodon-streaming@4000}"

# ---------------------------------------------------------------
STEP="DBバックアップ"
log "$STEP"
LABEL="$(as_app "git describe --tags --always $SHA" | tr '/' '-')"
# DBの形が変わらない反映(db/ に差が無く、今のDBに未適用のmigrationも無い)なら、
# 20分ほどかかるバックアップを飛ばす(2026-12-05、本人)。--backup で必ず取る
NEED_BACKUP=1
if [[ "$FORCE_BACKUP" != "--backup" ]] && as_app "git diff --quiet $PREV_SHA $SHA -- db/"; then
  # 調べられなかった時は、取る方に倒す
  if MIGRATE_STATUS="$(as_app "bundle exec rails db:migrate:status" 2>/dev/null)"; then
    PENDING="$(grep -cE '^[[:space:]]*down' <<<"$MIGRATE_STATUS" || true)"
  else
    PENDING="?(調べられませんでした)"
  fi
  if [[ "$PENDING" == "0" ]]; then
    NEED_BACKUP=""
  else
    echo "今のDBに未適用のmigrationがあります: $PENDING 件"
  fi
fi
if [[ -z "$NEED_BACKUP" ]]; then
  echo "db/ に変更が無く、未適用のmigrationも無いので、バックアップは飛ばします(必ず取るなら --backup)"
else
  BACKUP_FILE="$BACKUP_DIR/mastodon-before-$LABEL-$(date +%Y%m%d%H%M).dump"
  # 本番は20分ほどかかるので、30秒ごとに経過と書き出した量を出す
  DUMP_TMP="/tmp/$(basename "$BACKUP_FILE")"
  DB_SIZE="$(sudo -u postgres psql -Atc "select pg_size_pretty(pg_database_size('$DB_NAME'))" 2>/dev/null || echo '?')"
  echo "DBの大きさ: $DB_SIZE(書き出しは圧縮されるので、これより小さくなります)"
  DUMP_START=$SECONDS
  sudo -u postgres pg_dump -Fc -f "$DUMP_TMP" "$DB_NAME" &
  DUMP_PID=$!
  while kill -0 "$DUMP_PID" 2>/dev/null; do
    sleep 30
    kill -0 "$DUMP_PID" 2>/dev/null || break
    printf '  バックアップ中: %d分%02d秒経過、%s 書き出し済み\n' \
      $(((SECONDS - DUMP_START) / 60)) $(((SECONDS - DUMP_START) % 60)) \
      "$(du -h "$DUMP_TMP" 2>/dev/null | cut -f1)"
  done
  wait "$DUMP_PID"
  printf '  バックアップ完了: %d分%02d秒\n' $(((SECONDS - DUMP_START) / 60)) $(((SECONDS - DUMP_START) % 60))
  mv "/tmp/$(basename "$BACKUP_FILE")" "$BACKUP_FILE"
  ls -lh "$BACKUP_FILE"
  # 古いものは BACKUP_KEEP 個だけ残す
  ls -1t "$BACKUP_DIR"/mastodon-before-*.dump 2>/dev/null | tail -n +$((BACKUP_KEEP + 1)) | xargs -r rm -v
fi

# ---------------------------------------------------------------
STEP="checkout"
log "$STEP"
as_app "git checkout --quiet --detach $SHA"

STEP="bundle install"
log "$STEP"
as_app "bundle install --quiet"

STEP="yarn install"
log "$STEP"
as_app "yarn install --immutable"

STEP="db:migrate(post-deploy以外)"
log "$STEP"
MIGRATED=1
as_app "SKIP_POST_DEPLOYMENT_MIGRATIONS=true bundle exec rails db:migrate"

STEP="assets:precompile"
log "$STEP"
as_app "bundle exec rails assets:precompile"

STEP="ソースのリンク(.env.production)"
log "$STEP"
ENV_FILE="$APP_DIR/.env.production"
set_env() {
  if grep -q "^$1=" "$ENV_FILE"; then
    sed -i "s|^$1=.*|$1=$2|" "$ENV_FILE"
  else
    printf '%s=%s\n' "$1" "$2" >> "$ENV_FILE"
  fi
}
set_env GITHUB_REPOSITORY "$FORK_REPO"
set_env SOURCE_TAG "$SHA"

STEP="再起動"
log "$STEP"
systemctl restart mastodon-web mastodon-sidekiq $STREAMING_UNITS

STEP="db:migrate(post-deploy)"
log "$STEP"
as_app "bundle exec rails db:migrate"

# ---------------------------------------------------------------
STEP="動作確認"
log "$STEP"
for unit in mastodon-web mastodon-sidekiq $STREAMING_UNITS; do
  systemctl is-active --quiet "$unit" || { echo "$unit が動いていません"; systemctl status "$unit" --no-pager | tail -20; false; }
  echo "$unit: active"
done

DOMAIN="$(grep '^LOCAL_DOMAIN=' "$ENV_FILE" | cut -d= -f2)"
EXPECTED="$(as_app "git show $SHA:lib/mastodon/version.rb" | awk '/def (major|minor|patch)$/{getline; gsub(/ /,""); v=v (v?".":"") $0} END{print v}')"
# /api/v2/instance はサーバー内で3分ほどキャッシュされ、再起動の直後は前の版を返すことがある。
# 期待の版になるまで最大4分待つ(2026-12-03、5.0.0の本番で誤って失敗扱いになったため)
VERSION=""
CHECK_START=$SECONDS
while :; do
  VERSION="$(curl -fsS -H "Host: $DOMAIN" -H 'X-Forwarded-Proto: https' \
    "http://127.0.0.1:3000/api/v2/instance?nocache=$RANDOM" 2>/dev/null \
    | grep -o '"version":"[^"]*"' | head -1 | cut -d'"' -f4)" || true
  [[ "$VERSION" == "$EXPECTED"* ]] && break
  (( SECONDS - CHECK_START < 240 )) || break
  if (( (SECONDS - CHECK_START) % 30 < 5 )); then
    echo "  待っています(${VERSION:-応答なし}、キャッシュが切れるまで最大4分): $((SECONDS - CHECK_START))秒"
  fi
  sleep 5
done
echo "期待: $EXPECTED / 実際: ${VERSION:-(応答なし)}"
[[ "$VERSION" == "$EXPECTED"* ]] || { echo "版が一致しません"; false; }

trap - ERR
log "完了: $PREV_SHA → $SHA ($LABEL)、全体 $((SECONDS / 60))分$((SECONDS % 60))秒"
echo "バックアップ: ${BACKUP_FILE:-(DBの変更が無いため取っていません)}"
