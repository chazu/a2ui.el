;;; a2ui-canvas.el --- Canvas renderer for A2UI surfaces (Emacs 32) -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Chaz Straney

;; Author: Chaz Straney <chaz.straney@gmail.com>
;; Maintainer: Chaz Straney <chaz.straney@gmail.com>
;; URL: https://github.com/chazu/a2ui.el
;; Keywords: tools, multimedia
;; SPDX-License-Identifier: GPL-3.0-or-later

;; This file is not part of GNU Emacs.

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; The canvas renderer draws a whole A2UI surface as pixels into
;; Emacs 32 canvas images (docs/canvas-renderer.md).  For now this
;; file holds only its loader: the native module that measures text
;; with Pango and paints a draw list with Cairo.
;;
;; The module's source is module/a2ui-canvas-module.c.  Build it with
;; `make canvas-module' in a checkout, or with
;; M-x a2ui-canvas-module-compile, which needs a C compiler,
;; pkg-config, and the development files of Cairo and Pango.  It is
;; written next to this file as a2ui-canvas-module plus
;; `module-file-suffix'.  No Lisp file may have that base name: `load'
;; tries the module suffix before .elc and .el.
;;
;; The module defines these functions.  Sizes are logical pixels,
;; except the W and H of a target, which are device pixels.
;;
;; - (a2ui-canvas-module-version): the interface version.
;; - (a2ui-canvas-measure TEXT FONT WIDTH) => [W H BASELINE LINES].
;;   FONT is a Pango font description string, such as "Sans 13px".
;;   WIDTH 0 means no wrapping.
;; - (a2ui-canvas-index-at TEXT FONT WIDTH X Y) => a character index.
;; - (a2ui-canvas-caret TEXT FONT WIDTH INDEX) => [X Y H].
;; - (a2ui-canvas-paint TARGET W H SCALE OPS &optional CLIP) paints
;;   the draw list OPS, scaled by SCALE.  The ops are listed in the
;;   module's source.
;; - (a2ui-canvas-buffer W H) makes a module-owned pixel buffer, a
;;   target for tests and benchmarks on any Emacs.
;; - (a2ui-canvas-write-png TARGET W H FILE) and
;;   (a2ui-canvas-pixel TARGET X Y) read a target back.
;;
;; A TARGET is a canvas image spec or a module buffer.
;; `a2ui-canvas-available-p' tells whether a frame can show canvases
;; painted by the module.

;;; Code:

(require 'cl-lib)
(require 'a2ui-raster)

(defgroup a2ui-canvas nil
  "The canvas renderer of A2UI surfaces."
  :group 'a2ui
  :prefix "a2ui-canvas-")

;;;; The native module

(defcustom a2ui-canvas-module-auto-load t
  "Whether to load the native canvas module when it has been compiled.
When non-nil, `a2ui-canvas-module-p' loads the module that
`a2ui-canvas-module-compile' or `make canvas-module' wrote, the first
time it is called, if that file exists."
  :type 'boolean
  :group 'a2ui-canvas)

(defcustom a2ui-canvas-module-compile-flags '("-O2" "-fPIC" "-shared")
  "Flags `a2ui-canvas-module-compile' gives the C compiler.
The include directory of emacs-module.h, the flags pkg-config gives
for Cairo and Pango, the output file and the source are added to
them.  emacs-module.h is found as for the raster module: see
`a2ui-raster-module-include-directories'."
  :type '(repeat string)
  :group 'a2ui-canvas)

(defconst a2ui-canvas--module-version 1
  "The interface version the native canvas module must report.
It is A2UI_CANVAS_MODULE_VERSION in module/a2ui-canvas-module.c; a
module built from another version is not used.")

(defconst a2ui-canvas--module-packages '("cairo" "pangocairo")
  "The pkg-config packages the canvas module is built against.")

(defconst a2ui-canvas--directory
  (and (or load-file-name buffer-file-name)
       (file-name-directory (or load-file-name buffer-file-name)))
  "The directory a2ui-canvas was loaded from.")

(defvar a2ui-canvas--module-tried nil
  "Non-nil once the module has been looked for this session.")

;; Defined by module/a2ui-canvas-module.c, once it is loaded.
(declare-function a2ui-canvas-module-version nil ())
(declare-function a2ui-canvas-module-canvas-supported nil ())
(declare-function a2ui-canvas-measure nil (text font width))
(declare-function a2ui-canvas-index-at nil (text font width x y))
(declare-function a2ui-canvas-caret nil (text font width index))
(declare-function a2ui-canvas-paint nil (target w h scale ops &optional clip))
(declare-function a2ui-canvas-buffer nil (w h))
(declare-function a2ui-canvas-write-png nil (target w h file))
(declare-function a2ui-canvas-pixel nil (target x y))

(defun a2ui-canvas--directory ()
  "Return the directory of a2ui's files, which holds module/."
  (or a2ui-canvas--directory
      (let ((file (locate-library "a2ui-canvas")))
        (and file (file-name-directory file)))
      default-directory))

(defun a2ui-canvas-module-file ()
  "Return the file the native canvas module is compiled to, or nil.
It is nil when this Emacs cannot load modules."
  (and (bound-and-true-p module-file-suffix)
       (expand-file-name (concat "a2ui-canvas-module" module-file-suffix)
                         (a2ui-canvas--directory))))

(defun a2ui-canvas-module-load (&optional noerror)
  "Load the compiled canvas module, and return non-nil if it is loaded.
Signal an error when it cannot be loaded, unless NOERROR."
  (or (featurep 'a2ui-canvas-module)
      (let ((file (a2ui-canvas-module-file)))
        (condition-case err
            (cond ((not (and file (fboundp 'module-load)))
                   (error "This Emacs cannot load dynamic modules"))
                  ((not (file-exists-p file))
                   (error "No canvas module at %s; see `a2ui-canvas-module-compile'"
                          file))
                  (t (module-load file)
                     (featurep 'a2ui-canvas-module)))
          (error (unless noerror (signal (car err) (cdr err)))
                 nil)))))

