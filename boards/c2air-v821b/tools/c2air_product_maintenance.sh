#!/bin/sh
set -eu
case ${1:-ncm} in
    ncm) touch /var/lib/ocbm/maintenance ;;
    ocbm) rm -f /var/lib/ocbm/maintenance ;;
    *) echo 'usage: c2air-ocbm-maintenance ncm|ocbm' >&2; exit 2 ;;
esac
sync
