;;; a2ui-chart.el --- Charts from a Vega-Lite subset, drawn as SVG -*- lexical-binding: t; -*-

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

;; The rendering library behind the Chart component (DESIGN.md,
;; "Chart").  It reads a subset of Vega-Lite and draws it as SVG with
;; svg.el, in colours taken from the user's faces.  Nothing here
;; touches buffers, windows or the network, and the same inputs always
;; give the same SVG.
;;
;; - `a2ui-chart-validate' lists what a spec or its data uses outside
;;   the subset, naming what is supported instead.
;;   `a2ui-chart-validate-spec' gives the same problems with JSON
;;   pointer paths, for a component validator.
;; - `a2ui-chart-theme' derives the palette from faces.
;; - `a2ui-chart-scene' lays a chart out: its SVG nodes, and a hotspot
;;   per datum with its shape, datum and tooltip.  `a2ui-chart-svg'
;;   encodes a scene, optionally with one hotspot focused, and
;;   `a2ui-chart-image-map' turns hotspots into an image `:map'.
;; - `a2ui-chart-render' does all of that at once.
;; - For an Emacs 32 canvas (docs/design/canvas.md), a hybrid scene's
;;   marks are painted into an `a2ui-raster' by `a2ui-chart-paint',
;;   its focus ring by `a2ui-chart-paint-focus', and
;;   `a2ui-chart-hover-map' gives the canvas a coarse hover map.
;; - `a2ui-chart-frame-scene' lays out the frame alone, band axes and
;;   a ramp legend around an empty plot, and `a2ui-chart-heatmap-scene'
;;   puts a Heatmap's matrix in one: as SVG cells averaged down to
;;   `a2ui-chart-max-marks', or for a canvas, painted pixel by pixel.
;;   `a2ui-chart-heatmap-text' draws the matrix in shade characters.
;;
;; JSON values are as `a2ui-json-parse' makes them: hash tables,
;; vectors, nil for null and `:false'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'seq)
(require 'svg)
(require 'color)
(require 'iso8601)
(require 'a2ui-core)
(require 'a2ui-raster)

(defgroup a2ui-chart nil
  "Charts drawn from a Vega-Lite subset."
  :group 'a2ui
  :prefix "a2ui-chart-")

(defcustom a2ui-chart-max-marks 5000
  "Most marks a chart draws.
Line and area series beyond it are downsampled; other marks are an
error.  At most this many hotspots are made."
  :type 'natnum)

(defcustom a2ui-chart-max-rows 50000
  "Most data rows a chart accepts."
  :type 'natnum)

(defcustom a2ui-chart-max-redraws-per-second 4
  "How often a Chart whose data keeps changing is drawn again.
Changes in between show the last image until the interval is up; the
last change is always drawn."
  :type 'number)

(defcustom a2ui-chart-renderer 'auto
  "How a Chart is drawn where Emacs can show canvas images (Emacs 32).
`svg' draws every chart as one SVG image.  `canvas' draws every chart
as a hybrid: an SVG frame of titles, labels and legends around a
canvas holding the gridlines, axes and marks.  `auto' draws a chart
as a hybrid when it has more than `a2ui-chart-canvas-min-marks'
marks, or once its data has twice in a row changed again before
`a2ui-chart-max-redraws-per-second' allowed a redraw; otherwise it
is SVG.  A live chart stays a hybrid, and a dense one becomes SVG
again only below 80% of the threshold.  Where canvas images cannot
be shown, every chart is SVG."
  :type '(choice (const :tag "Hybrid when dense" auto)
                 (const :tag "Always SVG" svg)
                 (const :tag "Always hybrid" canvas)))

(defcustom a2ui-chart-canvas-min-marks 2000
  "Marks above which `auto' in `a2ui-chart-renderer' draws on a canvas.
Marks are counted after line and area series are downsampled."
  :type 'natnum)

(defcustom a2ui-chart-max-raster-marks 50000
  "Most marks a Chart drawn on a canvas draws.
It takes the place of `a2ui-chart-max-marks' for charts drawn on a
canvas; rows are still limited by `a2ui-chart-max-rows'."
  :type 'natnum)

(defcustom a2ui-chart-canvas-max-fps 30
  "How often a Chart drawn on a canvas whose data keeps changing is drawn again.
It takes the place of `a2ui-chart-max-redraws-per-second' for charts
drawn on a canvas; the last change is always drawn."
  :type 'number)

(defcustom a2ui-chart-canvas-hover-cell 8
  "Size in logical pixels of the hover cells of a Chart on a canvas.
Tooltips are one per cell; the cell grows until at most
`a2ui-chart-max-marks' cells hold a mark."
  :type 'natnum)

(defcustom a2ui-heatmap-max-cells 250000
  "Most cells a Heatmap accepts.
A matrix with more is an error asking the agent to downsample it.
Short rows count as padded to the longest."
  :type 'natnum)

(defcustom a2ui-chart-fallback-rows 20
  "Rows of data a Chart shows as text where SVG cannot be displayed."
  :type 'natnum)

(defvar a2ui-chart--now #'float-time
  "Function returning the time in seconds, for the Chart redraw throttle.
Tests bind it to drive the clock.")

(define-error 'a2ui-chart-error "Chart error" 'a2ui-error)

;;;; JSON helpers

(defconst a2ui-chart--absent (make-symbol "absent")
  "Marker for a key missing from a JSON object.")

(defun a2ui-chart--get (object key)
  "Return KEY of OBJECT, or nil when OBJECT is not an object."
  (and (hash-table-p object) (gethash key object)))

(defun a2ui-chart--has (object key)
  "Return non-nil when OBJECT is an object holding KEY, even as null."
  (and (hash-table-p object)
       (not (eq (gethash key object a2ui-chart--absent) a2ui-chart--absent))))

(defun a2ui-chart--keys (object)
  "Return the keys of OBJECT in insertion order."
  (and (hash-table-p object)
       (let (keys)
         (maphash (lambda (k _) (push k keys)) object)
         (nreverse keys))))

(defun a2ui-chart--describe (value)
  "Describe the JSON type of VALUE, with an article."
  (cond ((null value) "null")
        ((memq value '(t :false)) "a boolean")
        ((numberp value) "a number")
        ((stringp value) "a string")
        ((vectorp value) "an array")
        (t "an object")))

(defun a2ui-chart--quote (value)
  "Return VALUE as it would appear in JSON, for a message."
  (if (stringp value) (format "%S" value) (a2ui-json-encode value)))

(defun a2ui-chart--path (&rest segments)
  "Return a JSON pointer built from SEGMENTS."
  (mapconcat (lambda (s)
               (concat "/" (replace-regexp-in-string
                            "/" "~1" (replace-regexp-in-string "~" "~0" (format "%s" s) t t) t t)))
             segments ""))

(defun a2ui-chart--nan-p (value)
  "Return non-nil when VALUE is a NaN."
  (and (floatp value) (isnan value)))

(defun a2ui-chart--number-p (value)
  "Return non-nil when VALUE is a number other than NaN."
  (and (numberp value) (not (a2ui-chart--nan-p value))))

;;;; Fields

(defvar a2ui-chart--field-paths (make-hash-table :test 'equal)
  "Field strings, parsed into key lists.")

(defun a2ui-chart--field-path (field)
  "Split FIELD at dots into keys; a backslash makes the next char literal."
  (or (gethash field a2ui-chart--field-paths)
      (let ((parts nil) (chars nil) (i 0) (n (length field)))
        (while (< i n)
          (let ((c (aref field i)))
            (cond ((and (eq c ?\\) (< (1+ i) n))
                   (push (aref field (1+ i)) chars)
                   (cl-incf i 2))
                  ((eq c ?.)
                   (push (concat (nreverse chars)) parts)
                   (setq chars nil)
                   (cl-incf i))
                  (t (push c chars) (cl-incf i)))))
        (push (concat (nreverse chars)) parts)
        (puthash field (nreverse parts) a2ui-chart--field-paths))))

(defun a2ui-chart--field-value (row field)
  "Return FIELD of ROW, reaching into nested objects, or nil."
  (let ((node row))
    (dolist (key (a2ui-chart--field-path field) node)
      (setq node (a2ui-chart--get node key)))))

(defun a2ui-chart--field-present-p (row field)
  "Return non-nil when ROW has FIELD, even as null."
  (let ((node row) (present t))
    (dolist (key (a2ui-chart--field-path field) present)
      (if (a2ui-chart--has node key)
          (setq node (gethash key node))
        (setq present nil node nil)))))

;;;; Vocabulary

(defconst a2ui-chart--spec-keys
  '("mark" "layer" "encoding" "data" "transform" "title" "width" "height"
    "$schema" "description" "name")
  "Top-level spec keys that are accepted.")

(defconst a2ui-chart--marks '("bar" "line" "area" "point" "rect" "rule")
  "Mark types.")

(defconst a2ui-chart--mark-props
  '("type" "color" "opacity" "filled" "size" "strokeWidth" "point" "tooltip")
  "Mark properties.")

(defconst a2ui-chart--channels '("x" "y" "x2" "y2" "color" "size" "tooltip")
  "Encoding channels.")

(defconst a2ui-chart--channel-props
  '("field" "type" "aggregate" "bin" "timeUnit" "title" "scale" "axis" "legend"
    "sort" "stack" "datum" "value")
  "Channel definition properties.")

(defconst a2ui-chart--types '("quantitative" "temporal" "ordinal" "nominal")
  "Field types.")

(defconst a2ui-chart--aggregates '("count" "sum" "mean" "average" "min" "max")
  "Aggregate operations.")

(defconst a2ui-chart--time-units
  '("year" "yearmonth" "yearmonthdate" "yearmonthdatehours" "month" "date" "day" "hours")
  "Time units, without the utc prefix.")

(defconst a2ui-chart--cyclic-units '("month" "date" "day" "hours")
  "Time units that repeat, and so draw as an ordinal axis.")

(defconst a2ui-chart--colour-names
  '("success" "warning" "error" "muted" "category1" "category2" "category3"
    "category4" "category5" "category6" "category7" "category8")
  "Theme colour names a spec may use.")

(defconst a2ui-chart--month-abbrevs
  ["Jan" "Feb" "Mar" "Apr" "May" "Jun" "Jul" "Aug" "Sep" "Oct" "Nov" "Dec"]
  "Month labels of a cyclic month axis.")

(defconst a2ui-chart--day-abbrevs ["Sun" "Mon" "Tue" "Wed" "Thu" "Fri" "Sat"]
  "Day labels of a cyclic day axis.")

;;;; Validation

(defvar a2ui-chart--problems nil
  "Problems found by the validator, newest first, as (PATH . MESSAGE).")

(defun a2ui-chart--problem (path format-string &rest args)
  "Record a problem at PATH, its message made by FORMAT-STRING and ARGS."
  (push (cons path (apply #'format format-string args)) a2ui-chart--problems))

(defconst a2ui-chart--layer-message
  "layer holds 1 to 4 specs, each {mark, encoding, transform}; nested layers, facet, concat and repeat are not supported"
  "The message for a malformed layer.")

(defconst a2ui-chart--predicate-message
  "A filter predicate is {\"field\"} plus one of equal, lt, lte, gt, gte, range, oneOf, valid; or and, or, not of predicates"
  "The message for a malformed filter predicate.")

(defun a2ui-chart-validate-spec (spec)
  "Return the problems with chart SPEC as a list of (PATH . MESSAGE).
PATH is a JSON pointer relative to the spec, such as
/encoding/x/aggregate.  An empty list means SPEC is in the subset."
  (let ((a2ui-chart--problems nil))
    (if (not (hash-table-p spec))
        (a2ui-chart--problem "" "A chart spec must be an object with mark or layer")
      (a2ui-chart--check-spec spec))
    (delete-dups (nreverse a2ui-chart--problems))))

(defun a2ui-chart-validate (spec &optional data)
  "Return a list of error strings for chart SPEC and its DATA.
DATA is the value of the Chart's data prop, or nil to check the rows
in spec.data.values.  Each string names what is unsupported and what
to use instead; nil means the chart can be drawn."
  (delete-dups (append (mapcar #'cdr (a2ui-chart-validate-spec spec))
                       (a2ui-chart-validate-data spec data))))

(defun a2ui-chart-validate-data (spec data)
  "Return error strings for DATA, the rows to draw SPEC with.
When DATA is nil, the rows are spec.data.values, whose shape the spec
check already covers; then only missing fields are reported here."
  (if data
      (or (mapcar #'cdr (a2ui-chart--row-problems data))
          (a2ui-chart--field-problems spec data))
    (let ((values (a2ui-chart--get (a2ui-chart--get spec "data") "values")))
      (and (vectorp values)
           (null (a2ui-chart--row-problems values))
           (a2ui-chart--field-problems spec values)))))

(defun a2ui-chart--row-problems (rows)
  "Return problems with ROWS as a list of (SUBPATH . MESSAGE)."
  (cond ((not (vectorp rows))
         (list (cons "" "Chart data must be an array of row objects")))
        ((> (length rows) a2ui-chart-max-rows)
         (list (cons "" (format "Chart data has %d rows; at most %d; aggregate or filter on your side"
                                (length rows) a2ui-chart-max-rows))))
        (t (let ((i (cl-position-if-not #'hash-table-p rows)))
             (and i (list (cons (a2ui-chart--path i)
                                (format "Chart data rows must be objects; row %d is %s"
                                        i (a2ui-chart--describe (aref rows i))))))))))

(defun a2ui-chart--spec-fields (spec)
  "Return every field SPEC's encodings name, in order, without repeats."
  (let ((fields nil))
    (cl-labels ((def (d) (let ((f (a2ui-chart--get d "field")))
                           (when (stringp f) (cl-pushnew f fields :test #'equal))))
                (enc (e) (dolist (k (a2ui-chart--keys e))
                           (let ((d (gethash k e)))
                             (if (vectorp d) (mapc #'def d) (def d))))))
      (enc (a2ui-chart--get spec "encoding"))
      (let ((layers (a2ui-chart--get spec "layer")))
        (when (vectorp layers)
          (seq-doseq (layer layers) (enc (a2ui-chart--get layer "encoding"))))))
    (nreverse fields)))

(defun a2ui-chart--field-problems (spec rows)
  "Return a message for each field of SPEC that no row of ROWS has."
  (when (and (vectorp rows) (> (length rows) 0) (cl-every #'hash-table-p rows))
    (let ((names nil) problems)
      (seq-doseq (row rows)
        (dolist (k (a2ui-chart--keys row))
          (unless (member k names) (push k names))))
      (setq names (nreverse names))
      (dolist (field (a2ui-chart--spec-fields spec))
        (unless (seq-some (lambda (row) (a2ui-chart--field-present-p row field)) rows)
          (push (format "Field \"%s\" is in none of the %d rows; their fields are %s"
                        field (length rows)
                        (if (> (length names) 20)
                            (concat (string-join (seq-take names 20) ", ") ", …")
                          (string-join names ", ")))
                problems)))
      (nreverse problems))))

(defun a2ui-chart--check-spec (spec)
  "Check the top level of SPEC."
  (dolist (key (a2ui-chart--keys spec))
    (let ((path (a2ui-chart--path key)))
      (cond ((member key a2ui-chart--spec-keys))
            ((member key '("params" "selection"))
             (a2ui-chart--problem
              path "\"%s\" is not supported: charts have no selections; clicking a mark sends the action with context.datum" key))
            ((member key '("config" "autosize" "padding" "background" "projection" "resolve"))
             (a2ui-chart--problem
              path "\"%s\" is not supported: layout and colours come from Emacs and the user's theme" key))
            (t (a2ui-chart--problem
                path "Chart spec key \"%s\" is not supported; use mark or layer, encoding, data, transform, title, width, height" key)))))
  (when (a2ui-chart--has spec "data")
    (a2ui-chart--check-data (gethash "data" spec) "/data"))
  (when (a2ui-chart--has spec "title")
    (let ((title (gethash "title" spec)))
      (unless (or (stringp title)
                  (and (hash-table-p title) (equal (a2ui-chart--keys title) '("text"))
                       (stringp (gethash "text" title))))
        (a2ui-chart--problem "/title" "title takes a string or {\"text\": string}"))))
  (dolist (key '("width" "height"))
    (when (a2ui-chart--has spec key)
      (let ((v (gethash key spec)))
        (unless (or (a2ui-chart--number-p v) (equal v "container"))
          (a2ui-chart--problem (a2ui-chart--path key) "%s takes a number or \"container\"" key)))))
  (when (and (a2ui-chart--has spec "encoding") (not (hash-table-p (gethash "encoding" spec))))
    (a2ui-chart--problem "/encoding" "encoding takes an object of channels"))
  (when (a2ui-chart--has spec "transform")
    (a2ui-chart--check-transforms (gethash "transform" spec) "/transform"))
  (let ((mark (a2ui-chart--has spec "mark")) (layer (a2ui-chart--has spec "layer")))
    (cond ((eq mark layer) (a2ui-chart--problem "" "A chart spec has either mark or layer"))
          (mark (a2ui-chart--check-unit spec "" nil))
          (t (a2ui-chart--check-layers (gethash "layer" spec) (gethash "encoding" spec))))))

(defun a2ui-chart--check-data (data path)
  "Check DATA, a spec's data object, at PATH."
  (if (not (hash-table-p data))
      (a2ui-chart--problem path "data takes {\"values\": [row objects]}")
    (dolist (key (a2ui-chart--keys data))
      (cond ((equal key "values"))
            ((member key '("url" "name"))
             (a2ui-chart--problem
              (concat path (a2ui-chart--path key))
              "data.%s is not supported: charts never fetch; put rows in data.values or bind the data prop to a path" key))
            (t (a2ui-chart--problem
                (concat path (a2ui-chart--path key))
                "data.%s is not supported; data takes only values: put rows in data.values or bind the data prop to a path" key))))
    (when (a2ui-chart--has data "values")
      (pcase-dolist (`(,sub . ,message) (a2ui-chart--row-problems (gethash "values" data)))
        (a2ui-chart--problem (concat path "/values" sub) "%s" message)))))

(defun a2ui-chart--check-layers (layers top-encoding)
  "Check LAYERS, each merged over TOP-ENCODING."
  (if (not (and (vectorp layers) (<= 1 (length layers) 4)))
      (a2ui-chart--problem "/layer" "%s" a2ui-chart--layer-message)
    (dotimes (i (length layers))
      (let ((layer (aref layers i)) (prefix (a2ui-chart--path "layer" i)))
        (if (not (hash-table-p layer))
            (a2ui-chart--problem prefix "%s" a2ui-chart--layer-message)
          (dolist (key (a2ui-chart--keys layer))
            (cond ((member key '("mark" "encoding" "transform")))
                  ((equal key "data")
                   (a2ui-chart--problem
                    (concat prefix "/data")
                    "Layers share the chart's data; move data to the top level or the data prop"))
                  (t (a2ui-chart--problem (concat prefix (a2ui-chart--path key))
                                          "%s" a2ui-chart--layer-message))))
          (if (not (a2ui-chart--has layer "mark"))
              (a2ui-chart--problem prefix "%s" a2ui-chart--layer-message)
            (a2ui-chart--check-unit layer prefix top-encoding)))))))

(defun a2ui-chart--merge-encoding (top encoding prefix)
  "Merge ENCODING over TOP, channel by channel.
Return a list of (NAME DEF PATH); PATH is under PREFIX for ENCODING's
channels and at the top level for TOP's."
  (let ((channels (mapcar (lambda (k) (list k (gethash k top) (a2ui-chart--path "encoding" k)))
                          (a2ui-chart--keys top))))
    (dolist (k (a2ui-chart--keys encoding))
      (let ((entry (list k (gethash k encoding) (concat prefix (a2ui-chart--path "encoding" k))))
            (cell (assoc k channels)))
        (if cell
            (setcdr cell (cdr entry))
          (setq channels (append channels (list entry))))))
    channels))

(defun a2ui-chart--def-type (def)
  "Return the field type of channel DEF, with Vega-Lite's defaults."
  (or (a2ui-chart--get def "type")
      (cond ((or (a2ui-chart--get def "aggregate")
                 (a2ui-true-p (a2ui-chart--get def "bin")))
             "quantitative")
            ((a2ui-chart--get def "timeUnit") "temporal")
            (t "nominal"))))

(defun a2ui-chart--band-def-p (def)
  "Return non-nil when channel DEF draws as bands or bins."
  (let ((unit (a2ui-chart--get def "timeUnit")))
    (or (member (a2ui-chart--def-type def) '("ordinal" "nominal"))
        (and (stringp unit) (member (string-remove-prefix "utc" unit) a2ui-chart--cyclic-units))
        (a2ui-true-p (a2ui-chart--get def "bin"))
        (equal (a2ui-chart--get (a2ui-chart--get def "scale") "type") "band"))))

(defun a2ui-chart--check-unit (unit prefix top-encoding)
  "Check UNIT, the spec or one layer at PREFIX, merged over TOP-ENCODING."
  (let* ((mark (a2ui-chart--check-mark (gethash "mark" unit) (concat prefix "/mark")))
         (encoding (gethash "encoding" unit))
         ;; A null channel in a layer removes the shared one.
         (channels (seq-filter #'cadr (a2ui-chart--merge-encoding
                                       (and (hash-table-p top-encoding) top-encoding)
                                       (and (hash-table-p encoding) encoding) prefix)))
         (where (concat prefix "/encoding")))
    (unless (string-empty-p prefix)
      (when (and (a2ui-chart--has unit "encoding") (not (hash-table-p encoding)))
        (a2ui-chart--problem where "encoding takes an object of channels"))
      (when (a2ui-chart--has unit "transform")
        (a2ui-chart--check-transforms (gethash "transform" unit) (concat prefix "/transform"))))
    (pcase-dolist (`(,name ,def ,path) channels)
      (if (member name a2ui-chart--channels)
          (a2ui-chart--check-channel name def path mark)
        (a2ui-chart--problem
         path "Encoding channel \"%s\" is not supported; use x, y, x2, y2, color, size or tooltip" name)))
    (when mark
      (let ((x (assoc "x" channels)) (y (assoc "y" channels))
            (x2 (assoc "x2" channels)) (y2 (assoc "y2" channels)))
        (cond ((equal mark "rule")
               (cond ((not (or x y)) (a2ui-chart--problem where "A rule needs x or y"))
                     ((not (or (and x (not y) (not x2) (not y2))
                               (and y (not x) (not x2) (not y2))
                               (and x y (or x2 y2))))
                      (a2ui-chart--problem
                       where "A rule takes x alone, y alone, x and y with x2 or y2, or all four"))))
              ((not (and x y))
               (a2ui-chart--problem where "%s %s needs x and y"
                                    (if (equal mark "area") "An" "A") mark))
              ((equal mark "rect")
               (dolist (axis (list x y))
                 (when (and (hash-table-p (nth 1 axis))
                            (not (a2ui-chart--band-def-p (nth 1 axis)))
                            (not (assoc (concat (car axis) "2") channels)))
                   (a2ui-chart--problem
                    (nth 2 axis)
                    "A rect needs x and y as bands (ordinal, nominal, a cyclic timeUnit or binned quantitative), or continuous extents through x2 and y2")))))))))

(defun a2ui-chart--check-mark (mark path)
  "Check MARK at PATH and return its type, or nil when it has none."
  (cond ((stringp mark)
         (if (member mark a2ui-chart--marks)
             mark
           (a2ui-chart--problem
            path "Mark \"%s\" is not supported; use bar, line, area, point, rect or rule" mark)
           nil))
        ((hash-table-p mark)
         (let ((type (gethash "type" mark)))
           (cond ((member type a2ui-chart--marks))
                 ((stringp type)
                  (a2ui-chart--problem
                   (concat path "/type")
                   "Mark \"%s\" is not supported; use bar, line, area, point, rect or rule" type)
                  (setq type nil))
                 (t (a2ui-chart--problem
                     path "A mark object needs a type: bar, line, area, point, rect or rule")
                    (setq type nil)))
           (dolist (key (a2ui-chart--keys mark))
             (let ((v (gethash key mark)) (sub (concat path (a2ui-chart--path key))))
               (pcase key
                 ("type")
                 ("color" (a2ui-chart--check-colour v sub))
                 ("opacity" (unless (and (a2ui-chart--number-p v) (<= 0 v 1))
                              (a2ui-chart--problem sub "opacity takes a number from 0 to 1")))
                 ((or "filled" "point" "tooltip")
                  (unless (memq v '(t :false))
                    (a2ui-chart--problem sub "%s takes true or false" key)))
                 ((or "size" "strokeWidth")
                  (unless (and (a2ui-chart--number-p v) (>= v 0))
                    (a2ui-chart--problem sub "%s takes a number of pixels" key)))
                 (_ (a2ui-chart--problem
                     sub "Mark property \"%s\" is not supported; use type, color, opacity, filled, size, strokeWidth, point or tooltip" key)))
               (when type
                 (pcase key
                   ((or "filled" "size")
                    (unless (equal type "point")
                      (a2ui-chart--problem sub "%s works only with point marks" key)))
                   ("point" (unless (member type '("line" "area"))
                              (a2ui-chart--problem sub "point works only with line and area marks")))
                   ("strokeWidth"
                    (unless (member type '("line" "rule" "point"))
                      (a2ui-chart--problem sub "strokeWidth works only with line, rule and point marks")))))))
           type))
        (t (a2ui-chart--problem path "mark takes a mark name or {\"type\": name, ...}")
           nil)))

(defun a2ui-chart--check-colour (colour path)
  "Check COLOUR, a theme colour name, at PATH."
  (unless (member colour a2ui-chart--colour-names)
    (a2ui-chart--problem
     path "Colour %s is not supported: colours come from the user's theme; use a tone (success, warning, error, muted) or category1 to category8"
     (a2ui-chart--quote colour))))

(defun a2ui-chart--check-channel (name def path mark)
  "Check channel NAME's DEF at PATH, on a MARK (nil when unknown)."
  (cond ((not (equal name "tooltip")) (a2ui-chart--check-def name def path mark))
        ((vectorp def)
         (dotimes (i (length def))
           (a2ui-chart--check-def name (aref def i) (concat path (a2ui-chart--path i)) mark)))
        ((null def))
        (t (a2ui-chart--check-def name def path mark))))

(defun a2ui-chart--check-def (name def path mark)
  "Check DEF, a definition of channel NAME at PATH, on a MARK."
  (if (not (hash-table-p def))
      (a2ui-chart--problem
       path "%s takes a channel definition, such as {\"field\": \"ms\", \"type\": \"quantitative\"}" name)
    (let ((sub (lambda (k) (concat path (a2ui-chart--path k))))
          (has (lambda (k) (a2ui-chart--has def k)))
          (field (gethash "field" def))
          (aggregate (gethash "aggregate" def)))
      (when (and mark (equal name "size") (not (equal mark "point")))
        (a2ui-chart--problem path "size works only with point marks"))
      (when (and mark (member name '("x2" "y2")) (not (member mark '("rule" "rect"))))
        (a2ui-chart--problem path "x2 and y2 work only with rule and rect marks"))
      (dolist (key (a2ui-chart--keys def))
        (unless (member key a2ui-chart--channel-props)
          (a2ui-chart--problem
           (funcall sub key)
           "Encoding property \"%s\" is not supported; use field, type, aggregate, bin, timeUnit, title, scale, axis, legend, sort, stack, datum or value" key)))
      (when (and (funcall has "field") (not (stringp field)))
        (a2ui-chart--problem (funcall sub "field") "field takes a string"))
      (unless (or (stringp field) (equal aggregate "count") (funcall has "datum")
                  (and (equal name "color") (funcall has "value")))
        (a2ui-chart--problem path "%s needs a field (or aggregate \"count\")" name))
      (when (and (funcall has "type") (not (member (gethash "type" def) a2ui-chart--types)))
        (a2ui-chart--problem
         (funcall sub "type") "type %s is not supported; use quantitative, temporal, ordinal or nominal"
         (a2ui-chart--quote (gethash "type" def))))
      (when (and (funcall has "aggregate") (not (member aggregate a2ui-chart--aggregates)))
        (a2ui-chart--problem
         (funcall sub "aggregate") "aggregate %s is not supported; use count, sum, mean, min or max"
         (a2ui-chart--quote aggregate)))
      (when (funcall has "bin")
        (let ((bin (gethash "bin" def)))
          (unless (or (memq bin '(t :false))
                      (and (hash-table-p bin) (equal (a2ui-chart--keys bin) '("maxbins"))
                           (a2ui-chart--number-p (gethash "maxbins" bin))
                           (<= 2 (gethash "maxbins" bin) 100)))
            (a2ui-chart--problem (funcall sub "bin")
                                 "bin takes true or {\"maxbins\": N} with N from 2 to 100"))))
      (when (funcall has "timeUnit")
        (let ((unit (gethash "timeUnit" def)))
          (unless (and (stringp unit)
                       (member (string-remove-prefix "utc" unit) a2ui-chart--time-units))
            (a2ui-chart--problem
             (funcall sub "timeUnit")
             "timeUnit %s is not supported; use year, yearmonth, yearmonthdate, yearmonthdatehours, month, date, day or hours, optionally with a utc prefix"
             (a2ui-chart--quote unit)))))
      (when (funcall has "title")
        (unless (or (null (gethash "title" def)) (stringp (gethash "title" def)))
          (a2ui-chart--problem (funcall sub "title") "title takes a string or null")))
      (when (funcall has "scale")
        (a2ui-chart--check-scale name def (funcall sub "scale") mark))
      (dolist (key '("axis" "legend"))
        (when (funcall has key)
          (let ((v (gethash key def)))
            (unless (or (null v)
                        (and (hash-table-p v)
                             (cl-every (lambda (k) (equal k "title")) (a2ui-chart--keys v))
                             (or (null (gethash "title" v)) (stringp (gethash "title" v)))))
              (a2ui-chart--problem (funcall sub key) "%s takes only title (or null for no %s)" key key)))))
      (when (funcall has "sort")
        (let ((sort (gethash "sort" def)))
          (cond ((not (or (null sort) (vectorp sort)
                          (member sort '("ascending" "descending" "x" "-x" "y" "-y"))))
                 (a2ui-chart--problem
                  (funcall sub "sort")
                  "sort takes \"ascending\", \"descending\", null, an array of values, or \"x\", \"-x\", \"y\", \"-y\""))
                ((not (and (member name '("x" "y")) (a2ui-chart--band-def-p def)))
                 (a2ui-chart--problem (funcall sub "sort")
                                      "sort works only on band (ordinal or nominal) x and y")))))
      (when (funcall has "stack")
        (unless (member (gethash "stack" def) '(nil :false "zero"))
          (a2ui-chart--problem (funcall sub "stack") "stack takes \"zero\" or null")))
      (when (funcall has "datum")
        (let ((datum (gethash "datum" def)))
          (cond ((and mark (not (and (equal mark "rule") (member name '("x" "y" "x2" "y2")))))
                 (a2ui-chart--problem (funcall sub "datum")
                                      "datum works only on the position channels of a rule"))
                ((not (or (a2ui-chart--number-p datum) (a2ui-chart--time datum)))
                 (a2ui-chart--problem (funcall sub "datum")
                                      "datum takes a number, or an ISO 8601 date for a temporal axis")))))
      (when (funcall has "value")
        (if (equal name "color")
            (a2ui-chart--check-colour (gethash "value" def) (funcall sub "value"))
          (a2ui-chart--problem (funcall sub "value") "value works only on color"))))))

(defun a2ui-chart--check-scale (name def path mark)
  "Check the scale of DEF, channel NAME on a MARK, at PATH."
  (let ((scale (gethash "scale" def)) (type (a2ui-chart--def-type def)))
    (cond ((null scale))
          ((not (hash-table-p scale))
           (a2ui-chart--problem path "scale takes {\"domain\", \"zero\", \"type\"}"))
          (t
           (dolist (key (a2ui-chart--keys scale))
             (unless (member key '("domain" "zero" "type"))
               (a2ui-chart--problem
                (concat path (a2ui-chart--path key))
                "scale %s is not supported; scale takes domain, zero and type, and colours come from the user's theme"
                (a2ui-chart--quote key))))
           (when (a2ui-chart--has scale "type")
             (let ((stype (gethash "type" scale)) (sub (concat path "/type")))
               (cond ((not (member stype '("linear" "log" "time" "band")))
                      (a2ui-chart--problem
                       sub "scale type %s is not supported; use linear, log, time or band"
                       (a2ui-chart--quote stype)))
                     ((and (member stype '("linear" "log")) (not (equal type "quantitative")))
                      (a2ui-chart--problem sub "scale type \"%s\" needs a quantitative field" stype))
                     ((and (equal stype "time") (not (equal type "temporal")))
                      (a2ui-chart--problem sub "scale type \"time\" needs a temporal field"))
                     ((and (equal stype "band")
                           (not (or (member type '("ordinal" "nominal"))
                                    (and (equal type "quantitative") (member name '("x" "y"))
                                         (or (null mark) (member mark '("bar" "rect")))))))
                      (a2ui-chart--problem
                       sub "scale type \"band\" needs an ordinal or nominal field, or a quantitative x or y of a bar or rect")))))
           (when (a2ui-chart--has scale "domain")
             (let ((domain (gethash "domain" scale)))
               (unless (and (vectorp domain)
                            (or (a2ui-chart--band-def-p def)
                                (and (= (length domain) 2)
                                     (cl-every (lambda (v) (or (a2ui-chart--number-p v)
                                                               (a2ui-chart--time v)))
                                               domain))))
                 (a2ui-chart--problem (concat path "/domain")
                                      "scale domain takes [min, max], or the values of a band in order"))))
           (when (a2ui-chart--has scale "zero")
             (unless (memq (gethash "zero" scale) '(t :false))
               (a2ui-chart--problem (concat path "/zero") "scale zero takes true or false")))))))

(defun a2ui-chart--check-transforms (transforms path)
  "Check TRANSFORMS at PATH."
  (cond ((null transforms))
        ((not (vectorp transforms))
         (a2ui-chart--problem path "transform takes an array of {\"filter\": predicate}"))
        (t
         (dotimes (i (length transforms))
           (let ((tf (aref transforms i)) (sub (concat path (a2ui-chart--path i))))
             (if (not (hash-table-p tf))
                 (a2ui-chart--problem sub "transform takes an array of {\"filter\": predicate}")
               (let ((other (seq-remove (lambda (k) (equal k "filter")) (a2ui-chart--keys tf))))
                 (cond (other
                        (a2ui-chart--problem
                         (concat sub (a2ui-chart--path (car other)))
                         "transform %s is not supported; use filter with a field predicate, e.g. {\"filter\": {\"field\": \"status\", \"equal\": \"failed\"}}"
                         (a2ui-chart--quote (car other))))
                       ((stringp (gethash "filter" tf))
                        (a2ui-chart--problem
                         (concat sub "/filter")
                         "Filter expressions are not evaluated; use a field predicate, e.g. {\"field\": \"ms\", \"gt\": 100}"))
                       ((not (a2ui-chart--predicate-ok-p (gethash "filter" tf)))
                        (a2ui-chart--problem (concat sub "/filter") "%s"
                                             a2ui-chart--predicate-message))))))))))

(defun a2ui-chart--predicate-ok-p (predicate)
  "Return non-nil when PREDICATE is a field predicate or a combination."
  (and (hash-table-p predicate)
       (let ((keys (a2ui-chart--keys predicate)))
         (cond ((member keys '(("and") ("or")))
                (let ((v (gethash (car keys) predicate)))
                  (and (vectorp v) (> (length v) 0) (cl-every #'a2ui-chart--predicate-ok-p v))))
               ((equal keys '("not")) (a2ui-chart--predicate-ok-p (gethash "not" predicate)))
               (t (and (stringp (gethash "field" predicate)) (= (length keys) 2)
                       (let* ((op (car (remove "field" keys))) (v (gethash op predicate)))
                         (pcase op
                           ("equal" t)
                           ((or "lt" "lte" "gt" "gte") (or (numberp v) (stringp v)))
                           ("range" (and (vectorp v) (= (length v) 2)
                                         (cl-every (lambda (e) (or (null e) (numberp e) (stringp e))) v)))
                           ("oneOf" (vectorp v))
                           ("valid" (memq v '(t :false)))))))))))

;;;; Colour

(defconst a2ui-chart--category-faces
  '(font-lock-keyword-face font-lock-string-face font-lock-function-name-face
    font-lock-type-face font-lock-constant-face font-lock-variable-name-face
    font-lock-builtin-face a2ui-tone-success a2ui-tone-warning a2ui-tone-error
    font-lock-preprocessor-face font-lock-comment-face)
  "Faces whose foregrounds become category colours, in order.")

(defconst a2ui-chart--light-fallback
  '("#0072B2" "#D55E00" "#009E73" "#CC79A7" "#E69F00" "#56B4E9" "#8B6D2F" "#6A5ACD")
  "Category colours added on a light theme.")

(defconst a2ui-chart--dark-fallback
  '("#56B4E9" "#E69F00" "#4FD1A5" "#F28C6B" "#E3A6CF" "#9DB2FF" "#F0E442" "#C9A27E")
  "Category colours added on a dark theme.")

(defconst a2ui-chart--theme-inputs
  (append '((default . :foreground) (default . :background) (shadow . :foreground)
            (cursor . :background) (a2ui-tone-success . :foreground)
            (a2ui-tone-warning . :foreground) (a2ui-tone-error . :foreground)
            (a2ui-tone-muted . :foreground))
          (mapcar (lambda (face) (cons face :foreground)) a2ui-chart--category-faces))
  "The face attributes a theme is derived from.")

(defvar a2ui-chart--theme-cache (make-hash-table :test 'equal)
  "Themes, keyed by the face colours they were made from.")

(defun a2ui-chart-clear-theme-cache ()
  "Forget every derived chart theme."
  (clrhash a2ui-chart--theme-cache))

(defun a2ui-chart--face-colour (face attribute)
  "Return FACE's ATTRIBUTE as a colour string, following inheritance."
  (and (facep face)
       (let ((v (face-attribute face attribute nil t)))
         (and (stringp v) v))))

(defun a2ui-chart--rgb (colour)
  "Return COLOUR as a list of three floats from 0 to 1, or nil."
  (when (and (stringp colour) (not (string-prefix-p "unspecified" colour)))
    (or (let ((v (color-values-from-color-spec colour)))
          (and v (mapcar (lambda (c) (/ c 65535.0)) v)))
        (ignore-errors (color-name-to-rgb colour))
        (let ((v (ignore-errors (color-values colour))))
          (and v (mapcar (lambda (c) (/ c 65535.0)) v))))))

(defun a2ui-chart--hex (rgb)
  "Return RGB as #rrggbb."
  (apply #'format "#%02x%02x%02x"
         (mapcar (lambda (c) (round (* 255 (color-clamp c)))) rgb)))

(defun a2ui-chart--luminance (rgb)
  "Return the WCAG relative luminance of RGB."
  (apply #'+ (cl-mapcar (lambda (c w)
                          (* w (if (<= c 0.03928) (/ c 12.92) (expt (/ (+ c 0.055) 1.055) 2.4))))
                        rgb '(0.2126 0.7152 0.0722))))

(defun a2ui-chart--contrast (a b)
  "Return the WCAG contrast ratio of colours A and B."
  (let ((la (a2ui-chart--luminance a)) (lb (a2ui-chart--luminance b)))
    (/ (+ (max la lb) 0.05) (+ (min la lb) 0.05))))

(defun a2ui-chart--mix (a b part)
  "Return PART of colour A mixed with the rest of colour B."
  (cl-mapcar (lambda (x y) (+ (* part x) (* (- 1 part) y))) a b))

(defun a2ui-chart--distance (a b)
  "Return the CIEDE2000 difference of colours A and B."
  (color-cie-de2000 (apply #'color-srgb-to-lab a) (apply #'color-srgb-to-lab b)))

(defun a2ui-chart-theme (&optional face-colour)
  "Return the chart palette derived from faces, as a plist.
The keys are :fg, :bg, :axis, :grid, :focus, :tones (an alist from
tone names to colours), :categories (8 colours), :ramp (9 colours) and
:light; every colour is #rrggbb.  FACE-COLOUR, a function of a face
and an attribute returning a colour string or nil, reads the faces; by
default it reads them with `face-attribute'.  Themes are cached by the
colours they were made from."
  (let* ((inputs (mapcar (lambda (input)
                           (funcall (or face-colour #'a2ui-chart--face-colour)
                                    (car input) (cdr input)))
                         a2ui-chart--theme-inputs))
         (key inputs))
    (or (gethash key a2ui-chart--theme-cache)
        (puthash key (a2ui-chart--derive-theme
                      (cl-mapcar #'cons a2ui-chart--theme-inputs inputs))
                 a2ui-chart--theme-cache))))

(defun a2ui-chart--derive-theme (colours)
  "Derive a theme from COLOURS, an alist from (FACE . ATTRIBUTE) to a colour."
  (let* ((get (lambda (face attribute)
                (a2ui-chart--rgb (cdr (assoc (cons face attribute) colours)))))
         (fg (or (funcall get 'default :foreground) '(0.0 0.0 0.0)))
         (bg (or (funcall get 'default :background) '(1.0 1.0 1.0)))
         (light (> (a2ui-chart--luminance bg) 0.5))
         (shadow (funcall get 'shadow :foreground))
         (axis (if (and shadow (>= (a2ui-chart--contrast shadow bg) 2))
                   shadow
                 (a2ui-chart--mix fg bg 0.55)))
         (fallback (mapcar #'a2ui-chart--rgb
                           (if light a2ui-chart--light-fallback a2ui-chart--dark-fallback)))
         (tones (cl-loop for (name face default) in
                         `(("success" a2ui-tone-success
                            ,(a2ui-chart--rgb (if light "#009E73" "#4FD1A5")))
                           ("warning" a2ui-tone-warning ,(a2ui-chart--rgb "#E69F00"))
                           ("error" a2ui-tone-error
                            ,(a2ui-chart--rgb (if light "#D55E00" "#F28C6B")))
                           ("muted" a2ui-tone-muted ,axis))
                         collect (cons name (a2ui-chart--hex
                                             (or (funcall get face :foreground) default)))))
         (kept nil))
    (cl-flet ((try (colour)
                (when (and colour (< (length kept) 8)
                           (>= (a2ui-chart--contrast colour bg) 2.0)
                           (>= (a2ui-chart--distance colour fg) 10)
                           (cl-every (lambda (k) (>= (a2ui-chart--distance colour k) 12)) kept))
                  (setq kept (append kept (list colour))))))
      (dolist (face a2ui-chart--category-faces) (try (funcall get face :foreground)))
      (dolist (colour fallback) (try colour)))
    (let ((i 0))
      (while (< (length kept) 8)
        (setq kept (append kept (list (nth (% i 8) fallback))))
        (cl-incf i)))
    (let* ((first (car kept))
           (from (apply #'color-srgb-to-lab (a2ui-chart--mix first bg 0.15)))
           (to (apply #'color-srgb-to-lab first)))
      (list :fg (a2ui-chart--hex fg)
            :bg (a2ui-chart--hex bg)
            :axis (a2ui-chart--hex axis)
            :grid (a2ui-chart--hex (a2ui-chart--mix fg bg 0.12))
            :focus (a2ui-chart--hex (or (funcall get 'cursor :background) fg))
            :tones tones
            :categories (mapcar #'a2ui-chart--hex kept)
            :ramp (cl-loop for i from 0 to 8
                           collect (a2ui-chart--hex
                                    (apply #'color-lab-to-srgb
                                           (a2ui-chart--mix to from (/ i 8.0)))))
            :light light))))

(defun a2ui-chart--named-colour (theme name)
  "Return the colour of theme colour NAME in THEME."
  (or (cdr (assoc name (plist-get theme :tones)))
      (and (string-prefix-p "category" name)
           (nth (1- (string-to-number (substring name 8))) (plist-get theme :categories)))
      (plist-get theme :fg)))

(defun a2ui-chart--ramp-colour (theme fraction)
  "Return the colour at FRACTION, from 0 to 1, along THEME's ramp."
  (let* ((ramp (plist-get theme :ramp))
         (pos (* 8 (max 0.0 (min 1.0 fraction))))
         (i (min 7 (floor pos))))
    (a2ui-chart--hex (a2ui-chart--mix (a2ui-chart--rgb (nth (1+ i) ramp))
                                      (a2ui-chart--rgb (nth i ramp))
                                      (- pos i)))))

;;;; Numbers, times and text

(defun a2ui-chart--clean (x)
  "Return X rounded to 12 significant digits; integral floats become integers."
  (if (integerp x) x (string-to-number (format "%.12g" x))))

(defun a2ui-chart--trim (string)
  "Strip trailing zeros after the decimal point of STRING."
  (let ((s (if (string-search "." string)
               (replace-regexp-in-string "\\.?0+\\'" "" string)
             string)))
    (if (equal s "-0") "0" s)))

(defun a2ui-chart--n (x)
  "Format X, a coordinate, with at most 2 decimals."
  (if (integerp x) (number-to-string x) (a2ui-chart--trim (format "%.2f" x))))

(defun a2ui-chart--number (x)
  "Format X for a tooltip, with at most 4 decimals."
  (if (integerp x) (number-to-string x) (a2ui-chart--trim (format "%.4f" x))))

(defun a2ui-chart--nice-step (raw)
  "Return the smallest step of 1, 2 or 5 × 10^k that is at least RAW."
  (let* ((k (floor (log raw 10))) (base (expt 10.0 k)))
    (a2ui-chart--clean
     (cl-loop for m in '(1 2 5 10)
              when (>= (* m base) (* raw (- 1 1e-9))) return (* m base)))))

(defun a2ui-chart--decimals (step)
  "Return how many decimals STEP needs."
  (cl-loop for d from 0 to 10
           when (< (abs (- (* step (expt 10.0 d)) (fround (* step (expt 10.0 d))))) 1e-6)
           return d
           finally return 10))

(defun a2ui-chart--tick-label (value step)
  "Format VALUE, a tick of a scale stepping by STEP."
  (if (>= (abs value) 10000)
      (let ((unit (cond ((>= (abs value) 1e9) '(1e9 . "G"))
                        ((>= (abs value) 1e6) '(1e6 . "M"))
                        (t '(1e3 . "k")))))
        (concat (a2ui-chart--trim (format "%.2f" (/ value (car unit)))) (cdr unit)))
    (a2ui-chart--trim (format (format "%%.%df" (a2ui-chart--decimals step)) value))))

(defun a2ui-chart--time (value)
  "Return VALUE, an ISO 8601 string or epoch milliseconds, as seconds, or nil.
A string without a zone is read in `a2ui-time-zone'."
  (cond ((a2ui-chart--number-p value) (/ value 1000.0))
        ((stringp value)
         (let ((d (ignore-errors (iso8601-parse value))))
           (when d
             (dolist (slot '(0 1 2)) (unless (nth slot d) (setf (nth slot d) 0)))
             (dolist (slot '(3 4)) (unless (nth slot d) (setf (nth slot d) 1)))
             (unless (decoded-time-zone d)
               (setf (decoded-time-zone d) a2ui-time-zone)
               (setf (decoded-time-dst d) -1))
             (ignore-errors (float-time (encode-time d))))))))

(defun a2ui-chart--encode (sec minute hour day month year zone)
  "Return the time of SEC MINUTE HOUR DAY MONTH YEAR in ZONE, as seconds."
  (float-time (encode-time (list sec minute hour day month year nil -1 zone))))

(defun a2ui-chart--truncate-time (seconds unit zone)
  "Truncate SECONDS to time UNIT in ZONE.
A cyclic UNIT gives an integer: the month from 0, the day of the
month, the weekday from Sunday as 0, or the hour."
  (let ((d (decode-time seconds zone)))
    (pcase unit
      ("month" (1- (decoded-time-month d)))
      ("date" (decoded-time-day d))
      ("day" (decoded-time-weekday d))
      ("hours" (decoded-time-hour d))
      (_ (a2ui-chart--encode 0 0
                             (if (equal unit "yearmonthdatehours") (decoded-time-hour d) 0)
                             (if (member unit '("year" "yearmonth")) 1 (decoded-time-day d))
                             (if (equal unit "year") 1 (decoded-time-month d))
                             (decoded-time-year d) zone)))))

(defun a2ui-chart--iso (seconds zone)
  "Format SECONDS in ZONE as ISO 8601."
  (format-time-string "%Y-%m-%dT%H:%M:%S%:z" seconds zone))

(defun a2ui-chart--cyclic-iso (value unit zone)
  "Return cyclic VALUE of UNIT as an ISO 8601 time in 2012, in ZONE."
  (a2ui-chart--iso
   (pcase unit
     ("month" (a2ui-chart--encode 0 0 0 1 (1+ value) 2012 zone))
     ("date" (a2ui-chart--encode 0 0 0 value 1 2012 zone))
     ;; 1 January 2012 was a Sunday.
     ("day" (a2ui-chart--encode 0 0 0 (1+ value) 1 2012 zone))
     (_ (a2ui-chart--encode 0 0 value 1 1 2012 zone)))
   zone))

(defun a2ui-chart--cyclic-label (value unit)
  "Return the label of cyclic VALUE of time UNIT."
  (pcase unit
    ("month" (aref a2ui-chart--month-abbrevs value))
    ("day" (aref a2ui-chart--day-abbrevs value))
    (_ (number-to-string value))))

(defun a2ui-chart--string (value)
  "Return JSON VALUE as display text."
  (cond ((stringp value) value)
        ((numberp value) (a2ui-chart--number value))
        ((eq value t) "true")
        ((eq value :false) "false")
        ((null value) "")
        (t (a2ui-json-encode value))))

(defun a2ui-chart--escape (string)
  "Escape STRING for XML text or a quoted attribute."
  (replace-regexp-in-string
   "[&<>\"]" (lambda (c) (pcase c ("&" "&amp;") ("<" "&lt;") (">" "&gt;") (_ "&quot;")))
   string t t))

(defun a2ui-chart--fit (string pixels char-width)
  "Cut STRING with … to fit PIXELS, at CHAR-WIDTH per character."
  (let ((chars (floor (+ (/ pixels char-width) 1e-6))))
    (cond ((<= (length string) chars) string)
          ((<= chars 1) "…")
          (t (concat (substring string 0 (1- chars)) "…")))))

;;;; Normalized spec

(cl-defstruct (a2ui-chart--ch (:constructor a2ui-chart--ch-make) (:copier nil))
  "A channel definition, normalized."
  name field type aggregate maxbins unit utc title title-given
  axis-off axis-title legend-off legend-title domain zero zero-given stype
  sort sort-given stack datum datum-given value bin-start bin-step
  ;; A vector of tick labels, one per band, for a band axis whose
  ;; domain is the band indices (`a2ui-chart-frame-scene').
  labels)

(cl-defstruct (a2ui-chart--layer (:constructor a2ui-chart--layer-make) (:copier nil))
  "One layer of a chart: its mark, channels, filters and records."
  index mark chans tips filters recs dep ind stacked)

(cl-defstruct (a2ui-chart--rec (:constructor a2ui-chart--rec-make) (:copier nil))
  "A datum ready to draw: channel values, bin ends, the datum sent on click."
  vals ends datum row brk (series 0) base top)

(defun a2ui-chart--channel (name def)
  "Normalize DEF, the definition of channel NAME, a symbol."
  (let* ((aggregate (gethash "aggregate" def))
         (bin (gethash "bin" def))
         (maxbins (cond ((hash-table-p bin) (gethash "maxbins" bin))
                        ((eq bin t) 10)))
         (time-unit (gethash "timeUnit" def))
         (utc (and (stringp time-unit) (string-prefix-p "utc" time-unit)))
         (scale (gethash "scale" def))
         (axis (gethash "axis" def))
         (legend (gethash "legend" def))
         (stack (gethash "stack" def)))
    (a2ui-chart--ch-make
     :name name :field (gethash "field" def) :type (a2ui-chart--def-type def)
     :aggregate (if (equal aggregate "average") "mean" aggregate)
     :maxbins maxbins
     :unit (if utc (substring time-unit 3) time-unit) :utc utc
     :title (gethash "title" def) :title-given (a2ui-chart--has def "title")
     :axis-off (and (a2ui-chart--has def "axis") (null axis))
     :axis-title (and (a2ui-chart--has axis "title") (or (gethash "title" axis) :none))
     :legend-off (and (a2ui-chart--has def "legend") (null legend))
     :legend-title (and (a2ui-chart--has legend "title") (or (gethash "title" legend) :none))
     :domain (a2ui-chart--get scale "domain")
     :zero (a2ui-true-p (a2ui-chart--get scale "zero"))
     :zero-given (a2ui-chart--has scale "zero")
     :stype (a2ui-chart--get scale "type")
     :sort (gethash "sort" def) :sort-given (a2ui-chart--has def "sort")
     :stack (cond ((equal stack "zero") 'zero)
                  ((a2ui-chart--has def "stack") 'none))
     :datum (gethash "datum" def) :datum-given (a2ui-chart--has def "datum")
     :value (gethash "value" def))))

(defun a2ui-chart--ch-cyclic (ch)
  "Return CH's time unit when it is cyclic."
  (and ch (car (member (a2ui-chart--ch-unit ch) a2ui-chart--cyclic-units))))

(defun a2ui-chart--ch-zone (ch)
  "Return the time zone CH's times are read and shown in."
  (if (and ch (a2ui-chart--ch-utc ch)) t a2ui-time-zone))

(defun a2ui-chart--ch-data-p (ch)
  "Return non-nil when CH draws from the data, by field or count."
  (and ch (or (a2ui-chart--ch-field ch) (a2ui-chart--ch-aggregate ch))))

(defun a2ui-chart--own-kind (ch)
  "Return the scale kind CH asks for: `band', `time', `log' or `linear'."
  (let ((stype (a2ui-chart--ch-stype ch)))
    (cond ((a2ui-chart--ch-cyclic ch) 'band)
          ((equal stype "band") 'band)
          ((a2ui-chart--ch-maxbins ch) 'linear)
          ((member (a2ui-chart--ch-type ch) '("ordinal" "nominal")) 'band)
          ((equal (a2ui-chart--ch-type ch) "temporal") 'time)
          ((equal stype "log") 'log)
          (t 'linear))))

(defun a2ui-chart--default-title (ch)
  "Return the title CH gets from its field."
  (let ((field (a2ui-chart--ch-field ch)) (aggregate (a2ui-chart--ch-aggregate ch)))
    (cond ((equal aggregate "count") "Count of Records")
          (aggregate (format "%s of %s" (capitalize aggregate) field))
          ((a2ui-chart--ch-maxbins ch) (format "%s (binned)" field))
          ((a2ui-chart--ch-unit ch) (format "%s (%s)" field (a2ui-chart--ch-unit ch)))
          (t field))))

(defun a2ui-chart--title (ch &optional which)
  "Return CH's title for WHICH, `axis' or `legend', or nil for none."
  (let ((own (pcase which
               ('axis (a2ui-chart--ch-axis-title ch))
               ('legend (a2ui-chart--ch-legend-title ch)))))
    (cond ((eq own :none) nil)
          (own)
          ((a2ui-chart--ch-title-given ch) (a2ui-chart--ch-title ch))
          (t (a2ui-chart--default-title ch)))))

(defun a2ui-chart--mark (mark)
  "Normalize MARK, a name or a mark object, to a plist."
  (let* ((object (hash-table-p mark))
         (type (if object (gethash "type" mark) mark))
         (get (lambda (k) (and object (gethash k mark)))))
    (list :type type
          :color (funcall get "color")
          :opacity (or (funcall get "opacity")
                       (pcase type ("area" 0.7) ("point" 0.8) (_ 1)))
          :filled (a2ui-true-p (funcall get "filled"))
          :size (or (funcall get "size") 30)
          :stroke-width (or (funcall get "strokeWidth") (if (equal type "line") 2 1))
          :point (a2ui-true-p (funcall get "point"))
          :tooltip (a2ui-true-p (funcall get "tooltip")))))

(defun a2ui-chart--layers (spec)
  "Return SPEC's layers, normalized."
  (let* ((top (gethash "encoding" spec))
         (top-filters (append (gethash "transform" spec) nil))
         (layered (a2ui-chart--has spec "layer"))
         (units (if layered (append (gethash "layer" spec) nil) (list spec)))
         (i -1))
    (mapcar
     (lambda (unit)
       (let ((channels (a2ui-chart--merge-encoding
                        (and (hash-table-p top) top)
                        (and layered (hash-table-p (gethash "encoding" unit))
                             (gethash "encoding" unit))
                        ""))
             chans tips)
         (pcase-dolist (`(,name ,def ,_) channels)
           (cond ((equal name "tooltip")
                  (let ((defs (if (vectorp def) (append def nil) (and def (list def)))) (j -1))
                    (dolist (d defs)
                      (push (cons (intern (format "tip%d" (cl-incf j)))
                                  (a2ui-chart--channel 'tooltip d))
                            tips))))
                 ((hash-table-p def)
                  (let ((sym (intern name)))
                    (push (cons sym (a2ui-chart--channel sym def)) chans)))))
         (a2ui-chart--layer-make
          :index (cl-incf i)
          :mark (a2ui-chart--mark (gethash "mark" unit))
          :chans (nreverse chans) :tips (nreverse tips)
          :filters (mapcar (lambda (tf) (gethash "filter" tf))
                           (append top-filters
                                   (and layered (append (gethash "transform" unit) nil)))))))
     units)))

(defun a2ui-chart--layer-type (layer)
  "Return LAYER's mark type."
  (plist-get (a2ui-chart--layer-mark layer) :type))

(defun a2ui-chart--chan (layer name)
  "Return LAYER's channel NAME, or nil."
  (alist-get name (a2ui-chart--layer-chans layer)))

;;;; Filters

(defun a2ui-chart--iso-like-p (value)
  "Return non-nil when VALUE is a string that looks like an ISO date."
  (and (stringp value) (string-match-p "\\`[0-9]\\{4\\}-[0-9]\\{2\\}" value)))

(defun a2ui-chart--compare (a b temporal)
  "Compare A and B: -1, 0 or 1, or nil when they cannot be compared.
Times are compared as times when TEMPORAL or both look like dates."
  (let ((sign (lambda (x y) (cond ((< x y) -1) ((> x y) 1) (t 0)))))
    (cond ((and (a2ui-chart--number-p a) (a2ui-chart--number-p b) (not temporal))
           (funcall sign a b))
          ((or temporal (and (a2ui-chart--iso-like-p a) (a2ui-chart--iso-like-p b)))
           (let ((ta (a2ui-chart--time a)) (tb (a2ui-chart--time b)))
             (and ta tb (funcall sign ta tb))))
          ((and (stringp a) (stringp b))
           (cond ((string< a b) -1) ((string= a b) 0) (t 1))))))

(defun a2ui-chart--json-eq (a b temporal)
  "Return non-nil when A equals B as JSON, or as times when TEMPORAL."
  (cond (temporal (eql 0 (a2ui-chart--compare a b t)))
        ((and (numberp a) (numberp b)) (= a b))
        (t (equal a b))))

(defun a2ui-chart--test (predicate row temporal-fields)
  "Return non-nil when ROW passes PREDICATE.
TEMPORAL-FIELDS are the fields the layer encodes as temporal."
  (cond ((a2ui-chart--has predicate "and")
         (seq-every-p (lambda (p) (a2ui-chart--test p row temporal-fields))
                      (gethash "and" predicate)))
        ((a2ui-chart--has predicate "or")
         (seq-some (lambda (p) (a2ui-chart--test p row temporal-fields))
                   (gethash "or" predicate)))
        ((a2ui-chart--has predicate "not")
         (not (a2ui-chart--test (gethash "not" predicate) row temporal-fields)))
        (t
         (let* ((field (gethash "field" predicate))
                (v (a2ui-chart--field-value row field))
                (temporal (member field temporal-fields))
                (cmp (lambda (op) (a2ui-chart--compare v (gethash op predicate) temporal))))
           (cond ((a2ui-chart--has predicate "equal")
                  (a2ui-chart--json-eq v (gethash "equal" predicate) temporal))
                 ((a2ui-chart--has predicate "lt") (eql (funcall cmp "lt") -1))
                 ((a2ui-chart--has predicate "lte") (memql (funcall cmp "lte") '(-1 0)))
                 ((a2ui-chart--has predicate "gt") (eql (funcall cmp "gt") 1))
                 ((a2ui-chart--has predicate "gte") (memql (funcall cmp "gte") '(0 1)))
                 ((a2ui-chart--has predicate "range")
                  (let ((lo (aref (gethash "range" predicate) 0))
                        (hi (aref (gethash "range" predicate) 1)))
                    (and v
                         (or (null lo) (memql (a2ui-chart--compare v lo temporal) '(0 1)))
                         (or (null hi) (memql (a2ui-chart--compare v hi temporal) '(-1 0))))))
                 ((a2ui-chart--has predicate "oneOf")
                  (seq-some (lambda (o) (a2ui-chart--json-eq v o temporal))
                            (gethash "oneOf" predicate)))
                 ((a2ui-chart--has predicate "valid")
                  (let ((valid (and v (not (a2ui-chart--nan-p v)))))
                    (if (a2ui-true-p (gethash "valid" predicate)) valid (not valid)))))))))

(defun a2ui-chart--filter (layer rows)
  "Return the ROWS that pass LAYER's filters."
  (let ((filters (a2ui-chart--layer-filters layer))
        (temporal (delq nil (mapcar (lambda (e)
                                      (and (equal (a2ui-chart--ch-type (cdr e)) "temporal")
                                           (a2ui-chart--ch-field (cdr e))))
                                    (a2ui-chart--layer-chans layer)))))
    (if (null filters)
        rows
      (seq-filter (lambda (row)
                    (seq-every-p (lambda (p) (a2ui-chart--test p row temporal)) filters))
                  rows))))

;;;; Records

(cl-defstruct (a2ui-chart--cx (:constructor a2ui-chart--cx-make) (:copier nil))
  "The state of one chart while it is laid out."
  width height fs family theme title layers kinds xs ys color size
  legends captions px0 px1 py0 py1 invalid downsampled clip
  max-marks canvas strip-min lazy)

(defun a2ui-chart--kind (cx axis)
  "Return the scale kind of AXIS (x, y, color or size) in CX."
  (car (alist-get axis (a2ui-chart--cx-kinds cx))))

(defun a2ui-chart--axis-ch (cx axis)
  "Return the channel that defines AXIS in CX, or nil."
  (cdr (alist-get axis (a2ui-chart--cx-kinds cx))))

(defun a2ui-chart--find-kind (layers names)
  "Return (KIND . CH) for the scale shared by channels NAMES of LAYERS."
  (or (cl-loop for name in names
               thereis (cl-loop for layer in layers
                                for ch = (a2ui-chart--chan layer name)
                                when (a2ui-chart--ch-data-p ch)
                                return (cons (a2ui-chart--own-kind ch) ch)))
      (cl-loop for name in names
               thereis (cl-loop for layer in layers
                                for ch = (a2ui-chart--chan layer name)
                                when (and ch (a2ui-chart--ch-datum-given ch))
                                return (cons (if (numberp (a2ui-chart--ch-datum ch)) 'linear 'time)
                                             nil)))
      (cons 'linear nil)))

(defun a2ui-chart--use-kind (cx name ch)
  "Return the scale kind channel NAME, defined by CH, is read with."
  (pcase name
    ((or 'x 'x2) (a2ui-chart--kind cx 'x))
    ((or 'y 'y2) (a2ui-chart--kind cx 'y))
    ('color (a2ui-chart--kind cx 'color))
    ('size (a2ui-chart--kind cx 'size))
    (_ (a2ui-chart--own-kind ch))))

(defun a2ui-chart--value (ch kind raw)
  "Read RAW, a field value, for CH on a scale of KIND.
Return (VALUE . BIN-END), or nil when RAW cannot be drawn."
  (let ((unit (a2ui-chart--ch-unit ch)))
    (cond ((null raw) nil)
          ((a2ui-chart--ch-aggregate ch) (and (a2ui-chart--number-p raw) (list raw)))
          ((eq kind 'band)
           (if (a2ui-chart--ch-cyclic ch)
               (let ((s (a2ui-chart--time raw)))
                 (and s (list (a2ui-chart--truncate-time s unit (a2ui-chart--ch-zone ch)))))
             (list raw)))
          ((eq kind 'time)
           (let ((s (a2ui-chart--time raw)))
             (and s (list (if unit (a2ui-chart--truncate-time s unit (a2ui-chart--ch-zone ch)) s)))))
          ((not (a2ui-chart--number-p raw)) nil)
          ((and (eq kind 'log) (<= raw 0)) nil)
          ((a2ui-chart--ch-bin-step ch)
           (let* ((step (a2ui-chart--ch-bin-step ch)) (start (a2ui-chart--ch-bin-start ch))
                  (lo (a2ui-chart--clean (+ start (* step (floor (- raw start) step))))))
             (cons lo (a2ui-chart--clean (+ lo step)))))
          (t (list raw)))))

(defun a2ui-chart--setup-bins (ch rows)
  "Choose the bins of CH from the values ROWS hold."
  (let (lo hi)
    (dolist (row rows)
      (let ((v (a2ui-chart--field-value row (a2ui-chart--ch-field ch))))
        (when (a2ui-chart--number-p v)
          (setq lo (if lo (min lo v) v) hi (if hi (max hi v) v)))))
    (when lo
      (let ((step (if (> hi lo)
                      (a2ui-chart--nice-step (/ (float (- hi lo)) (a2ui-chart--ch-maxbins ch)))
                    1)))
        (setf (a2ui-chart--ch-bin-step ch) step
              (a2ui-chart--ch-bin-start ch) (a2ui-chart--clean (* step (floor lo step))))))))

(defun a2ui-chart--datum-value (cx name ch)
  "Return the constant datum of CH, channel NAME, on its scale in CX."
  (let ((datum (a2ui-chart--ch-datum ch)))
    (if (eq (a2ui-chart--use-kind cx name ch) 'time)
        (a2ui-chart--time datum)
      datum)))

(defun a2ui-chart--records (cx layer rows)
  "Return LAYER's records drawn from ROWS, aggregated when it asks.
Rows that cannot be drawn are noted in CX's invalid table."
  (let* ((type (a2ui-chart--layer-type layer))
         (entries (append (a2ui-chart--layer-chans layer) (a2ui-chart--layer-tips layer)))
         (aggregated (seq-some (lambda (e) (a2ui-chart--ch-aggregate (cdr e))) entries))
         (recs nil))
    (dolist (e entries)
      (when (and (a2ui-chart--ch-maxbins (cdr e)) (a2ui-chart--ch-field (cdr e)))
        (a2ui-chart--setup-bins (cdr e) rows)))
    (if (seq-every-p (lambda (e) (a2ui-chart--ch-datum-given (cdr e)))
                     (a2ui-chart--layer-chans layer))
        ;; A rule made only of constants is drawn once.
        (list (a2ui-chart--rec-make
               :vals (mapcar (lambda (e) (cons (car e) (a2ui-chart--datum-value cx (car e) (cdr e))))
                             (a2ui-chart--layer-chans layer))
               :datum (a2ui-obj)))
      (dolist (row rows)
        (let (vals ends bad)
          (pcase-dolist (`(,name . ,ch) entries)
            (cond ((a2ui-chart--ch-datum-given ch)
                   (push (cons name (a2ui-chart--datum-value cx name ch)) vals))
                  ((equal (a2ui-chart--ch-aggregate ch) "count"))
                  ((not (a2ui-chart--ch-field ch)))
                  (t (let ((r (a2ui-chart--value
                               ch (a2ui-chart--use-kind cx name ch)
                               (a2ui-chart--field-value row (a2ui-chart--ch-field ch)))))
                       (cond (r (push (cons name (car r)) vals)
                                (when (cdr r) (push (cons name (cdr r)) ends)))
                             ((string-prefix-p "tip" (symbol-name name)))
                             (t (push name bad)))))))
          (setq vals (nreverse vals) ends (nreverse ends))
          (cond ((null bad)
                 (push (a2ui-chart--rec-make :vals vals :ends ends :datum row :row row) recs))
                (t
                 (puthash row t (a2ui-chart--cx-invalid cx))
                 ;; A line breaks where its value is missing.
                 (when (and (member type '("line" "area")) (not aggregated)
                            (equal bad (list (a2ui-chart--layer-dep layer)))
                            (assq (a2ui-chart--layer-ind layer) vals))
                   (push (a2ui-chart--rec-make :vals vals :ends ends :row row :brk t) recs))))))
      (setq recs (nreverse recs))
      (if aggregated (a2ui-chart--aggregate entries recs) recs))))

(defun a2ui-chart--aggregate (entries recs)
  "Group RECS by ENTRIES' unaggregated channels and aggregate the rest."
  (let ((keys (seq-remove (lambda (e) (a2ui-chart--ch-aggregate (cdr e))) entries))
        (ops (seq-filter (lambda (e) (a2ui-chart--ch-aggregate (cdr e))) entries))
        (groups (make-hash-table :test 'equal))
        (order nil))
    (dolist (rec recs)
      (let ((key (mapcar (lambda (e) (alist-get (car e) (a2ui-chart--rec-vals rec))) keys)))
        (unless (gethash key groups) (push key order))
        (puthash key (cons rec (gethash key groups)) groups)))
    (mapcar
     (lambda (key)
       (let* ((members (nreverse (gethash key groups)))
              (first (car members))
              (vals (seq-filter (lambda (v) (assq (car v) keys)) (a2ui-chart--rec-vals first)))
              (datum (a2ui-obj)))
         (pcase-dolist (`(,name . ,ch) keys)
           (let ((field (a2ui-chart--ch-field ch)) (v (alist-get name vals))
                 (end (alist-get name (a2ui-chart--rec-ends first))))
             (when field
               (cond (end (puthash field v datum) (puthash (concat field "_end") end datum))
                     ((a2ui-chart--ch-cyclic ch)
                      (puthash field (a2ui-chart--cyclic-iso v (a2ui-chart--ch-unit ch)
                                                             (a2ui-chart--ch-zone ch))
                               datum))
                     ((and (a2ui-chart--ch-unit ch) (numberp v))
                      (puthash field (a2ui-chart--iso v (a2ui-chart--ch-zone ch)) datum))
                     (t (puthash field (a2ui-chart--field-value (a2ui-chart--rec-row first) field)
                                 datum))))))
         (pcase-dolist (`(,name . ,ch) ops)
           (let* ((op (a2ui-chart--ch-aggregate ch))
                  (xs (mapcar (lambda (r) (alist-get name (a2ui-chart--rec-vals r))) members))
                  (result (pcase op
                            ("count" (length members))
                            ("sum" (apply #'+ xs))
                            ("mean" (/ (float (apply #'+ xs)) (length xs)))
                            ("min" (apply #'min xs))
                            ("max" (apply #'max xs)))))
             (setq result (a2ui-chart--clean result))
             (push (cons name result) vals)
             (puthash (if (equal op "count") "count" (format "%s_%s" op (a2ui-chart--ch-field ch)))
                      result datum)))
         (a2ui-chart--rec-make :vals vals :ends (a2ui-chart--rec-ends first)
                               :datum datum :row (a2ui-chart--rec-row first))))
     (nreverse order))))

(defun a2ui-chart--band-ish (cx layer axis)
  "Return non-nil when LAYER's AXIS draws as bands or bins in CX."
  (or (eq (a2ui-chart--kind cx axis) 'band)
      (let ((ch (a2ui-chart--chan layer axis)))
        (and ch (a2ui-chart--ch-maxbins ch)))))

(defun a2ui-chart--orient (cx layer)
  "Set LAYER's dependent and independent channels, and whether it stacks."
  (let* ((type (a2ui-chart--layer-type layer))
         (horizontal (and (equal type "bar")
                          (a2ui-chart--band-ish cx layer 'y)
                          (not (a2ui-chart--band-ish cx layer 'x))))
         (dep (if horizontal 'x 'y))
         (ch (a2ui-chart--chan layer dep))
         (colour (a2ui-chart--chan layer 'color)))
    (setf (a2ui-chart--layer-dep layer) dep
          (a2ui-chart--layer-ind layer) (if horizontal 'y 'x)
          (a2ui-chart--layer-stacked layer)
          (and (member type '("bar" "area"))
               (eq (a2ui-chart--kind cx dep) 'linear)
               ch (not (eq (a2ui-chart--ch-stack ch) 'none))
               (or (eq (a2ui-chart--ch-stack ch) 'zero)
                   (and (a2ui-chart--ch-data-p colour)
                        (eq (a2ui-chart--kind cx 'color) 'band)))))))

(defun a2ui-chart--stack (layer)
  "Stack LAYER's records, or give each its own top."
  (let ((dep (a2ui-chart--layer-dep layer)) (ind (a2ui-chart--layer-ind layer)))
    (if (not (a2ui-chart--layer-stacked layer))
        (dolist (rec (a2ui-chart--layer-recs layer))
          (setf (a2ui-chart--rec-top rec) (alist-get dep (a2ui-chart--rec-vals rec))))
      (let ((pos (make-hash-table :test 'equal)) (neg (make-hash-table :test 'equal)))
        (dolist (rec (sort (copy-sequence (a2ui-chart--layer-recs layer))
                           (lambda (a b) (< (a2ui-chart--rec-series a) (a2ui-chart--rec-series b)))))
          (unless (a2ui-chart--rec-brk rec)
            (let* ((key (alist-get ind (a2ui-chart--rec-vals rec)))
                   (v (alist-get dep (a2ui-chart--rec-vals rec)))
                   (table (if (>= v 0) pos neg))
                   (base (gethash key table 0)))
              (setf (a2ui-chart--rec-base rec) base
                    (a2ui-chart--rec-top rec) (a2ui-chart--clean (+ base v)))
              (puthash key (a2ui-chart--rec-top rec) table))))))))

;;;; Scales

(cl-defstruct (a2ui-chart--scale (:constructor a2ui-chart--scale-make) (:copier nil))
  "A scale: its kind, domain, range and ticks."
  kind ch cyclic zone lo hi values index r0 r1 step ticks fixed)

(defun a2ui-chart--value< (a b)
  "Order JSON values A and B ascending: numbers, then strings, then the rest."
  (cond ((and (numberp a) (numberp b)) (< a b))
        ((numberp a) t)
        ((numberp b) nil)
        ((and (stringp a) (stringp b)) (string< a b))
        ((stringp a) t)
        ((stringp b) nil)
        (t (string< (a2ui-chart--string a) (a2ui-chart--string b)))))

(defun a2ui-chart--map (scale value)
  "Return the pixel position of VALUE on SCALE, or nil."
  (when value
    (let ((r0 (a2ui-chart--scale-r0 scale)) (r1 (a2ui-chart--scale-r1 scale))
          (lo (a2ui-chart--scale-lo scale)) (hi (a2ui-chart--scale-hi scale)))
      (pcase (a2ui-chart--scale-kind scale)
        ('band (let ((i (gethash value (a2ui-chart--scale-index scale))))
                 (and i (+ r0 (* (+ i 0.5) (a2ui-chart--scale-step scale))))))
        ('log (and (numberp value) (> value 0)
                   (+ r0 (* (/ (- (log value 10) (log lo 10)) (- (log hi 10) (log lo 10)))
                            (- r1 r0)))))
        (_ (and (numberp value)
                (+ r0 (* (/ (- value lo) (float (- hi lo))) (- r1 r0)))))))))

(defun a2ui-chart--band-span (scale value padding)
  "Return (START . END) of VALUE's band on SCALE, less PADDING of the step."
  (let ((i (gethash value (a2ui-chart--scale-index scale))))
    (when i
      (let* ((step (a2ui-chart--scale-step scale))
             (start (+ (a2ui-chart--scale-r0 scale) (* i step)))
             (inset (* step padding 0.5)))
        (cons (+ start inset) (- (+ start step) inset))))))

(defun a2ui-chart--baseline (scale)
  "Return the pixel position bars and areas on SCALE grow from."
  (if (eq (a2ui-chart--scale-kind scale) 'linear)
      (a2ui-chart--map scale (max (a2ui-chart--scale-lo scale) (min (a2ui-chart--scale-hi scale) 0)))
    (a2ui-chart--scale-r0 scale)))

(defun a2ui-chart--centre (scale value end)
  "Return the pixel centre of VALUE on SCALE, or of the bin to END."
  (if end
      (let ((a (a2ui-chart--map scale value)) (b (a2ui-chart--map scale end)))
        (and a b (/ (+ a b) 2.0)))
    (a2ui-chart--map scale value)))

(defun a2ui-chart--sort-band (cx scale axis values)
  "Order VALUES, the bands of AXIS on SCALE in CX, as its channel says."
  (let* ((ch (a2ui-chart--scale-ch scale))
         (sort (and ch (a2ui-chart--ch-sort ch)))
         (ascending (sort (copy-sequence values) #'a2ui-chart--value<)))
    (cond ((or (null ch) (not (a2ui-chart--ch-sort-given ch)) (equal sort "ascending")) ascending)
          ((null sort) values)
          ((equal sort "descending") (nreverse ascending))
          ((vectorp sort)
           (let ((listed (seq-filter (lambda (v) (member v values)) (append sort nil))))
             (append listed (seq-remove (lambda (v) (member v listed)) values))))
          (t
           (let* ((other (if (string-suffix-p "x" sort) 'x 'y))
                  (sums (make-hash-table :test 'equal)))
             (dolist (layer (a2ui-chart--cx-layers cx))
               (dolist (rec (a2ui-chart--layer-recs layer))
                 (let ((key (alist-get axis (a2ui-chart--rec-vals rec)))
                       (v (alist-get other (a2ui-chart--rec-vals rec))))
                   (when (and key (numberp v) (not (a2ui-chart--rec-brk rec)))
                     (puthash key (+ v (gethash key sums 0)) sums)))))
             (let ((sorted (sort (copy-sequence values)
                                 (lambda (a b) (< (gethash a sums 0) (gethash b sums 0))))))
               (if (string-prefix-p "-" sort) (nreverse sorted) sorted)))))))

(defun a2ui-chart--collect (cx names axis)
  "Return every value of channels NAMES in CX's records, for scale AXIS."
  (let (values)
    (dolist (layer (a2ui-chart--cx-layers cx))
      (dolist (rec (a2ui-chart--layer-recs layer))
        (unless (a2ui-chart--rec-brk rec)
          (dolist (name names)
            (let ((v (alist-get name (a2ui-chart--rec-vals rec)))
                  (end (alist-get name (a2ui-chart--rec-ends rec))))
              (when v (push v values))
              (when end (push end values))))
          (when (and (eq (a2ui-chart--layer-dep layer) axis)
                     (member (a2ui-chart--layer-type layer) '("bar" "area")))
            (when (a2ui-chart--rec-base rec) (push (a2ui-chart--rec-base rec) values))
            (when (a2ui-chart--rec-top rec) (push (a2ui-chart--rec-top rec) values))))))
    (nreverse values)))

(defun a2ui-chart--band-scale (cx scale axis names)
  "Fill in SCALE, a band scale for channels NAMES of AXIS in CX."
  (let* ((ch (a2ui-chart--scale-ch scale))
         (values (if (and ch (vectorp (a2ui-chart--ch-domain ch)))
                     (append (a2ui-chart--ch-domain ch) nil)
                   (let ((seen (make-hash-table :test 'equal)) out)
                     (dolist (v (a2ui-chart--collect cx names nil))
                       (unless (gethash v seen) (puthash v t seen) (push v out)))
                     (a2ui-chart--sort-band cx scale axis (nreverse out)))))
         (index (make-hash-table :test 'equal))
         (i -1))
    (dolist (v values) (puthash v (cl-incf i) index))
    (setf (a2ui-chart--scale-values scale) values
          (a2ui-chart--scale-index scale) index
          (a2ui-chart--scale-step scale)
          (/ (float (- (a2ui-chart--scale-r1 scale) (a2ui-chart--scale-r0 scale)))
             (max 1 (length values)))
          (a2ui-chart--scale-ticks scale)
          (let ((cyclic (a2ui-chart--scale-cyclic scale))
                (labels (and ch (a2ui-chart--ch-labels ch))))
            (mapcar (lambda (v) (cons v (cond (labels (aref labels v))
                                              (cyclic (a2ui-chart--cyclic-label v cyclic))
                                              (t (a2ui-chart--string v)))))
                    values)))))

(defun a2ui-chart--linear-ticks (lo hi step)
  "Return the multiples of STEP from LO to HI, labelled."
  (let ((first (ceiling (- (/ lo (float step)) 1e-9))) (last (floor (+ (/ hi (float step)) 1e-9))))
    (cl-loop for i from first to last
             for v = (a2ui-chart--clean (* i step))
             collect (cons v (a2ui-chart--tick-label v step)))))

(defun a2ui-chart--label-width (cx ticks)
  "Return the widest label of TICKS in pixels, in CX's font."
  (* 0.6 (a2ui-chart--cx-fs cx)
     (apply #'max 0 (mapcar (lambda (tk) (length (cdr tk))) ticks))))

(defconst a2ui-chart--time-units-table
  '((minute 60 (1 2 5 10 15 30) "%H:%M")
    (hour 3600 (1 2 3 6 12) "%H:%M")
    (day 86400 (1 2 7 14) "%b %d")
    (month 2629746 (1 2 3 6) "%b %Y")
    (year 31556952 (1 2 5 10 20 25 50 100 200 500 1000) "%Y"))
  "Tick units of a time axis: name, rough seconds, steps and label format.")

(defun a2ui-chart--time-ticks (cx lo hi length zone)
  "Return labelled ticks from LO to HI, seconds, over LENGTH pixels in ZONE."
  (let* ((span (- hi lo))
         (unit (assq (cond ((< span 7200) 'minute) ((< span 172800) 'hour)
                           ((< span (* 60 86400)) 'day) ((< span (* 2 31556952)) 'month)
                           (t 'year))
                     a2ui-chart--time-units-table))
         (format-string (nth 3 unit))
         (label-width (+ 12 (* 0.6 (a2ui-chart--cx-fs cx)
                               (length (format-time-string format-string lo zone)))))
         (most (max 2 (floor (/ length (max 40 label-width)))))
         (step (or (cl-loop for s in (nth 2 unit)
                            when (<= (1+ (/ span (* s (nth 1 unit)))) most) return s)
                   (car (last (nth 2 unit)))))
         (d (decode-time lo zone))
         (fields (list 0 (decoded-time-minute d) (decoded-time-hour d) (decoded-time-day d)
                       (decoded-time-month d) (decoded-time-year d)))
         (slot (pcase (car unit) ('minute 1) ('hour 2) ('day 3) ('month 4) ('year 5)))
         (ticks nil))
    ;; Truncate to the unit, then to a multiple of the step.
    (cl-loop for i from 0 below slot
             do (setf (nth i fields) (if (memq i '(3 4)) 1 0)))
    (setf (nth slot fields)
          (if (memq slot '(3 4))
              (1+ (* step (floor (1- (nth slot fields)) step)))
            (* step (floor (nth slot fields) step))))
    (cl-loop for i from 0 below 500
             for f = (let ((copy (copy-sequence fields)))
                       (setf (nth slot copy) (+ (nth slot copy) (* i step)))
                       copy)
             for v = (a2ui-chart--encode (nth 0 f) (nth 1 f) (nth 2 f) (nth 3 f) (nth 4 f)
                                         (nth 5 f) zone)
             while (<= v (+ hi 1e-6))
             when (>= v (- lo 1e-6))
             do (push (cons v (format-time-string format-string v zone)) ticks))
    (nreverse ticks)))

(defun a2ui-chart--continuous-scale (cx scale axis names)
  "Fill in SCALE, a continuous scale for channels NAMES of AXIS in CX."
  (let* ((ch (a2ui-chart--scale-ch scale))
         (kind (a2ui-chart--scale-kind scale))
         (fixed (and ch (vectorp (a2ui-chart--ch-domain ch))
                     (= (length (a2ui-chart--ch-domain ch)) 2)
                     (a2ui-chart--ch-domain ch)))
         (read (lambda (v) (if (eq kind 'time) (a2ui-chart--time v) v)))
         (values (seq-filter #'numberp (a2ui-chart--collect cx names axis)))
         (length (abs (- (a2ui-chart--scale-r1 scale) (a2ui-chart--scale-r0 scale))))
         (zero (and (eq kind 'linear)
                    (if (and ch (a2ui-chart--ch-zero-given ch))
                        (a2ui-chart--ch-zero ch)
                      (and ch (not fixed) (memq axis '(x y))
                           (not (a2ui-chart--ch-maxbins ch))
                           (equal (a2ui-chart--ch-type ch) "quantitative")))))
         (lo (if fixed (funcall read (aref fixed 0)) (and values (apply #'min values))))
         (hi (if fixed (funcall read (aref fixed 1)) (and values (apply #'max values)))))
    (when (and (eq kind 'log) (not fixed))
      (setq values (seq-filter (lambda (v) (> v 0)) values)
            lo (and values (apply #'min values)) hi (and values (apply #'max values))))
    (unless (and lo hi)
      (setq lo (pcase kind ('log 1) (_ 0)) hi (pcase kind ('log 10) ('time 86400) (_ 1))))
    (when zero (setq lo (min lo 0) hi (max hi 0)))
    (when (= lo hi)
      (pcase kind
        ('log (setq lo (/ lo 10.0) hi (* hi 10.0)))
        ('time (setq lo (- lo 86400) hi (+ hi 86400)))
        (_ (let ((pad (if (= lo 0) 1 (abs (* lo 0.1))))) (setq lo (- lo pad) hi (+ hi pad))))))
    (setf (a2ui-chart--scale-fixed scale) (and fixed t))
    (pcase kind
      ('log
       (unless fixed
         (setq lo (expt 10.0 (floor (+ (log lo 10) 1e-9))) hi (expt 10.0 (ceiling (- (log hi 10) 1e-9)))))
       (when (<= hi lo) (setq hi (* lo 10)))
       (let* ((powers (cl-loop for k from (ceiling (- (log lo 10) 1e-9)) to (floor (+ (log hi 10) 1e-9))
                               collect k))
              (every (max 1 (ceiling (/ (length powers) (max 2.0 (/ length 30.0)))))))
         (setf (a2ui-chart--scale-ticks scale)
               (cl-loop for k in powers for i from 0
                        when (zerop (% i every))
                        collect (let ((v (a2ui-chart--clean (expt 10.0 k))))
                                  (cons v (a2ui-chart--tick-label v v)))))))
      ('time
       (setf (a2ui-chart--scale-ticks scale)
             (a2ui-chart--time-ticks cx lo hi length (a2ui-chart--scale-zone scale))))
      (_
       (let ((count (max 2 (floor (/ length 40)))) ticks)
         (while
             (let* ((step (a2ui-chart--nice-step (/ (float (- hi lo)) count)))
                    (nlo (if fixed lo (a2ui-chart--clean (* step (floor (+ (/ lo (float step)) 1e-9))))))
                    (nhi (if fixed hi (a2ui-chart--clean (* step (ceiling (- (/ hi (float step)) 1e-9)))))))
               (setq ticks (a2ui-chart--linear-ticks nlo nhi step))
               (setf (a2ui-chart--scale-lo scale) nlo (a2ui-chart--scale-hi scale) nhi)
               ;; Thin the ticks of an x axis until their labels fit.
               (and (eq axis 'x) (> count 2) (> (length ticks) 1)
                    (> (+ 6 (a2ui-chart--label-width cx ticks))
                       (/ length (float (1- (length ticks)))))
                    (setq count (max 2 (/ count 2))))))
         (setq lo (a2ui-chart--scale-lo scale) hi (a2ui-chart--scale-hi scale))
         (setf (a2ui-chart--scale-ticks scale) ticks))))
    (setf (a2ui-chart--scale-lo scale) lo (a2ui-chart--scale-hi scale) hi)))

(defun a2ui-chart--position-scale (cx axis r0 r1)
  "Return the scale of AXIS, x or y, in CX, mapped onto R0 to R1."
  (let* ((ch (a2ui-chart--axis-ch cx axis))
         (scale (a2ui-chart--scale-make
                 :kind (a2ui-chart--kind cx axis) :ch ch :r0 r0 :r1 r1
                 :cyclic (a2ui-chart--ch-cyclic ch) :zone (a2ui-chart--ch-zone ch)))
         (names (if (eq axis 'x) '(x x2) '(y y2))))
    (if (eq (a2ui-chart--scale-kind scale) 'band)
        (a2ui-chart--band-scale cx scale axis names)
      (a2ui-chart--continuous-scale cx scale axis names))
    scale))

;;;; Colour and size scales

(defun a2ui-chart--colour-scale (cx)
  "Build CX's colour scale and give each record its series."
  (let ((ch (a2ui-chart--axis-ch cx 'color)))
    (when (a2ui-chart--ch-data-p ch)
      (let ((scale (a2ui-chart--scale-make :kind (a2ui-chart--kind cx 'color) :ch ch
                                           :r0 0 :r1 1 :cyclic (a2ui-chart--ch-cyclic ch)
                                           :zone (a2ui-chart--ch-zone ch))))
        (if (eq (a2ui-chart--scale-kind scale) 'band)
            (progn
              (a2ui-chart--band-scale cx scale 'color '(color))
              (dolist (layer (a2ui-chart--cx-layers cx))
                (when (a2ui-chart--ch-data-p (a2ui-chart--chan layer 'color))
                  (dolist (rec (a2ui-chart--layer-recs layer))
                    (setf (a2ui-chart--rec-series rec)
                          (gethash (alist-get 'color (a2ui-chart--rec-vals rec))
                                   (a2ui-chart--scale-index scale) 0))))))
          (let ((values (seq-filter #'numberp (a2ui-chart--collect cx '(color) nil))))
            (setf (a2ui-chart--scale-lo scale) (if values (apply #'min values) 0)
                  (a2ui-chart--scale-hi scale) (if values (apply #'max values) 1))))
        (setf (a2ui-chart--cx-color cx) scale)))))

(defun a2ui-chart--size-scale (cx)
  "Build CX's size scale."
  (let ((ch (a2ui-chart--axis-ch cx 'size)))
    (when (a2ui-chart--ch-data-p ch)
      (let ((scale (a2ui-chart--scale-make :kind (a2ui-chart--kind cx 'size) :ch ch :r0 0 :r1 1
                                           :cyclic (a2ui-chart--ch-cyclic ch))))
        (if (eq (a2ui-chart--scale-kind scale) 'band)
            (a2ui-chart--band-scale cx scale 'size '(size))
          (let ((values (seq-filter #'numberp (a2ui-chart--collect cx '(size) nil))))
            (setf (a2ui-chart--scale-lo scale) (min 0 (if values (apply #'min values) 0))
                  (a2ui-chart--scale-hi scale) (if values (apply #'max values) 1))))
        (setf (a2ui-chart--cx-size cx) scale)))))

(defun a2ui-chart--area (cx value)
  "Return the area in px² of a point of size VALUE in CX."
  (let ((scale (a2ui-chart--cx-size cx)))
    (if (eq (a2ui-chart--scale-kind scale) 'band)
        (let ((i (gethash value (a2ui-chart--scale-index scale) 0))
              (n (length (a2ui-chart--scale-values scale))))
          (+ 9 (* 352.0 (/ i (float (max 1 (1- n)))))))
      (let ((lo (a2ui-chart--scale-lo scale)) (hi (a2ui-chart--scale-hi scale)))
        (if (<= hi lo) 100.0
          (+ 9 (* 352.0 (/ (- (max lo (min hi value)) lo) (float (- hi lo))))))))))

(defun a2ui-chart--rec-colour (cx layer rec)
  "Return the colour of REC, in LAYER of CX."
  (let ((ch (a2ui-chart--chan layer 'color))
        (scale (a2ui-chart--cx-color cx))
        (theme (a2ui-chart--cx-theme cx))
        (mark-colour (plist-get (a2ui-chart--layer-mark layer) :color)))
    (cond ((and (a2ui-chart--ch-data-p ch) scale)
           (if (eq (a2ui-chart--scale-kind scale) 'band)
               (let ((categories (plist-get theme :categories)))
                 (nth (% (a2ui-chart--rec-series rec) (length categories)) categories))
             (let ((v (alist-get 'color (a2ui-chart--rec-vals rec)))
                   (lo (a2ui-chart--scale-lo scale)) (hi (a2ui-chart--scale-hi scale)))
               (a2ui-chart--ramp-colour theme (if (and (numberp v) (> hi lo))
                                                  (/ (- v lo) (float (- hi lo)))
                                                0.5)))))
          ((and ch (a2ui-chart--ch-value ch))
           (a2ui-chart--named-colour theme (a2ui-chart--ch-value ch)))
          (mark-colour (a2ui-chart--named-colour theme mark-colour))
          (t (car (plist-get theme :categories))))))

;;;; SVG nodes

(defun a2ui-chart--node (tag attributes &rest children)
  "Return an SVG node TAG with ATTRIBUTES, a plist, and CHILDREN.
Nil attributes are left out; numbers are formatted."
  (apply #'dom-node tag
         (cl-loop for (k v) on attributes by #'cddr
                  when v collect (cons k (if (numberp v) (a2ui-chart--n v)
                                           (a2ui-chart--escape v))))
         children))

(defun a2ui-chart--text (x y string &rest attributes)
  "Return a text node with STRING at X, Y, with more ATTRIBUTES."
  (a2ui-chart--node 'text (append (list 'x x 'y y) attributes) (a2ui-chart--escape string)))

(defun a2ui-chart--line (x1 y1 x2 y2 colour &optional width)
  "Return a line from X1, Y1 to X2, Y2 in COLOUR, WIDTH pixels wide."
  (a2ui-chart--node 'line (list 'x1 x1 'y1 y1 'x2 x2 'y2 y2 'stroke colour
                                'stroke-width (or width 1))))

(defun a2ui-chart--opacity (layer)
  "Return LAYER's opacity attribute value, or nil when opaque."
  (let ((o (plist-get (a2ui-chart--layer-mark layer) :opacity)))
    (and (< o 1) o)))

;;;; Layout

(defun a2ui-chart--legend-specs (cx)
  "Return the legends CX draws, as plists."
  (let ((theme (a2ui-chart--cx-theme cx)) legends)
    (let* ((scale (a2ui-chart--cx-color cx))
           (ch (and scale (a2ui-chart--scale-ch scale))))
      (when (and ch (not (a2ui-chart--ch-legend-off ch)))
        (if (eq (a2ui-chart--scale-kind scale) 'band)
            (let* ((categories (plist-get theme :categories))
                   (items (cl-loop for (_ . label) in (a2ui-chart--scale-ticks scale)
                                   for i from 0
                                   collect (cons label (nth (% i (length categories)) categories))))
                   (shape (if (seq-some (lambda (l) (and (a2ui-chart--ch-data-p (a2ui-chart--chan l 'color))
                                                         (member (a2ui-chart--layer-type l)
                                                                 '("point" "line"))))
                                        (a2ui-chart--cx-layers cx))
                              'circle 'square)))
              (push (list :kind 'cat :title (a2ui-chart--title ch 'legend)
                          :items (seq-take items 20)
                          :more (max 0 (- (length items) 20)) :shape shape)
                    legends))
          (let ((fmt (lambda (v)
                       (if (eq (a2ui-chart--scale-kind scale) 'time)
                           (format-time-string "%Y-%m-%d" v (a2ui-chart--scale-zone scale))
                         (a2ui-chart--number v)))))
            (push (list :kind 'ramp :title (a2ui-chart--title ch 'legend)
                        :lo (funcall fmt (a2ui-chart--scale-lo scale))
                        :hi (funcall fmt (a2ui-chart--scale-hi scale)))
                  legends)))))
    (let* ((scale (a2ui-chart--cx-size cx))
           (ch (and scale (a2ui-chart--scale-ch scale))))
      (when (and ch (not (a2ui-chart--ch-legend-off ch)))
        (let ((values (if (eq (a2ui-chart--scale-kind scale) 'band)
                          (seq-take (a2ui-chart--scale-ticks scale) 5)
                        (let* ((lo (a2ui-chart--scale-lo scale)) (hi (a2ui-chart--scale-hi scale))
                               (step (a2ui-chart--nice-step (/ (float (max 1e-9 (- hi lo))) 3))))
                          (seq-take (seq-remove (lambda (tk) (<= (car tk) 0))
                                                (a2ui-chart--linear-ticks lo hi step))
                                    4)))))
          (push (list :kind 'size :title (a2ui-chart--title ch 'legend)
                      :items (mapcar (lambda (tk)
                                       (cons (cdr tk) (sqrt (/ (a2ui-chart--area cx (car tk)) float-pi))))
                                     values))
                legends))))
    (nreverse legends)))

(defun a2ui-chart--legends (cx x y avail below)
  "Lay out CX's legends at X, Y within AVAIL pixels.
BELOW lays them out in rows under the plot.  Return (WIDTH HEIGHT NODES)."
  (let* ((fs (a2ui-chart--cx-fs cx)) (cw (* 0.6 fs)) (row (* 1.4 fs))
         (theme (a2ui-chart--cx-theme cx))
         (cy y) (width 0) (nodes nil) (first t))
    (dolist (legend (a2ui-chart--cx-legends cx))
      (unless first (setq cy (+ cy (* 0.6 fs))))
      (setq first nil)
      (let ((title (plist-get legend :title)))
        (when title
          (push (a2ui-chart--text x (+ cy (* 0.85 fs)) (a2ui-chart--fit title avail cw)
                                  'font-weight "bold")
                nodes)
          (setq width (max width (min avail (* cw (length title)))) cy (+ cy row))))
      (pcase (plist-get legend :kind)
        ('ramp
         (let ((horizontal below) (id "a2ui-chart-ramp"))
           (push (apply #'a2ui-chart--node 'linearGradient
                        (list 'id id 'x1 0 'y1 (if horizontal 0 1) 'x2 (if horizontal 1 0) 'y2 0)
                        (cl-loop for colour in (plist-get theme :ramp) for i from 0
                                 collect (a2ui-chart--node 'stop (list 'offset (format "%d%%" (* i 12.5))
                                                                       'stop-color colour))))
                 nodes)
           (if horizontal
               (let ((w (min 150 avail)))
                 (push (a2ui-chart--node 'rect (list 'x x 'y cy 'width w 'height 10
                                                     'fill (format "url(#%s)" id)))
                       nodes)
                 (push (a2ui-chart--text x (+ cy 10 (* 0.95 fs)) (plist-get legend :lo)) nodes)
                 (push (a2ui-chart--text (+ x w) (+ cy 10 (* 0.95 fs)) (plist-get legend :hi)
                                         'text-anchor "end")
                       nodes)
                 (setq width (max width w) cy (+ cy 10 row)))
             (push (a2ui-chart--node 'rect (list 'x x 'y cy 'width 10 'height 100
                                                 'fill (format "url(#%s)" id)))
                   nodes)
             (push (a2ui-chart--text (+ x 14) (+ cy (* 0.7 fs)) (plist-get legend :hi)) nodes)
             (push (a2ui-chart--text (+ x 14) (+ cy 100) (plist-get legend :lo)) nodes)
             (setq width (max width (+ 14 (* cw (max (length (plist-get legend :hi))
                                                     (length (plist-get legend :lo))))))
                   cy (+ cy 100)))))
        (kind
         (let* ((items (plist-get legend :items))
                (more (plist-get legend :more))
                (rmax (if (eq kind 'size) (apply #'max 5 (mapcar #'cdr items)) 5))
                (swatch (* 2 rmax))
                (cx0 x) (line-h row))
           (dolist (item (append items (and more (> more 0) (list (cons (format "+%d more" more) nil)))))
             (let* ((label (car item))
                    (h (if (eq kind 'size) (max row (+ 4 (* 2 (or (cdr item) 0)))) row))
                    (label-w (min (* cw (length label)) (- avail swatch 4)))
                    (item-w (+ swatch 4 label-w 12)))
               (when (and below (> (+ cx0 item-w) (+ x avail)) (> cx0 x))
                 (setq cx0 x cy (+ cy line-h) line-h row))
               (let ((mid (+ cy (/ h 2.0))))
                 (when (cdr item)
                   (push (pcase kind
                           ('size (a2ui-chart--node 'circle (list 'cx (+ cx0 rmax) 'cy mid 'r (cdr item)
                                                                  'fill "none"
                                                                  'stroke (car (plist-get theme :categories)))))
                           (_ (if (eq (plist-get legend :shape) 'circle)
                                  (a2ui-chart--node 'circle (list 'cx (+ cx0 5) 'cy mid 'r 5
                                                                  'fill (cdr item)))
                                (a2ui-chart--node 'rect (list 'x cx0 'y (- mid 5) 'width 10 'height 10
                                                              'fill (cdr item))))))
                         nodes))
                 (push (a2ui-chart--text (+ cx0 swatch 4) (+ mid (* 0.35 fs))
                                         (a2ui-chart--fit label (- avail swatch 4) cw))
                       nodes))
               (setq width (max width (+ swatch 4 label-w)))
               (if below
                   (setq cx0 (+ cx0 item-w) line-h (max line-h h))
                 (setq cy (+ cy h)))))
           (when below
             (setq cy (+ cy line-h) width avail))))))
    (list width (- cy y) (nreverse nodes))))

(defun a2ui-chart--axis-on (cx axis)
  "Return non-nil when CX draws an axis for AXIS."
  (let ((ch (a2ui-chart--axis-ch cx axis)))
    (and ch (not (a2ui-chart--ch-axis-off ch)))))

(defun a2ui-chart--axis-title (cx axis)
  "Return the title of AXIS in CX, or nil."
  (and (a2ui-chart--axis-on cx axis)
       (a2ui-chart--title (a2ui-chart--axis-ch cx axis) 'axis)))

(defun a2ui-chart--layout (cx)
  "Place the plot, legends and scales of CX."
  (let* ((w (a2ui-chart--cx-width cx)) (h (a2ui-chart--cx-height cx))
         (fs (a2ui-chart--cx-fs cx)) (cw (* 0.6 fs)) (pad 8)
         (legends (a2ui-chart--cx-legends cx))
         (right (and legends (>= w 360)))
         (legend-w (and right (car (a2ui-chart--legends cx 0 0 (* 0.3 w) nil))))
         (legend-h (if (and legends (not right))
                       (+ 8 (nth 1 (a2ui-chart--legends cx 0 0 (- w (* 2 pad)) t)))
                     0))
         (title-h (if (a2ui-chart--cx-title cx) (+ (* 1.3 fs) 6) 0))
         (x-axis-h (if (a2ui-chart--axis-on cx 'x)
                       (+ 6 fs (if (a2ui-chart--axis-title cx 'x) (+ fs 6) 0))
                     0))
         (caption-h (* 1.4 fs (length (a2ui-chart--cx-captions cx))))
         ;; In hybrid layout the top and bottom strips around the
         ;; canvas rect are at least STRIP pixels tall.
         (strip (and (a2ui-chart--cx-canvas cx) (a2ui-chart--cx-strip-min cx)))
         (py0 (let ((y (+ pad title-h (* 0.5 fs))))
                (if strip (max y (ceiling strip)) y)))
         (py1 (max (+ py0 20)
                   (let ((y (- h pad caption-h legend-h x-axis-h)))
                     (if strip (min y (- (floor (- h strip)) 4)) y))))
         (y-band (eq (a2ui-chart--kind cx 'y) 'band))
         (ys (a2ui-chart--position-scale cx 'y (if y-band py0 py1) (if y-band py1 py0)))
         (y-label-w (if (a2ui-chart--axis-on cx 'y)
                        (min (a2ui-chart--label-width cx (a2ui-chart--scale-ticks ys)) (* 0.25 w))
                      0))
         (y-axis-w (if (a2ui-chart--axis-on cx 'y)
                       (+ y-label-w 6 (if (a2ui-chart--axis-title cx 'y) (+ fs 6) 0))
                     0))
         (px0 (+ pad y-axis-w))
         (px1 (max (+ px0 20)
                   (- w pad (if right (+ legend-w 12) 0)
                      (if (memq (a2ui-chart--kind cx 'x) '(linear log time)) (* 2 cw) 0)))))
    (setf (a2ui-chart--cx-py0 cx) py0 (a2ui-chart--cx-py1 cx) py1
          (a2ui-chart--cx-px0 cx) px0 (a2ui-chart--cx-px1 cx) px1
          (a2ui-chart--cx-ys cx) ys
          (a2ui-chart--cx-xs cx) (a2ui-chart--position-scale cx 'x px0 px1))
    (list :legend-right right :legend-w legend-w :legend-h legend-h
          :y-label-w y-label-w)))

;;;; Downsampling

(defun a2ui-chart--series (layer)
  "Return LAYER's records grouped by series, in legend order."
  (let ((groups nil))
    (dolist (rec (a2ui-chart--layer-recs layer))
      (let ((cell (assq (a2ui-chart--rec-series rec) groups)))
        (if cell (push rec (cdr cell))
          (push (list (a2ui-chart--rec-series rec) rec) groups))))
    (mapcar (lambda (g) (nreverse (cdr g)))
            (sort groups (lambda (a b) (< (car a) (car b)))))))

(defun a2ui-chart--sorted-points (cx layer recs)
  "Return RECS of LAYER as (X Y REC) in CX, sorted by screen x then y.
Y is nil for a break."
  (let* ((xs (a2ui-chart--cx-xs cx)) (ys (a2ui-chart--cx-ys cx))
         (points (delq nil
                       (mapcar (lambda (rec)
                                 (let ((x (a2ui-chart--centre xs (alist-get 'x (a2ui-chart--rec-vals rec))
                                                              (alist-get 'x (a2ui-chart--rec-ends rec))))
                                       (y (and (not (a2ui-chart--rec-brk rec))
                                               (if (a2ui-chart--layer-stacked layer)
                                                   (a2ui-chart--map ys (a2ui-chart--rec-top rec))
                                                 (a2ui-chart--centre ys (alist-get 'y (a2ui-chart--rec-vals rec))
                                                                     (alist-get 'y (a2ui-chart--rec-ends rec)))))))
                                   (and x (or y (a2ui-chart--rec-brk rec)) (list x y rec))))
                               recs))))
    (sort points (lambda (a b) (or (< (car a) (car b))
                                   (and (= (car a) (car b)) (cadr a) (cadr b) (< (cadr a) (cadr b))))))))

(defun a2ui-chart--downsample (points)
  "Keep the first, lowest, highest and last of POINTS in each pixel column.
POINTS are (X Y REC), sorted by x, without breaks."
  (let ((out nil) (column nil) (current nil))
    (cl-flet ((flush ()
                (when column
                  (let* ((col (nreverse column))
                         (keep (list (car col) (car (last col))
                                     (seq-reduce (lambda (a b) (if (< (cadr b) (cadr a)) b a)) col (car col))
                                     (seq-reduce (lambda (a b) (if (> (cadr b) (cadr a)) b a)) col (car col)))))
                    (dolist (p col) (when (memq p keep) (push p out)))))))
      (dolist (p points)
        (let ((c (floor (car p))))
          (unless (eql c current) (flush) (setq column nil current c))
          (push p column)))
      (flush))
    (nreverse out)))

(defun a2ui-chart--downsample-layers (cx)
  "Downsample long line and area series in CX; return the points dropped from."
  (let ((limit (* 2 (- (a2ui-chart--cx-px1 cx) (a2ui-chart--cx-px0 cx)))) (from 0))
    (dolist (layer (a2ui-chart--cx-layers cx))
      (when (member (a2ui-chart--layer-type layer) '("line" "area"))
        (let ((kept nil))
          (dolist (series (a2ui-chart--series layer))
            (let* ((points (a2ui-chart--sorted-points cx layer series))
                   (n (seq-count #'cadr points)))
              (if (<= n limit)
                  (setq kept (append kept series))
                (cl-incf from n)
                ;; Downsample each unbroken run on its own.
                (let ((run nil) (out nil))
                  (dolist (p (append points (list nil)))
                    (if (and p (cadr p))
                        (push p run)
                      (setq out (append out (mapcar #'cl-caddr (a2ui-chart--downsample (nreverse run)))))
                      (setq run nil)
                      (when p (setq out (append out (list (nth 2 p)))))))
                  (setq kept (append kept out))))))
          (setf (a2ui-chart--layer-recs layer) kept))))
    from))

;;;; Drawing

(defun a2ui-chart--tooltip (cx layer rec)
  "Return REC's tooltip in LAYER of CX, as a list of (TITLE . VALUE)."
  (cond ((plist-get (a2ui-chart--layer-mark layer) :tooltip)
         (let ((datum (a2ui-chart--rec-datum rec)))
           (mapcar (lambda (k) (cons k (a2ui-chart--string (gethash k datum))))
                   (a2ui-chart--keys datum))))
        ((a2ui-chart--layer-tips layer)
         (mapcar (lambda (e) (cons (a2ui-chart--title (cdr e))
                                   (a2ui-chart--format-value cx (car e) (cdr e) rec)))
                 (a2ui-chart--layer-tips layer)))
        (t (cl-loop for name in '(x y color size x2 y2)
                    for ch = (a2ui-chart--chan layer name)
                    when (a2ui-chart--ch-data-p ch)
                    collect (cons (a2ui-chart--title ch)
                                  (a2ui-chart--format-value cx name ch rec))))))

(defun a2ui-chart--format-value (cx name ch rec)
  "Format the value of channel NAME, defined by CH, of REC in CX."
  (let ((kind (a2ui-chart--use-kind cx name ch))
        (v (alist-get name (a2ui-chart--rec-vals rec)))
        (end (alist-get name (a2ui-chart--rec-ends rec))))
    (cond ((null v) "")
          ((a2ui-chart--ch-aggregate ch) (a2ui-chart--number v))
          (end (format "%s – %s" (a2ui-chart--number v) (a2ui-chart--number end)))
          ((and (eq kind 'band) (a2ui-chart--ch-cyclic ch))
           (a2ui-chart--cyclic-label v (a2ui-chart--ch-cyclic ch)))
          ((and (eq kind 'time) (numberp v))
           (format-time-string "%Y-%m-%d %H:%M" v (a2ui-chart--ch-zone ch)))
          (t (a2ui-chart--string v)))))

(defun a2ui-chart--cells (cx layer rec)
  "Return REC's cells in LAYER of CX for the text table, as an alist.
Keys are channel symbols, and tooltip titles for the tooltip fields."
  (append
   (cl-loop for name in '(x y color size x2 y2)
            for ch = (a2ui-chart--chan layer name)
            when (a2ui-chart--ch-data-p ch)
            collect (cons name (a2ui-chart--format-value cx name ch rec)))
   (mapcar (lambda (e) (cons (a2ui-chart--title (cdr e))
                             (a2ui-chart--format-value cx (car e) (cdr e) rec)))
           (a2ui-chart--layer-tips layer))))

(defun a2ui-chart--columns (cx)
  "Return the text table's columns for CX as a list of (KEY . TITLE).
The encoded channels come first, x, y, color, size, x2, y2, titled as
on the axes, then the tooltip fields."
  (let ((columns nil))
    (dolist (name '(x y color size x2 y2))
      (when-let* ((ch (seq-some (lambda (layer)
                                  (let ((ch (a2ui-chart--chan layer name)))
                                    (and (a2ui-chart--ch-data-p ch) ch)))
                                (a2ui-chart--cx-layers cx))))
        (push (cons name (or (and (memq name '(x y x2 y2)) (a2ui-chart--title ch 'axis))
                             (a2ui-chart--title ch (and (memq name '(color size)) 'legend))
                             (a2ui-chart--default-title ch)))
              columns)))
    (dolist (layer (a2ui-chart--cx-layers cx))
      (dolist (e (a2ui-chart--layer-tips layer))
        (let ((title (a2ui-chart--title (cdr e))))
          (unless (assoc title columns)
            (push (cons title title) columns)))))
    (nreverse columns)))

(defun a2ui-chart--sparkline (cx hotspots)
  "Return (LABEL . VALUES) when CX is one uncoloured series, else nil.
That is one line or area layer with no colour channel and a
quantitative y.  VALUES are its y values in x order, from HOTSPOTS."
  (let* ((layers (a2ui-chart--cx-layers cx))
         (layer (car layers))
         (y (and layer (a2ui-chart--chan layer 'y))))
    (when (and (= (length layers) 1)
               (member (a2ui-chart--layer-type layer) '("line" "area"))
               (not (a2ui-chart--ch-data-p (a2ui-chart--chan layer 'color)))
               (a2ui-chart--ch-data-p y)
               (equal (a2ui-chart--ch-type y) "quantitative"))
      (cons (or (a2ui-chart--title y 'axis) (a2ui-chart--default-title y))
            (mapcar (lambda (spot) (alist-get 'y (plist-get spot :vals)))
                    (sort (copy-sequence hotspots)
                          (lambda (a b) (< (plist-get a :x) (plist-get b :x)))))))))

(defun a2ui-chart--join-tooltip (pairs separator)
  "Return tooltip PAIRS, (TITLE . VALUE), as one string joined by SEPARATOR."
  (mapconcat (lambda (p) (concat (car p) ": " (cdr p))) pairs separator))

(defun a2ui-chart--hotspot (cx layer rec shape x y)
  "Return the hotspot of REC in LAYER of CX: SHAPE, centred at X, Y.
When CX's tooltips are lazy, the hotspot has a :source, (CX LAYER
REC), in place of :tooltip, :echo and :cells."
  (if (a2ui-chart--cx-lazy cx)
      (list :shape shape
            :datum (a2ui-chart--rec-datum rec)
            :source (list cx layer rec)
            :vals (a2ui-chart--rec-vals rec)
            :layer (a2ui-chart--layer-index layer)
            :series (a2ui-chart--rec-series rec)
            :x (round x) :y (round y))
    (let ((pairs (a2ui-chart--tooltip cx layer rec)))
      (list :shape shape
            :datum (a2ui-chart--rec-datum rec)
            :tooltip (a2ui-chart--join-tooltip pairs "\n")
            :echo (a2ui-chart--join-tooltip pairs ", ")
            :cells (a2ui-chart--cells cx layer rec)
            :vals (a2ui-chart--rec-vals rec)
            :layer (a2ui-chart--layer-index layer)
            :series (a2ui-chart--rec-series rec)
            :x (round x) :y (round y)))))

(defun a2ui-chart--hotspot-pairs (hotspot)
  "Return the tooltip pairs of HOTSPOT, a lazy one, from its :source."
  (apply #'a2ui-chart--tooltip (plist-get hotspot :source)))

(defun a2ui-chart-hotspot-tooltip (hotspot)
  "Return HOTSPOT's tooltip, its lines joined by newlines.
HOTSPOT is from `a2ui-chart-scene', with lazy tooltips or without."
  (if (plist-member hotspot :tooltip)
      (plist-get hotspot :tooltip)
    (a2ui-chart--join-tooltip (a2ui-chart--hotspot-pairs hotspot) "\n")))

(defun a2ui-chart-hotspot-echo (hotspot)
  "Return HOTSPOT's tooltip for the echo area, its lines joined by commas.
HOTSPOT is from `a2ui-chart-scene', with lazy tooltips or without."
  (if (plist-member hotspot :echo)
      (plist-get hotspot :echo)
    (a2ui-chart--join-tooltip (a2ui-chart--hotspot-pairs hotspot) ", ")))

(defun a2ui-chart-hotspot-cells (hotspot)
  "Return HOTSPOT's cells for the text table, an alist.
HOTSPOT is from `a2ui-chart-scene', with lazy tooltips or without."
  (if (plist-member hotspot :cells)
      (plist-get hotspot :cells)
    (apply #'a2ui-chart--cells (plist-get hotspot :source))))

(defun a2ui-chart--rect-shape (x0 y0 x1 y1)
  "Return an image map rectangle from X0, Y0 to X1, Y1."
  (cons 'rect (cons (cons (round (min x0 x1)) (round (min y0 y1)))
                    (cons (round (max x0 x1)) (round (max y0 y1))))))

(defun a2ui-chart--circle-shape (x y r)
  "Return an image map circle at X, Y of radius R."
  (cons 'circle (cons (cons (round x) (round y)) (round r))))

(defun a2ui-chart--continuous-width (cx layer axis)
  "Return the width of a bar of LAYER on continuous AXIS in CX."
  (let ((seen (make-hash-table :test 'equal)) (n 0)
        (length (if (eq axis 'x)
                    (- (a2ui-chart--cx-px1 cx) (a2ui-chart--cx-px0 cx))
                  (- (a2ui-chart--cx-py1 cx) (a2ui-chart--cx-py0 cx)))))
    (dolist (rec (a2ui-chart--layer-recs layer))
      (let ((v (alist-get axis (a2ui-chart--rec-vals rec))))
        (unless (gethash v seen) (puthash v t seen) (cl-incf n))))
    (max 2 (min 20 (/ length (* 2.0 (max 1 n)))))))

(defun a2ui-chart--extent (cx layer rec axis padding)
  "Return (FROM . TO), the pixels REC of LAYER spans on independent AXIS.
Bands lose PADDING of their step."
  (let* ((scale (if (eq axis 'x) (a2ui-chart--cx-xs cx) (a2ui-chart--cx-ys cx)))
         (vals (a2ui-chart--rec-vals rec))
         (v (alist-get axis vals))
         (end (alist-get axis (a2ui-chart--rec-ends rec)))
         (v2 (alist-get (if (eq axis 'x) 'x2 'y2) vals)))
    (cond ((null v) nil)
          ((eq (a2ui-chart--scale-kind scale) 'band) (a2ui-chart--band-span scale v padding))
          (end (let ((a (a2ui-chart--map scale v)) (b (a2ui-chart--map scale end)))
                 (and a b (if (> padding 0)
                              (cons (+ (min a b) 0.5) (- (max a b) 0.5))
                            (cons a b)))))
          (v2 (let ((a (a2ui-chart--map scale v)) (b (a2ui-chart--map scale v2)))
                (and a b (cons a b))))
          (t (let ((c (a2ui-chart--map scale v))
                   (half (/ (a2ui-chart--continuous-width cx layer axis) 2.0)))
               (and c (cons (- c half) (+ c half))))))))

(defun a2ui-chart--dependent (cx layer rec)
  "Return (FROM . TO), the pixels REC of LAYER spans on its dependent axis."
  (let* ((dep (a2ui-chart--layer-dep layer))
         (scale (if (eq dep 'x) (a2ui-chart--cx-xs cx) (a2ui-chart--cx-ys cx)))
         (top (a2ui-chart--map scale (a2ui-chart--rec-top rec)))
         (base (if (a2ui-chart--rec-base rec)
                   (a2ui-chart--map scale (a2ui-chart--rec-base rec))
                 (a2ui-chart--baseline scale))))
    (and top base (cons base top))))

(defun a2ui-chart--draw-bars (cx layer)
  "Return (NODES . HOTSPOTS) for LAYER, a bar or rect layer of CX."
  (let ((rect (equal (a2ui-chart--layer-type layer) "rect"))
        (vertical (eq (a2ui-chart--layer-dep layer) 'y))
        (opacity (a2ui-chart--opacity layer))
        nodes hotspots)
    (dolist (rec (a2ui-chart--layer-recs layer))
      (let* ((a (a2ui-chart--extent cx layer rec (a2ui-chart--layer-ind layer) (if rect 0 0.1)))
             (b (if rect
                    (a2ui-chart--extent cx layer rec (a2ui-chart--layer-dep layer) 0)
                  (a2ui-chart--dependent cx layer rec))))
        (when (and a b)
          (let* ((xe (if vertical a b)) (ye (if vertical b a))
                 (x0 (min (car xe) (cdr xe))) (x1 (max (car xe) (cdr xe)))
                 (y0 (min (car ye) (cdr ye))) (y1 (max (car ye) (cdr ye))))
            (push (a2ui-chart--node 'rect (list 'x x0 'y y0 'width (- x1 x0) 'height (- y1 y0)
                                                'fill (a2ui-chart--rec-colour cx layer rec)
                                                'opacity opacity))
                  nodes)
            (push (a2ui-chart--hotspot cx layer rec (a2ui-chart--rect-shape x0 y0 x1 y1)
                                       (/ (+ x0 x1) 2.0) (/ (+ y0 y1) 2.0))
                  hotspots)))))
    (cons (nreverse nodes) hotspots)))

(defun a2ui-chart--draw-points (cx layer)
  "Return (NODES . HOTSPOTS) for LAYER, a point layer of CX."
  (let* ((mark (a2ui-chart--layer-mark layer))
         (size-ch (a2ui-chart--chan layer 'size))
         nodes hotspots)
    (dolist (rec (a2ui-chart--layer-recs layer))
      (let* ((vals (a2ui-chart--rec-vals rec)) (ends (a2ui-chart--rec-ends rec))
             (x (a2ui-chart--centre (a2ui-chart--cx-xs cx) (alist-get 'x vals) (alist-get 'x ends)))
             (y (a2ui-chart--centre (a2ui-chart--cx-ys cx) (alist-get 'y vals) (alist-get 'y ends))))
        (when (and x y)
          (let* ((area (if (and (a2ui-chart--ch-data-p size-ch) (a2ui-chart--cx-size cx))
                           (a2ui-chart--area cx (alist-get 'size vals))
                         (plist-get mark :size)))
                 (r (sqrt (/ area float-pi)))
                 (colour (a2ui-chart--rec-colour cx layer rec)))
            (push (a2ui-chart--node 'circle
                                    (if (plist-get mark :filled)
                                        (list 'cx x 'cy y 'r r 'fill colour
                                              'opacity (a2ui-chart--opacity layer))
                                      (list 'cx x 'cy y 'r r 'fill "none" 'stroke colour
                                            'stroke-width (plist-get mark :stroke-width)
                                            'opacity (a2ui-chart--opacity layer))))
                  nodes)
            (push (a2ui-chart--hotspot cx layer rec (a2ui-chart--circle-shape x y (max 5 (+ r 2))) x y)
                  hotspots)))))
    (cons (nreverse nodes) hotspots)))

(defun a2ui-chart--path-data (points)
  "Return SVG path data through POINTS, (X Y ...) lists."
  (mapconcat (lambda (p) (format "%s,%s" (a2ui-chart--n (car p)) (a2ui-chart--n (cadr p))))
             points " L"))

(defun a2ui-chart--draw-lines (cx layer)
  "Return (NODES . HOTSPOTS) for LAYER, a line or area layer of CX."
  (let* ((mark (a2ui-chart--layer-mark layer))
         (area (equal (plist-get mark :type) "area"))
         (ys (a2ui-chart--cx-ys cx))
         nodes hotspots)
    (dolist (series (a2ui-chart--series layer))
      (let* ((points (a2ui-chart--sorted-points cx layer series))
             (colour (a2ui-chart--rec-colour cx layer (car series)))
             (runs nil) (run nil))
        (dolist (p (append points (list nil)))
          (if (and p (cadr p))
              (push p run)
            (when run (push (nreverse run) runs))
            (setq run nil)))
        (dolist (run (nreverse runs))
          (if area
              (let ((bases (mapcar (lambda (p)
                                     (let ((rec (nth 2 p)))
                                       (list (car p)
                                             (if (a2ui-chart--rec-base rec)
                                                 (a2ui-chart--map ys (a2ui-chart--rec-base rec))
                                               (a2ui-chart--baseline ys)))))
                                   run)))
                (push (a2ui-chart--node 'path (list 'd (concat "M" (a2ui-chart--path-data
                                                                     (append run (reverse bases)))
                                                               " Z")
                                                    'fill colour 'opacity (a2ui-chart--opacity layer)))
                      nodes))
            (when (cdr run)
              (push (a2ui-chart--node 'path (list 'd (concat "M" (a2ui-chart--path-data run))
                                                  'fill "none" 'stroke colour
                                                  'stroke-width (plist-get mark :stroke-width)
                                                  'stroke-linejoin "round" 'stroke-linecap "round"
                                                  'opacity (a2ui-chart--opacity layer)))
                    nodes)))
          (dolist (p run)
            (when (plist-get mark :point)
              (push (a2ui-chart--node 'circle (list 'cx (car p) 'cy (cadr p)
                                                    'r (sqrt (/ (plist-get mark :size) float-pi))
                                                    'fill colour))
                    nodes))
            (push (a2ui-chart--hotspot cx layer (nth 2 p) (a2ui-chart--circle-shape (car p) (cadr p) 5)
                                       (car p) (cadr p))
                  hotspots)))))
    (cons (nreverse nodes) hotspots)))

(defun a2ui-chart--draw-rules (cx layer)
  "Return (NODES) for LAYER, a rule layer of CX.  Rules have no hotspots."
  (let* ((mark (a2ui-chart--layer-mark layer))
         (xs (a2ui-chart--cx-xs cx)) (ys (a2ui-chart--cx-ys cx))
         (has (lambda (n) (a2ui-chart--chan layer n)))
         nodes)
    (dolist (rec (a2ui-chart--layer-recs layer))
      (let* ((vals (a2ui-chart--rec-vals rec)) (ends (a2ui-chart--rec-ends rec))
             (x (a2ui-chart--centre xs (alist-get 'x vals) (alist-get 'x ends)))
             (y (a2ui-chart--centre ys (alist-get 'y vals) (alist-get 'y ends)))
             (x2 (a2ui-chart--map xs (alist-get 'x2 vals)))
             (y2 (a2ui-chart--map ys (alist-get 'y2 vals)))
             (line (cond ((and (funcall has 'x) (not (funcall has 'y)))
                          (and x (list x (a2ui-chart--cx-py0 cx) x (a2ui-chart--cx-py1 cx))))
                         ((and (funcall has 'y) (not (funcall has 'x)))
                          (and y (list (a2ui-chart--cx-px0 cx) y (a2ui-chart--cx-px1 cx) y)))
                         ((and (funcall has 'x2) (funcall has 'y2))
                          (and x y x2 y2 (list x y x2 y2)))
                         ((funcall has 'x2) (and x y x2 (list x y x2 y)))
                         ((funcall has 'y2) (and x y y2 (list x y x y2))))))
        (when line
          (push (a2ui-chart--node 'line (list 'x1 (nth 0 line) 'y1 (nth 1 line)
                                              'x2 (nth 2 line) 'y2 (nth 3 line)
                                              'stroke (a2ui-chart--rec-colour cx layer rec)
                                              'stroke-width (plist-get mark :stroke-width)
                                              'opacity (a2ui-chart--opacity layer)))
                nodes))))
    (list (nreverse nodes))))

(defun a2ui-chart--thin-ticks-p (scale)
  "Return non-nil when SCALE's ticks are drawn only where labelled.
That is so for the labelled band axes of `a2ui-chart-frame-scene',
which may have a band per pixel."
  (let ((ch (a2ui-chart--scale-ch scale)))
    (and ch (a2ui-chart--ch-labels ch) t)))

(defun a2ui-chart--draw-axes (cx)
  "Return (GRID . AXES), the nodes of CX's gridlines and axes."
  (let* ((theme (a2ui-chart--cx-theme cx))
         (fs (a2ui-chart--cx-fs cx)) (cw (* 0.6 fs))
         (axis-colour (plist-get theme :axis))
         (px0 (a2ui-chart--cx-px0 cx)) (px1 (a2ui-chart--cx-px1 cx))
         (py0 (a2ui-chart--cx-py0 cx)) (py1 (a2ui-chart--cx-py1 cx))
         (xs (a2ui-chart--cx-xs cx)) (ys (a2ui-chart--cx-ys cx))
         grid axes)
    (when (and (a2ui-chart--axis-on cx 'y) (memq (a2ui-chart--scale-kind ys) '(linear log)))
      (dolist (tick (a2ui-chart--scale-ticks ys))
        (let ((y (a2ui-chart--map ys (car tick))))
          (push (a2ui-chart--line px0 y px1 y (plist-get theme :grid)) grid))))
    (when (a2ui-chart--axis-on cx 'x)
      (push (a2ui-chart--line px0 py1 px1 py1 axis-colour) axes)
      (let* ((ticks (a2ui-chart--scale-ticks xs))
             (band (eq (a2ui-chart--scale-kind xs) 'band))
             (step (and band (abs (a2ui-chart--scale-step xs))))
             (widest (a2ui-chart--label-width cx ticks))
             (every 1) (avail (and band (- step 2)))
             (thin (a2ui-chart--thin-ticks-p xs)))
        (when (and band (> widest avail))
          (let ((least (* cw (min 4 (apply #'max 1 (mapcar (lambda (tk) (length (cdr tk))) ticks))))))
            (when (> least avail) (setq every (ceiling (/ (+ least 2) step))))
            (setq avail (- (* every step) 2))))
        (cl-loop for (v . label) in ticks for i from 0
                 for x = (a2ui-chart--map xs v)
                 do (when x
                      (when (or (not thin) (zerop (% i every)))
                        (push (a2ui-chart--line x py1 x (+ py1 4) axis-colour) axes))
                      (when (zerop (% i every))
                        (push (a2ui-chart--text x (+ py1 6 (* 0.8 fs))
                                                (if band (a2ui-chart--fit label avail cw) label)
                                                'text-anchor "middle")
                              axes)))))
      (let ((title (a2ui-chart--axis-title cx 'x)))
        (when title
          (push (a2ui-chart--text (/ (+ px0 px1) 2.0) (+ py1 6 fs 6 (* 0.8 fs))
                                  (a2ui-chart--fit title (- px1 px0) cw)
                                  'text-anchor "middle" 'font-weight "bold")
                axes))))
    (when (a2ui-chart--axis-on cx 'y)
      (push (a2ui-chart--line px0 py0 px0 py1 axis-colour) axes)
      (let* ((ticks (a2ui-chart--scale-ticks ys))
             (band (eq (a2ui-chart--scale-kind ys) 'band))
             (step (and band (abs (a2ui-chart--scale-step ys))))
             (every (if (and band (< step (* 1.1 fs))) (ceiling (/ (* 1.1 fs) step)) 1))
             (avail (min (a2ui-chart--label-width cx ticks) (* 0.25 (a2ui-chart--cx-width cx))))
             (thin (a2ui-chart--thin-ticks-p ys)))
        (cl-loop for (v . label) in ticks for i from 0
                 for y = (a2ui-chart--map ys v)
                 do (when y
                      (when (or (not thin) (zerop (% i every)))
                        (push (a2ui-chart--line (- px0 4) y px0 y axis-colour) axes))
                      (when (zerop (% i every))
                        (push (a2ui-chart--text (- px0 6) (+ y (* 0.35 fs))
                                                (a2ui-chart--fit label avail cw)
                                                'text-anchor "end")
                              axes)))))
      (let ((title (a2ui-chart--axis-title cx 'y)))
        (when title
          (let ((x (+ 8 (* 0.8 fs))) (y (/ (+ py0 py1) 2.0)))
            (push (a2ui-chart--text x y (a2ui-chart--fit title (- py1 py0) cw)
                                    'text-anchor "middle" 'font-weight "bold"
                                    'transform (format "rotate(-90 %s %s)"
                                                       (a2ui-chart--n x) (a2ui-chart--n y)))
                  axes)))))
    (cons (nreverse grid) (nreverse axes))))

;;;; Scenes

(defun a2ui-chart--spec-title (spec)
  "Return the title SPEC gives, or nil."
  (let ((title (a2ui-chart--get spec "title")))
    (if (hash-table-p title) (a2ui-chart--get title "text") title)))

(defun a2ui-chart--signal (message)
  "Signal a chart error with MESSAGE."
  (signal 'a2ui-chart-error (list message)))

(defun a2ui-chart--mark-count (cx)
  "Return (TOTAL . OTHER): CX's marks, and those not on lines or areas."
  (let ((total 0) (other 0))
    (dolist (layer (a2ui-chart--cx-layers cx))
      (let ((n (seq-count (lambda (r) (not (a2ui-chart--rec-brk r))) (a2ui-chart--layer-recs layer))))
        (cl-incf total n)
        (unless (member (a2ui-chart--layer-type layer) '("line" "area")) (cl-incf other n))))
    (cons total other)))

(cl-defun a2ui-chart-scene (spec rows width height theme
                                 &key title font-size font-family
                                 canvas strip-min max-marks lazy-tooltips)
  "Lay out chart SPEC over ROWS in WIDTH by HEIGHT pixels, coloured by THEME.
ROWS is a vector of row objects, or nil for spec.data.values.  THEME is
a plist from `a2ui-chart-theme'.  TITLE, when non-nil, wins over the
spec's.  FONT-SIZE is in pixels (default 11) and FONT-FAMILY a family
name or nil.

Return a plist: :width, :height, :nodes (SVG nodes), :hotspots (in
datum order, each a plist with :shape, an image map area; :datum;
:tooltip, its lines joined by newlines; :echo, joined by commas;
:cells; :layer, :series, :x and :y), :captions (strings), :plot (X0
Y0 X1 Y1) and the font and colours `a2ui-chart-svg' needs.  Signal
`a2ui-chart-error' when SPEC or ROWS cannot be drawn.

CANVAS non-nil asks for the hybrid layout, where marks are painted
on a canvas.  The scene then also has :canvas (X0 Y0 X1 Y1), the
plot rounded outward to integers and grown by 4 pixels on the left
and bottom to hold the axis lines and ticks; :mark-nodes, the
gridlines, marks, axis lines and ticks in draw order;
:frame-nodes, everything else, none of it inside :canvas; and :bg,
the theme background the canvas is painted on (`a2ui-chart-paint').
STRIP-MIN, in pixels, is then the least height of the strips above
and below :canvas.

MAX-MARKS, by default `a2ui-chart-max-marks', limits the marks that
are not on lines or areas, and the hotspots.  LAZY-TOOLTIPS non-nil
leaves :tooltip, :echo and :cells out of the hotspots, to be made
when needed by `a2ui-chart-hotspot-tooltip', `a2ui-chart-hotspot-echo'
and `a2ui-chart-hotspot-cells'."
  (let ((problems (a2ui-chart-validate spec rows)))
    (when problems (a2ui-chart--signal (car problems))))
  (let* ((rows (append (or rows (a2ui-chart--get (a2ui-chart--get spec "data") "values")) nil))
         (fs (or font-size 11))
         (layers (a2ui-chart--layers spec))
         (max-marks (or max-marks a2ui-chart-max-marks))
         (cx (a2ui-chart--cx-make
              :width width :height height :fs fs :family font-family :theme theme
              :title (or title (a2ui-chart--spec-title spec))
              :layers layers :invalid (make-hash-table :test 'eq)
              :max-marks max-marks :canvas canvas :strip-min strip-min
              :lazy lazy-tooltips)))
    (setf (a2ui-chart--cx-kinds cx)
          (list (cons 'x (a2ui-chart--find-kind layers '(x x2)))
                (cons 'y (a2ui-chart--find-kind layers '(y y2)))
                (cons 'color (a2ui-chart--find-kind layers '(color)))
                (cons 'size (a2ui-chart--find-kind layers '(size)))))
    (dolist (layer layers)
      (a2ui-chart--orient cx layer)
      (setf (a2ui-chart--layer-recs layer)
            (a2ui-chart--records cx layer (a2ui-chart--filter layer rows))))
    (a2ui-chart--colour-scale cx)
    (a2ui-chart--size-scale cx)
    (mapc #'a2ui-chart--stack layers)
    (let ((count (a2ui-chart--mark-count cx)))
      (when (> (cdr count) max-marks)
        (a2ui-chart--signal
         (format "Chart would draw %d marks; at most %d; aggregate (aggregate, bin or timeUnit) or filter first"
                 (car count) max-marks))))
    (setf (a2ui-chart--cx-legends cx) (a2ui-chart--legend-specs cx))
    (let ((invalid (hash-table-count (a2ui-chart--cx-invalid cx))))
      (when (> invalid 0)
        (setf (a2ui-chart--cx-captions cx)
              (list (format "%d row%s without valid values not drawn"
                            invalid (if (= invalid 1) "" "s")))))
      (a2ui-chart--layout cx)
      (let ((from (a2ui-chart--downsample-layers cx)))
        (when (> from 0)
          (setf (a2ui-chart--cx-captions cx)
                (append (a2ui-chart--cx-captions cx)
                        (list (format "downsampled from %d points" from))))
          (a2ui-chart--layout cx))))
    (a2ui-chart--draw cx)))

(defun a2ui-chart--draw (cx)
  "Draw CX, laid out, and return its scene."
  (let* ((theme (a2ui-chart--cx-theme cx))
         (fs (a2ui-chart--cx-fs cx))
         (w (a2ui-chart--cx-width cx)) (h (a2ui-chart--cx-height cx))
         (axes (a2ui-chart--draw-axes cx))
         ;; Axis lines and ticks are lines; their labels are text.
         (axis-lines (seq-filter (lambda (n) (eq (dom-tag n) 'line)) (cdr axes)))
         (axis-labels (seq-remove (lambda (n) (eq (dom-tag n) 'line)) (cdr axes)))
         (marks nil) (hotspots nil) (nodes nil) (plotted nil) (frame nil))
    (dolist (layer (a2ui-chart--cx-layers cx))
      (let ((drawn (pcase (a2ui-chart--layer-type layer)
                     ((or "bar" "rect") (a2ui-chart--draw-bars cx layer))
                     ("point" (a2ui-chart--draw-points cx layer))
                     ((or "line" "area") (a2ui-chart--draw-lines cx layer))
                     ("rule" (a2ui-chart--draw-rules cx layer)))))
        (setq marks (append marks (car drawn)))
        (setq hotspots
              (append hotspots
                      (sort (cdr drawn)
                            (lambda (a b)
                              (let ((sa (plist-get a :series)) (sb (plist-get b :series)))
                                (or (< sa sb)
                                    (and (= sa sb)
                                         (or (< (plist-get a :x) (plist-get b :x))
                                             (and (= (plist-get a :x) (plist-get b :x))
                                                  (< (plist-get a :y) (plist-get b :y)))))))))))))
    (let ((ys (a2ui-chart--cx-ys cx)) (xs (a2ui-chart--cx-xs cx)))
      (setq plotted
            (if (or (a2ui-chart--scale-fixed xs) (a2ui-chart--scale-fixed ys))
                (let ((x0 (a2ui-chart--cx-px0 cx)) (y0 (a2ui-chart--cx-py0 cx)))
                  (list (a2ui-chart--node
                         'clipPath '(id "a2ui-chart-clip")
                         (a2ui-chart--node 'rect (list 'x x0 'y y0
                                                       'width (- (a2ui-chart--cx-px1 cx) x0)
                                                       'height (- (a2ui-chart--cx-py1 cx) y0))))
                        (apply #'a2ui-chart--node 'g '(clip-path "url(#a2ui-chart-clip)")
                               marks)))
              marks)))
    (setq nodes (append (car axes) plotted (cdr axes))
          frame (a2ui-chart--frame-extras cx))
    (append
     (list :width w :height h :font-size fs :font-family (a2ui-chart--cx-family cx)
           :fg (plist-get theme :fg) :focus-colour (plist-get theme :focus)
           :nodes (append nodes frame)
           :hotspots (seq-take hotspots (a2ui-chart--cx-max-marks cx))
           :columns (a2ui-chart--columns cx)
           :sparkline (a2ui-chart--sparkline cx hotspots)
           :captions (a2ui-chart--cx-captions cx)
           :plot (list (a2ui-chart--cx-px0 cx) (a2ui-chart--cx-py0 cx)
                       (a2ui-chart--cx-px1 cx) (a2ui-chart--cx-py1 cx)))
     (and (a2ui-chart--cx-canvas cx)
          (list :bg (plist-get theme :bg)
                :frame-nodes (append axis-labels frame)
                :mark-nodes (append (car axes) plotted axis-lines)
                :canvas (a2ui-chart--canvas-rect cx))))))

(defun a2ui-chart--canvas-rect (cx)
  "Return the canvas rect (X0 Y0 X1 Y1) of CX, laid out.
It is the plot rounded outward to integers and grown by 4 pixels on
the left and bottom, for the axis lines and ticks."
  (list (floor (- (a2ui-chart--cx-px0 cx) 4))
        (floor (a2ui-chart--cx-py0 cx))
        (ceiling (a2ui-chart--cx-px1 cx))
        (ceiling (+ (a2ui-chart--cx-py1 cx) 4))))

(defun a2ui-chart--frame-extras (cx)
  "Return the nodes of CX's legends, title and captions, CX laid out."
  (let* ((theme (a2ui-chart--cx-theme cx))
         (fs (a2ui-chart--cx-fs cx)) (cw (* 0.6 fs))
         (w (a2ui-chart--cx-width cx)) (h (a2ui-chart--cx-height cx)) (pad 8)
         (frame nil))
    (when (a2ui-chart--cx-legends cx)
      (let* ((right (>= w 360))
             (box (if right
                      (let ((lw (car (a2ui-chart--legends cx 0 0 (* 0.3 w) nil))))
                        (a2ui-chart--legends cx (- w pad lw) (a2ui-chart--cx-py0 cx) lw nil))
                    (let ((lh (nth 1 (a2ui-chart--legends cx 0 0 (- w (* 2 pad)) t))))
                      (a2ui-chart--legends
                       cx pad (- h pad (* 1.4 fs (length (a2ui-chart--cx-captions cx))) lh)
                       (- w (* 2 pad)) t)))))
        (setq frame (append frame (nth 2 box)))))
    (when (a2ui-chart--cx-title cx)
      (setq frame (append frame
                          (list (a2ui-chart--text (/ w 2.0) (+ pad (* 1.15 fs))
                                                  (a2ui-chart--fit (a2ui-chart--cx-title cx) (- w (* 2 pad))
                                                                   (* 1.15 cw))
                                                  'text-anchor "middle" 'font-weight "bold"
                                                  'font-size (round (* 1.15 fs)))))))
    (let ((captions (a2ui-chart--cx-captions cx)))
      (cl-loop for caption in captions for i from 0
               do (setq frame
                        (append frame
                                (list (a2ui-chart--text
                                       pad (- h pad (* 1.4 fs (- (length captions) i 1)) (* 0.3 fs))
                                       caption 'fill (plist-get theme :axis)))))))
    frame))

(defun a2ui-chart--focus-node (hotspot colour)
  "Return an outline of HOTSPOT's shape in COLOUR."
  (let ((shape (plist-get hotspot :shape)))
    (pcase (car shape)
      ('rect (let ((x0 (car (cadr shape))) (y0 (cdr (cadr shape)))
                   (x1 (car (cddr shape))) (y1 (cdr (cddr shape))))
               (a2ui-chart--node 'rect (list 'x (1- x0) 'y (1- y0) 'width (+ 2 (- x1 x0))
                                             'height (+ 2 (- y1 y0)) 'fill "none"
                                             'stroke colour 'stroke-width 2))))
      (_ (a2ui-chart--node 'circle (list 'cx (car (cadr shape)) 'cy (cdr (cadr shape))
                                         'r (cddr shape) 'fill "none"
                                         'stroke colour 'stroke-width 2))))))

(defun a2ui-chart--svg (scene nodes)
  "Return an svg.el dom the size of SCENE, holding NODES."
  (let ((svg (svg-create (round (plist-get scene :width)) (round (plist-get scene :height)))))
    (dom-append-child svg (apply #'a2ui-chart--node 'g
                                 (list 'font-family (plist-get scene :font-family)
                                       'font-size (plist-get scene :font-size)
                                       'fill (plist-get scene :fg))
                                 nodes))
    svg))

(defun a2ui-chart-svg (scene &optional focus)
  "Return the SVG of SCENE, from `a2ui-chart-scene', as an svg.el dom.
FOCUS, an index into the scene's hotspots, draws that datum's outline."
  (let ((svg (a2ui-chart--svg scene (plist-get scene :nodes)))
        (spot (and focus (nth focus (plist-get scene :hotspots)))))
    (when spot
      (dom-append-child svg (a2ui-chart--focus-node spot (plist-get scene :focus-colour))))
    svg))

(defun a2ui-chart-frame-svg (scene)
  "Return the frame SVG of SCENE, a hybrid one, as an svg.el dom.
It holds SCENE's :frame-nodes, the titles, labels, legends and
captions around its :canvas rect, and is SCENE's full size."
  (a2ui-chart--svg scene (plist-get scene :frame-nodes)))

(defun a2ui-chart-svg-string (svg)
  "Return SVG, an svg.el dom, as a string."
  (with-temp-buffer
    (svg-print svg)
    (buffer-string)))

(defun a2ui-chart-image-map (hotspots)
  "Return HOTSPOTS as an image `:map'.
Every area has the id `a2ui-chart', its tooltip as `help-echo' and a
hand pointer."
  (mapcar (lambda (spot)
            (list (plist-get spot :shape) 'a2ui-chart
                  (list 'help-echo (plist-get spot :tooltip) 'pointer 'hand)))
          hotspots))

;;;; Hit-testing

(defun a2ui-chart--inside-p (shape x y)
  "Return non-nil when the point X, Y lies in image map SHAPE."
  (pcase shape
    (`(rect (,x0 . ,y0) . (,x1 . ,y1)) (and (<= x0 x x1) (<= y0 y y1)))
    (`(circle (,cx . ,cy) . ,r)
     (<= (+ (* (- x cx) (- x cx)) (* (- y cy) (- y cy))) (* r r)))))

(defun a2ui-chart-hit (hotspots x y)
  "Return the index in HOTSPOTS of the topmost one containing X, Y, or nil.
X and Y are pixels of the image, as `posn-object-x-y' gives them.
Later hotspots are drawn over earlier ones."
  (let ((spots (vconcat hotspots)))
    (cl-loop for i downfrom (1- (length spots)) to 0
             when (a2ui-chart--inside-p (plist-get (aref spots i) :shape) x y)
             return i)))

;;;; Painting on a canvas

(cl-defstruct (a2ui-chart--painter (:constructor a2ui-chart--painter-make) (:copier nil))
  "What painting a hybrid scene into a raster needs.
RASTER is drawn on; chart coordinates less (OX, OY), times SCALE,
are its pixels, and SCALE also multiplies widths and radii.  BG and FG are the scene's background and foreground hex colours.
COLOURS caches pixel values by (COLOUR . OPACITY), and CLIPS holds
the clip rects seen so far, an alist from id to (X Y WIDTH HEIGHT)."
  raster ox oy (scale 1) bg fg (colours (make-hash-table :test 'equal)) clips)

(defconst a2ui-chart--paint-attributes
  '((line x1 y1 x2 y2 stroke stroke-width opacity)
    (rect x y width height fill stroke stroke-width opacity)
    (circle cx cy r fill stroke stroke-width opacity)
    (path d fill stroke stroke-width stroke-linejoin stroke-linecap opacity)
    (g clip-path)
    (clipPath id))
  "The node tags `a2ui-chart-paint' draws, each with the attributes it reads.")

(defun a2ui-chart--paint-error (node)
  "Signal that NODE is outside the painter's vocabulary."
  (a2ui-chart--signal
   (format "Cannot paint a chart node on a canvas: %s"
           (let ((print-length 4) (print-level 3)) (prin1-to-string node)))))

(defun a2ui-chart--paint-number (node attribute &optional default)
  "Return NODE's ATTRIBUTE as a number, or DEFAULT when it has none."
  (let ((v (dom-attr node attribute)))
    (if v (string-to-number v)
      (or default (a2ui-chart--paint-error node)))))

(defun a2ui-chart--paint-colour (p node attribute)
  "Return NODE's ATTRIBUTE colour as a pixel value for painter P, or nil.
Nil means none.  A missing fill is the scene's foreground, as the
SVG's enclosing group gives it; a missing stroke is none.  The
node's opacity is mixed with the background."
  (let ((colour (or (dom-attr node attribute)
                    (and (eq attribute 'fill) (a2ui-chart--painter-fg p)))))
    (unless (or (null colour) (equal colour "none"))
      (let ((key (cons colour (dom-attr node 'opacity)))
            (cache (a2ui-chart--painter-colours p)))
        (or (gethash key cache)
            (puthash key (condition-case nil
                             (a2ui-raster-colour colour
                                                 (and (cdr key) (string-to-number (cdr key)))
                                                 (a2ui-chart--painter-bg p))
                           (error (a2ui-chart--paint-error node)))
                     cache))))))

(defun a2ui-chart--paint-width (node &optional scale)
  "Return NODE's stroke width, times SCALE, in whole pixels, at least 1."
  (max 1 (floor (+ (* (a2ui-chart--paint-number node 'stroke-width 1) (or scale 1)) 0.5))))

(defun a2ui-chart--first-pixel (edge)
  "Return the first pixel whose centre is not left of EDGE."
  (ceiling (- edge 0.5)))

(defun a2ui-chart--paint-rect-outline (p x y width height stroke colour)
  "Stroke the rect from X, Y, WIDTH by HEIGHT, for painter P.
The stroke is STROKE pixels wide, centred on the rect's edges as in
SVG, in COLOUR; coordinates are the raster's."
  (let ((r (a2ui-chart--painter-raster p))
        (half (/ stroke 2.0)))
    (a2ui-raster-fill-rect r (- x half) (- y half) (+ width stroke) stroke colour)
    (a2ui-raster-fill-rect r (- x half) (- (+ y height) half) (+ width stroke) stroke colour)
    (a2ui-raster-fill-rect r (- x half) (+ y half) stroke (- height stroke) colour)
    (a2ui-raster-fill-rect r (- (+ x width) half) (+ y half) stroke (- height stroke) colour)))

(defun a2ui-chart--disc-radius (r)
  "Return the whole radius of the raster disc closest to an SVG circle of R.
A raster disc of radius N reaches N + 1/2 from its centre pixel."
  (max 0 (floor r)))

(defun a2ui-chart--paint-circle (p x y r fill stroke width)
  "Paint the circle at X, Y of radius R, in raster coordinates, for painter P.
FILL and STROKE are pixel values or nil; the stroke is WIDTH pixels
wide, centred on the circle as in SVG."
  (let ((raster (a2ui-chart--painter-raster p)))
    (when fill
      (a2ui-raster-disc raster x y (a2ui-chart--disc-radius r) fill))
    (when stroke
      (a2ui-raster-ring raster x y (a2ui-chart--disc-radius (+ r (/ width 2.0))) stroke width))))

(defun a2ui-chart--path-runs (node ox oy &optional scale)
  "Return the runs of path NODE's data, less OX and OY, as (CLOSED . POINTS).
The points are also multiplied by SCALE, if given.  POINTS are
\(X . Y).  The data may only use absolute M, L and Z, as
`a2ui-chart--path-data' writes them; anything else signals."
  (let ((d (string-trim (or (dom-attr node 'd) (a2ui-chart--paint-error node)) "[ \t\n,]+" "[ \t\n,]+"))
        (pos 0) (command nil) (numbers nil) (run nil) (runs nil) (start nil))
    (cl-flet ((finish (closed)
                (when run (push (cons closed (nreverse run)) runs))
                (setq run nil)))
      (while (< pos (length d))
        (unless (and (string-match "[ \t\n,]*\\([MLZ]\\|[-+]?[0-9]*\\.?[0-9]+\\)" d pos)
                     (= (match-beginning 0) pos))
          (a2ui-chart--paint-error node))
        (setq pos (match-end 0))
        (let ((token (match-string 1 d)))
          (cond ((equal token "Z")
                 (when numbers (a2ui-chart--paint-error node))
                 (finish t)
                 (setq command nil))
                ((member token '("M" "L"))
                 (when numbers (a2ui-chart--paint-error node))
                 (setq command token))
                ((null command) (a2ui-chart--paint-error node))
                ((null numbers) (setq numbers (list (string-to-number token))))
                (t (let ((point (cons (* (- (car numbers) ox) (or scale 1))
                                      (* (- (string-to-number token) oy) (or scale 1)))))
                     (setq numbers nil)
                     (cond ((equal command "M")
                            (finish nil)
                            (setq start point command "L"))
                           ((null run) (when start (push start run))))
                     (push point run))))))
      (when numbers (a2ui-chart--paint-error node))
      (finish nil))
    (nreverse runs)))

(defun a2ui-chart--paint-clipped (p rect children)
  "Paint CHILDREN for painter P, clipped to RECT, (X Y WIDTH HEIGHT).
The pixels outside RECT are saved first and put back afterwards."
  (let* ((raster (a2ui-chart--painter-raster p))
         (w (a2ui-raster-width raster)) (h (a2ui-raster-height raster))
         (s (a2ui-chart--painter-scale p))
         (x (* (- (nth 0 rect) (a2ui-chart--painter-ox p)) s))
         (y (* (- (nth 1 rect) (a2ui-chart--painter-oy p)) s))
         (x0 (min w (max 0 (a2ui-chart--first-pixel x))))
         (x1 (min w (max x0 (a2ui-chart--first-pixel (+ x (* (nth 2 rect) s))))))
         (y0 (min h (max 0 (a2ui-chart--first-pixel y))))
         (y1 (min h (max y0 (a2ui-chart--first-pixel (+ y (* (nth 3 rect) s))))))
         (outside (list (a2ui-raster-save-region raster 0 0 w y0)
                        (a2ui-raster-save-region raster 0 y1 w (- h y1))
                        (a2ui-raster-save-region raster 0 y0 x0 (- y1 y0))
                        (a2ui-raster-save-region raster x1 y0 (- w x1) (- y1 y0)))))
    (dolist (child children) (a2ui-chart--paint-node p child))
    (dolist (region outside) (a2ui-raster-restore-region raster region))))

(defun a2ui-chart--paint-node (p node)
  "Paint NODE, a mark node of a hybrid scene, for painter P.
Signal `a2ui-chart-error' when NODE is outside the painter's vocabulary."
  (let* ((tag (and (consp node) (symbolp (car node)) (dom-tag node)))
         (known (assq tag a2ui-chart--paint-attributes))
         (raster (a2ui-chart--painter-raster p))
         (ox (a2ui-chart--painter-ox p)) (oy (a2ui-chart--painter-oy p))
         (s (a2ui-chart--painter-scale p)))
    (unless (and known
                 (cl-every (lambda (a) (memq (car-safe a) (cdr known))) (dom-attributes node))
                 (or (memq tag '(g clipPath)) (null (dom-children node))))
      (a2ui-chart--paint-error node))
    (pcase tag
      ('line
       (let ((stroke (a2ui-chart--paint-colour p node 'stroke)))
         (when stroke
           (a2ui-raster-line raster
                             (* (- (a2ui-chart--paint-number node 'x1) ox) s)
                             (* (- (a2ui-chart--paint-number node 'y1) oy) s)
                             (* (- (a2ui-chart--paint-number node 'x2) ox) s)
                             (* (- (a2ui-chart--paint-number node 'y2) oy) s)
                             stroke (a2ui-chart--paint-width node s)))))
      ('rect
       (let ((x (* (- (a2ui-chart--paint-number node 'x) ox) s))
             (y (* (- (a2ui-chart--paint-number node 'y) oy) s))
             (width (* (a2ui-chart--paint-number node 'width) s))
             (height (* (a2ui-chart--paint-number node 'height) s))
             (fill (a2ui-chart--paint-colour p node 'fill))
             (stroke (a2ui-chart--paint-colour p node 'stroke)))
         (when fill (a2ui-raster-fill-rect raster x y width height fill))
         (when stroke
           (a2ui-chart--paint-rect-outline p x y width height
                                           (a2ui-chart--paint-width node s) stroke))))
      ('circle
       (a2ui-chart--paint-circle p
                                 (* (- (a2ui-chart--paint-number node 'cx) ox) s)
                                 (* (- (a2ui-chart--paint-number node 'cy) oy) s)
                                 (* (a2ui-chart--paint-number node 'r) s)
                                 (a2ui-chart--paint-colour p node 'fill)
                                 (a2ui-chart--paint-colour p node 'stroke)
                                 (a2ui-chart--paint-width node s)))
      ('path
       (let ((runs (a2ui-chart--path-runs node ox oy s))
             (fill (a2ui-chart--paint-colour p node 'fill))
             (stroke (a2ui-chart--paint-colour p node 'stroke)))
         (when fill
           (a2ui-raster-polygon raster (cdr (cl-loop for run in runs
                                                     nconc (cons nil (copy-sequence (cdr run)))))
                                fill))
         (when stroke
           (a2ui-raster-polyline raster
                                 (cdr (cl-loop for (closed . points) in runs
                                               nconc (cons nil (if closed
                                                                   (append points (list (car points)))
                                                                 (copy-sequence points)))))
                                 stroke (a2ui-chart--paint-width node s)))))
      ('clipPath
       (let ((children (dom-children node))
             (id (dom-attr node 'id)))
         (unless (and id (= (length children) 1) (eq (dom-tag (car children)) 'rect))
           (a2ui-chart--paint-error node))
         (let ((rect (car children)))
           (push (cons id (mapcar (lambda (a) (a2ui-chart--paint-number rect a))
                                  '(x y width height)))
                 (a2ui-chart--painter-clips p)))))
      ('g
       (let ((clip (dom-attr node 'clip-path)))
         (if (null clip)
             (dolist (child (dom-children node)) (a2ui-chart--paint-node p child))
           (let ((rect (and (string-match "\\`url(#\\(.*\\))\\'" clip)
                            (cdr (assoc (match-string 1 clip) (a2ui-chart--painter-clips p))))))
             (unless rect (a2ui-chart--paint-error node))
             (a2ui-chart--paint-clipped p rect (dom-children node)))))))))

(defun a2ui-chart--painter (scene raster &optional scale)
  "Return a painter for SCENE, a hybrid one, into RASTER, at SCALE.
SCALE, a positive integer, is RASTER's pixels per chart pixel; 1 by
default."
  (let ((canvas (plist-get scene :canvas))
        (scale (or scale 1)))
    (unless canvas
      (a2ui-chart--signal "Only a hybrid scene (made with :canvas) can be painted"))
    (unless (and (natnump scale) (> scale 0))
      (a2ui-chart--signal (format "A canvas scale must be a positive integer, not %S" scale)))
    (a2ui-chart--painter-make :raster raster :ox (nth 0 canvas) :oy (nth 1 canvas) :scale scale
                              :bg (plist-get scene :bg) :fg (plist-get scene :fg))))

(defun a2ui-chart-paint (scene raster &optional scale)
  "Paint the marks of SCENE into RASTER, and return RASTER.
SCENE is from `a2ui-chart-scene' with :canvas.  RASTER, from
`a2ui-raster-create', is the canvas: its pixel (0, 0) is the scene's
canvas origin, and it is usually as big as the canvas rect times
SCALE.  SCALE, a positive integer and 1 by default, is the canvas
pixels per chart pixel: at 2, for a HiDPI canvas shown at :scale
0.5, every coordinate, line width and radius is doubled.  It is
cleared to the scene's background, and then the scene's :mark-nodes
are drawn in order: rects, filled or stroked circles, lines, paths
of M, L and Z, filled or stroked, and clip groups.  Opacity is mixed
with the background once, so overlapping marks do not darken.
Signal `a2ui-chart-error' on a node outside that vocabulary, rather
than leave marks out.  A Heatmap scene is painted by
`a2ui-chart-heatmap-paint'."
  (if (plist-get scene :heatmap)
      (a2ui-chart-heatmap-paint scene raster scale)
    (let ((p (a2ui-chart--painter scene raster scale)))
      (a2ui-raster-clear raster (a2ui-raster-colour (a2ui-chart--painter-bg p)))
      (dolist (node (plist-get scene :mark-nodes))
        (a2ui-chart--paint-node p node))
      raster)))

(defun a2ui-chart--focus-box (hotspot ox oy &optional scale)
  "Return (X Y WIDTH HEIGHT), less OX and OY, holding HOTSPOT's focus ring.
The box is in canvas pixels at SCALE, by default 1, per chart pixel."
  (let* ((shape (plist-get hotspot :shape))
         (box (pcase (car shape)
                ('rect (let ((x0 (car (cadr shape))) (y0 (cdr (cadr shape)))
                             (x1 (car (cddr shape))) (y1 (cdr (cddr shape))))
                         (list (- x0 ox 3) (- y0 oy 3) (+ (- x1 x0) 7) (+ (- y1 y0) 7))))
                (_ (let ((reach (+ (cddr shape) 3)))
                     (list (- (car (cadr shape)) ox reach) (- (cdr (cadr shape)) oy reach)
                           (1+ (* 2 reach)) (1+ (* 2 reach))))))))
    (mapcar (lambda (n) (* n (or scale 1))) box)))

(defun a2ui-chart-paint-focus (scene raster index saved &optional scale)
  "Move the focus ring in RASTER, painted from SCENE, to hotspot INDEX.
SAVED, the value of the last call or nil, is put back first, which
removes the old ring.  Then the pixels under the new ring are saved
and a 2 pixel ring, or an outline for a rect, is drawn in the
scene's focus colour, as `a2ui-chart-svg' draws it.  SCALE is as
for `a2ui-chart-paint', and must be the one RASTER was painted at;
the ring is then that many times as wide.  Return the
saved pixels, for the next call, or nil when INDEX is nil or names
no hotspot.  In a Heatmap scene, INDEX is a cell's, and its outline
is drawn."
  (when saved (a2ui-raster-restore-region raster saved))
  (let ((spot (and index (if (plist-get scene :heatmap)
                             (a2ui-chart--heat-spot scene index)
                           (nth index (plist-get scene :hotspots))))))
    (when spot
      (let* ((p (a2ui-chart--painter scene raster scale))
             (box (a2ui-chart--focus-box spot (a2ui-chart--painter-ox p) (a2ui-chart--painter-oy p)
                                         (a2ui-chart--painter-scale p)))
             (region (apply #'a2ui-raster-save-region raster box)))
        (a2ui-chart--paint-node p (a2ui-chart--focus-node spot (plist-get scene :focus-colour)))
        region))))

(defun a2ui-chart--hover-cells (spots ox oy width height cell)
  "Bin SPOTS, a vector of hotspots, into square cells CELL pixels wide.
The grid starts at OX, OY and covers WIDTH by HEIGHT pixels; hotspots
whose centre is outside it are left out.  Return a hash table from
cell number, row by row, to (COUNT . TOPMOST), TOPMOST being the
index of the last hotspot in the cell."
  (let ((cells (make-hash-table :test 'eql))
        (columns (ceiling width (float cell))))
    (dotimes (i (length spots))
      (let* ((spot (aref spots i))
             (x (- (plist-get spot :x) ox)) (y (- (plist-get spot :y) oy)))
        (when (and (< -1 x width) (< -1 y height))
          (let* ((key (+ (/ x cell) (* (/ y cell) columns)))
                 (entry (gethash key cells)))
            (puthash key (cons (1+ (or (car entry) 0)) i) cells)))))
    cells))

(defun a2ui-chart-hover-map (scene cell limit)
  "Return an image `:map' for SCENE's canvas, one area per occupied cell.
SCENE is a hybrid scene from `a2ui-chart-scene'.  Its canvas is cut
into square cells CELL pixels wide, from the canvas origin, and the
cell size doubles until at most LIMIT cells (by default
`a2ui-chart-max-marks') hold a hotspot's centre.  Each such cell is
a `rect' area with the id `a2ui-chart', a hand pointer and, as
`help-echo', the tooltip of its topmost hotspot, followed by
\"(and N more here)\" when it holds N more.  Only those tooltips are
formatted, so lazy ones stay cheap.  Areas are in chart pixels from
the canvas origin, which are the canvas image's pixels as shown,
whatever scale `a2ui-chart-paint' painted it at: a canvas painted at
2 and shown at :scale 0.5 takes the same map as one at 1.  A Heatmap
scene's map is of blocks of cells instead; see
`a2ui-chart--heat-hover-map'."
  (if (plist-get scene :heatmap)
      (a2ui-chart--heat-hover-map scene cell (or limit a2ui-chart-max-marks))
    (a2ui-chart--hover-map scene cell limit)))

(defun a2ui-chart--hover-map (scene cell limit)
  "Return the hover map of SCENE, a Chart's, in CELL pixel cells, at most LIMIT.
See `a2ui-chart-hover-map'."
  (let* ((canvas (or (plist-get scene :canvas)
                     (a2ui-chart--signal "Only a hybrid scene (made with :canvas) has a hover map")))
         (ox (nth 0 canvas)) (oy (nth 1 canvas))
         (width (- (nth 2 canvas) ox)) (height (- (nth 3 canvas) oy))
         (spots (vconcat (plist-get scene :hotspots)))
         (limit (or limit a2ui-chart-max-marks))
         (cell (max 1 (round cell)))
         (cells nil) (areas nil))
    (when (> limit 0)
      (while (progn (setq cells (a2ui-chart--hover-cells spots ox oy width height cell))
                    (> (hash-table-count cells) limit))
        (setq cell (* 2 cell)))
      (let ((columns (ceiling width (float cell))))
        (maphash
         (lambda (key entry)
           (let* ((x (* cell (% key columns))) (y (* cell (/ key columns)))
                  (more (1- (car entry)))
                  (tooltip (a2ui-chart-hotspot-tooltip (aref spots (cdr entry)))))
             (push (cons key
                         (list (cons 'rect (cons (cons x y)
                                                 (cons (min (1- width) (+ x cell -1))
                                                       (min (1- height) (+ y cell -1)))))
                               'a2ui-chart
                               (list 'help-echo (if (> more 0)
                                                    (format "%s\n(and %d more here)" tooltip more)
                                                  tooltip)
                                     'pointer 'hand)))
                   areas)))
         cells)))
    (mapcar #'cdr (sort areas (lambda (a b) (< (car a) (car b)))))))

;;;; Frames

(defun a2ui-chart--band-axis (labels title)
  "Return the channel of a band axis of LABELS, a vector of strings, titled TITLE.
Its domain is the band indices, labelled from LABELS."
  (a2ui-chart--ch-make :domain (vconcat (number-sequence 0 (1- (length labels))))
                       :labels labels :title title :title-given t))

(cl-defun a2ui-chart-frame-scene (width height theme
                                        &key title font-size font-family
                                        x y legend captions canvas strip-min)
  "Lay out a frame around an empty plot, WIDTH by HEIGHT pixels, in THEME.
It is what `a2ui-chart-scene' draws around a chart's marks, made from
the same layout, axes and legends, for a picture whose marks are
drawn by other means, such as a Heatmap's cells.  X and Y are band
axes, plists with :labels, a vector of strings, one per band (Y's
from the top), and :title, a string or nil.  Labels that would
overlap are thinned to every n-th, and so are the ticks.  LEGEND,
when non-nil, is a colour ramp legend: a plist with :lo and :hi, the
strings at its ends, and :title.  CAPTIONS are lines of text at the
bottom.  TITLE, FONT-SIZE, FONT-FAMILY, CANVAS and STRIP-MIN are as
for `a2ui-chart-scene'.

Return a scene as `a2ui-chart-scene' does, with no hotspots: :width,
:height, :font-size, :font-family, :fg, :focus-colour, :nodes,
:captions and :plot (X0 Y0 X1 Y1), whose bands are equal divisions;
with CANVAS also :bg, :canvas, :frame-nodes and :mark-nodes, which
then hold the axis lines and ticks."
  (let* ((fs (or font-size 11))
         (cx (a2ui-chart--cx-make
              :width width :height height :fs fs :family font-family :theme theme
              :title title :layers nil :invalid (make-hash-table :test 'eq)
              :max-marks 0 :canvas canvas :strip-min strip-min
              :kinds (list (cons 'x (cons 'band (a2ui-chart--band-axis (plist-get x :labels)
                                                                       (plist-get x :title))))
                           (cons 'y (cons 'band (a2ui-chart--band-axis (plist-get y :labels)
                                                                       (plist-get y :title))))
                           (cons 'color (cons 'linear nil))
                           (cons 'size (cons 'linear nil)))
              :captions captions
              :legends (and legend (list (list :kind 'ramp :title (plist-get legend :title)
                                               :lo (plist-get legend :lo)
                                               :hi (plist-get legend :hi)))))))
    (a2ui-chart--layout cx)
    (let* ((axes (a2ui-chart--draw-axes cx))
           (axis-lines (seq-filter (lambda (n) (eq (dom-tag n) 'line)) (cdr axes)))
           (axis-labels (seq-remove (lambda (n) (eq (dom-tag n) 'line)) (cdr axes)))
           (extras (a2ui-chart--frame-extras cx)))
      (append
       (list :width width :height height :font-size fs :font-family font-family
             :fg (plist-get theme :fg) :focus-colour (plist-get theme :focus)
             :nodes (append (car axes) (cdr axes) extras)
             :hotspots nil
             :captions captions
             :plot (list (a2ui-chart--cx-px0 cx) (a2ui-chart--cx-py0 cx)
                         (a2ui-chart--cx-px1 cx) (a2ui-chart--cx-py1 cx)))
       (and canvas
            (list :bg (plist-get theme :bg)
                  :frame-nodes (append axis-labels extras)
                  :mark-nodes (append (car axes) axis-lines)
                  :canvas (a2ui-chart--canvas-rect cx)))))))

;;;; Heatmaps

;; A Heatmap is a matrix of numbers drawn as coloured cells, row 0 at
;; the top, in a frame from `a2ui-chart-frame-scene'.  On a canvas each
;; cell is scaled to pixels, nearest neighbour; as SVG the matrix is
;; block-averaged down to `a2ui-chart-max-marks' cells; as text it is a
;; grid of shade characters.  The colours are the theme's ramp, looked
;; up in a 256-entry table.

(cl-defstruct (a2ui-chart--heat (:constructor a2ui-chart--heat-make) (:copier nil))
  "A Heatmap's matrix: ROWS by COLUMNS CELLS, row by row, numbers or nil.
A block-averaged one has in each cell the mean of KY rows by KX columns
of the matrix it came from, FROM-ROWS by FROM-COLUMNS."
  rows columns cells (ky 1) (kx 1) from-rows from-columns)

(defconst a2ui-chart--heat-shades " ░▒▓█"
  "The characters of a Heatmap drawn as text, from the least value up.")

(defconst a2ui-chart--heat-gap ?·
  "The character of a null cell in a Heatmap drawn as text.")

(defconst a2ui-chart--heat-text-size '(20 . 60)
  "The most rows and columns of a Heatmap drawn as text.")

(defun a2ui-chart--heat-width (values)
  "Return the length of the longest row of VALUES, a vector of vectors."
  (let ((most 0))
    (cl-loop for row across values do (setq most (max most (length row))))
    most))

(defun a2ui-chart-heatmap-validate (values)
  "Return the problems of VALUES, a Heatmap's matrix, as a list of messages.
VALUES must be an array of rows, each an array of numbers or nulls,
with at most `a2ui-heatmap-max-cells' cells, counting short rows as
padded with nulls to the longest.  Only the first problem is given."
  (cond
   ((not (vectorp values))
    (list (format "Heatmap values must be an array of rows, each an array of numbers or null; they are %s"
                  (a2ui-chart--describe values))))
   ((cl-position-if-not #'vectorp values)
    (let ((r (cl-position-if-not #'vectorp values)))
      (list (format "Heatmap rows must be arrays of numbers or null; row %d is %s"
                    r (a2ui-chart--describe (aref values r))))))
   ((> (* (length values) (a2ui-chart--heat-width values)) a2ui-heatmap-max-cells)
    (list (format "Heatmap has %d cells; at most %d; downsample on your side"
                  (* (length values) (a2ui-chart--heat-width values)) a2ui-heatmap-max-cells)))
   (t
    (cl-loop for row across values for r from 0
             for c = (cl-position-if-not (lambda (v) (or (null v) (a2ui-chart--number-p v))) row)
             when c
             return (list (format "Heatmap values must be numbers or null; row %d, column %d is %s"
                                  r c (a2ui-chart--describe (aref row c))))))))

(defun a2ui-chart--heat-grid (values)
  "Return VALUES, a valid Heatmap matrix, as an `a2ui-chart--heat'."
  (let* ((rows (length values))
         (columns (a2ui-chart--heat-width values))
         (cells (make-vector (* rows columns) nil)))
    (cl-loop for row across values for base from 0 by columns
             do (cl-loop for v across row for c from 0
                         do (aset cells (+ base c) v)))
    (a2ui-chart--heat-make :rows rows :columns columns :cells cells
                           :from-rows rows :from-columns columns)))

(defun a2ui-chart--heat-range (heat lo hi)
  "Return (LO . HI), the ends of HEAT's colour ramp.
LO and HI win when they are numbers; otherwise they are the least and
greatest value, or 0 and 1 when there is none."
  (let ((least nil) (most nil))
    (unless (and (numberp lo) (numberp hi))
      (cl-loop for v across (a2ui-chart--heat-cells heat)
               when v do (setq least (if least (min least v) v)
                               most (if most (max most v) v))))
    (cons (cond ((numberp lo) lo) (least) (t 0))
          (cond ((numberp hi) hi) (most) (t 1)))))

(defun a2ui-chart--heat-block (rows columns most)
  "Return the least K that averages ROWS by COLUMNS to at most MOST cells.
The cells are averaged in blocks of K by K."
  (let ((k 1))
    (while (> (* (ceiling rows (float k)) (ceiling columns (float k))) (max 1 most))
      (cl-incf k))
    k))

(defun a2ui-chart--heat-average (heat ky kx)
  "Return HEAT averaged over blocks of KY rows by KX columns.
Each cell of the result is the mean of the numbers in its block, or
nil when the block has none."
  (if (and (= ky 1) (= kx 1))
      heat
    (let* ((rows (a2ui-chart--heat-rows heat)) (columns (a2ui-chart--heat-columns heat))
           (cells (a2ui-chart--heat-cells heat))
           (nr (ceiling rows (float ky))) (nc (ceiling columns (float kx)))
           (sums (make-vector (* nr nc) 0)) (counts (make-vector (* nr nc) 0)))
      (dotimes (r rows)
        (let ((base (* (/ r ky) nc)) (row (* r columns)))
          (dotimes (c columns)
            (let ((v (aref cells (+ row c))))
              (when v
                (let ((i (+ base (/ c kx))))
                  (aset sums i (+ (aref sums i) v))
                  (aset counts i (1+ (aref counts i)))))))))
      (dotimes (i (length sums))
        (aset sums i (and (> (aref counts i) 0)
                          (a2ui-chart--clean (/ (float (aref sums i)) (aref counts i))))))
      (a2ui-chart--heat-make :rows nr :columns nc :cells sums
                             :ky (* ky (a2ui-chart--heat-ky heat)) :kx (* kx (a2ui-chart--heat-kx heat))
                             :from-rows (a2ui-chart--heat-from-rows heat)
                             :from-columns (a2ui-chart--heat-from-columns heat)))))

(defun a2ui-chart--heat-averaged-p (heat)
  "Return non-nil when HEAT is block-averaged."
  (or (> (a2ui-chart--heat-ky heat) 1) (> (a2ui-chart--heat-kx heat) 1)))

(defun a2ui-chart--heat-caption (heat)
  "Return the caption saying HEAT was averaged, or nil."
  (and (a2ui-chart--heat-averaged-p heat)
       (format "averaged from %d×%d to %d×%d cells"
               (a2ui-chart--heat-from-rows heat) (a2ui-chart--heat-from-columns heat)
               (a2ui-chart--heat-rows heat) (a2ui-chart--heat-columns heat))))

(defun a2ui-chart--heat-fraction (v lo hi)
  "Return where V lies from LO to HI, from 0 to 1; 0.5 when LO is not below HI."
  (if (> hi lo) (max 0.0 (min 1.0 (/ (- v lo) (float (- hi lo))))) 0.5))

(defvar a2ui-chart--heat-luts (make-hash-table :test 'eq :weakness 'key)
  "Theme -> its Heatmap lookup table.")

(defun a2ui-chart-heatmap-lut (theme)
  "Return THEME's colour ramp as a 256-entry lookup table, (HEXES . PIXELS).
HEXES is a vector of #rrggbb strings and PIXELS one of opaque
#xFFRRGGBB values; entry I is the ramp's colour at I/255."
  (or (gethash theme a2ui-chart--heat-luts)
      (puthash theme
               (let ((hexes (make-vector 256 nil)) (pixels (make-vector 256 0)))
                 (dotimes (i 256)
                   (let ((hex (a2ui-chart--ramp-colour theme (/ i 255.0))))
                     (aset hexes i hex)
                     (aset pixels i (a2ui-raster-colour hex))))
                 (cons hexes pixels))
               a2ui-chart--heat-luts)))

(defun a2ui-chart--heat-entry (v lo hi)
  "Return the lookup table entry of value V on a ramp from LO to HI."
  (round (* 255 (a2ui-chart--heat-fraction v lo hi))))

(defun a2ui-chart--heat-labels (given k n)
  "Return N labels of bands K source bands wide, from GIVEN or indices.
Band I is labelled with source band I × K's label in GIVEN, a vector
of strings or nil, or else its index."
  (let ((labels (make-vector n nil)))
    (dotimes (i n)
      (let ((j (* i k)))
        (aset labels i (if (and given (< j (length given))) (aref given j) (number-to-string j)))))
    labels))

(cl-defun a2ui-chart-heatmap-scene (values width height theme
                                           &key title font-size font-family columns rows
                                           min max canvas strip-min max-cells)
  "Lay out VALUES, a Heatmap's matrix, in WIDTH by HEIGHT pixels in THEME.
VALUES is an array of rows, each an array of numbers or nulls, row 0
at the top; short rows are padded with nulls.  COLUMNS and ROWS,
vectors of strings or nil, label the axes, by default with indices
from 0.  MIN and MAX, numbers or nil, are the ends of the colour ramp,
by default the least and greatest value.  TITLE, FONT-SIZE,
FONT-FAMILY, CANVAS and STRIP-MIN are as for `a2ui-chart-scene'.
Signal `a2ui-chart-error' when VALUES is not such a matrix, or has
more than `a2ui-heatmap-max-cells' cells.

Without CANVAS the matrix is block-averaged, in square blocks, down to
at most MAX-CELLS (by default `a2ui-chart-max-marks') cells, with a
caption saying so, and the scene's :nodes hold a rect per cell and
its :hotspots one per cell, row by row.  With CANVAS it is drawn whole
by `a2ui-chart-paint', and has no hotspots.  Either way the cells are
indexed row by row, as for `a2ui-chart-heatmap-hit',
`a2ui-chart-heatmap-cell' and `a2ui-chart-heatmap-cell-text', and
`a2ui-chart-paint-focus' and `a2ui-chart-hover-map' know them.  The
scene is otherwise one from `a2ui-chart-frame-scene', with a gradient
legend from the low end to the high one, and has a :heatmap."
  (let ((problems (a2ui-chart-heatmap-validate values)))
    (when problems (a2ui-chart--signal (car problems))))
  (let* ((source (a2ui-chart--heat-grid values))
         (range (a2ui-chart--heat-range source min max))
         (k (if canvas 1
              (a2ui-chart--heat-block (a2ui-chart--heat-rows source) (a2ui-chart--heat-columns source)
                                      (or max-cells a2ui-chart-max-marks))))
         (heat (a2ui-chart--heat-average source k k))
         (nr (a2ui-chart--heat-rows heat)) (nc (a2ui-chart--heat-columns heat))
         (caption (a2ui-chart--heat-caption heat))
         (lut (a2ui-chart-heatmap-lut theme))
         (scene (a2ui-chart-frame-scene
                 width height theme :title title :font-size font-size :font-family font-family
                 :x (list :labels (a2ui-chart--heat-labels columns k nc))
                 :y (list :labels (a2ui-chart--heat-labels rows k nr))
                 :legend (list :lo (a2ui-chart--number (car range)) :hi (a2ui-chart--number (cdr range)))
                 :captions (and caption (list caption))
                 :canvas canvas :strip-min strip-min))
         (plot (plist-get scene :plot))
         (x0 (nth 0 plot)) (y0 (nth 1 plot))
         (cw (/ (- (nth 2 plot) x0) (float (max 1 nc))))
         (ch (/ (- (nth 3 plot) y0) (float (max 1 nr))))
         (geometry (list :heat heat :x0 x0 :y0 y0 :cw cw :ch ch
                         :lo (car range) :hi (cdr range) :lut lut
                         :null (plist-get theme :grid) :columns columns :rows rows)))
    (setq scene (append (list :heatmap geometry) scene))
    (unless canvas
      (let ((rects nil) (spots nil)
            (cells (a2ui-chart--heat-cells heat)))
        (dotimes (r nr)
          (dotimes (c nc)
            (let* ((i (+ c (* r nc)))
                   (v (aref cells i))
                   (x (+ x0 (* c cw))) (y (+ y0 (* r ch)))
                   (text (a2ui-chart-heatmap-cell-text scene i)))
              (push (a2ui-chart--node 'rect (list 'x x 'y y 'width cw 'height ch
                                                  'fill (if v (aref (car lut) (a2ui-chart--heat-entry
                                                                               v (car range) (cdr range)))
                                                          (plist-get theme :grid))))
                    rects)
              (push (list :shape (a2ui-chart--rect-shape x y (+ x cw) (+ y ch))
                          :tooltip text :echo text :cell i
                          :x (round (+ x (/ cw 2))) :y (round (+ y (/ ch 2))))
                    spots))))
        (setq scene (plist-put scene :nodes
                               (cons (apply #'a2ui-chart--node 'g '(shape-rendering "crispEdges")
                                            (nreverse rects))
                                     (plist-get scene :nodes))))
        (setq scene (plist-put scene :hotspots (nreverse spots)))))
    scene))

(defun a2ui-chart-heatmap-size (scene)
  "Return (ROWS . COLUMNS), the cells Heatmap SCENE shows."
  (let ((heat (plist-get (plist-get scene :heatmap) :heat)))
    (cons (a2ui-chart--heat-rows heat) (a2ui-chart--heat-columns heat))))

(defun a2ui-chart--heat-span (heat index)
  "Return (R0 R1 C0 C1), the source rows and columns of HEAT's cell INDEX.
R1 and C1 are inclusive."
  (let* ((nc (a2ui-chart--heat-columns heat))
         (ky (a2ui-chart--heat-ky heat)) (kx (a2ui-chart--heat-kx heat))
         (r0 (* ky (/ index nc))) (c0 (* kx (% index nc))))
    (list r0 (min (1- (a2ui-chart--heat-from-rows heat)) (+ r0 ky -1))
          c0 (min (1- (a2ui-chart--heat-from-columns heat)) (+ c0 kx -1)))))

(defun a2ui-chart--heat-label (labels i)
  "Return the label of band I from LABELS, a vector of strings or nil, or nil."
  (and labels (< i (length labels)) (aref labels i)))

(defun a2ui-chart--heat-name (labels start end what)
  "Name source bands START to END of WHAT, \"row\" or \"column\", from LABELS."
  (let ((a (a2ui-chart--heat-label labels start))
        (b (a2ui-chart--heat-label labels end)))
    (cond ((and (= start end) a) a)
          ((= start end) (format "%s %d" what start))
          ((and a b) (format "%s–%s" a b))
          (t (format "%ss %d–%d" what start end)))))

(defun a2ui-chart--heat-describe (geometry span value mean)
  "Describe the cell of GEOMETRY over SPAN, (R0 R1 C0 C1), holding VALUE.
MEAN non-nil says VALUE is the mean of the span."
  (format "%s, %s: %s%s"
          (a2ui-chart--heat-name (plist-get geometry :rows) (nth 0 span) (nth 1 span) "row")
          (a2ui-chart--heat-name (plist-get geometry :columns) (nth 2 span) (nth 3 span) "column")
          (if value (a2ui-chart--number value) "no value")
          (if (and mean value) " (mean)" "")))

(defun a2ui-chart-heatmap-cell-text (scene index)
  "Return the text of Heatmap SCENE's cell INDEX: \"ROW, COLUMN: VALUE\".
Rows and columns are named by their labels, or as \"row 3\"; an
averaged cell names its block, as \"rows 4–7\", and its mean."
  (let* ((geometry (plist-get scene :heatmap))
         (heat (plist-get geometry :heat)))
    (a2ui-chart--heat-describe geometry (a2ui-chart--heat-span heat index)
                               (aref (a2ui-chart--heat-cells heat) index)
                               (a2ui-chart--heat-averaged-p heat))))

(defun a2ui-chart-heatmap-cell (scene index)
  "Return Heatmap SCENE's cell INDEX as a JSON object, for context.cell.
It has \"row\", \"column\" and \"value\" (null for a gap), and
\"rowLabel\" and \"columnLabel\" when the heatmap labels them.  An
averaged cell gives its block's first row and column, and its mean."
  (let* ((geometry (plist-get scene :heatmap))
         (heat (plist-get geometry :heat))
         (span (a2ui-chart--heat-span heat index))
         (row-label (a2ui-chart--heat-label (plist-get geometry :rows) (nth 0 span)))
         (column-label (a2ui-chart--heat-label (plist-get geometry :columns) (nth 2 span))))
    (apply #'a2ui-obj "row" (nth 0 span) "column" (nth 2 span)
           "value" (aref (a2ui-chart--heat-cells heat) index)
           (append (and row-label (list "rowLabel" row-label))
                   (and column-label (list "columnLabel" column-label))))))

(defun a2ui-chart-heatmap-hit (scene x y)
  "Return the index of Heatmap SCENE's cell at X, Y, chart pixels, or nil."
  (let* ((geometry (plist-get scene :heatmap))
         (heat (plist-get geometry :heat))
         (c (floor (- x (plist-get geometry :x0)) (plist-get geometry :cw)))
         (r (floor (- y (plist-get geometry :y0)) (plist-get geometry :ch))))
    (and (< -1 c (a2ui-chart--heat-columns heat)) (< -1 r (a2ui-chart--heat-rows heat))
         (+ c (* r (a2ui-chart--heat-columns heat))))))

(defun a2ui-chart--heat-spot (scene index)
  "Return a hotspot for Heatmap SCENE's cell INDEX, with its :shape, or nil."
  (let* ((geometry (plist-get scene :heatmap))
         (heat (plist-get geometry :heat))
         (nc (a2ui-chart--heat-columns heat)))
    (when (< -1 index (* nc (a2ui-chart--heat-rows heat)))
      (let ((x (+ (plist-get geometry :x0) (* (% index nc) (plist-get geometry :cw))))
            (y (+ (plist-get geometry :y0) (* (/ index nc) (plist-get geometry :ch)))))
        (list :shape (a2ui-chart--rect-shape x y (+ x (plist-get geometry :cw))
                                             (+ y (plist-get geometry :ch))))))))

(defun a2ui-chart-heatmap-paint (scene raster &optional scale)
  "Paint Heatmap SCENE, made with :canvas, into RASTER, and return RASTER.
RASTER and SCALE are as for `a2ui-chart-paint', which calls this for a
Heatmap.  Each canvas pixel whose centre is in the plot takes the
colour of the cell under that centre (nearest neighbour), so the work
is one lookup per pixel however many cells there are.  The axis lines
and ticks are painted over the cells."
  (let* ((p (a2ui-chart--painter scene raster scale))
         (s (a2ui-chart--painter-scale p))
         (ox (a2ui-chart--painter-ox p)) (oy (a2ui-chart--painter-oy p))
         (geometry (plist-get scene :heatmap))
         (heat (plist-get geometry :heat))
         (nr (a2ui-chart--heat-rows heat)) (nc (a2ui-chart--heat-columns heat))
         (cells (a2ui-chart--heat-cells heat))
         (lut (cdr (plist-get geometry :lut)))
         (gap (a2ui-raster-colour (plist-get geometry :null)))
         (lo (plist-get geometry :lo)) (hi (plist-get geometry :hi))
         (x0 (plist-get geometry :x0)) (y0 (plist-get geometry :y0))
         (cw (plist-get geometry :cw)) (ch (plist-get geometry :ch))
         (w (a2ui-raster-width raster)) (h (a2ui-raster-height raster))
         (pixels (a2ui-raster-pixels raster))
         (px0 (max 0 (a2ui-chart--first-pixel (* (- x0 ox) s))))
         (px1 (min w (a2ui-chart--first-pixel (* (- (+ x0 (* nc cw)) ox) s))))
         (py0 (max 0 (a2ui-chart--first-pixel (* (- y0 oy) s))))
         (py1 (min h (a2ui-chart--first-pixel (* (- (+ y0 (* nr ch)) oy) s))))
         (colours (make-vector (length cells) gap))
         (across (make-vector (max 0 (- px1 px0)) 0)))
    (a2ui-raster-clear raster (a2ui-raster-colour (a2ui-chart--painter-bg p)))
    (dotimes (i (length cells))
      (let ((v (aref cells i)))
        (when v (aset colours i (aref lut (a2ui-chart--heat-entry v lo hi))))))
    (dotimes (i (length across))
      (aset across i (min (1- nc) (max 0 (floor (- (+ ox (/ (+ px0 i 0.5) s)) x0) cw)))))
    (cl-loop for py from py0 below py1
             do (let ((base (* nc (min (1- nr) (max 0 (floor (- (+ oy (/ (+ py 0.5) s)) y0) ch)))))
                      (out (+ px0 (* py w))))
                  (dotimes (i (length across))
                    (aset pixels (+ out i) (aref colours (+ base (aref across i)))))))
    (dolist (node (plist-get scene :mark-nodes))
      (a2ui-chart--paint-node p node))
    raster))

(defun a2ui-chart--heat-hover-map (scene cell limit)
  "Return the hover map of Heatmap SCENE, made with :canvas.
The cells are grouped in blocks at least CELL pixels wide and high,
doubled until at most LIMIT blocks remain.  A block of one cell shows
its text, and a bigger one its rows, columns and mean.  Areas are as
for `a2ui-chart-hover-map'."
  (let* ((canvas (plist-get scene :canvas))
         (ox (nth 0 canvas)) (oy (nth 1 canvas))
         (geometry (plist-get scene :heatmap))
         (heat (plist-get geometry :heat))
         (cells (a2ui-chart--heat-cells heat))
         (nr (a2ui-chart--heat-rows heat)) (nc (a2ui-chart--heat-columns heat))
         (x0 (plist-get geometry :x0)) (y0 (plist-get geometry :y0))
         (cw (plist-get geometry :cw)) (ch (plist-get geometry :ch))
         (cell (max 1 cell)) (kx 1) (ky 1))
    (when (> limit 0)
      (while (and (< (* kx cw) cell) (< kx nc)) (setq kx (* 2 kx)))
      (while (and (< (* ky ch) cell) (< ky nr)) (setq ky (* 2 ky)))
      (while (> (* (ceiling nr (float ky)) (ceiling nc (float kx))) limit)
        (if (<= (* kx cw) (* ky ch)) (setq kx (* 2 kx)) (setq ky (* 2 ky))))
      (cl-loop
       for r0 from 0 below nr by ky
       nconc
       (cl-loop
        for c0 from 0 below nc by kx
        collect
        (let* ((r1 (min nr (+ r0 ky))) (c1 (min nc (+ c0 kx)))
               (ax0 (round (- (+ x0 (* c0 cw)) ox))) (ax1 (round (- (+ x0 (* c1 cw)) ox)))
               (ay0 (round (- (+ y0 (* r0 ch)) oy))) (ay1 (round (- (+ y0 (* r1 ch)) oy)))
               (text (if (and (= r1 (1+ r0)) (= c1 (1+ c0)))
                         (a2ui-chart-heatmap-cell-text scene (+ c0 (* r0 nc)))
                       (let ((sum 0) (n 0))
                         (cl-loop for r from r0 below r1
                                  do (cl-loop for c from c0 below c1
                                              for v = (aref cells (+ c (* r nc)))
                                              when v do (setq sum (+ sum v) n (1+ n))))
                         (a2ui-chart--heat-describe
                          geometry
                          (list (car (a2ui-chart--heat-span heat (* r0 nc)))
                                (nth 1 (a2ui-chart--heat-span heat (* (1- r1) nc)))
                                (nth 2 (a2ui-chart--heat-span heat c0))
                                (nth 3 (a2ui-chart--heat-span heat (1- c1))))
                          (and (> n 0) (a2ui-chart--clean (/ (float sum) n)))
                          t)))))
          (list (cons 'rect (cons (cons ax0 ay0) (cons (max ax0 (1- ax1)) (max ay0 (1- ay1)))))
                'a2ui-chart
                (list 'help-echo text 'pointer 'hand))))))))

(cl-defun a2ui-chart-heatmap-text (values &key min max)
  "Return VALUES, a Heatmap's matrix, drawn as shade characters.
VALUES, MIN and MAX are as for `a2ui-chart-heatmap-scene'.  The matrix
is block-averaged to at most 20 rows by 60 columns, and each cell is
one of \" ░▒▓█\" from the low end of the ramp to the high one, or
\"·\" for a gap.  Return a plist: :lines, the rows as strings; :lo and
:hi, the ends of the ramp as text; :caption, saying it was averaged,
or nil.  Signal `a2ui-chart-error' as `a2ui-chart-heatmap-scene' does."
  (let ((problems (a2ui-chart-heatmap-validate values)))
    (when problems (a2ui-chart--signal (car problems))))
  (let* ((source (a2ui-chart--heat-grid values))
         (range (a2ui-chart--heat-range source min max))
         (heat (a2ui-chart--heat-average
                source
                (max 1 (ceiling (a2ui-chart--heat-rows source) (float (car a2ui-chart--heat-text-size))))
                (max 1 (ceiling (a2ui-chart--heat-columns source)
                                (float (cdr a2ui-chart--heat-text-size))))))
         (nc (a2ui-chart--heat-columns heat))
         (cells (a2ui-chart--heat-cells heat))
         (top (1- (length a2ui-chart--heat-shades))))
    (list :lines (cl-loop for r below (a2ui-chart--heat-rows heat)
                          collect (apply #'string
                                         (cl-loop for c below nc
                                                  for v = (aref cells (+ c (* r nc)))
                                                  collect (if v
                                                              (aref a2ui-chart--heat-shades
                                                                    (min top (floor (* (1+ top)
                                                                                       (a2ui-chart--heat-fraction
                                                                                        v (car range) (cdr range))))))
                                                            a2ui-chart--heat-gap))))
          :lo (a2ui-chart--number (car range))
          :hi (a2ui-chart--number (cdr range))
          :caption (a2ui-chart--heat-caption heat))))

(cl-defun a2ui-chart-render (spec rows width height &optional theme
                                  &key title font-size font-family focus)
  "Draw chart SPEC over ROWS in WIDTH by HEIGHT pixels.
THEME is a plist from `a2ui-chart-theme', by default the current one.
TITLE, FONT-SIZE and FONT-FAMILY are as for `a2ui-chart-scene', and
FOCUS is the index of a focused hotspot.  Return a plist: :svg, the
svg.el dom; :hotspots; :map, the image map; :captions; :scene.  Signal
`a2ui-chart-error' when the chart cannot be drawn."
  (let* ((scene (a2ui-chart-scene spec rows width height (or theme (a2ui-chart-theme))
                                  :title title :font-size font-size :font-family font-family))
         (hotspots (plist-get scene :hotspots)))
    (list :svg (a2ui-chart-svg scene focus)
          :hotspots hotspots
          :map (a2ui-chart-image-map hotspots)
          :captions (plist-get scene :captions)
          :scene scene)))

(provide 'a2ui-chart)
;;; a2ui-chart.el ends here
