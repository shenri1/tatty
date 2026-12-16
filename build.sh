#!/bin/sh
set -e
cd "$(dirname "$0")"

# ldc2 needs -P before C preprocessor flags and -L before linker flags
CFLAGS=$(pkg-config --cflags sdl3 freetype2 fontconfig | sed 's/[^ ][^ ]*/-P&/g')
LIBS=$(pkg-config --libs-only-L --libs-only-l sdl3 freetype2 fontconfig | sed 's/[^ ][^ ]*/-L&/g')

ldc2 -g -O2 source/*.d source/cdeps.c $CFLAGS $LIBS -L-lutil -of=tatty -od=build
