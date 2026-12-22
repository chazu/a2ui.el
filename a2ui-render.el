;;; a2ui-render.el --- Renderer-neutral A2UI component logic -*- lexical-binding: t; -*-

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

;; What a component means, apart from how a renderer draws it.  The
;; vui renderer (`a2ui-vui') calls these helpers, and so can any other
;; renderer, so a component behaves the same whichever one draws it:
;;
;; - keys, visibility, child ids and template scopes;
;; - display strings, labels, icons and the simple Markdown of Text;
;; - which check failures an input shows, and when;
;; - writes to the data model on the user's behalf;
;; - the rule for where a Modal's trigger shows;
;; - values of ChoicePicker, Slider and DateTimeInput;
;; - which renderer shows a surface.
;;
;; Nothing here needs vui.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'a2ui-core)

;;;; Faces

(defface a2ui-heading-1 '((t :inherit (outline-1 bold) :height 1.3))
  "Face for h1 Text." :group 'a2ui)
(defface a2ui-heading-2 '((t :inherit (outline-2 bold) :height 1.2))
  "Face for h2 Text." :group 'a2ui)
(defface a2ui-heading-3 '((t :inherit (outline-3 bold) :height 1.1))
  "Face for h3 Text." :group 'a2ui)
(defface a2ui-heading-4 '((t :inherit (outline-4 bold)))
  "Face for h4 Text." :group 'a2ui)
(defface a2ui-heading-5 '((t :inherit (outline-5 bold)))
  "Face for h5 Text." :group 'a2ui)
(defface a2ui-caption '((t :inherit shadow))
  "Face for caption Text." :group 'a2ui)
(defface a2ui-code '((t :inherit (fixed-pitch font-lock-constant-face)))
  "Face for inline code in Text." :group 'a2ui)
(defface a2ui-link '((t :inherit link))
  "Face for links in Text." :group 'a2ui)
(defface a2ui-quote '((t :inherit shadow))
  "Face for block quotes in Markdown." :group 'a2ui)

(defface a2ui-tone-success '((t :inherit success))
  "Face for text and gauges an agent marks as a success." :group 'a2ui)

(defface a2ui-tone-warning '((t :inherit warning))
  "Face for text and gauges an agent marks as a warning." :group 'a2ui)

(defface a2ui-tone-error '((t :inherit error))
  "Face for text and gauges an agent marks as an error." :group 'a2ui)

(defface a2ui-tone-muted '((t :inherit shadow))
  "Face for text and gauges an agent marks as muted." :group 'a2ui)

(defun a2ui-render-tone-face (tone)
  "Return the face for TONE, a string from an agent, or nil."
  (pcase tone
    ("success" 'a2ui-tone-success) ("warning" 'a2ui-tone-warning)
    ("error" 'a2ui-tone-error) ("muted" 'a2ui-tone-muted)))

(defun a2ui-render-variant-face (variant)
  "Return the face for Text VARIANT, or nil for body text."
  (pcase variant
    ("h1" 'a2ui-heading-1) ("h2" 'a2ui-heading-2) ("h3" 'a2ui-heading-3)
    ("h4" 'a2ui-heading-4) ("h5" 'a2ui-heading-5)
    ("caption" 'a2ui-caption)))

;;;; Components and children

(defun a2ui-render-key (component scope)
  "Return a key that names COMPONENT rendered in SCOPE.
Renderers use it to keep the state of one component instance, such
as a selected tab, across renders."
  (concat (gethash "id" component) "@" (or scope "")))

(defun a2ui-render-visible-p (component surface scope)
  "Return non-nil unless COMPONENT on SURFACE in SCOPE is hidden.
A component without `visible' shows."
  (or (eq (gethash "visible" component 'absent) 'absent)
      (a2ui-true-p (a2ui-resolve-prop component "visible" surface scope))))

(defvar a2ui-render-template-function nil
  "Function called with (PATH ITEMS) for each list a template binds to.
PATH is the list's data path and ITEMS its value.  A renderer binds
this to note the lists a render templated over.")

(defun a2ui-render-template-scopes (surface template scope)
  "Return the item paths of SURFACE's list that TEMPLATE binds to, in SCOPE."
  (let* ((path (a2ui-pointer-resolve (gethash "path" template) scope))
         (items (let ((a2ui--read-function nil)) (a2ui-get surface path)))
         (base (string-remove-suffix "/" path)))
    (when a2ui-render-template-function
      (funcall a2ui-render-template-function path items))
    (cond ((vectorp items)
           (cl-loop for i below (length items) collect (format "%s/%d" base i)))
          ((hash-table-p items)
           (mapcar (lambda (k)
                     (concat base "/" (string-replace "/" "~1" (string-replace "~" "~0" k))))
                   (hash-table-keys items))))))

(defun a2ui-render-child-ids (component surface scope)
  "Return (ID . SCOPE) for each child COMPONENT renders on SURFACE in SCOPE.
A static array gives each id in SCOPE; a template gives its component
once per item of the bound list, each in the item's scope."
  (let ((children (gethash "children" component)))
    (cond ((vectorp children)
           (mapcar (lambda (id) (cons id scope)) children))
          ((hash-table-p children)
           (let ((tid (gethash "componentId" children)))
             (mapcar (lambda (item) (cons tid item))
                     (a2ui-render-template-scopes surface children scope)))))))

(defun a2ui-render-some-descendant (pred component surface scope)
  "Return a component under COMPONENT satisfying PRED, or nil.
SURFACE and SCOPE are where COMPONENT renders.  Each component is
visited once in each scope it renders in."
  (let ((seen (make-hash-table :test 'equal))
        (stack (list (cons component scope))))
    (catch 'found
      (while stack
        (pcase-let ((`(,c . ,sc) (pop stack)))
          (dolist (ref (append (a2ui-render-child-ids c surface sc)
                               (mapcar (lambda (prop) (cons (gethash prop c) sc))
                                       '("child" "trigger" "content"))
                               (cl-loop for tab across (let ((tabs (gethash "tabs" c)))
                                                         (if (vectorp tabs) tabs []))
                                        when (hash-table-p tab)
                                        collect (cons (gethash "child" tab) sc))))
            (let ((child (and (stringp (car ref)) (a2ui-surface-component surface (car ref)))))
              (when (and child (not (gethash ref seen)))
                (puthash ref t seen)
                (when (funcall pred child) (throw 'found child))
                (push (cons child (cdr ref)) stack)))))))))

;;;; Strings and labels

(defun a2ui-render-string (component prop surface scope)
  "Resolve PROP of COMPONENT on SURFACE in SCOPE to a display string."
  (a2ui-stringify (a2ui-resolve-prop component prop surface scope)))

(defun a2ui-render-label-text (component surface scope)
  "Return the \"Label:\" text of COMPONENT on SURFACE in SCOPE, or nil.
A label that ends in a colon or a question mark keeps its own end."
  (let ((label (a2ui-render-string component "label" surface scope)))
    (unless (string-empty-p label)
      (if (string-match-p "[:?]\\'" label) label (concat label ":")))))

;;;; Markdown

(defconst a2ui-render--markdown-inline
  '(("`\\([^`]+\\)`" . a2ui-code)
    ("\\*\\*\\(.+?\\)\\*\\*" . bold)
    ("__\\(.+?\\)__" . bold)
    ("\\*\\([^*\n]+\\)\\*" . italic))
  "Inline Markdown patterns and the face for group 1 of each.")

(defun a2ui-render-markdown (text &optional face)
  "Render the simple Markdown in TEXT as a propertized string.
Headings, bullets, emphasis, inline code and links are understood;
everything else stays as it is.  FACE applies beneath the result.
A link's label has the face `a2ui-link' and its URL as `help-echo'."
  (let ((lines
         (mapcar
          (lambda (line)
            (cond
             ((string-match "\\`\\(#\\{1,6\\}\\)[ \t]+\\(.*\\)\\'" line)
              (let ((level (min 5 (length (match-string 1 line)))))
                (propertize (match-string 2 line) 'face
                            (or face (intern (format "a2ui-heading-%d" level))))))
             ((string-match "\\`\\([ \t]*\\)[-*+][ \t]+\\(.*\\)\\'" line)
              (concat (match-string 1 line) "• " (match-string 2 line)))
             (t line)))
          (split-string text "\n"))))
    (let ((result (string-join lines "\n")))
      (pcase-dolist (`(,re . ,f) a2ui-render--markdown-inline)
        (setq result
              (replace-regexp-in-string
               re (lambda (m)
                    (let ((inner (match-string 1 m)))
                      (add-face-text-property 0 (length inner) f t inner)
                      inner))
               result t t)))
      (setq result
            (replace-regexp-in-string
             "\\[\\([^]]+\\)\\](\\([^)]+\\))"
             (lambda (m)
               (let ((label (match-string 1 m)))
                 (add-face-text-property 0 (length label) 'a2ui-link t label)
                 (propertize label 'help-echo (match-string 2 m))))
             result t t))
      (when face
        (add-face-text-property 0 (length result) face t result))
      result)))

(defun a2ui-render-plain (text)
  "Strip common Markdown markers from TEXT."
  (substring-no-properties (a2ui-render-markdown text)))

;;;;; Block Markdown

(defconst a2ui-render--bullets ["•" "◦" "▪"]
  "The bullets of list items, by depth.  Deeper items repeat them.")

(defconst a2ui-render--md-item-re
  "\\`[ \t]*\\([-*+]\\|\\([0-9]\\{1,9\\}\\)\\([.)]\\)\\)[ \t]+\\(.*\\)\\'"
  "A list item line.
Group 1 is the marker, 2 the number of a numbered item, 3 its
delimiter, and 4 the text.")

(defconst a2ui-render--md-quote-re "\\`[ \t]\\{0,3\\}>[ \t]?\\(.*\\)\\'"
  "A line of a block quote: group 1 is the line inside the quote.")

(defconst a2ui-render--md-fence-re "\\`\\([ \t]*\\)\\(```+\\|~~~+\\)"
  "The opening line of a fenced code block.
Group 1 is its indentation and group 2 the fence.")

(defconst a2ui-render--md-heading-re "\\`[ \t]\\{0,3\\}#\\{1,6\\}[ \t]"
  "An ATX heading.")

(defun a2ui-render--md-indent (line)
  "Return the width of LINE's indentation, a tab counting as 4."
  (string-match "\\`[ \t]*" line)
  (string-width (string-replace "\t" "    " (match-string 0 line))))

(cl-defstruct (a2ui-render--md-item (:constructor a2ui-render--md-item-make) (:copier nil))
  "An open list item of a Markdown block."
  indent                                ; the source indentation of its marker
  number                                ; the number of the next item, or nil for bullets
  column                                ; the output column of its marker
  content)                              ; the output column of its text

(defun a2ui-render-markdown-blocks (text)
  "Render the block Markdown in TEXT as a propertized string.
It understands paragraphs, bullet and numbered lists nested by
indentation, block quotes, ATX headings and fenced code blocks.
Each line's inline Markdown, such as emphasis, code and links, is
rendered by `a2ui-render-markdown', so links behave as they do in
Text.  Lines keep the breaks they have in TEXT, and a run of blank
lines becomes one."
  (string-join (a2ui-render--md-lines (split-string text "\n")) "\n"))

(defun a2ui-render--md-lines (lines)
  "Return the rendered lines of the block Markdown LINES, a list of strings."
  (let ((out nil)                      ; the rendered lines, newest first
        (stack nil)                    ; the open list items, innermost first
        (blank nil)                    ; non-nil after a blank line
        (lazy nil))                    ; non-nil after a list item's text
    (cl-flet* ((flush ()
                 ;; A blank line before the next block, but not first.
                 (when (and blank out) (push "" out))
                 (setq blank nil))
               (emit (line)
                 (flush)
                 (push line out))
               (base (indent)
                 ;; The output column of a block at INDENT: inside the
                 ;; innermost list item when indented, else a new start.
                 (if (and stack (> indent 0))
                     (a2ui-render--md-item-content (car stack))
                   (setq stack nil)
                   0)))
      (while lines
        (let* ((line (pop lines))
               (indent (a2ui-render--md-indent line))
               (after-text (prog1 lazy (setq lazy nil))))
          (cond
           ((string-blank-p line) (setq blank t))
           ;; A fenced code block, shown as code without inline Markdown.
           ((string-match a2ui-render--md-fence-re line)
            (let* ((strip (length (match-string 1 line)))
                   (fence (match-string 2 line))
                   (close (format "\\`[ \t]*%s%s*[ \t]*\\'"
                                  (regexp-quote fence) (regexp-quote (substring fence 0 1))))
                   (prefix (make-string (+ (base indent) 2) ?\s)))
              (flush)
              (while (and lines (not (string-match-p close (car lines))))
                (let ((code (pop lines)))
                  (string-match (format "\\`[ \t]\\{0,%d\\}" strip) code)
                  (setq code (substring code (match-end 0)))
                  (push (if (string-empty-p code) ""
                          (concat prefix (propertize code 'face 'a2ui-code)))
                        out)))
              (pop lines)))
           ;; A block quote: its lines, without the markers, are
           ;; rendered as blocks of their own, behind a bar.
           ((string-match a2ui-render--md-quote-re line)
            (let ((inner (list (match-string 1 line)))
                  (prefix (make-string (base indent) ?\s))
                  (bar (propertize "│ " 'face 'a2ui-quote)))
              (while (and lines (string-match a2ui-render--md-quote-re (car lines)))
                (push (match-string 1 (pop lines)) inner))
              (dolist (shown (a2ui-render--md-lines (nreverse inner)))
                (add-face-text-property 0 (length shown) 'a2ui-quote t shown)
                (emit (if (string-empty-p shown)
                          (concat prefix (string-trim-right bar))
                        (concat prefix bar shown))))))
           ((string-match-p a2ui-render--md-heading-re line)
            (setq stack nil)
            (emit (a2ui-render-markdown
                   (replace-regexp-in-string "[ \t]+#+[ \t]*\\'" "" (string-trim line)))))
           ((string-match a2ui-render--md-item-re line)
            (let* ((number (and (match-string 2 line) (string-to-number (match-string 2 line))))
                   (delimiter (match-string 3 line))
                   (content (match-string 4 line)))
              (while (and stack (< indent (a2ui-render--md-item-indent (car stack))))
                (pop stack))
              (let* ((sibling (and stack (= indent (a2ui-render--md-item-indent (car stack)))
                                   (pop stack)))
                     (number (and number
                                  (or (and sibling (a2ui-render--md-item-number sibling))
                                      number)))
                     (column (cond (sibling (a2ui-render--md-item-column sibling))
                                   (stack (a2ui-render--md-item-content (car stack)))
                                   (t 0)))
                     (marker (if number
                                 (format "%d%s" number delimiter)
                               (aref a2ui-render--bullets
                                     (mod (length stack) (length a2ui-render--bullets))))))
                (push (a2ui-render--md-item-make
                       :indent indent :number (and number (1+ number)) :column column
                       :content (+ column (string-width marker) 1))
                      stack)
                (setq lazy t)
                (emit (concat (make-string column ?\s) marker " "
                              (a2ui-render-markdown content))))))
           ;; A line that goes on with a list item: indented, under
           ;; the item it is indented past, or straight after its text.
           ((and stack (or (> indent 0) (and after-text (not blank))))
            (when (> indent 0)
              (while (and (cdr stack) (<= indent (a2ui-render--md-item-indent (car stack))))
                (pop stack)))
            (setq lazy t)
            (emit (concat (make-string (a2ui-render--md-item-content (car stack)) ?\s)
                          (a2ui-render-markdown (string-trim line)))))
           (t
            (setq stack nil)
            (emit (a2ui-render-markdown (string-trim line))))))))
    (nreverse out)))

(defconst a2ui-render-icons
  '(("accountCircle" . "◉") ("add" . "+") ("arrowBack" . "←") ("arrowForward" . "→")
    ("attachFile" . "⎘") ("calendarToday" . "▦") ("call" . "☎") ("camera" . "◎")
    ("check" . "✓") ("close" . "✕") ("delete" . "⌫") ("download" . "↓")
    ("edit" . "✎") ("event" . "▦") ("error" . "⊗") ("fastForward" . "⏩")
    ("favorite" . "♥") ("favoriteOff" . "♡") ("folder" . "▤") ("help" . "?")
    ("home" . "⌂") ("info" . "ℹ") ("locationOn" . "⌖") ("lock" . "🔒")
    ("lockOpen" . "🔓") ("mail" . "✉") ("menu" . "≡") ("moreVert" . "⋮")
    ("moreHoriz" . "⋯") ("notifications" . "🔔") ("notificationsOff" . "🔕")
    ("pause" . "⏸") ("payment" . "$") ("person" . "☺") ("phone" . "☎")
    ("photo" . "▣") ("play" . "▶") ("print" . "⎙") ("refresh" . "↻")
    ("rewind" . "⏪") ("search" . "⌕") ("send" . "➤") ("settings" . "⚙")
    ("share" . "⇪") ("shoppingCart" . "🛒") ("skipNext" . "⏭") ("skipPrevious" . "⏮")
    ("star" . "★") ("starHalf" . "⯪") ("starOff" . "☆") ("stop" . "■")
    ("upload" . "↑") ("visibility" . "◉") ("visibilityOff" . "○")
    ("volumeDown" . "🔉") ("volumeMute" . "🔈") ("volumeOff" . "🔇") ("volumeUp" . "🔊")
    ("warning" . "⚠"))
  "Glyphs for the basic catalog's icon names.")

