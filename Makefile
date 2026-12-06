# Makefile for a2ui's native modules.
#
# The Lisp package needs no build step: Eldev compiles and tests it.
# This file builds the optional canvas module, which needs a C
# compiler, pkg-config, and the development files of Cairo and Pango.
# When pkg-config also finds gdk-pixbuf-2.0, the module decodes JPEG,
# GIF and WebP images with it (-DA2UI_HAVE_PIXBUF).  Without it, the
# module decodes PNG only.
# When pkg-config finds librsvg-2.0, the module is built with it
# (-DA2UI_HAVE_RSVG) and paints Diagrams' SVG itself; without it, a
# Diagram is a native image between two canvas strips.
#
#   make canvas-module            build a2ui-canvas-module.<suffix>
#   make canvas-module EMACS=...  build against another Emacs
#   make clean                    remove the built module
#
# The module is written next to a2ui's Lisp files, where
# a2ui-canvas.el looks for it.  emacs-module.h is looked for in the
# include directories near the Emacs binary, as excali-mode does.
# Set EMACS_INCLUDE to its directory to override that.  On a machine
# whose default SDK fails to link, pass the SDK in CFLAGS and LDFLAGS,
# for example CFLAGS="-O2 -isysroot /path/to/MacOSX26.sdk".

EMACS ?= emacs
CC ?= cc
PKG_CONFIG ?= pkg-config
CFLAGS ?= -O2
LDFLAGS ?=

# Optional packages, used when pkg-config finds them.
CANVAS_PIXBUF := $(shell $(PKG_CONFIG) --exists gdk-pixbuf-2.0 2>/dev/null && echo gdk-pixbuf-2.0)
CANVAS_RSVG := $(shell $(PKG_CONFIG) --exists librsvg-2.0 2>/dev/null && echo librsvg-2.0)
CANVAS_PACKAGES = cairo pangocairo $(CANVAS_PIXBUF) $(CANVAS_RSVG)
CANVAS_DEFINES = $(if $(CANVAS_PIXBUF),-DA2UI_HAVE_PIXBUF) \
  $(if $(CANVAS_RSVG),-DA2UI_HAVE_RSVG)
CANVAS_SOURCE = module/a2ui-canvas-module.c

# The real path of the Emacs binary, then the include directories of
# up to four of its parents (Homebrew's Emacs.app sits four levels
# below the prefix whose include/ holds emacs-module.h).
EMACS_BIN := $(realpath $(shell command -v $(EMACS)))
EMACS_INCLUDE ?= $(firstword $(foreach up,. .. ../.. ../../.. ../../../..,\
  $(wildcard $(abspath $(dir $(EMACS_BIN))$(up)/include/emacs-module.h))))
EMACS_INCLUDE_DIR = $(patsubst %/,%,$(dir $(EMACS_INCLUDE)))
MODULE_SUFFIX := $(shell $(EMACS) -Q --batch --eval '(princ module-file-suffix)' 2>/dev/null)

CANVAS_MODULE = a2ui-canvas-module$(MODULE_SUFFIX)

.PHONY: canvas-module clean

canvas-module: $(CANVAS_MODULE)

$(CANVAS_MODULE): $(CANVAS_SOURCE)
	@test -n "$(MODULE_SUFFIX)" || \
	  { echo "$(EMACS) cannot load dynamic modules" >&2; exit 1; }
	@test -n "$(EMACS_INCLUDE)" || \
	  { echo "No emacs-module.h near $(EMACS_BIN); set EMACS_INCLUDE" >&2; exit 1; }
	$(CC) $(CFLAGS) -fPIC -shared -I$(EMACS_INCLUDE_DIR) $(CANVAS_DEFINES) \
	  $$($(PKG_CONFIG) --cflags $(CANVAS_PACKAGES)) \
	  -o $@ $< $(LDFLAGS) $$($(PKG_CONFIG) --libs $(CANVAS_PACKAGES)) -lm

clean:
	rm -f a2ui-canvas-module$(MODULE_SUFFIX)
