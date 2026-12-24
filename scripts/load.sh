#!/usr/bin/env bash
# Generates traffic against the app through a port-forward, for the dashboards
# and the demo. Usage: scripts/load.sh [dev|production]. Ctrl+C stops it.
#
# dev gets reads and writes; every item created is deleted again. production
# gets reads only, as in the CD smoke tests (ADR-0009).
set -uo pipefail

ns=${1:-dev}
case $ns in
  dev | production) ;;
  *) echo "usage: $0 [dev|production]" >&2; exit 2 ;;
esac

port=${LOAD_PORT:-18000}
url=http://127.0.0.1:$port
forward=

stop_forward() {
  [ -n "$forward" ] && kill "$forward" 2>/dev/null
  forward=
}
trap stop_forward EXIT
trap 'exit 0' INT TERM

# A port-forward is tied to one pod and is useless once that pod is gone, so it
# is restarted whenever a request gets no answer.
start_forward() {
  stop_forward
  kubectl port-forward -n "$ns" svc/items-api "$port:80" >/dev/null &
  forward=$!
  sleep 2
}

# Prints the status code, or 000 if there was no answer.
status() {
  curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$@"
}

echo "load on $ns (Ctrl+C stops)"
start_forward
while true; do
  code=$(status "$url/items")

  if [ "$ns" = dev ] && [ "$code" != 000 ]; then
    body=$(curl -s --max-time 5 -H 'Content-Type: application/json' \
      -d '{"name":"load"}' "$url/items")
    id=$(printf '%s' "$body" | sed -nE 's/.*"id": *([0-9]+).*/\1/p')
    [ -n "$id" ] && status -X DELETE "$url/items/$id" >/dev/null
  fi

  case $code in
    200) ;;
    000) echo "$(date +%T) no answer, restarting the port-forward"; start_forward ;;
    *) echo "$(date +%T) GET /items returned $code" ;;
  esac
  sleep 0.5
done
