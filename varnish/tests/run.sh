#!/bin/sh
# Builds the varnish image from this checkout and runs the varnishtests in this
# directory against shopware.vcl. The backend host "webserver" resolves to
# 127.0.0.2, where the vtc servers listen. tests/acls.vcl stands in for the
# acls a Shopware project mounts.
# Usage: varnish/tests/run.sh [test name without .vtc]
set -eu
dir=$(cd "$(dirname "$0")/.." && pwd)
image=$(docker build -q --target varnish "$dir")
docker run --rm --user root --add-host webserver:127.0.0.2 \
  -v "$dir/tests:/vtc:ro" \
  -v "$dir/tests/acls.vcl:/etc/varnish/includes/acls.vcl:ro" \
  --entrypoint sh "$image" \
  -c 'rc=0; for f in /vtc/${1:-*}.vtc; do varnishtest -q "$f" && echo "passed $f" || rc=1; done; exit $rc' sh "$@"
