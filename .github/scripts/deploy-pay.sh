#!/usr/bin/env bash
set -euo pipefail

STAGE=$1
SITE=/var/www/bb_crm/data/www/pay.bb-crm.com
PARENT=/var/www/bb_crm/data/www
NAME=pay.bb-crm.com
BACKUP_DIR=/var/www/bb_crm/data/pay-deploy-backups

STARTED=0
RESTORE_DIR=""
BACKUP=""

restore_snapshot() {
  local source=$1
  local target=$2

  rsync -a --checksum --no-perms --chmod=u=rwX,go=rX \
    --exclude='/.env' \
    --exclude='/.git' \
    --exclude='/.github' \
    --exclude='/storage' \
    --exclude='/node_modules' \
    --exclude='/public/storage' \
    --exclude='/config/database.php' \
    --exclude='/vendor' \
    --exclude='/bootstrap/cache' \
    "$source/" "$target/" || return 1

  rsync -a --checksum --delete --no-perms --chmod=u=rwX,go=rX \
    "$source/vendor/" "$target/vendor/" || return 1

  rsync -a --checksum --delete --no-perms --chmod=u=rwX,go=rX \
    "$source/bootstrap/cache/" "$target/bootstrap/cache/" || return 1
}

cleanup() {
  local status=$?
  trap - EXIT

  if [ "$status" -ne 0 ] && [ "$STARTED" -eq 1 ]; then
    echo "Помилка деплою: відновлюємо попередні файли..."

    if restore_snapshot "$RESTORE_DIR/$NAME" "$SITE"; then
      echo "Попередні файли відновлено."
      echo "Нові файли поза vendor і кешем могли залишитися."
    else
      echo "ПОМИЛКА ВІДНОВЛЕННЯ."
      echo "Архів: $BACKUP"
      echo "Розпакована копія: $RESTORE_DIR/$NAME"
      RESTORE_DIR=""
    fi
  fi

  if [ -n "$RESTORE_DIR" ]; then
    rm -rf -- "$RESTORE_DIR"
  fi

  exit "$status"
}

trap cleanup EXIT
umask 022

test -f "$SITE/.env"
test -f "$SITE/config/database.php"
test -d "$SITE/vendor"
test -d "$SITE/bootstrap/cache"

# Не допускаємо одночасного запуску двох копій скрипту.
exec 9>"$HOME/.pay-deploy.lock"
flock -n 9 || {
  echo "Інший деплой уже виконується."
  exit 1
}

echo "Готуємо серверні налаштування для збірки..."
cp "$SITE/.env" "$STAGE/.env"
chmod 600 "$STAGE/.env"
cp "$SITE/config/database.php" "$STAGE/config/database.php"

cd "$STAGE"

echo "Встановлюємо PHP-залежності через PHP 8.3..."
/opt/php83/bin/php "$(command -v composer)" install \
  --no-dev \
  --no-interaction \
  --prefer-dist \
  --optimize-autoloader \
  --no-scripts \
  --no-plugins

echo "Встановлюємо npm-залежності..."
npm ci --include=dev --ignore-scripts --no-audit --no-fund

echo "Збираємо production-ресурси..."
CI=true timeout 600s npm run production --ignore-scripts

echo "Готуємо список пакетів Laravel..."
/opt/php83/bin/php artisan package:discover --no-ansi

echo "Створюємо резервну копію перед оновленням..."
umask 077
install -d -m 700 "$BACKUP_DIR"
BACKUP=$(mktemp "$BACKUP_DIR/site-XXXXXXXX.tar.gz")

tar -czf "$BACKUP" \
  --exclude="$NAME/storage" \
  --exclude="$NAME/node_modules" \
  --exclude="$NAME/public/storage" \
  -C "$PARENT" "$NAME"

RESTORE_DIR=$(mktemp -d /var/www/bb_crm/data/pay-restore.XXXXXXXX)
umask 022
tar -xzf "$BACKUP" -C "$RESTORE_DIR"

test -d "$RESTORE_DIR/$NAME/vendor"
test -d "$RESTORE_DIR/$NAME/bootstrap/cache"

echo "Резервна копія: $BACKUP"
echo "Оновлюємо сайт..."

STARTED=1

rsync -a --no-perms --chmod=u=rwX,go=rX \
  --exclude='/.env' \
  --exclude='/.git' \
    --exclude='/.github' \
  --exclude='/.htaccess' \
  --exclude='/storage' \
  --exclude='/node_modules' \
  --exclude='/public/storage' \
  --exclude='/config/database.php' \
  --exclude='/bootstrap/cache/config.php' \
  "$STAGE/" "$SITE/"

echo "Очищаємо кеш маршрутів і скомпільованих шаблонів..."

rm -f \
  "$SITE/bootstrap/cache/routes.php" \
  "$SITE/bootstrap/cache/routes-"*.php \
  "$SITE/bootstrap/cache/events.php"

if [ -d "$SITE/storage/framework/views" ]; then
  find "$SITE/storage/framework/views" -maxdepth 1 -type f -name '*.php' -delete
fi

echo "Перевіряємо відповідь сайту..."

OK=0

for attempt in 1 2 3; do
  STATUS=$(curl -sS -o /dev/null -w '%{http_code}' \
    --max-time 15 https://pay.bb-crm.com/billiards || true)

  echo "Спроба $attempt: HTTP $STATUS"

  case "$STATUS" in
    2*|3*) OK=1; break ;;
  esac

  sleep 2
done

if [ "$OK" -ne 1 ]; then
  echo "Сайт не пройшов HTTP-перевірку."
  exit 1
fi

STARTED=0
echo "Деплой завершено. Сайт відповідає."
