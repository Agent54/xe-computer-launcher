#!/bin/sh
set -eu
runtime="$(cd "$(dirname "$0")" && pwd)"
umask 077
# The VM entrypoint owns this process. /run is private to the workload, and
# stdout/stderr go to its console for the host's existing log collector.
exec "$runtime/compose-relay" -socket /run/xe/compose-relay.sock
