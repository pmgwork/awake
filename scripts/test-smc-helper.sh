#!/bin/sh
# The test includes the helper source and mocks all device and pmset I/O.
set -eu
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
clang -std=gnu17 -O1 -g -fsanitize=address,undefined -fno-sanitize-recover=all \
    -Wall -Wno-unused-variable awakeTests/SMCHelperControlTests.c \
    -framework CoreFoundation -o "$work/control-tests"
if ! "$work/control-tests" 2>"$work/log"; then
    cat "$work/log" >&2
    exit 1
fi
echo "Fan rollback and closed-lid helper tests passed."
