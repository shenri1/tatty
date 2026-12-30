#!/bin/sh
set -e
cd "$(dirname "$0")"

CFLAGS=$(pkg-config --cflags sdl3 freetype2 fontconfig harfbuzz dbus-1 | sed 's/[^ ][^ ]*/-P&/g')
LIBS=$(pkg-config --libs-only-L --libs-only-l sdl3 freetype2 fontconfig harfbuzz dbus-1| sed 's/[^ ][^ ]*/-L&/g')

ldc2 -g -O2 source/*.d source/cdeps.c $CFLAGS $LIBS -L-lutil -of=tatty -od=build
