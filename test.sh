#!/bin/sh
# Builds with the "unittest" blocks enabled and runs only the tests.
set -e
cd "$(dirname "$0")"

CFLAGS=$(pkg-config --cflags sdl3 freetype2 fontconfig | sed 's/[^ ][^ ]*/-P&/g')
LIBS=$(pkg-config --libs-only-L --libs-only-l sdl3 freetype2 fontconfig | sed 's/[^ ][^ ]*/-L&/g')

ldc2 -g -unittest source/*.d source/cdeps.c $CFLAGS $LIBS -L-lutil -of=build/tests -od=build/test-obj
./build/tests