(defun a2ui-canvas-module-p ()
  "Return non-nil when the canvas module is loaded and its version matches.
It is loaded the first time here when `a2ui-canvas-module-auto-load'
is non-nil and the compiled file exists."
  (and (or (featurep 'a2ui-canvas-module)
           (and a2ui-canvas-module-auto-load
                (not a2ui-canvas--module-tried)
                (progn (setq a2ui-canvas--module-tried t)
                       (a2ui-canvas-module-load t))))
       (fboundp 'a2ui-canvas-module-version)
       (eql (a2ui-canvas-module-version) a2ui-canvas--module-version)))

(defun a2ui-canvas-available-p (&optional frame)
  "Return non-nil when FRAME can show surfaces painted by the canvas module.
FRAME defaults to the selected frame.  That needs a graphical
frame, an Emacs with canvas images and `canvas-refresh', and the
canvas module, loaded, of the right version, and built against an
emacs-module.h with canvas support."
  (and (display-graphic-p frame)
       (image-type-available-p 'canvas)
       (fboundp 'canvas-refresh)
       (a2ui-canvas-module-p)
       (a2ui-canvas-module-canvas-supported)
       t))

;;;;; Compiling it

(defun a2ui-canvas--pkg-config-flags ()
  "Return the C flags and libraries of Cairo and Pango, from pkg-config."
  (unless (executable-find "pkg-config")
    (user-error "The canvas module needs pkg-config; install it"))
  (condition-case err
      (split-string-and-unquote
       (mapconcat #'identity
                  (apply #'process-lines "pkg-config" "--cflags" "--libs"
                         a2ui-canvas--module-packages)
                  " "))
    (error (user-error "Pkg-config found no Cairo or Pango development files: %s"
                       (error-message-string err)))))

(declare-function compilation-mode "compile" (&optional name-of-mode))

(defun a2ui-canvas-module-compile ()
  "Compile a2ui's native canvas module, and load it.
The C compiler is $CC, or else cc, gcc or clang.  It gets
`a2ui-canvas-module-compile-flags', the directory of emacs-module.h
\(see `a2ui-raster-module-include-directories'), and the flags of
Cairo and Pango from pkg-config.  The module is written next to
a2ui's Lisp files, named for `module-file-suffix', and loaded.  It
paints canvas images on Emacs 32 and later, when built against
Emacs 32's emacs-module.h.  On older Emacsen it loads, and only
paints into its own buffers.  A module loaded already stays in use
until Emacs restarts."
  (interactive)
  (let* ((output (or (a2ui-canvas-module-file)
                     (user-error "This Emacs cannot load dynamic modules")))
         (dir (a2ui-canvas--directory))
         (source (expand-file-name "module/a2ui-canvas-module.c" dir))
         (cc (or (getenv "CC")
                 (cl-find-if #'executable-find '("cc" "gcc" "clang"))
                 (user-error "No C compiler found: install one, or set CC")))
         (include (or (a2ui-raster-module--include-directory)
                      (user-error "No emacs-module.h found: add its directory to `a2ui-raster-module-include-directories'")))
         (temp (concat output ".new"))
         (command (append (split-string-and-unquote cc)
                          a2ui-canvas-module-compile-flags
                          (list (concat "-I" include) "-o" temp source)
                          (a2ui-canvas--pkg-config-flags)
                          '("-lm")))
         (loaded (featurep 'a2ui-canvas-module)))
    (unless (file-exists-p source)
      (user-error "The module's source is missing: %s" source))
    (require 'compile)
    (with-current-buffer (get-buffer-create "*a2ui canvas module*")
      (let ((inhibit-read-only t)
            (default-directory dir))
        (erase-buffer)
        (compilation-mode)
        (insert (format "Compiling a2ui's canvas module against %s\n"
                        (expand-file-name "emacs-module.h" include))
                (mapconcat #'shell-quote-argument command " ") "\n")
        (unless (eql 0 (apply #'call-process (car command) nil t t (cdr command)))
          (insert "Compilation failed\n")
          (display-buffer (current-buffer))
          (user-error "Compiling a2ui's canvas module failed; see *a2ui canvas module*"))
        ;; Rename over the old file, never write into it: a loaded
        ;; module stays mapped.
        (rename-file temp output t)
        (insert "Compiled " output "\n")))
    (cond (loaded
           (message "Compiled %s; restart Emacs to use the new module" output))
          ((a2ui-canvas-module-load)
           (message "Compiled and loaded %s%s" output
                    (if (a2ui-canvas-module-canvas-supported) ""
                      " (canvases need Emacs 32 and its emacs-module.h)"))))
    output))

(provide 'a2ui-canvas)
;;; a2ui-canvas.el ends here
