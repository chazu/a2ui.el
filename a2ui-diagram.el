;;; a2ui-diagram.el --- Graphviz diagrams for A2UI, drawn by a sandboxed dot -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Chaz Straney

;; Author: Chaz Straney <chaz.straney@gmail.com>
;; Maintainer: Chaz Straney <chaz.straney@gmail.com>
;; URL: https://github.com/chazu/a2ui.el
;; Keywords: tools, comm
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

;; The engine behind the Diagram component (DESIGN.md, "Diagram"):
;; Graphviz DOT source drawn by `dot' as SVG with a client-side image
;; map.  The component itself is in a2ui-emacs.el.
;;
;; - `a2ui-diagram-validate' refuses what `dot' must not do: read
;;   files (image, shapefile, imagepath, fontpath, stylesheet, epsf
;;   and custom shapes, <IMG> in HTML labels), put links in the output,
;;   or change the coordinates the map relies on.  It scans DOT's
;;   tokens, so a label that merely mentions "image" passes.
;; - `a2ui-diagram-get' returns a drawn diagram from the cache, or
;;   starts `dot' and calls back when it is done.  `dot' runs through
;;   `make-process' (no shell) in a fresh temporary directory, with
;;   SERVER_NAME set, which makes Graphviz refuse every file load, and
;;   GV_FILE_PATH unset, since current Graphviz exits when it is set.
;;   A run is killed after `a2ui-diagram-timeout' seconds, at most
;;   `a2ui-diagram-max-processes' run at once, and results and errors
;;   are cached by a hash of the source and the theme arguments.
;; - `a2ui-diagram-theme-args' turns a chart theme into dot's default
;;   graph, node and edge attributes, `a2ui-diagram-svg' sizes the SVG
;;   and outlines a focused node, and `a2ui-diagram-image-map' scales
;;   the node areas into an image `:map'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'seq)
(require 'a2ui-chart)

(defgroup a2ui-diagram nil
  "Graphviz diagrams drawn by dot."
  :group 'a2ui
  :prefix "a2ui-diagram-")

(defcustom a2ui-diagram-dot-program "dot"
  "The Graphviz dot program, found with `executable-find'."
  :type 'string)

