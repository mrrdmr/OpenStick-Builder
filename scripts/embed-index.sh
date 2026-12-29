#!/bin/sh
# Embed index.html into a C header: escape backslashes and quotes, quote each
# line, keep the \n.  Used by the standalone build (net-web/build.sh) and by
# the image build (scripts/build_net_web.sh).
#   usage: embed-index.sh <index.html> <output-header>
set -e
IN=$1
OUT=$2
{
    printf 'static const char INDEX_HTML[] ='
    sed 's/\\/\\\\/g; s/"/\\"/g; s/$/\\n"/; s/^/ "/' "$IN"
    printf ' "";\n'
} > "$OUT"
