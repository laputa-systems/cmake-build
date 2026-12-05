#!/bin/sh
set -eu
case "${1:-}" in
  create|run) action=$1; shift; exec /usr/local/bin/docker "$action" --cpus 4 --memory 8g --memory-swap 8g "$@" ;;
  *) exec /usr/local/bin/docker "$@" ;;
esac