(defcustom a2ui-diagram-max-source 100000
  "Most characters of DOT source a Diagram accepts."
  :type 'natnum)

(defcustom a2ui-diagram-timeout 10
  "Seconds `dot' may run before it is killed."
  :type 'number)

(defcustom a2ui-diagram-max-output (* 5 1024 1024)
  "Most bytes of SVG `dot' may write."
  :type 'natnum)

(defcustom a2ui-diagram-max-processes 2
  "Most `dot' processes running at once; the rest queue in order."
  :type 'natnum)

(defcustom a2ui-diagram-cache-size 50
  "How many drawn diagrams, or their errors, are kept."
  :type 'natnum)

(defconst a2ui-diagram-missing-message
  "Diagram cannot be drawn: Graphviz is not installed on the user's machine; show the structure another way (Table, List or Code)"
  "The error the agent gets when `dot' is not installed.")

(defconst a2ui-diagram-missing-text
  "Graphviz `dot' is not installed, so this diagram cannot be drawn."
  "What a Diagram shows when `dot' is not installed.")

;;;; Validation

(defconst a2ui-diagram--file-attributes
  '("image" "imagepath" "shapefile" "fontpath" "stylesheet")
  "Graphviz attributes that read files, or say where files are found.")

(defconst a2ui-diagram--link-attributes
  (cl-loop for prefix in '("" "edge" "head" "tail" "label")
           append (mapcar (lambda (name) (concat prefix name)) '("url" "href" "target")))
  "Graphviz attributes that put links in the output, downcased.")

(defconst a2ui-diagram--geometry-attributes
  '("dpi" "resolution" "rotate" "landscape")
  "Graphviz attributes that change the size or orientation of the drawing.")

(defconst a2ui-diagram--numeral
  "\\`-?\\(?:\\.[0-9]+\\|[0-9]+\\(?:\\.[0-9]*\\)?\\)\\'"
  "A DOT numeral.")

(defun a2ui-diagram--tokens (source)
  "Return the DOT tokens of SOURCE as (TYPE TEXT LINE), in order.
TYPE is `id' (a bare name or numeral), `string' (a quoted string,
unescaped and joined across +), `html' (the text inside <...>),
`edgeop' or `punct'.  Comments, and lines starting with #, are
skipped.  LINE is where the token starts, from 1."
  (let ((i 0) (n (length source)) (line 1) (bol t) (join nil) tokens)
    (cl-flet* ((peek (&optional k) (let ((j (+ i (or k 0)))) (and (< j n) (aref source j))))
               (newline () (cl-incf line) (setq bol t))
               (skip-to-eol () (while (and (< i n) (/= (aref source i) ?\n)) (cl-incf i))))
      (while (< i n)
        (let ((ch (aref source i)))
          (cond
           ((eq ch ?\n) (newline) (cl-incf i))
           ((memq ch '(?\s ?\t ?\r ?\f ?\v)) (cl-incf i))
           ((and bol (eq ch ?#)) (skip-to-eol))
           ((and (eq ch ?/) (eq (peek 1) ?/)) (skip-to-eol))
           ((and (eq ch ?/) (eq (peek 1) ?*))
            (cl-incf i 2)
            (while (and (< i n) (not (and (eq (aref source i) ?*) (eq (peek 1) ?/))))
              (when (eq (aref source i) ?\n) (newline))
              (cl-incf i))
            (setq i (min n (+ i 2)) bol nil))
           (t
            (setq bol nil)
            (cond
             ((eq ch ?\")
              (let ((start line) (chars nil))
                (cl-incf i)
                (while (and (< i n) (not (eq (aref source i) ?\")))
                  (let ((c (aref source i)))
                    (cond ((and (eq c ?\\) (eq (peek 1) ?\")) (push ?\" chars) (cl-incf i 2))
                          ((and (eq c ?\\) (eq (peek 1) ?\n)) (cl-incf line) (cl-incf i 2))
                          (t (when (eq c ?\n) (cl-incf line))
                             (push c chars) (cl-incf i)))))
                (cl-incf i)
                (let ((text (concat (nreverse chars))))
                  (if (and join (eq (car (car tokens)) 'string))
                      (setcar tokens (list 'string (concat (nth 1 (car tokens)) text)
                                           (nth 2 (car tokens))))
                    (push (list 'string text start) tokens)))
                (setq join nil)))
             ((eq ch ?<)
              (let ((start line) (depth 0) (from (1+ i)))
                (while (and (< i n) (progn (pcase (aref source i)
                                             (?< (cl-incf depth))
                                             (?> (cl-decf depth))
                                             (?\n (cl-incf line)))
                                           (cl-incf i)
                                           (> depth 0))))
                (push (list 'html (substring source from (max from (1- i))) start) tokens)))
             ((and (eq ch ?-) (memq (peek 1) '(?> ?-)))
              (push (list 'edgeop (substring source i (+ i 2)) line) tokens)
              (cl-incf i 2))
             ((or (eq ch ?_) (eq ch ?.) (eq ch ?-)
                  (and (>= ch ?a) (<= ch ?z)) (and (>= ch ?A) (<= ch ?Z))
                  (and (>= ch ?0) (<= ch ?9)) (>= ch 128))
              (let ((start i))
                (cl-incf i)
                (while (and (< i n)
                            (let ((c (aref source i)))
                              (or (eq c ?_) (eq c ?.) (>= c 128)
                                  (and (>= c ?a) (<= c ?z)) (and (>= c ?A) (<= c ?Z))
                                  (and (>= c ?0) (<= c ?9)))))
                  (cl-incf i))
                (push (list 'id (substring source start i) line) tokens)))
             ((and (eq ch ?+) (eq (car (car tokens)) 'string))
              (setq join t)
              (cl-incf i))
             (t
              (push (list 'punct (string ch) line) tokens)
              (cl-incf i))))))))
    (nreverse tokens)))

(defun a2ui-diagram--check-tokens (tokens)
  "Return messages about what TOKENS ask Graphviz to do and must not."
  (let (problems)
    (cl-flet ((refuse (line format-string &rest args)
                (push (format "line %d: %s" line (apply #'format format-string args)) problems)))
      (cl-loop
       for (tok next value) on tokens
       do (pcase-let ((`(,type ,text ,line) tok))
            (when (and (eq type 'html) (string-match-p "<[ \t\n]*img\\b" (downcase (concat "<" text))))
              (refuse line "<IMG> in HTML labels is not allowed: it reads files"))
            (when (and (eq type 'html)
                       (string-match-p "\\b\\(href\\|url\\|target\\)[ \t\n]*=" (downcase text)))
              (refuse line "Graphviz attribute \"HREF\" is not allowed: links are not followed; clicking a node sends the action with context.nodeId"))
            (when (and (memq type '(id string))
                       (eq (car next) 'punct) (equal (nth 1 next) "="))
              (let ((name (downcase text))
                    (val (and value (memq (car value) '(id string html)) (nth 1 value))))
                (cond
                 ((member name a2ui-diagram--file-attributes)
                  (refuse line "Graphviz attribute %S is not allowed: it reads files; draw with labels, shapes and colours instead" text))
                 ((member name a2ui-diagram--link-attributes)
                  (refuse line "Graphviz attribute %S is not allowed: links are not followed; clicking a node sends the action with context.nodeId" text))
                 ((or (member name a2ui-diagram--geometry-attributes)
                      (and (equal name "orientation") val
                           (not (string-match-p a2ui-diagram--numeral (string-trim val)))))
                  (refuse line "Graphviz attribute %S is not allowed: the client sets the size and orientation" text))
                 ((and (equal name "shape") val (member (downcase (string-trim val)) '("epsf" "custom")))
                  (refuse line "Graphviz shape %S is not allowed: it reads a file" val))))))))
    (nreverse problems)))

(defun a2ui-diagram-validate (source &optional language)
  "Return (PATH . MESSAGE) pairs for what is wrong with a Diagram.
SOURCE is its DOT source, or nil when it is not known yet, and
LANGUAGE its language, nil meaning \"dot\".  PATH is relative to the
component: \"/language\" or \"/source\"."
  (append
   (when (and language (not (equal language "dot")))
     (list (cons "/language" (format "language %S is not supported yet; use \"dot\" (Graphviz)"
                                     (if (stringp language) language (format "%s" language))))))
   (when (stringp source)
     (if (> (length source) a2ui-diagram-max-source)
         (list (cons "/source" (format "Diagram source is %d characters; at most %d"
                                       (length source) a2ui-diagram-max-source)))
       (mapcar (lambda (message) (cons "/source" message))
               (a2ui-diagram--check-tokens (a2ui-diagram--tokens source)))))))

;;;; Theme

(defun a2ui-diagram-theme-args (theme &optional family points)
  "Return dot's default attributes for THEME, a chart theme, as arguments.
FAMILY is the font family, and POINTS the font size in points; either
may be nil.  The source's own attributes override these."
  (let* ((fg (plist-get theme :fg))
         (axis (plist-get theme :axis))
         (edge (a2ui-chart--hex (a2ui-chart--mix (a2ui-chart--rgb fg)
                                                 (a2ui-chart--rgb (plist-get theme :bg)) 0.7))))
    (append
     (list "-Gdpi=72" "-NURL=\\N" "-Gbgcolor=transparent")
     (when (and (stringp family) (not (string-empty-p family)))
       (mapcar (lambda (k) (format "-%sfontname=%s" k family)) '("G" "N" "E")))
     (when (numberp points)
       (mapcar (lambda (k) (format "-%sfontsize=%s" k (a2ui-chart--clean points))) '("G" "N" "E")))
     (mapcar (lambda (k) (format "-%sfontcolor=%s" k fg)) '("G" "N" "E"))
     (list (concat "-Ncolor=" fg) (concat "-Ecolor=" edge) (concat "-Gcolor=" axis)))))

;;;; Running dot

(defvar a2ui-diagram--cache (make-hash-table :test 'equal)
  "Cache key -> entry: (:svg :areas :width :height) or (:error :shown).")

(defvar a2ui-diagram--lru nil
  "Cache keys, the most recently used first.")

(defvar a2ui-diagram--jobs (make-hash-table :test 'equal)
  "Cache key -> job plist of a run queued or under way.")

(defvar a2ui-diagram--queue nil
  "Cache keys of jobs waiting for a process, oldest first.")

(defvar a2ui-diagram--running 0
  "How many `dot' processes run now.")

(defvar a2ui-diagram--found nil
  "(TIME PROGRAM PATH) of the last `executable-find' of `dot'.")

(defvar a2ui-diagram-runs 0
  "How many `dot' processes have been started, for tests.")

(defun a2ui-diagram-clear-cache ()
  "Forget every drawn diagram, and where `dot' was found."
  (clrhash a2ui-diagram--cache)
  (setq a2ui-diagram--lru nil a2ui-diagram--found nil))

(defun a2ui-diagram-program ()
  "Return the absolute file name of `dot', or nil when there is none.
The answer is kept for 60 seconds."
  (pcase-let ((`(,time ,program ,path) a2ui-diagram--found))
    (if (and time (equal program a2ui-diagram-dot-program) (< (- (float-time) time) 60))
        path
      (let ((path (executable-find a2ui-diagram-dot-program)))
        (setq a2ui-diagram--found (list (float-time) a2ui-diagram-dot-program path))
        path))))

(defun a2ui-diagram-key (source args)
  "Return the cache key of SOURCE drawn with dot ARGS."
  (secure-hash 'sha1 (encode-coding-string (string-join (cons source args) "\0") 'utf-8)))

(defun a2ui-diagram-command (program args)
  "Return the command that runs PROGRAM with theme ARGS in its directory."
  (append (list program) args
          '("-Tsvg" "-o" "out.svg" "-Tcmapx" "-o" "out.map" "input.dot")))

(defun a2ui-diagram-environment ()
  "Return `process-environment' as `dot' gets it.
SERVER_NAME makes Graphviz refuse to load any file.  GV_FILE_PATH is
unset: since Graphviz 6.0.1, `dot' exits when it is set."
  (append '("SERVER_NAME=a2ui.el" "GV_FILE_PATH")
          (seq-remove (lambda (e) (string-match-p "\\`\\(?:GV_FILE_PATH\\|SERVER_NAME\\)\\(?:=\\|\\'\\)" e))
                      process-environment)))

(defun a2ui-diagram--remember (key entry)
  "Cache ENTRY as KEY, dropping the least recently used past the limit."
  (puthash key entry a2ui-diagram--cache)
  (setq a2ui-diagram--lru (cons key (delete key a2ui-diagram--lru)))
  (while (> (length a2ui-diagram--lru) (max 1 a2ui-diagram-cache-size))
    (remhash (car (last a2ui-diagram--lru)) a2ui-diagram--cache)
    (setq a2ui-diagram--lru (butlast a2ui-diagram--lru)))
  entry)

(defun a2ui-diagram-get (source args &optional waiter callback)
  "Return SOURCE drawn by `dot' with theme ARGS, or nil while it is drawn.
The result is a plist: (:svg TEXT :areas AREAS :width W :height H),
W by H being the SVG's viewBox and AREAS the nodes' areas in its
units (see `a2ui-diagram-parse-map'), or (:error MESSAGE :shown TEXT),
MESSAGE being for the agent and TEXT for the user.  A source that
`a2ui-diagram-validate' refuses is an error without running `dot'.

When nil is returned, `dot' has been started or queued, and CALLBACK
is called with no arguments once the result is cached.  WAITER, any
value, keeps one callback per waiter for the same drawing."
  (let ((key (a2ui-diagram-key source args)))
    (cond
     ((let ((problems (a2ui-diagram-validate source)))
        (when problems
          (let ((message (cdr (car problems))))
            (list :error message :shown message)))))
     ((not (a2ui-diagram-program))
      (list :error a2ui-diagram-missing-message :shown a2ui-diagram-missing-text :missing t))
     ((gethash key a2ui-diagram--cache)
      (setq a2ui-diagram--lru (cons key (delete key a2ui-diagram--lru)))
      (gethash key a2ui-diagram--cache))
     (t
      (let ((job (gethash key a2ui-diagram--jobs)))
        (unless job
          (setq job (list :source source :args args :callbacks nil))
          (puthash key job a2ui-diagram--jobs)
          (setq a2ui-diagram--queue (append a2ui-diagram--queue (list key))))
        (when callback
          (setf (alist-get waiter (plist-get job :callbacks) nil nil #'equal) callback)
          (puthash key job a2ui-diagram--jobs)))
      (a2ui-diagram--next)
      nil))))

(defun a2ui-diagram--next ()
  "Start queued jobs while fewer than `a2ui-diagram-max-processes' run."
  (while (and a2ui-diagram--queue (< a2ui-diagram--running (max 1 a2ui-diagram-max-processes)))
    (let ((key (pop a2ui-diagram--queue)))
      (when-let* ((job (gethash key a2ui-diagram--jobs)))
        (cl-incf a2ui-diagram--running)
        (condition-case err
            (a2ui-diagram--start key (plist-get job :source) (plist-get job :args))
          (error (a2ui-diagram--finish key (list :error (format "dot could not run: %s" (error-message-string err))
                                                 :shown (format "dot could not run: %s" (error-message-string err))))))))))

(defun a2ui-diagram--start (key source args)
  "Run `dot' on SOURCE with ARGS for cache KEY.
It runs in a fresh temporary directory, deleted when it ends, and is
killed after `a2ui-diagram-timeout' seconds; `a2ui-diagram--finish'
gets the result."
  (let* ((dir (file-name-as-directory (make-temp-file "a2ui-dot-" t)))
         (program (or (a2ui-diagram-program) (error "Graphviz dot is not installed")))
         (buffer (generate-new-buffer " *a2ui-dot*"))
         (timed-out nil)
         process timer)
    (let ((coding-system-for-write 'utf-8-unix))
      (write-region source nil (expand-file-name "input.dot" dir) nil 'silent))
    (cl-incf a2ui-diagram-runs)
    (let ((default-directory dir)
          (process-environment (a2ui-diagram-environment)))
      (setq process
            (make-process
             :name "a2ui-dot"
             :buffer buffer
             ;; dot writes its outputs to files, so the buffer holds
             ;; only what it says on stderr.
             :command (a2ui-diagram-command program args)
             :connection-type 'pipe
             :noquery t
             :coding 'utf-8
             :sentinel
             (lambda (proc _event)
               (unless (process-live-p proc)
                 (when timer (cancel-timer timer))
                 (let ((entry
                        (unwind-protect
                            (condition-case err
                                (a2ui-diagram--result proc dir timed-out)
                              (error (let ((m (format "dot's output could not be read: %s"
                                                      (error-message-string err))))
                                       (list :error m :shown m))))
                          (when (buffer-live-p buffer) (kill-buffer buffer))
                          (ignore-errors (delete-directory dir t)))))
                   (a2ui-diagram--finish key entry)))))))
    (setq timer (run-at-time a2ui-diagram-timeout nil
                             (lambda ()
                               (when (process-live-p process)
                                 (setq timed-out t)
                                 (delete-process process)))))
    process))

(defun a2ui-diagram--result (process dir timed-out)
  "Return the cache entry for PROCESS, which ran in DIR and has ended.
TIMED-OUT is non-nil when it was killed for taking too long."
  (let ((svg-file (expand-file-name "out.svg" dir))
        (map-file (expand-file-name "out.map" dir)))
    (cond
     (timed-out
      (let ((m (format "dot took longer than %s seconds; simplify the graph"
                       (a2ui-chart--clean a2ui-diagram-timeout))))
        (list :error m :shown m)))
     ((not (and (eq (process-status process) 'exit) (zerop (process-exit-status process))))
      (let ((stderr (if (buffer-live-p (process-buffer process))
                        (with-current-buffer (process-buffer process) (buffer-string))
                      "")))
        (list :error (concat "dot failed: "
                             (truncate-string-to-width
                              (string-trim (replace-regexp-in-string "[ \t\n\r]+" " " stderr)) 500))
              :shown (concat "dot failed:\n"
                             (string-join (seq-take (split-string (string-trim-right stderr) "\n") 20)
                                          "\n")))))
     ((not (file-exists-p svg-file))
      (list :error "dot wrote no SVG" :shown "dot wrote no SVG"))
     ((> (file-attribute-size (file-attributes svg-file)) a2ui-diagram-max-output)
      (let ((m (format "dot's SVG is %d bytes; at most %d; simplify the graph"
                       (file-attribute-size (file-attributes svg-file)) a2ui-diagram-max-output)))
        (list :error m :shown m)))
     (t
      (let* ((svg (with-temp-buffer
                    (let ((coding-system-for-read 'utf-8))
                      (insert-file-contents svg-file))
                    (buffer-string)))
             (map (if (file-exists-p map-file)
                      (with-temp-buffer
                        (let ((coding-system-for-read 'utf-8))
                          (insert-file-contents map-file))
                        (buffer-string))
                    ""))
             (box (a2ui-diagram-view-box svg)))
        (if box
            (list :svg svg :areas (a2ui-diagram-parse-map map) :width (car box) :height (cdr box))
          (list :error "dot's SVG has no viewBox" :shown "dot's SVG has no viewBox")))))))

(defun a2ui-diagram--finish (key entry)
  "Cache ENTRY for KEY, start the next job and call KEY's callbacks."
  (a2ui-diagram--remember key entry)
  (let ((job (gethash key a2ui-diagram--jobs)))
    (remhash key a2ui-diagram--jobs)
    (setq a2ui-diagram--queue (delete key a2ui-diagram--queue))
    (setq a2ui-diagram--running (max 0 (1- a2ui-diagram--running)))
    (a2ui-diagram--next)
    (dolist (callback (reverse (plist-get job :callbacks)))
      (condition-case err
          (funcall (cdr callback))
        (error (message "a2ui: diagram callback failed: %s" (error-message-string err)))))))

;;;; SVG and image map

(defun a2ui-diagram-view-box (svg)
  "Return (WIDTH . HEIGHT) of SVG's viewBox, or nil."
  (when (string-match "<svg\\b[^>]*?\\bviewBox=\"[-0-9.]+[ ,]+[-0-9.]+[ ,]+\\([0-9.]+\\)[ ,]+\\([0-9.]+\\)\"" svg)
    (let ((w (string-to-number (match-string 1 svg)))
          (h (string-to-number (match-string 2 svg))))
      (and (> w 0) (> h 0) (cons w h)))))

(defun a2ui-diagram--unescape (text)
  "Return TEXT with XML character references and entities replaced."
  (replace-regexp-in-string
   "&\\(#x[0-9a-fA-F]+\\|#[0-9]+\\|lt\\|gt\\|amp\\|quot\\|apos\\);"
   (lambda (m)
     (let ((name (match-string 1 m)))
       (pcase name
         ("lt" "<") ("gt" ">") ("amp" "&") ("quot" "\"") ("apos" "'")
         (_ (string (if (string-prefix-p "#x" name)
                        (string-to-number (substring name 2) 16)
                      (string-to-number (substring name 1))))))))
   text t t))

(defun a2ui-diagram-parse-map (text)
  "Return the node areas in TEXT, dot's -Tcmapx output, in order.
Each is a plist (:id ID :title TITLE :shape SHAPE): ID is the area's
href, which is the node's name, TITLE its tooltip, and SHAPE an image
map shape in the SVG's viewBox units, (rect (X0 . Y0) . (X1 . Y1)),
\(circle (X . Y) . R) or (poly . [X0 Y0 ...]).  Areas without an
href, those of edges and clusters, are left out."
  (let ((start 0) areas)
    (while (string-match "<area\\b\\([^>]*?\\)/?>" text start)
      (setq start (match-end 0))
      (let ((attrs (match-string 1 text)) (alist nil) (from 0))
        (while (string-match "\\([a-zA-Z]+\\)=\"\\([^\"]*\\)\"" attrs from)
          (push (cons (downcase (match-string 1 attrs))
                      (a2ui-diagram--unescape (match-string 2 attrs)))
                alist)
          (setq from (match-end 0)))
        (let* ((href (cdr (assoc "href" alist)))
               (coords (mapcar #'string-to-number
                               (split-string (or (cdr (assoc "coords" alist)) "") "[ ,]+" t)))
               (shape (pcase (cdr (assoc "shape" alist))
                        ("rect" (and (= (length coords) 4)
                                     (cons 'rect (cons (cons (nth 0 coords) (nth 1 coords))
                                                       (cons (nth 2 coords) (nth 3 coords))))))
                        ("circle" (and (= (length coords) 3)
                                       (cons 'circle (cons (cons (nth 0 coords) (nth 1 coords))
                                                           (nth 2 coords)))))
                        ("poly" (and (>= (length coords) 6) (cl-evenp (length coords))
                                     (cons 'poly (vconcat coords)))))))
          (when (and href shape)
            (push (list :id href :title (or (cdr (assoc "title" alist)) href) :shape shape)
                  areas)))))
    (nreverse areas)))

(defun a2ui-diagram-scale-shape (shape k)
  "Return image map SHAPE with its coordinates multiplied by K, rounded."
  (let ((r (lambda (v) (round (* v k)))))
    (pcase shape
      (`(rect (,x0 . ,y0) . (,x1 . ,y1))
       (cons 'rect (cons (cons (funcall r x0) (funcall r y0)) (cons (funcall r x1) (funcall r y1)))))
      (`(circle (,x . ,y) . ,radius)
       (cons 'circle (cons (cons (funcall r x) (funcall r y)) (funcall r radius))))
      (`(poly . ,points) (cons 'poly (vconcat (mapcar r points)))))))

(defun a2ui-diagram-image-map (areas k)
  "Return AREAS scaled by K as an image `:map'.
Every area has the id `a2ui-diagram', its title as `help-echo' and a
hand pointer."
  (mapcar (lambda (area)
            (list (a2ui-diagram-scale-shape (plist-get area :shape) k) 'a2ui-diagram
                  (list 'help-echo (plist-get area :title) 'pointer 'hand)))
          areas))

(defun a2ui-diagram--polygon-points (shape)
  "Return SHAPE's outline as an SVG points string."
  (let ((points
         (pcase shape
           (`(rect (,x0 . ,y0) . (,x1 . ,y1)) (list x0 y0 x1 y0 x1 y1 x0 y1))
           (`(circle (,x . ,y) . ,radius)
            (cl-loop for i below 24
                     for a = (/ (* 2 float-pi i) 24)
                     append (list (+ x (* radius (cos a))) (+ y (* radius (sin a))))))
           (`(poly . ,points) (append points nil)))))
    (mapconcat (lambda (v) (format "%s" (a2ui-chart--clean (/ (round (* v 100)) 100.0))))
               points " ")))

(defun a2ui-diagram-svg (entry width height &optional focus colour)
  "Return ENTRY's SVG text shown WIDTH by HEIGHT device pixels.
The root's width and height are rewritten, so the image needs no
scaling.  FOCUS, an area of ENTRY, is outlined 2 pixels wide in
COLOUR."
  (let* ((svg (plist-get entry :svg))
         (start (string-match "<svg\\b[^>]*>" svg))
         (end (match-end 0))
         (tag (match-string 0 svg)))
    (when start
      (dolist (attr (list (cons "width" width) (cons "height" height)))
        (let ((value (format "%s=\"%d\"" (car attr) (cdr attr))))
          (setq tag (if (string-match (format "\\([ \t\n]\\)%s=\"[^\"]*\"" (car attr)) tag)
                        (replace-match (concat "\\1" value) t nil tag)
                      (replace-regexp-in-string "\\`<svg\\b" (concat "<svg " value) tag t t)))))
      (setq svg (concat (substring svg 0 start) tag (substring svg end))))
    (if-let* ((focus focus)
              (close (string-match "</svg>[ \t\n]*\\'" svg)))
        (let ((stroke (/ 2.0 (/ (float width) (plist-get entry :width)))))
          (concat (substring svg 0 close)
                  (format "<polygon fill=\"none\" stroke=\"%s\" stroke-width=\"%s\" points=\"%s\"/>\n"
                          (or colour "#000000") (a2ui-chart--clean (/ (round (* stroke 100)) 100.0))
                          (a2ui-diagram--polygon-points (plist-get focus :shape)))
                  (substring svg close)))
      svg)))

(provide 'a2ui-diagram)
;;; a2ui-diagram.el ends here