(defun a2ui-render-icon (component surface scope)
  "Return the glyph string for Icon COMPONENT on SURFACE in SCOPE."
  (let ((name (a2ui-resolve-prop component "name" surface scope)))
    (cond ((stringp name) (or (cdr (assoc name a2ui-render-icons)) (format "[%s]" name)))
          (t "◆"))))

(defun a2ui-render-label (surface id scope)
  "Return a plain label for component ID of SURFACE in SCOPE, for a Button."
  (let ((c (and (stringp id) (a2ui-surface-component surface id))))
    (pcase (and c (gethash "component" c))
      ('nil "…")
      ((or "Text" "Markdown") (a2ui-render-plain (a2ui-render-string c "text" surface scope)))
      ("Icon" (a2ui-render-icon c surface scope))
      ((or "Row" "Column")
       (mapconcat (pcase-lambda (`(,cid . ,cscope)) (a2ui-render-label surface cid cscope))
                  (a2ui-render-child-ids c surface scope) " "))
      (type (format "[%s]" type)))))

;;;; Checks and failures

(defvar a2ui-render--touched (make-hash-table :test 'eq :weakness 'key)
  "Surface -> hash table of data paths the user has edited.
The key `:all' means a submit was attempted, so every failing check
is shown.")

(defun a2ui-render-touch (surface key)
  "Record that the user touched KEY, a path or `:all', on SURFACE."
  (puthash key t (or (gethash surface a2ui-render--touched)
                     (puthash surface (make-hash-table :test 'equal) a2ui-render--touched))))

(defun a2ui-render-touched-p (surface path)
  "Return non-nil when failures at PATH on SURFACE should be shown."
  (when-let* ((table (gethash surface a2ui-render--touched)))
    (or (gethash :all table) (and path (gethash path table)))))

(defun a2ui-render-shown-failures (c surface scope &optional failures-fn)
  "Return the failing checks of input C to show on SURFACE in SCOPE.
FAILURES-FN, called with no arguments, returns the failing checks;
it defaults to C's `checks'.  An input's failures stay hidden until
the user edits it or a submit is blocked, so a fresh form does not
open covered in errors."
  (when (a2ui-render-touched-p surface (a2ui-binding-path c "value" scope))
    (if failures-fn
        (funcall failures-fn)
      (a2ui-check-failures c surface scope))))

(defun a2ui-render-regexp-matches-p (surface id regexp value)
  "Return non-nil when VALUE matches the JavaScript REGEXP.
A pattern Emacs cannot run, such as one with lookahead, is reported
to SURFACE's agent as an error in component ID, and passes."
  (condition-case err
      (string-match-p (a2ui-js-regex-to-emacs regexp) value)
    (a2ui-error
     (a2ui-report-validation-error surface (format "/components/%s/validationRegexp" id)
                                   (error-message-string err))
     t)))

(defun a2ui-render-text-field-failures (c surface scope)
  "Return the failures TextField C on SURFACE shows in SCOPE.
They are its failing checks, then \"Invalid format.\" when its value
does not match its `validationRegexp'."
  (a2ui-render-shown-failures
   c surface scope
   (lambda ()
     (let ((regexp (gethash "validationRegexp" c)))
       (append (a2ui-check-failures c surface scope)
               (and (stringp regexp)
                    (not (a2ui-render-regexp-matches-p
                          surface (gethash "id" c) regexp
                          (a2ui-render-string c "value" surface scope)))
                    (list "Invalid format.")))))))

(defun a2ui-render-submit-failures (c surface scope)
  "Return the failing checks that stop a press of Button C, or nil.
SURFACE and SCOPE are where C renders.  The checks run again, as
the data may have changed since the last render.  When some fail,
every input of SURFACE shows its failures from now on, to show why."
  (when-let* ((failures (a2ui-check-failures c surface scope)))
    (a2ui-render-touch surface :all)
    failures))

;;;; Writes

(defun a2ui-render-canonical-path (path)
  "Return the absolute pointer PATH without empty segments."
  (concat "/" (string-join (split-string path "/" t) "/")))

(defvar a2ui-render-writing nil
  "The field edit being announced, or nil.
A list (SURFACE PATH KEY FAILURES-FN HOST); see `a2ui-render-write'.")

(defun a2ui-render-write (surface path value &optional key failures-fn host)
  "Store VALUE at PATH of SURFACE on behalf of the user.
PATH then shows its failures (see `a2ui-render-shown-failures').
KEY and FAILURES-FN are given by a text field as the user types: its
key, and a function returning the failures it shows now.  HOST is
the renderer's view that holds the field.  While the data model
changes, `a2ui-render-writing' describes the edit, so a renderer can
skip views it does not affect."
  (when path
    (a2ui-render-touch surface path)
    (let ((a2ui-render-writing
           (and key (list surface (a2ui-render-canonical-path (a2ui-pointer-resolve path))
                          key failures-fn host))))
      (a2ui-set surface path value))))

;;;; Modals

(defun a2ui-render-modal-of (surface id)
  "Return the Modal of SURFACE whose trigger is component ID, or nil."
  (catch 'found
    (maphash (lambda (_ c)
               (when (and (equal (gethash "component" c) "Modal")
                          (equal (gethash "trigger" c) id))
                 (throw 'found c)))
             (a2ui-surface-components surface))
    nil))

(defun a2ui-render-has-parent-p (surface id except)
  "Return non-nil if a component of SURFACE other than EXCEPT shows ID."
  (catch 'found
    (maphash (lambda (_ c)
               (unless (eq c except)
                 (let ((children (gethash "children" c))
                       (tabs (gethash "tabs" c)))
                   (when (or (equal (gethash "child" c) id)
                             (equal (gethash "content" c) id)
                             (and (vectorp children) (seq-contains-p children id))
                             (and (vectorp tabs)
                                  (seq-some (lambda (tab) (and (hash-table-p tab) (equal (gethash "child" tab) id)))
                                            tabs)))
                     (throw 'found t)))))
             (a2ui-surface-components surface))
    nil))

(defun a2ui-render-modal-placement (modal surface)
  "Return where MODAL of SURFACE shows its trigger.
`elsewhere': another component shows the trigger, and it opens the
modal from there, so the Modal itself shows nothing.
`button': the trigger is a Button; the Modal shows it, and a press
opens the modal and sends nothing.
`beside': the Modal shows the trigger with an open button beside it."
  (let* ((trigger (gethash "trigger" modal))
         (tc (and (stringp trigger) (a2ui-surface-component surface trigger))))
    (cond ((and tc (a2ui-render-has-parent-p surface trigger modal)) 'elsewhere)
          ((equal (and tc (gethash "component" tc)) "Button") 'button)
          (t 'beside))))

;;;; Input values

(defun a2ui-render-selection (value)
  "Return the selected option values in the StringList VALUE."
  (cond ((vectorp value) (mapcar #'a2ui-stringify value))
        ((stringp value) (list value))))

(defun a2ui-render-slider-step (lo hi value)
  "Return a step for a slider from LO to HI at VALUE.
Whole-number sliders spanning at least ten step by whole numbers,
about a twentieth of the range; others by a twentieth."
  (if (and (integerp lo) (integerp hi) (integerp value) (>= (- hi lo) 10))
      (max 1 (/ (- hi lo) 20))
    (/ (- hi lo) 20.0)))

(defun a2ui-render-tidy-number (n)
  "Return N with floating-point noise such as 0.30000000000000004 removed."
  (if (floatp n) (/ (fround (* n 1e10)) 1e10) n))

(defun a2ui-render-datetime-kind (c)
  "Return `date', `time' or `datetime' for DateTimeInput C."
  (let ((date (a2ui-true-p (gethash "enableDate" c)))
        (time (a2ui-true-p (gethash "enableTime" c))))
    (cond ((and date time) 'datetime) (time 'time) (t 'date))))

(defun a2ui-render-parse-datetime (value)
  "Return the time in ISO 8601 VALUE, or nil if it does not parse.
Missing time fields are 0, and missing date fields are today's."
  (ignore-errors
    (let ((decoded (if (string-match-p "\\`[0-9]\\{2\\}:" value)
                       (iso8601-parse-time value)
                     (iso8601-parse value)))
          (now (decode-time)))
      (dolist (slot '(0 1 2))
        (unless (nth slot decoded) (setf (nth slot decoded) 0)))
      (dolist (slot '(3 4 5))
        (unless (nth slot decoded) (setf (nth slot decoded) (nth slot now))))
      (encode-time decoded))))

(defconst a2ui-render-datetime-formats
  '((date "%Y-%m-%d" "%a %b %-d, %Y")
    (time "%H:%M:%S" "%H:%M")
    (datetime "%Y-%m-%dT%H:%M:%S" "%a %b %-d, %Y %H:%M"))
  "Per kind: the ISO 8601 format written, then the format displayed.")

(declare-function org-read-date "org"
                  (&optional with-time to-time from-string prompt default-time
                             default-input inactive))

(defun a2ui-render-read-datetime (prompt kind default)
  "Read a date and/or time with PROMPT and return its ISO 8601 string.
KIND is `date', `time' or `datetime'; DEFAULT is a time or nil."
  (require 'org)
  (let ((time (org-read-date (not (eq kind 'date)) t nil prompt default)))
    (format-time-string (nth 1 (assq kind a2ui-render-datetime-formats)) time)))

;;;; Which renderer shows a surface

;; Both renderers can be loaded, and each attaches to a session's
;; `on-change-fn'.  Exactly one of them mounts a given surface.  A
;; renderer tells the others through this list which surfaces it
;; shows, so that each one ignores the surfaces of the other.

(defvar a2ui-render-view-functions nil
  "Functions that tell whether a renderer shows a surface.
Each is called with SESSION and SURFACE-ID.  It returns the buffer
of the surface's own view when its renderer shows the surface there,
`inline' when its renderer shows the surface only inside other
buffers, and nil otherwise.")

(defun a2ui-render-surface-buffer (session surface-id)
  "Return the live buffer that shows SURFACE-ID of SESSION, or nil.
Any renderer's view counts: see `a2ui-render-view-functions'."
  (cl-loop for fn in a2ui-render-view-functions
           for where = (funcall fn session surface-id)
           when (and (bufferp where) (buffer-live-p where)) return where))

(defun a2ui-render-shown-p (session surface-id)
  "Return non-nil when some renderer shows SURFACE-ID of SESSION.
That is in a buffer of its own, or inside another buffer."
  (cl-loop for fn in a2ui-render-view-functions
           for where = (funcall fn session surface-id)
           thereis (if (bufferp where) (buffer-live-p where) where)))

(cl-defgeneric a2ui-render-inline-bounds (view)
  "Return (START . END), the region inline VIEW takes, or nil.
VIEW is the value the insertion of an inline surface returned:
see `a2ui-insert-surface'.  Nil means VIEW has no live region."
  (ignore view)
  nil)

(provide 'a2ui-render)
;;; a2ui-render.el ends here
