#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
exec sh bootstrap/buildlib-tasks tests/tls/run.xsh "$@"
