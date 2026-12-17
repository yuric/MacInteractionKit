#!/bin/sh
set -eu
umask 077

python manage.py migrate --noinput
python manage.py prune

(
    while sleep 3600; do
        python manage.py prune || echo "Pruning failed; will retry in one hour." >&2
    done
) &

exec gunicorn kit.wsgi:application --bind 0.0.0.0:8118 --workers 1 --threads 4 --no-control-socket
