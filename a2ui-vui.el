;;; a2ui-vui.el --- Render A2UI surfaces with vui.el -*- lexical-binding: t; -*-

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

;; Turns an `a2ui-core' surface into a vui.el component tree.  Each
;; surface is one `a2ui-vui-surface-view' mounted in its own buffer;
;; it re-renders from `root' whenever the core reports a change.  The
;; renderer holds no protocol state: inputs write through `a2ui-set'
;; and buttons through `a2ui-dispatch-action'.
;;
;; Component renderers are registered per catalog with
;; `a2ui-define-component'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'vui)
(require 'url-parse)
(require 'a2ui-core)
(require 'a2ui-render)

(defcustom a2ui-vui-width 60
  "Width in characters of rules drawn by Card and Divider."
  :type 'natnum
  :group 'a2ui)

(defcustom a2ui-vui-inline-images 'ask
  "Whether Image components show the picture in frames that can.
`ask' shows a button that asks before fetching an http(s) image, t
fetches at once and nil shows only a link.  data: URLs need no
network, so they show unless this is nil.  Hosts listed in
`a2ui-vui-image-hosts' are fetched without asking."
  :type '(choice (const :tag "Ask before fetching" ask)
                 (const :tag "Fetch at once" t)
                 (const :tag "Links only" nil))
  :group 'a2ui)

(defcustom a2ui-vui-image-hosts nil
  "Hosts whose images are fetched without asking, e.g. \"img.example.com\"."
  :type '(repeat string)
  :group 'a2ui)

(defcustom a2ui-vui-image-max-bytes (* 5 1024 1024)
  "Largest image, in bytes, that an Image component fetches."
  :type 'natnum
  :group 'a2ui)

(defcustom a2ui-vui-field-width 30
  "Width in characters of single-line text fields."
  :type 'natnum
  :group 'a2ui)

(defcustom a2ui-vui-auto-show t
  "When non-nil, display a surface's buffer as soon as it is created."
  :type 'boolean
  :group 'a2ui)

(defcustom a2ui-vui-display-action '(a2ui-vui-display-in-main-window)
  "How `display-buffer' shows standalone A2UI surfaces.
By default, reuse the largest ordinary window in the selected frame,
leaving side windows such as agent-shell alone.  An existing ordinary
window showing the surface is preferred.  Display does not select it.
Entries in `display-buffer-alist' take precedence.  Set this to nil
to use Emacs's usual display behavior."
  :type 'sexp
  :group 'a2ui)

(defcustom a2ui-trust-agent-display-name nil
  "When non-nil, show the surface theme's `agentDisplayName'.
By default the header line names the agent from the session, which
the user configured, so a surface cannot claim to come from another
agent."
  :type 'boolean
  :group 'a2ui)

(defface a2ui-button-primary '((t :inherit (custom-button bold)))
  "Face for primary buttons." :group 'a2ui)
(defface a2ui-button-inactive '((t :inherit shadow))
  "Face for buttons whose checks fail." :group 'a2ui)
(defface a2ui-tab '((t :inherit shadow))
  "Face for the titles of unselected tabs." :group 'a2ui)
(defface a2ui-tab-selected '((t :inherit bold :underline t))
  "Face for the title of the selected tab." :group 'a2ui)
(defface a2ui-error '((t :inherit error))
  "Face for failing check messages." :group 'a2ui)
(defface a2ui-rule '((t :inherit shadow))
  "Face for Card and Divider rules." :group 'a2ui)
(defface a2ui-placeholder '((t :inherit shadow :slant italic))
  "Face for components that have not arrived or cannot be shown." :group 'a2ui)

;;;; Component registry

(defvar a2ui-vui--renderers (make-hash-table :test 'eq)
  "Catalog symbol -> hash table of component type -> render function.")

(defun a2ui-vui--register (catalog type fn)
  "Register FN to render component TYPE of CATALOG."
  (let ((table (or (gethash catalog a2ui-vui--renderers)
                   (puthash catalog (make-hash-table :test 'equal) a2ui-vui--renderers))))
    (puthash type fn table)))

(defmacro a2ui-define-component (catalog type arglist &rest body)
  "Define how component TYPE of CATALOG renders.
ARGLIST names three arguments: the component object, the surface and
the scope (the item path inside a list template, or nil).  BODY
returns a vui vnode."
  (declare (indent 3) (debug (symbolp stringp sexp body)))
  `(a2ui-vui--register ',catalog ,type (lambda ,arglist ,@body)))

(defun a2ui-vui--renderer (surface type)
  "Return the render function for TYPE in SURFACE's catalog, or nil.
A catalog that extends another falls back to its renderers."
  (seq-some (lambda (catalog)
              (when-let* ((table (gethash (a2ui-catalog-name catalog) a2ui-vui--renderers)))
                (gethash type table)))
            (a2ui-catalog-ancestors (a2ui-surface-catalog surface))))

;;;; Rendering

(defvar a2ui-vui--rendering nil
  "The (ID . SCOPE) pairs being rendered, innermost first.")

(defvar a2ui-vui--indent 0
  "Columns of indentation the component being rendered sits at.")

(defun a2ui-vui--placeholder (text)
  "Return a dim placeholder vnode showing TEXT."
  (vui-text text :face 'a2ui-placeholder))

(defun a2ui-vui-render (surface id &optional scope)
  "Return the vnode for component ID of SURFACE rendered in SCOPE.
A component that has not arrived yet renders as a placeholder, as
does one whose type has no renderer.  One whose `visible' is false
renders as nil."
  (let ((c (and (stringp id) (a2ui-surface-component surface id))))
    (cond
     ((null c) (a2ui-vui--placeholder "…"))
     ((member (cons id scope) a2ui-vui--rendering)
      (a2ui-report-validation-error surface (format "/components/%s" id)
                                    (format "Component %s contains itself" id))
      (a2ui-vui--placeholder (format "[cycle: %s]" id)))
     ((not (a2ui-render-visible-p c surface scope)) nil)
     (t
      (let ((type (gethash "component" c))
            (a2ui-vui--rendering (cons (cons id scope) a2ui-vui--rendering)))
        (if-let* ((fn (a2ui-vui--renderer surface type)))
            (condition-case err
                (funcall fn c surface scope)
              (error
               ;; What it would have read is unknown: depend on all of it
               (when a2ui--read-function (funcall a2ui--read-function "/"))
               (message "a2ui: rendering %s failed: %s" id (error-message-string err))
               (a2ui-vui--placeholder (format "[error in %s: %s]" type
                                              (error-message-string err)))))
          (a2ui-vui--placeholder (format "[unsupported: %s]" type))))))))

(defun a2ui-vui-children (component surface scope &optional prop)
  "Return vnodes for ChildList PROP of COMPONENT on SURFACE in SCOPE.
PROP defaults to `children'.
A static array renders each id in order; a template renders its
component once per item of the bound list, each in the item's scope."
  (let ((children (gethash (or prop "children") component)))
    ;; Hidden children render as nil and take no space.
    (delq nil
          (cond ((vectorp children)
                 (mapcar (lambda (id) (a2ui-vui-render surface id scope)) children))
                ((hash-table-p children)
                 (let ((tid (gethash "componentId" children)))
                   (mapcar (lambda (item) (a2ui-vui-render surface tid item))
                           (a2ui-render-template-scopes surface children scope))))))))

(defun a2ui-vui--rule ()
  "Return a horizontal rule vnode that fits the current indentation."
  (vui-text (make-string (max 8 (- a2ui-vui-width a2ui-vui--indent)) ?─)
            :face 'a2ui-rule))

(defun a2ui-vui--failures (messages)
  "Return a vnode listing failing check MESSAGES, or nil."
  (when messages
    (vui-text (string-join messages "; ") :face 'a2ui-error)))

(defun a2ui-vui--write (surface path value &optional key failures-fn)
  "Store VALUE at PATH of SURFACE on behalf of the user.
KEY and FAILURES-FN are given by a text field as the user types: its
key, and a function returning the failures it shows now.  Views whose
last render read nothing at PATH, besides that field showing what is
already in it, are then not rendered again.  See `a2ui-render-write'."
  (a2ui-render-write surface path value key failures-fn vui--current-instance))

;;;;; Render dependencies

;; Typing in a long surface would render all of it on every key, and
;; vui rebuilds the whole buffer to do that.  So each view records what
;; its render read from the data model, and a keystroke renders a view
;; again only when that view shows something the edit changed.

(cl-defstruct (a2ui-vui--deps (:constructor a2ui-vui--deps-make) (:copier nil))
  "What the last render of a view read from the data model."
  (reads (make-hash-table :test 'equal)
         :documentation "Path -> readers: t, or the key of a field reading its own value.")
  (shapes (make-hash-table :test 'equal)
          :documentation "Path of a templated list -> its size.")
  (failures (make-hash-table :test 'equal)
            :documentation "Key of a text field -> the failures it shows."))

(defvar a2ui-vui--view-deps (make-hash-table :test 'eq :weakness 'key)
  "View instance -> the `a2ui-vui--deps' of its last render.")

(defvar a2ui-vui--recording nil
  "The `a2ui-vui--deps' the render in progress records into, or nil.")

(defvar a2ui-vui--reader t
  "Who reads the data model now: t, or the key of a field reading its value.")

(defun a2ui-vui--below-p (path ancestor)
  "Return non-nil when canonical PATH lies strictly under ANCESTOR."
  (and (not (equal path ancestor))
       (or (equal ancestor "/") (string-prefix-p (concat ancestor "/") path))))

(defun a2ui-vui--related-p (a b)
  "Return non-nil when canonical paths A and B overlap."
  (or (equal a b) (a2ui-vui--below-p a b) (a2ui-vui--below-p b a)))

(defun a2ui-vui--size (value)
  "Return the number of items in VALUE, or nil if it holds none."
  (cond ((vectorp value) (length value))
        ((hash-table-p value) (hash-table-count value))))

(defun a2ui-vui--record-read (path)
  "Record that the render in progress read PATH."
  (let ((path (a2ui-render-canonical-path path))
        (reads (a2ui-vui--deps-reads a2ui-vui--recording)))
    (unless (member a2ui-vui--reader (gethash path reads))
      (push a2ui-vui--reader (gethash path reads)))))

(defun a2ui-vui--record-shape (path items)
  "Record that the render in progress templated over ITEMS at PATH."
  (when a2ui-vui--recording
    (puthash (a2ui-render-canonical-path path) (a2ui-vui--size items)
             (a2ui-vui--deps-shapes a2ui-vui--recording))))

(defun a2ui-vui--record-failures (key failures)
  "Record that the field with KEY shows FAILURES.
A field a view shows twice under one key, as when two Lists template
the same items with the same component, is marked `twice': typing in
one copy renders the view again, to update the other."
  (when a2ui-vui--recording
    (let ((table (a2ui-vui--deps-failures a2ui-vui--recording)))
      (puthash key (if (eq (gethash key table 'none) 'none) failures 'twice) table))))

(defmacro a2ui-vui--recording-reads (&rest body)
  "Run BODY, the render of the current view, recording what it reads."
  (declare (indent 0) (debug t))
  `(let ((a2ui-vui--recording (a2ui-vui--deps-make))
         (a2ui--read-function #'a2ui-vui--record-read)
         (a2ui-render-template-function #'a2ui-vui--record-shape)
         (a2ui-vui--reader t))
     (remhash vui--current-instance a2ui-vui--view-deps)
     (prog1 (progn ,@body)
       (puthash vui--current-instance a2ui-vui--recording a2ui-vui--view-deps))))

(defun a2ui-vui--unaffected-p (view write)
  "Return non-nil when the field edit WRITE changes nothing VIEW shows.
WRITE is a value of `a2ui-render-writing'.  When in doubt, as when a
check fails to run, return nil, so the view renders again."
  (ignore-errors (a2ui-vui--unaffected-p-1 view write)))

(defun a2ui-vui--unaffected-p-1 (view write)
  "Do the work of `a2ui-vui--unaffected-p' for VIEW and WRITE."
  (pcase-let ((`(,surface ,path ,key ,failures-fn ,host) write))
    (when-let* ((deps (gethash view a2ui-vui--view-deps)))
      ;; The field that was typed in shows the new text already
      (let ((own (and (eq view host) key)))
        (and (catch 'affected
               (maphash (lambda (read readers)
                          (when (and (a2ui-vui--related-p read path)
                                     (cl-some (lambda (r) (not (equal r own))) readers))
                            (throw 'affected nil)))
                        (a2ui-vui--deps-reads deps))
               (maphash (lambda (list size)
                          (when (and (a2ui-vui--related-p list path)
                                     (not (and (a2ui-vui--below-p path list)
                                               (eql size (a2ui-vui--size
                                                          (a2ui-get surface list))))))
                            (throw 'affected nil)))
                        (a2ui-vui--deps-shapes deps))
               t)
             (or (not own)
                 (equal (gethash key (a2ui-vui--deps-failures deps) 'unknown)
                        (funcall failures-fn))))))))

;;;; Basic catalog

(defun a2ui-vui--lines (text &optional face)
  "Return a vnode showing TEXT, a line per element so indentation holds.
vui indents only the first line of a multi-line text.  FACE, when
non-nil, applies to every line."
  (let ((lines (mapcar (lambda (line) (vui-text line :face face))
                       (split-string text "\n"))))
    (if (cdr lines) (apply #'vui-vstack lines) (car lines))))

(a2ui-define-component basic "Text" (c surface scope)
  (let ((variant (a2ui-render-variant-face (gethash "variant" c)))
        (tone (a2ui-render-tone-face (a2ui-resolve-prop c "tone" surface scope))))
    (a2ui-vui--lines (a2ui-render-markdown (a2ui-render-string c "text" surface scope)
                                        (if (and variant tone) (list tone variant) (or tone variant))))))

(a2ui-define-component basic "Icon" (c surface scope)
  (vui-text (a2ui-render-icon c surface scope)))

(a2ui-define-component basic "Divider" (c _surface _scope)
  (if (equal (gethash "axis" c) "vertical")
      (vui-text "│" :face 'a2ui-rule)
    (a2ui-vui--rule)))

(a2ui-define-component basic "Column" (c surface scope)
  (apply #'vui-vstack (a2ui-vui-children c surface scope)))

(defconst a2ui-vui--field-types '("TextField" "CheckBox" "ChoicePicker")
  "Component types that render editable widgets.
vui composes a wrapped row with multi-line children as plain text,
which keeps buttons working but drops widgets, so a Row holding any
of these stacks instead.")

(defun a2ui-vui--widget-free-p (component surface scope)
  "Return non-nil when nothing under COMPONENT renders an editable widget.
SURFACE and SCOPE are where COMPONENT renders.  A longText field
renders as text and an Edit button, so it counts as widget-free."
  (not (a2ui-render-some-descendant
        (lambda (c)
          (and (member (gethash "component" c) a2ui-vui--field-types)
               (not (equal (gethash "variant" c) "longText"))))
        component surface scope)))

(defconst a2ui-vui--single-line-types
  '("Text" "Icon" "Button" "CheckBox" "Image" "Video" "AudioPlayer"
    "Slider" "DateTimeInput")
  "Component types that usually render on one line.")

(defun a2ui-vui--single-line-p (component surface scope)
  "Return non-nil when each child of COMPONENT on SURFACE takes one line.
SCOPE is the item path the children render in."
  (cl-every (pcase-lambda (`(,id . ,_))
              (let ((child (a2ui-surface-component surface id)))
                (or (null child)
                    (member (gethash "component" child) a2ui-vui--single-line-types))))
            (a2ui-render-child-ids component surface scope)))

(defun a2ui-vui--row (c surface scope)
  "Render Row-like C of SURFACE in SCOPE with its children side by side.
Children wrap onto further lines when they do not fit.  A Row holding
editable widgets stacks as a column instead; see
`a2ui-vui--field-types'."
  (let ((children (a2ui-vui-children c surface scope)))
    (let ((justify (pcase (gethash "justify" c)
                     ("center" :center) ("end" :end)
                     ((or "spaceBetween" "spaceAround" "spaceEvenly") :space-between)
                     (_ :start)))
          (width (max 20 (- a2ui-vui-width a2ui-vui--indent))))
      (cond
       ;; vui ignores :justify when wrapping, so a justified row of
       ;; one-line children is laid out unwrapped.
       ((and (not (eq justify :start)) (a2ui-vui--single-line-p c surface scope))
        (apply #'vui-flex :spacing 2 :width width :justify justify children))
       ((a2ui-vui--widget-free-p c surface scope)
        (apply #'vui-flex :wrap t :spacing 2 :width width children))
       (t (apply #'vui-vstack children))))))

(a2ui-define-component basic "Row" (c surface scope)
  (a2ui-vui--row c surface scope))

(a2ui-define-component basic "List" (c surface scope)
  (if (equal (gethash "direction" c) "horizontal")
      (a2ui-vui--row c surface scope)
    (apply #'vui-vstack (a2ui-vui-children c surface scope))))

;;;;; View state

(defvar a2ui-vui--local (make-hash-table :test 'eq :weakness 'key)
  "Surface -> hash table of view state the data model does not hold.")

(defun a2ui-vui-local (surface key default)
  "Return SURFACE's view state at KEY, or DEFAULT.
View state, such as a fold or the selected tab, belongs to this
renderer, not to the data model the agent sees."
  (if-let* ((table (gethash surface a2ui-vui--local)))
      (gethash key table default)
    default))

(defun a2ui-vui-set-local (surface key value)
  "Set SURFACE's view state at KEY to VALUE and re-render."
  (puthash key value (or (gethash surface a2ui-vui--local)
                         (puthash surface (make-hash-table :test 'equal) a2ui-vui--local)))
  (a2ui-vui-refresh surface))

(a2ui-define-component basic "Card" (c surface scope)
  (vui-vstack
   (a2ui-vui--rule)
   (vui-vstack :indent 2 (let ((a2ui-vui--indent (+ a2ui-vui--indent 2)))
                           (a2ui-vui-render surface (gethash "child" c) scope)))
   (a2ui-vui--rule)))

(defun a2ui-vui--modal-opener (surface modal scope)
  "Return a command opening MODAL of SURFACE, its content in SCOPE."
  (lambda ()
    (interactive)
    (a2ui-vui-open-modal surface (gethash "id" modal) (gethash "content" modal) scope)))

(a2ui-define-component basic "Button" (c surface scope)
  (let* ((variant (gethash "variant" c))
         (failures (a2ui-check-failures c surface scope))
         (modal (a2ui-render-modal-of surface (gethash "id" c)))
         (open (and modal (a2ui-vui--modal-opener surface modal scope))))
    (vui-button (a2ui-render-label surface (gethash "child" c) scope)
      :key (a2ui-render-key c scope)
      :face (cond ((and failures (not open)) 'a2ui-button-inactive)
                  ((equal variant "primary") 'a2ui-button-primary))
      :no-decoration (equal variant "borderless")
      :help-echo (and failures (not open) (string-join failures "\n"))
      :on-click (lambda ()
                  ;; A Modal's trigger only opens the modal; it
                  ;; sends nothing.
                  (if-let* (((not open))
                            (now (a2ui-render-submit-failures c surface scope)))
                      (progn
                        (a2ui-vui-refresh surface)
                        (message "%s" (string-join now " ")))
                    (if open
                        (funcall open)
                      (a2ui-dispatch-action surface c scope)))))))

(a2ui-define-component basic "Tabs" (c surface scope)
  (let* ((tabs (cl-remove-if-not #'hash-table-p (append (gethash "tabs" c) nil)))
         (key (a2ui-render-key c scope))
         (selected (min (a2ui-vui-local surface key 0) (max 0 (1- (length tabs)))))
         (select (lambda (n) (a2ui-vui-set-local surface key (mod n (max 1 (length tabs))))))
         (titles (cl-loop for tab in tabs for i from 0
                          collect (let* ((i i)
                                         (prev (lambda () (interactive) (funcall select (1- i))))
                                         (next (lambda () (interactive) (funcall select (1+ i)))))
                                    (vui-button (a2ui-render-string tab "title" surface scope)
                                      :key (format "%s/tab/%d" key i)
                                      :face (if (= i selected) 'a2ui-tab-selected 'a2ui-tab)
                                      :help-echo "RET shows this tab; left and right switch"
                                      :keymap (define-keymap "<left>" prev "<right>" next)
                                      :on-click (lambda () (funcall select i)))))))
    (if (null tabs)
        (a2ui-vui--placeholder "[no tabs]")
      (vui-vstack
       (apply #'vui-flex :wrap t :spacing 1 :width (- a2ui-vui-width a2ui-vui--indent) titles)
       (a2ui-vui--rule)
       (a2ui-vui-render surface (gethash "child" (nth selected tabs)) scope)))))

(a2ui-define-component basic "Modal" (c surface scope)
  (let ((trigger (gethash "trigger" c)))
    (pcase (a2ui-render-modal-placement c surface)
      ('elsewhere nil)
      ('button (a2ui-vui-render surface trigger scope))
      (_ (vui-hstack :spacing 1
                     (a2ui-vui-render surface trigger scope)
                     (vui-button "Open" :key (concat (a2ui-render-key c scope) "/open")
                       :on-click (a2ui-vui--modal-opener surface c scope)))))))

(a2ui-define-component basic "TextField" (c surface scope)
  (let* ((path (a2ui-binding-path c "value" scope))
         (key (a2ui-render-key c scope))
         (failures-fn (lambda () (a2ui-render-text-field-failures c surface scope)))
         ;; Read as the field's own: typing in it changes neither
         (value (let ((a2ui-vui--reader key)) (a2ui-render-string c "value" surface scope)))
         (failures (let ((a2ui-vui--reader key)) (funcall failures-fn))))
    (a2ui-vui--record-failures key failures)
    (vui-vstack
     (if (equal (gethash "variant" c) "longText")
         (a2ui-vui--long-text c surface scope path value)
       (vui-hstack
        (a2ui-vui--label-prefix c surface scope)
        (vui-field :key key
                   :value value
                   :size a2ui-vui-field-width
                   :secret (equal (gethash "variant" c) "obscured")
                   :on-change (lambda (v) (a2ui-vui--write surface path v key failures-fn)))))
     (a2ui-vui--failures failures))))

(a2ui-define-component basic "CheckBox" (c surface scope)
  (let ((path (a2ui-binding-path c "value" scope)))
    (a2ui-vui--input
     c surface scope
     (vui-checkbox :key (a2ui-render-key c scope)
                   :checked (a2ui-true-p (a2ui-resolve-prop c "value" surface scope))
                   :label (a2ui-render-string c "label" surface scope)
                   :on-change (lambda (v) (a2ui-vui--write surface path (a2ui-bool v)))))))

(defun a2ui-vui--label-prefix (c surface scope)
  "Return a \"Label:\" text vnode for C on SURFACE in SCOPE, or nil."
  (when-let* ((text (a2ui-render-label-text c surface scope)))
    (vui-text text)))

(defun a2ui-vui--input (c surface scope control)
  "Return CONTROL for input C, with its failing checks shown beneath.
SURFACE and SCOPE are where C's checks are evaluated."
  (if-let* ((failures (a2ui-vui--failures (a2ui-render-shown-failures c surface scope))))
      (vui-vstack control failures)
    control))

(a2ui-define-component basic "ChoicePicker" (c surface scope)
  (let* ((path (a2ui-binding-path c "value" scope))
         (selected (a2ui-render-selection (a2ui-resolve-prop c "value" surface scope)))
         (options (cl-loop for o across (or (gethash "options" c) [])
                           when (hash-table-p o)
                           collect (cons (a2ui-stringify (gethash "value" o))
                                         (a2ui-render-string o "label" surface scope))))
         (label (a2ui-render-string c "label" surface scope))
         (key (a2ui-render-key c scope))
         (write (lambda (values) (a2ui-vui--write surface path (vconcat values)))))
    (a2ui-vui--input
     c surface scope
     (if (equal (gethash "variant" c) "multipleSelection")
         (let ((boxes
                (mapcar
                 (pcase-lambda (`(,value . ,text))
                   (vui-checkbox
                    :key (concat key "/" value)
                    :checked (member value selected)
                    :label text
                    :on-change
                    (lambda (on)
                      ;; Keep the options' order, whatever the click order.
                      (funcall write
                               (cl-loop for (v . _) in options
                                        when (if (equal v value) on (member v selected))
                                        collect v)))))
                 options)))
           (vui-vstack
            (a2ui-vui--label-prefix c surface scope)
            (if (equal (gethash "displayStyle" c) "chips")
                (apply #'vui-hstack :spacing 2 boxes)
              (apply #'vui-vstack :indent 2 boxes))))
       (vui-hstack
        (a2ui-vui--label-prefix c surface scope)
        (vui-select :key key
                    :value (car selected)
                    :options options
                    :prompt (format "%s: " (if (string-empty-p label) "Choose" label))
                    :on-change (lambda (v) (funcall write (list v)))))))))

(defun a2ui-vui--gauge (value lo hi)
  "Return a bar showing where VALUE lies between LO and HI."
  (let* ((width 20)
         (filled (if (> hi lo)
                     (round (* width (/ (float (- (min hi (max lo value)) lo)) (- hi lo))))
                   0)))
    (concat "▕" (make-string filled ?█) (make-string (- width filled) ?░) "▏")))

(a2ui-define-component basic "Slider" (c surface scope)
  (let* ((path (a2ui-binding-path c "value" scope))
         (lo (or (a2ui-number (gethash "min" c)) 0))
         (hi (or (a2ui-number (gethash "max" c)) 100))
         (value (or (a2ui-number (a2ui-resolve-prop c "value" surface scope)) lo))
         (step (a2ui-render-slider-step lo hi value))
         (key (a2ui-render-key c scope))
         (set (lambda (v) (a2ui-vui--write surface path
                                            (a2ui-render-tidy-number (min hi (max lo v))))))
         (down (lambda () (interactive) (funcall set (- value step))))
         (up (lambda () (interactive) (funcall set (+ value step)))))
    (a2ui-vui--input
     c surface scope
     (vui-hstack
      (a2ui-vui--label-prefix c surface scope)
      (vui-button "-" :key (concat key "-") :on-click down)
      (vui-button (a2ui-stringify value)
        :key key
        :keymap (define-keymap "-" down "+" up "<left>" down "<right>" up)
        :help-echo (format "%s to %s; - and + step by %s, RET to type a value" lo hi step)
        :on-click (lambda ()
                    (funcall set (read-number (format "Value (%s–%s): " lo hi) value))))
      (vui-button "+" :key (concat key "+") :on-click up)
      (vui-text (a2ui-vui--gauge value lo hi) :face 'a2ui-rule)
      (vui-text (format "%s–%s" lo hi) :face 'shadow)))))

(a2ui-define-component basic "DateTimeInput" (c surface scope)
  (let* ((path (a2ui-binding-path c "value" scope))
         (kind (a2ui-render-datetime-kind c))
         (value (a2ui-render-string c "value" surface scope))
         (time (and (not (string-empty-p value)) (a2ui-render-parse-datetime value)))
         (lo (a2ui-stringify (a2ui-resolve-prop c "min" surface scope)))
         (hi (a2ui-stringify (a2ui-resolve-prop c "max" surface scope)))
         (label (a2ui-render-string c "label" surface scope)))
    (a2ui-vui--input
     c surface scope
     (vui-hstack
      (a2ui-vui--label-prefix c surface scope)
      (vui-button (cond (time (format-time-string
                               (nth 2 (assq kind a2ui-render-datetime-formats)) time))
                        ((string-empty-p value) "Pick…")
                        (t value))
        :key (a2ui-render-key c scope)
        :on-click
        (lambda ()
          (let ((iso (a2ui-render-read-datetime
                      (format "%s: " (if (string-empty-p label) "Date" label)) kind time)))
            ;; ISO 8601 strings of one kind sort as their times do.
            (cond ((and (not (string-empty-p lo)) (string< iso lo))
                   (message "Choose %s or later" lo))
                  ((and (not (string-empty-p hi)) (string< hi iso))
                   (message "Choose %s or earlier" hi))
                  (t (a2ui-vui--write surface path iso))))))))))

;;;;; Media

(defun a2ui-vui--link (label url &optional key)
  "Return a button showing LABEL that opens URL after asking.
KEY is its reconciliation key."
  (vui-button label
    :key key
    :no-decoration t
    :face 'a2ui-link
    :help-echo url
    :on-click (lambda ()
                (condition-case err
                    (a2ui-open-url url)
                  (a2ui-error (message "%s" (error-message-string err)))))))

(defun a2ui-vui--media (c surface scope glyph kind)
  "Render media component C of SURFACE in SCOPE as a link.
GLYPH marks the link, labelled KIND when C has no description."
  (let ((url (a2ui-render-string c "url" surface scope))
        (description (a2ui-render-string c "description" surface scope)))
    (if (string-empty-p url)
        (a2ui-vui--placeholder (format "[%s]" kind))
      (a2ui-vui--link (format "%s %s" glyph (if (string-empty-p description) kind description))
                      url (a2ui-render-key c scope)))))

;;;;; Images

(defvar a2ui-vui--images (make-hash-table :test 'equal)
  "URL -> fetched image bytes, `loading', or (failed . TIME), oldest first.")

(defconst a2ui-vui--image-cache-bytes (* 50 1024 1024)
  "How many bytes of fetched images to keep; the oldest go first.")

(defconst a2ui-vui--image-retry-seconds 60
  "How long a failed image fetch shows as failed before it is tried again.")

(defun a2ui-vui--cached-image (url)
  "Return the bytes fetched from URL, `loading', `failed', or nil."
  (pcase (gethash url a2ui-vui--images)
    (`(failed . ,time) (and (< (- (float-time) time) a2ui-vui--image-retry-seconds)
                            'failed))
    (value value)))

(defun a2ui-vui--cache-image (url value)
  "Remember VALUE fetched from URL, forgetting the oldest images past the budget."
  (remhash url a2ui-vui--images)
  (puthash url value a2ui-vui--images)
  (let ((total 0) old)
    (maphash (lambda (k v) (when (stringp v)
                             (cl-incf total (length v))
                             (push k old)))
             a2ui-vui--images)
    (dolist (k (nreverse old))
      (when (> total a2ui-vui--image-cache-bytes)
        (cl-decf total (length (gethash k a2ui-vui--images)))
        (remhash k a2ui-vui--images)))))

(defun a2ui-vui--data-url-bytes (url)
  "Return the decoded bytes of URL if it is a base64 data: image URL."
  (when (string-match "\\`data:image/[-+.a-zA-Z0-9]+;base64," url)
    (ignore-errors (base64-decode-string (substring url (match-end 0))))))

(defun a2ui-vui--fetch-image (url surface &optional done)
  "Fetch the image at URL in the background, then re-render SURFACE.
DONE, when non-nil, is called with SURFACE in place of
`a2ui-vui-refresh', for a renderer that must show the image too."
  (puthash url 'loading a2ui-vui--images)
  (url-retrieve
   url
   (lambda (status)
     (let ((data (and (not (plist-get status :error))
                      (progn (set-buffer-multibyte nil)
                             (goto-char (point-min))
                             (re-search-forward "\r?\n\r?\n" nil t))
                      (buffer-substring-no-properties (point) (point-max)))))
       (kill-buffer)
       (a2ui-vui--cache-image url (if (and data (<= (length data) a2ui-vui-image-max-bytes)
                                           (image-type-from-data data))
                                      data
                                    (cons 'failed (float-time))))
       (funcall (or done #'a2ui-vui-refresh) surface)))
   nil t t))

(defun a2ui-vui--fetch-allowed-p (url)
  "Return non-nil if URL may be fetched without asking."
  (or (eq a2ui-vui-inline-images t)
      (member (url-host (url-generic-parse-url url)) a2ui-vui-image-hosts)))

(defun a2ui-vui--image-vnode (c data label scope)
  "Return a vnode showing image DATA for Image C in SCOPE, or nil.
LABEL describes it, for `help-echo' and where images cannot show."
  (let* ((small (member (gethash "variant" c) '("icon" "avatar")))
         (image (ignore-errors
                  (create-image data nil t
                                :max-width (* (max 8 (- a2ui-vui-width a2ui-vui--indent)) (frame-char-width))
                                :max-height (* (if small 2 16) (frame-char-height))
                                :ascent 'center))))
    (when image
      ;; Distinct text per image, so vui redraws when the image changes.
      (vui-text (propertize (format "[%s %s]" label (sxhash-equal data))
                            'display image 'help-echo label)
        :key (a2ui-render-key c scope)))))

(a2ui-define-component basic "Image" (c surface scope)
  (let* ((url (a2ui-render-string c "url" surface scope))
         (description (a2ui-render-string c "description" surface scope))
         (label (if (string-empty-p description) "Image" description))
         (inline (and a2ui-vui-inline-images (not (string-empty-p url)) (display-images-p)))
         (web (string-match-p "\\`https?://" url))
         (data (and inline (or (a2ui-vui--data-url-bytes url) (and web (a2ui-vui--cached-image url)))))
         (link (lambda () (a2ui-vui--media c surface scope "▣" "Image"))))
    (cond
     ((stringp data) (or (a2ui-vui--image-vnode c data label scope) (funcall link)))
     ((or (not inline) (not web) (eq data 'failed)) (funcall link))
     ((eq data 'loading) (vui-text (format "▣ %s (loading…)" label) :face 'shadow))
     ((a2ui-vui--fetch-allowed-p url)
      (a2ui-vui--fetch-image url surface)
      (vui-text (format "▣ %s (loading…)" label) :face 'shadow))
     (t (vui-hstack :spacing 1
                    (funcall link)
                    (vui-button "show"
                      :key (concat (a2ui-render-key c scope) "/show")
                      :help-echo (format "Fetch and show %s" url)
                      :on-click (lambda ()
                                  (when (y-or-n-p (format "Agent wants to show the image at %s; fetch it? " url))
                                    (a2ui-vui--fetch-image url surface)
                                    (a2ui-vui-refresh surface)))))))))

(a2ui-define-component basic "Video" (c surface scope)
  (a2ui-vui--media c surface scope "▶" "Video"))

(a2ui-define-component basic "AudioPlayer" (c surface scope)
  (a2ui-vui--media c surface scope "♪" "Audio"))

;;;; Long text editing

(defvar-local a2ui-vui--edit-commit nil
  "Function called with the text when this edit buffer is committed.")

(defun a2ui-edit-commit ()
  "Save the text of this edit buffer back to its field and close it."
  (interactive)
  (let ((commit a2ui-vui--edit-commit)
        (text (buffer-substring-no-properties (point-min) (point-max))))
    (quit-window t)
    (funcall commit text)))

(defun a2ui-edit-abort ()
  "Close this edit buffer without saving."
  (interactive)
  (quit-window t))

(defvar-keymap a2ui-edit-mode-map
  :doc "Keymap for buffers editing a long A2UI text field."
  "C-c C-c" #'a2ui-edit-commit
  "C-c C-k" #'a2ui-edit-abort)

(define-minor-mode a2ui-edit-mode
  "Minor mode for editing a long A2UI text field in its own buffer.

\\{a2ui-edit-mode-map}"
  :lighter " A2UI-Edit")

(defun a2ui-vui-edit-text (title text commit)
  "Pop up a buffer named after TITLE to edit TEXT.
COMMIT is called with the new text on \\[a2ui-edit-commit]."
  (let ((buffer (generate-new-buffer (format "*a2ui-edit: %s*" title))))
    (with-current-buffer buffer
      (insert text)
      (text-mode)
      (a2ui-edit-mode 1)
      (setq a2ui-vui--edit-commit commit)
      (setq header-line-format
            (substitute-command-keys
             " Edit, then \\[a2ui-edit-commit] to save or \\[a2ui-edit-abort] to cancel"))
      (set-buffer-modified-p nil)
      (goto-char (point-min)))
    (pop-to-buffer buffer)
    buffer))

(defun a2ui-vui--long-text (c surface scope path value)
  "Render longText field C of SURFACE at PATH: VALUE and an Edit button.
SCOPE is the item path C renders in."
  (let ((label (a2ui-render-string c "label" surface scope)))
    (vui-vstack
     (a2ui-vui--label-prefix c surface scope)
     (vui-vstack :indent 2
                 (if (string-empty-p value)
                     (vui-text "(empty)" :face 'shadow)
                   (a2ui-vui--lines value))
                 (vui-button "Edit"
                   :key (a2ui-render-key c scope)
                   :on-click (lambda ()
                               (a2ui-vui-edit-text
                                (if (string-empty-p label) (gethash "id" c) label)
                                value
                                (lambda (text)
                                  ;; The surface may have been deleted meanwhile.
                                  (when (eq surface (a2ui-session-surface
                                                     (a2ui-surface-session surface)
                                                     (a2ui-surface-id surface)))
                                    (a2ui-vui--write surface path text))))))))))

;;;; Surface views

(defvar a2ui-vui--views (make-hash-table :test 'eq :weakness 'key)
  "Session -> hash table of surface id -> (BUFFER . BUMP-FN).")

(defun a2ui-vui--view (session surface-id)
  "Return the (BUFFER . BUMP-FN) view of SURFACE-ID in SESSION, or nil."
  (when-let* ((views (gethash session a2ui-vui--views)))
    (gethash surface-id views)))

(defvar a2ui-vui--extra-views (make-hash-table :test 'eq :weakness 'key)
  "Session -> list of (SURFACE-ID . BUMP-FN) of open modals and inline views.")

(defun a2ui-vui--bump-extra (session surface-id &optional write)
  "Re-render the modals and inline views of SURFACE-ID in SESSION.
WRITE is the edit being announced, as in `a2ui-render-writing'.
Return non-nil if there were any."
  (let (found)
    (dolist (view (gethash session a2ui-vui--extra-views))
      (when (equal (car view) surface-id)
        (setq found t)
        (funcall (cdr view) write)))
    found))

(defun a2ui-vui--change (session surface-id)
  "Return the write being announced about SURFACE-ID of SESSION, or nil.
A field edit is `a2ui-render-writing'.  A write the core confines to
`a2ui-change-path', such as the AG-UI state mirror, is described the
same way, with no field: views showing nothing under it are left."
  (or a2ui-render-writing
      (when-let* ((path a2ui-change-path)
                  (surface (a2ui-session-surface session surface-id)))
        (list surface (a2ui-render-canonical-path path) nil nil nil))))

(defun a2ui-vui--on-change (session surface-id)
  "Re-render the views of SURFACE-ID in SESSION, showing new surfaces.
A new surface goes to the session's `display-fn' when it has one, and
to `a2ui-show-surface' otherwise, which picks the renderer.  A write
confined to `a2ui-change-path' shows no surface that is not shown
already.  A surface that another renderer shows is left to it."
  (let* ((write (a2ui-vui--change session surface-id))
         (elsewhere (a2ui-vui--bump-extra session surface-id write)))
    (if-let* ((view (a2ui-vui--view session surface-id)))
        (funcall (cdr view) write)
      ;; A surface another renderer shows is that renderer's.
      (when (and a2ui-vui-auto-show (not elsewhere) (not a2ui-change-path)
                 (a2ui-session-surface session surface-id)
                 (not (a2ui-render-shown-p session surface-id)))
        (if-let* ((display (a2ui-session-display-fn session)))
            (funcall display surface-id)
          (a2ui-show-surface session surface-id))))))

(defun a2ui-vui-attach (session)
  "Make this renderer SESSION's change listener.
An existing `on-change-fn' keeps being called."
  (unless (gethash session a2ui-vui--views)
    (puthash session (make-hash-table :test 'equal) a2ui-vui--views)
    (let ((previous (a2ui-session-on-change-fn session)))
      (setf (a2ui-session-on-change-fn session)
            (lambda (surface-id)
              (when previous (funcall previous surface-id))
              (a2ui-vui--on-change session surface-id)))))
  session)

(defun a2ui-vui--bumper ()
  "Return a function that renders the view being mounted again.
Given a field edit (see `a2ui-render-writing'), the function does
nothing when the edit changes nothing the view shows."
  (let ((view vui--current-instance)
        (bump (vui-with-async-context (vui-set-state :tick #'1+))))
    (lambda (&optional write)
      (unless (and write (a2ui-vui--unaffected-p view write))
        (funcall bump)))))

(vui-defcomponent a2ui-vui-surface-view (session surface-id)
  :state ((tick 0))
  :on-mount
  (progn
    (puthash surface-id
             (cons (current-buffer) (a2ui-vui--bumper))
             (gethash session a2ui-vui--views))
    (lambda ()
      (when-let* ((views (gethash session a2ui-vui--views)))
        (remhash surface-id views))))
  :render
  (let ((surface (a2ui-session-surface session surface-id)))
    (ignore tick)
    (a2ui-vui--recording-reads
      (cond ((null surface)
             (vui-text (format "Surface %s was deleted." surface-id) :face 'shadow))
            ((a2ui-surface-component surface "root")
             (a2ui-vui-render surface "root" nil))
            (t (vui-text "Waiting for agent…" :face 'shadow))))))

(defvar-local a2ui-vui-session nil
  "The session whose surface this buffer shows.")
(put 'a2ui-vui-session 'permanent-local t)

(defvar-local a2ui-vui-surface-id nil
  "The id of the surface this buffer shows.")
(put 'a2ui-vui-surface-id 'permanent-local t)

(defun a2ui-vui--header-line ()
  "Return the header line naming the agent and surface of this buffer."
  (let* ((surface (a2ui-session-surface a2ui-vui-session a2ui-vui-surface-id))
         (theme (and surface (a2ui-surface-theme surface)))
         (claimed (and (hash-table-p theme) (gethash "agentDisplayName" theme)))
         (agent (or (and a2ui-trust-agent-display-name claimed)
                    (a2ui-session-name a2ui-vui-session)
                    "agent")))
    (concat " " (propertize (format "%s" agent) 'face 'bold) "  " a2ui-vui-surface-id)))

(defun a2ui-vui-refresh (surface)
  "Re-render the view of SURFACE, and its open modals, if it has them."
  (a2ui-vui--bump-extra (a2ui-surface-session surface) (a2ui-surface-id surface))
  (when-let* ((view (a2ui-vui--view (a2ui-surface-session surface) (a2ui-surface-id surface))))
    (funcall (cdr view))))

(defun a2ui-surface-refresh (&rest _)
  "Re-render the surface in the current buffer."
  (interactive)
  (when-let* ((view (a2ui-vui--view a2ui-vui-session a2ui-vui-surface-id)))
    (funcall (cdr view))))

(defun a2ui-surface-delete ()
  "Delete the surface in the current buffer and kill the buffer.
A model waiting for a press on it is told the surface was closed."
  (interactive)
  (when (and a2ui-vui-session (yes-or-no-p (format "Delete surface %s? " a2ui-vui-surface-id)))
    (a2ui-delete-surface a2ui-vui-session a2ui-vui-surface-id)
    (kill-buffer)))

(declare-function a2ui-surface-toggle-renderer "a2ui-canvas" ())

(defvar-keymap a2ui-surface-mode-map
  :doc "Keymap for buffers showing an A2UI surface."
  "C-c C-k" #'a2ui-surface-delete
  "C-c C-t" #'a2ui-surface-toggle-renderer)

(define-minor-mode a2ui-surface-mode
  "Minor mode for buffers showing an A2UI surface.
TAB and S-TAB move between controls, RET activates, \\`g' re-renders
and \\`q' buries the buffer.

\\{a2ui-surface-mode-map}"
  :lighter " A2UI"
  (when a2ui-surface-mode
    (setq-local revert-buffer-function #'a2ui-surface-refresh)
    (setq header-line-format '(:eval (a2ui-vui--header-line)))))

;;;; Inline surfaces

(defvar-local a2ui-vui--inline-p nil
  "Non-nil in a buffer that holds inline A2UI surfaces.")

(defun a2ui-vui--outside-inline-edit (orig from to)
  "Call ORIG, `widget-before-change', unless FROM to TO is outside inline views.
widget.el refuses every edit outside a field in a buffer with widgets,
which would freeze the rest of a chat buffer around an inline surface.
Its text stays protected."
  (unless (and a2ui-vui--inline-p (not (a2ui-vui--inline-change-p from to)))
    (funcall orig from to)))

(defun a2ui-vui--inline-change-p (from to)
  "Return non-nil if changing the text from FROM to TO touches an inline view.
Insertion at either edge of a view is outside it."
  (seq-some (lambda (instance)
              (pcase (vui--inline-bounds instance)
                (`(,start . ,end) (if (= from to)
                                      (< start from end)
                                    (and (< from end) (> to start))))))
            vui--inline-instances))

(defun a2ui-vui--mark-inline (properties)
  "Put PROPERTIES on the region of the inline view now mounting or updating."
  (pcase (and vui--current-instance (vui--inline-bounds vui--current-instance))
    (`(,start . ,end)
     (with-silent-modifications
       (add-text-properties start end (append '(rear-nonsticky t) properties))))))

(vui-defcomponent a2ui-vui-inline-view (session surface-id properties newline)
  :state ((tick 0))
  :on-mount
  (let ((view (cons surface-id (a2ui-vui--bumper))))
    (push view (gethash session a2ui-vui--extra-views))
    (a2ui-vui--mark-inline properties)
    (lambda () (puthash session (delq view (gethash session a2ui-vui--extra-views)) a2ui-vui--extra-views)))
  :on-update (a2ui-vui--mark-inline properties)
  :render
  (let ((surface (a2ui-session-surface session surface-id)))
    (ignore tick)
    (vui-fragment
     (when newline (vui-newline))
     (vui-vstack
      (vui-text (format "┌─ %s" surface-id) :face 'a2ui-rule)
      (a2ui-vui--recording-reads
        (cond ((null surface)
               (vui-text (format "Surface %s was deleted." surface-id) :face 'shadow))
              ((a2ui-surface-component surface "root")
               (a2ui-vui-render surface "root" nil))
              (t (vui-text "Waiting for agent…" :face 'shadow))))
      (vui-text "└─" :face 'a2ui-rule))
     (vui-newline))))

(defun a2ui-vui-insert-inline (session surface-id &optional position properties)
  "Show SURFACE-ID of SESSION inside the current buffer, at POSITION, with vui.
POSITION defaults to point.  The surface is live, as in its own
buffer, and the rest of the buffer stays editable.  PROPERTIES, a
plist, go on its text after every render, e.g. (gptel ignore) to keep
it out of a gptel prompt.  Return the vui instance; `vui-unmount'
removes the surface again.  `a2ui-insert-surface' calls this when
vui is the renderer."
  (a2ui-vui-attach session)
  (advice-add 'widget-before-change :around #'a2ui-vui--outside-inline-edit)
  (setq a2ui-vui--inline-p t)
  (let ((pos (or position (point))))
    (vui-mount-inline (vui-component 'a2ui-vui-inline-view
                                     :session session :surface-id surface-id
                                     :properties properties
                                     :newline (save-excursion (goto-char pos) (not (bolp))))
                      pos)))

(defun a2ui-vui-unload-function ()
  "Remove the advice `a2ui-vui-insert-inline' installs."
  (advice-remove 'widget-before-change #'a2ui-vui--outside-inline-edit)
  nil)

;;;; Modals

(defcustom a2ui-vui-modal-display-action
  '((display-buffer-reuse-window display-buffer-below-selected)
    (window-height . fit-window-to-buffer))
  "How `display-buffer' shows a Modal's content.
Entries in `display-buffer-alist' for `*a2ui: SURFACE/MODAL*' buffers
take precedence."
  :type 'sexp
  :group 'a2ui)

(vui-defcomponent a2ui-vui-modal-view (session surface-id content scope)
  :state ((tick 0))
  :on-mount
  (let ((modal (cons surface-id (a2ui-vui--bumper))))
    (push modal (gethash session a2ui-vui--extra-views))
    (lambda () (puthash session (delq modal (gethash session a2ui-vui--extra-views)) a2ui-vui--extra-views)))
  :render
  (let ((surface (a2ui-session-surface session surface-id)))
    (ignore tick)
    (a2ui-vui--recording-reads
      (if surface
          (a2ui-vui-render surface content scope)
        (vui-text (format "Surface %s was deleted." surface-id) :face 'shadow)))))

(defun a2ui-modal-close ()
  "Close this modal."
  (interactive)
  (quit-window t))

(defvar-keymap a2ui-modal-mode-map
  :doc "Keymap for buffers showing a Modal's content."
  "C-c C-k" #'a2ui-modal-close
  "C-c C-c" #'a2ui-modal-close)

(define-minor-mode a2ui-modal-mode
  "Minor mode for the popup buffer of an A2UI Modal.
Edits go to the surface's data model as in the surface itself.

\\{a2ui-modal-mode-map}"
  :lighter " A2UI-Modal"
  (when a2ui-modal-mode
    (setq-local revert-buffer-function #'a2ui-surface-refresh)
    (setq header-line-format '(:eval (a2ui-vui--header-line)))))

(defvar-local a2ui-vui--modal-content nil
  "The (CONTENT . SCOPE) this Modal popup shows.")

(defun a2ui-vui-open-modal (surface modal-id content scope)
  "Show component CONTENT of SURFACE, in SCOPE, as Modal MODAL-ID's popup.
The popup shows live data and closes with \\<a2ui-modal-mode-map>\\[a2ui-modal-close].
Return its buffer."
  (let* ((session (a2ui-surface-session surface))
         (surface-id (a2ui-surface-id surface))
         (name (format "*a2ui: %s/%s*" surface-id modal-id))
         (buffer (get-buffer name)))
    ;; A templated trigger opens the same Modal for another item
    (when (and (buffer-live-p buffer)
               (not (equal (buffer-local-value 'a2ui-vui--modal-content buffer)
                           (cons content scope))))
      (kill-buffer buffer))
    (unless (buffer-live-p buffer)
      (setq buffer (get-buffer-create name))
      (with-current-buffer buffer
        (setq a2ui-vui-session session
              a2ui-vui-surface-id surface-id
              a2ui-vui--modal-content (cons content scope))
        (vui-render (vui-component 'a2ui-vui-modal-view
                                   :session session :surface-id surface-id
                                   :content content :scope scope)
                    buffer)
        (a2ui-modal-mode 1)))
    (pop-to-buffer buffer a2ui-vui-modal-display-action)
    buffer))

(defun a2ui-vui--buffer-name (surface-id)
  "Return a fresh buffer name for SURFACE-ID."
  (generate-new-buffer-name (format "*a2ui: %s*" surface-id)))

(defun a2ui-vui-display-in-main-window (buffer alist)
  "Display BUFFER in the main editing area, respecting action ALIST.
Reuse an ordinary window already showing BUFFER, otherwise the largest
non-dedicated, non-side window on the selected frame.  Return nil if
none is available, allowing `display-buffer' to try its other actions."
  (let* ((windows (seq-filter
                   (lambda (window)
                     (and (not (window-parameter window 'window-side))
                          (not (window-dedicated-p window))
                          (not (and (cdr (assq 'inhibit-same-window alist))
                                    (eq window (selected-window))))))
                   (window-list nil 'no-minibuffer)))
         (target (or (seq-find (lambda (window) (eq (window-buffer window) buffer)) windows)
                     (car (sort windows
                                (lambda (a b)
                                  (> (* (window-total-width a) (window-total-height a))
                                     (* (window-total-width b) (window-total-height b)))))))))
    (when target
      (display-buffer-use-some-window
       buffer (cons (cons 'some-window (lambda (_buffer _alist) target)) alist)))))

(defun a2ui-vui-mount (session surface-id buffer)
  "Render SURFACE-ID of SESSION with vui into BUFFER, and return BUFFER.
Whatever BUFFER showed before is erased.  BUFFER is not displayed."
  (a2ui-vui-attach session)
  (with-current-buffer buffer
    (setq a2ui-vui-session session
          a2ui-vui-surface-id surface-id)
    (vui-render (vui-component 'a2ui-vui-surface-view
                               :session session :surface-id surface-id)
                buffer)
    (a2ui-surface-mode 1))
  buffer)

(defun a2ui-vui-show-surface (session surface-id)
  "Display SURFACE-ID of SESSION in its vui buffer, mounting it if needed.
Use `a2ui-vui-display-action', unless `display-buffer-alist' overrides
it.  Return the buffer.  `a2ui-show-surface' calls this when vui is
the renderer."
  (a2ui-vui-attach session)
  (let ((buffer (car (a2ui-vui--view session surface-id))))
    (unless (buffer-live-p buffer)
      (setq buffer (a2ui-vui-mount session surface-id
                                   (get-buffer-create (a2ui-vui--buffer-name surface-id)))))
    (display-buffer buffer a2ui-vui-display-action)
    buffer))

(defun a2ui-vui--shows (session surface-id)
  "Tell `a2ui-render-view-functions' where vui shows SURFACE-ID of SESSION."
  (let ((buffer (car (a2ui-vui--view session surface-id))))
    (cond ((buffer-live-p buffer) buffer)
          ((seq-some (lambda (view) (equal (car view) surface-id))
                     (gethash session a2ui-vui--extra-views))
           'inline))))

(add-hook 'a2ui-render-view-functions #'a2ui-vui--shows)

(cl-defmethod a2ui-render-inline-bounds ((instance vui-instance))
  "Return (START . END), the region of vui INSTANCE, or nil."
  (vui--inline-bounds instance))

;;;; The renderer dispatcher

;; `a2ui' holds the dispatcher, which picks a renderer through
;; `a2ui-renderer'.  The old names stay, as aliases of it, so callers
;; that use them get the chosen renderer.
(autoload 'a2ui-display-surface "a2ui")
(autoload 'a2ui-insert-surface "a2ui")
(defalias 'a2ui-show-surface #'a2ui-display-surface)
(defalias 'a2ui-vui-insert-surface #'a2ui-insert-surface)

;;;; Obsolete names

;; These helpers moved to `a2ui-render', which any renderer can use.
(define-obsolete-function-alias 'a2ui-vui-key #'a2ui-render-key "0.5.0")
(define-obsolete-function-alias 'a2ui-vui-child-ids #'a2ui-render-child-ids "0.5.0")
(define-obsolete-function-alias 'a2ui-vui-label #'a2ui-render-label "0.5.0")
(define-obsolete-function-alias 'a2ui-vui-markdown #'a2ui-render-markdown "0.5.0")
(define-obsolete-function-alias 'a2ui-vui-tone-face #'a2ui-render-tone-face "0.5.0")
(define-obsolete-function-alias 'a2ui-vui-read-datetime #'a2ui-render-read-datetime "0.5.0")
(define-obsolete-function-alias 'a2ui-vui--string #'a2ui-render-string "0.5.0")
(define-obsolete-variable-alias 'a2ui-vui-icons 'a2ui-render-icons "0.5.0")

(provide 'a2ui-vui)
;;; a2ui-vui.el ends here
