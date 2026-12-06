;;; a2ui-canvas-test.el --- Tests for the canvas module and its loader -*- lexical-binding: t; -*-

;;; Commentary:

;; The canvas module's tests skip unless it is compiled and loads: run
;; `make canvas-module' (or M-x a2ui-canvas-module-compile) first.
;; They paint into module buffers, so they run on any Emacs with the
;; module.  Fonts differ between machines, so the tests check sample
;; pixels and coarse metrics, never whole images.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'a2ui-canvas)

(defconst a2ui-canvas-test--font "Sans 14px"
  "The Pango font description the tests measure and paint with.")

(defconst a2ui-canvas-test--white #xFFFFFFFF)
(defconst a2ui-canvas-test--red #xFFFF0000)
(defconst a2ui-canvas-test--blue #xFF0000FF)
(defconst a2ui-canvas-test--black #xFF000000)

(defun a2ui-canvas-test--module-p ()
  "Return non-nil when the canvas module is compiled and loaded."
  (and (a2ui-canvas-module-load t) (a2ui-canvas-module-p)))

(defun a2ui-canvas-test--paint (w h scale ops &optional clip)
  "Paint OPS into a new W by H module buffer at SCALE, and return it.
The buffer starts white."
  (let ((target (a2ui-canvas-buffer w h)))
    (should (eq t (a2ui-canvas-paint target w h scale
                                     (vector `[rect 0 0 ,w ,h ,a2ui-canvas-test--white])
                                     nil)))
    (should (eq t (a2ui-canvas-paint target w h scale ops clip)))
    target))

(defun a2ui-canvas-test--dark-p (pixel)
  "Return non-nil when PIXEL's red channel is below half."
  (< (logand (ash pixel -16) 255) 128))

;;;; Without the module

(ert-deftest a2ui-canvas-module-not-loaded ()
  ;; A module that was never compiled is not an error, nor a message.
  (unless (featurep 'a2ui-canvas-module)
    (cl-letf (((symbol-function 'a2ui-canvas-module-file)
               (lambda () "/nonexistent/a2ui-canvas-module.so")))
      (should-not (a2ui-canvas-module-load t))
      (should-error (a2ui-canvas-module-load))
      (let ((a2ui-canvas--module-tried nil) (a2ui-canvas-module-auto-load t))
        (should-not (a2ui-canvas-module-p))
        (should a2ui-canvas--module-tried))))
  ;; Batch Emacs has no graphical frame, so no canvas renderer.
  (should-not (a2ui-canvas-available-p)))

(ert-deftest a2ui-canvas-module-file-name ()
  ;; The module's base name is no Lisp file's base name.
  (let ((file (a2ui-canvas-module-file)))
    (when file
      (should (equal (file-name-base file) "a2ui-canvas-module"))
      (should-not (locate-library "a2ui-canvas-module.el")))))

;;;; Painting

(ert-deftest a2ui-canvas-paint-shapes ()
  (skip-unless (a2ui-canvas-test--module-p))
  (let ((target (a2ui-canvas-test--paint
                 40 30 1
                 (vector `[rect 10 10 10 10 ,a2ui-canvas-test--red]
                         `[line 0 25.5 40 25.5 ,a2ui-canvas-test--blue 1]
                         `[path [M 30 0 L 40 0 L 40 10 Z] ,a2ui-canvas-test--black nil 0]
                         `[rrect 22 12 16 8 3 nil ,a2ui-canvas-test--blue 2]))))
    (should (= (a2ui-canvas-pixel target 15 15) a2ui-canvas-test--red))
    (should (= (a2ui-canvas-pixel target 10 10) a2ui-canvas-test--red))
    (should (= (a2ui-canvas-pixel target 9 9) a2ui-canvas-test--white))
    (should (= (a2ui-canvas-pixel target 20 20) a2ui-canvas-test--white))
    (should (= (a2ui-canvas-pixel target 5 25) a2ui-canvas-test--blue))
    (should (= (a2ui-canvas-pixel target 5 24) a2ui-canvas-test--white))
    ;; The triangle's corner at the top right, and nothing below its
    ;; diagonal.
    (should (= (a2ui-canvas-pixel target 38 1) a2ui-canvas-test--black))
    (should (= (a2ui-canvas-pixel target 31 8) a2ui-canvas-test--white))
    ;; The rounded rectangle is stroked, not filled.
    (should (= (a2ui-canvas-pixel target 30 12) a2ui-canvas-test--blue))
    (should (= (a2ui-canvas-pixel target 30 16) a2ui-canvas-test--white))))

(ert-deftest a2ui-canvas-paint-scale ()
  ;; Ops are in logical pixels; SCALE 2 doubles them.
  (skip-unless (a2ui-canvas-test--module-p))
  (let ((target (a2ui-canvas-test--paint
                 80 60 2 (vector `[rect 10 10 10 10 ,a2ui-canvas-test--red]))))
    (should (= (a2ui-canvas-pixel target 20 20) a2ui-canvas-test--red))
    (should (= (a2ui-canvas-pixel target 39 39) a2ui-canvas-test--red))
    (should (= (a2ui-canvas-pixel target 19 19) a2ui-canvas-test--white))
    (should (= (a2ui-canvas-pixel target 40 40) a2ui-canvas-test--white))))

(ert-deftest a2ui-canvas-paint-clip-and-translate ()
  (skip-unless (a2ui-canvas-test--module-p))
  (let ((target (a2ui-canvas-test--paint
                 40 30 1
                 (vector [clip 0 0 10 10]
                         `[rect 0 0 40 30 ,a2ui-canvas-test--blue]
                         [unclip]
                         [translate 20 10]
                         `[rect 0 0 5 5 ,a2ui-canvas-test--red]
                         [untranslate]
                         `[rect 0 20 5 5 ,a2ui-canvas-test--black]))))
    (should (= (a2ui-canvas-pixel target 5 5) a2ui-canvas-test--blue))
    (should (= (a2ui-canvas-pixel target 15 5) a2ui-canvas-test--white))
    (should (= (a2ui-canvas-pixel target 22 12) a2ui-canvas-test--red))
    (should (= (a2ui-canvas-pixel target 2 12) a2ui-canvas-test--white))
    (should (= (a2ui-canvas-pixel target 2 22) a2ui-canvas-test--black)))
  ;; The CLIP argument limits the whole paint.
  (let ((target (a2ui-canvas-test--paint
                 40 30 1 (vector `[rect 0 0 40 30 ,a2ui-canvas-test--red])
                 [20 0 20 30])))
    (should (= (a2ui-canvas-pixel target 25 5) a2ui-canvas-test--red))
    (should (= (a2ui-canvas-pixel target 15 5) a2ui-canvas-test--white))))

(ert-deftest a2ui-canvas-paint-text ()
  ;; Text leaves dark pixels inside its measured box, and none outside.
  (skip-unless (a2ui-canvas-test--module-p))
  (let* ((size (a2ui-canvas-measure "Hello" a2ui-canvas-test--font 0))
         (tw (aref size 0)) (th (aref size 1))
         (target (a2ui-canvas-test--paint
                  100 40 1
                  (vector `[text 4 4 0 ,a2ui-canvas-test--font
                                 ,a2ui-canvas-test--black "Hello"]))))
    (should (cl-loop for y from 4 below (min 40 (+ 4 th))
                     thereis (cl-loop for x from 4 below (min 100 (+ 4 tw))
                                      thereis (a2ui-canvas-test--dark-p
                                               (a2ui-canvas-pixel target x y)))))
    (should (= (a2ui-canvas-pixel target 1 1) a2ui-canvas-test--white))
    (should (= (a2ui-canvas-pixel target 99 39) a2ui-canvas-test--white))))

(defconst a2ui-canvas-test--png
  (base64-decode-string "iVBORw0KGgoAAAANSUhEUgAAAAQAAAADCAIAAAA7ljmRAAAABmJLR0QA/wD/AP+gvaeTAAAAGklEQVQImWP8z8DAwMDAyPCfgYGBiQEJoHAARHgCBRUhR+8AAAAASUVORK5CYII=")
  "A 4 by 3 PNG: the left half red, the right half blue.")

(defconst a2ui-canvas-test--gif
  (base64-decode-string "R0lGODdhBAADAJEAAAAAAAAA//8AAP///yH5BAQAAAAALAAAAAAEAAMAAAIFlBKGGgUAOw==")
  "The same image as a GIF.")

(ert-deftest a2ui-canvas-image-decode ()
  ;; The module decodes PNG, paints it scaled into an image op's box,
  ;; and gives nil for bytes it cannot decode.
  (skip-unless (a2ui-canvas-test--module-p))
  (should (memq 'png (a2ui-canvas-image-formats)))
  (let ((handle (a2ui-canvas-image a2ui-canvas-test--png)))
    (should handle)
    (should (equal (a2ui-canvas-image-size handle) '(4 . 3)))
    (let ((target (a2ui-canvas-test--paint 40 30 1 (vector `[image 0 0 40 30 ,handle 0]))))
      (should (= (a2ui-canvas-pixel target 5 15) a2ui-canvas-test--red))
      (should (= (a2ui-canvas-pixel target 35 15) a2ui-canvas-test--blue)))
    ;; A radius rounds the corners off.
    (let ((target (a2ui-canvas-test--paint 40 30 1 (vector `[image 0 0 40 30 ,handle 10]))))
      (should (= (a2ui-canvas-pixel target 0 0) a2ui-canvas-test--white))
      (should (= (a2ui-canvas-pixel target 30 15) a2ui-canvas-test--blue))))
  (should-not (a2ui-canvas-image "not an image"))
  (should-not (a2ui-canvas-image ""))
  (should-error (a2ui-canvas-image-size "not a handle"))
  (should-error (a2ui-canvas-paint (a2ui-canvas-buffer 4 4) 4 4 1 [[image 0 0 4 4 nil 0]]))
  ;; GIF, JPEG and WebP decode when the module has gdk-pixbuf.
  (when (memq 'gif (a2ui-canvas-image-formats))
    (let ((handle (a2ui-canvas-image a2ui-canvas-test--gif)))
      (should (equal (a2ui-canvas-image-size handle) '(4 . 3)))
      (let ((target (a2ui-canvas-test--paint 4 3 1 (vector `[image 0 0 4 3 ,handle nil]))))
        (should (= (a2ui-canvas-pixel target 0 1) a2ui-canvas-test--red))
        (should (= (a2ui-canvas-pixel target 3 1) a2ui-canvas-test--blue))))))

(defun a2ui-canvas-test--find (target x0 y0 x1 y1 pred)
  "Return non-nil when a pixel of TARGET in X0..X1, Y0..Y1 meets PRED.
The ends are left out."
  (cl-loop for y from y0 below y1
           thereis (cl-loop for x from x0 below x1
                            thereis (funcall pred (a2ui-canvas-pixel target x y)))))

(defun a2ui-canvas-test--reddish-p (pixel)
  "Return non-nil when PIXEL is mostly red."
  (and (> (logand (ash pixel -16) 255) 160)
       (< (logand (ash pixel -8) 255) 90)
       (< (logand pixel 255) 90)))

(defun a2ui-canvas-test--bluish-p (pixel)
  "Return non-nil when PIXEL is mostly blue."
  (and (< (logand (ash pixel -16) 255) 90)
       (< (logand (ash pixel -8) 255) 90)
       (> (logand pixel 255) 160)))

(ert-deftest a2ui-canvas-paint-rich ()
  ;; A rich op paints each span in its own colour and background.
  (skip-unless (a2ui-canvas-test--module-p))
  (let* ((font "Sans Bold 28px")
         (text "MMMMMMMMMM")
         (half (aref (a2ui-canvas-measure "MMMMM" font 0) 0))
         (size (a2ui-canvas-measure text font 0))
         (w (+ 8 (aref size 0))) (h (+ 8 (aref size 1)))
         (target (a2ui-canvas-test--paint
                  w h 1
                  (vector `[rich 4 4 0 ,font ,a2ui-canvas-test--black ,text
                                 [[0 5 (:colour ,a2ui-canvas-test--red :link "x")]
                                  [5 10 (:background ,a2ui-canvas-test--blue
                                         :underline t :weight bold :slant italic)]]]))))
    ;; Red glyphs on the left half, none on the right.
    (should (a2ui-canvas-test--find target 4 4 (+ 4 half) (- h 4) #'a2ui-canvas-test--reddish-p))
    (should-not (a2ui-canvas-test--find target (+ 6 half) 4 (- w 4) (- h 4)
                                        #'a2ui-canvas-test--reddish-p))
    ;; A blue background behind the right half, none behind the left.
    (should (a2ui-canvas-test--find target (+ 6 half) 4 (- w 4) (- h 4)
                                    #'a2ui-canvas-test--bluish-p))
    (should-not (a2ui-canvas-test--find target 4 4 (- (+ 4 half) 2) (- h 4)
                                        #'a2ui-canvas-test--bluish-p))
    ;; Malformed spans are errors, not crashes.
    (should-error (a2ui-canvas-paint target w h 1 (vector `[rich 0 0 0 ,font 0 "ab" [[0]]])))
    (should-error (a2ui-canvas-paint target w h 1 (vector `[rich 0 0 0 ,font 0 "ab"])))
    ;; Indices past the text are clamped, and an empty span is ignored.
    (should (eq t (a2ui-canvas-paint target w h 1
                                     (vector `[rich 0 0 0 ,font 0 "ab" [[1 99 (:colour 0)]
                                                                        [1 1 (:scale 2)]]]))))))

(ert-deftest a2ui-canvas-measure-rich ()
  (skip-unless (a2ui-canvas-test--module-p))
  (let* ((font a2ui-canvas-test--font)
         (text "Hello world")
         (plain (a2ui-canvas-measure text font 0))
         (big (a2ui-canvas-measure-rich text [[0 5 (:scale 2.0)]] font 0))
         (styled (a2ui-canvas-measure-rich text [[0 11 (:colour 0 :underline t)]] font 0)))
    ;; Spans that change no size measure as plain text, and no spans too.
    (should (equal styled plain))
    (should (equal (a2ui-canvas-measure-rich text [] font 0) plain))
    ;; A larger span makes the text wider and taller.
    (should (> (aref big 0) (aref plain 0)))
    (should (> (aref big 1) (aref plain 1)))
    ;; Wrapping works as for plain text.
    (should (> (aref (a2ui-canvas-measure-rich text [[0 5 (:scale 2.0)]] font 40) 3) 1))))

(ert-deftest a2ui-canvas-index-at-spans ()
  ;; SPANS styles the text that a pixel is mapped into.
  (skip-unless (a2ui-canvas-test--module-p))
  (let* ((font a2ui-canvas-test--font)
         (text "abcdefghij")
         (x (aref (a2ui-canvas-measure "abc" font 0) 0))
         (plain (a2ui-canvas-index-at text font 0 x 2))
         (big (a2ui-canvas-index-at text font 0 x 2 [[0 3 (:scale 3.0)]])))
    (should (= plain 3))
    (should (< big plain))
    (should (= (a2ui-canvas-index-at text font 0 x 2 nil) plain))))

(ert-deftest a2ui-canvas-paint-errors ()
  (skip-unless (a2ui-canvas-test--module-p))
  (let ((target (a2ui-canvas-buffer 10 10)))
    ;; The size given must be the target's.
    (should-error (a2ui-canvas-paint target 20 10 1 []))
    (should-error (a2ui-canvas-write-png target 10 11 "/dev/null"))
    (should-error (a2ui-canvas-paint target 10 10 1 [[blob 1 2]]))
    (should-error (a2ui-canvas-paint target 10 10 1 [[rect 1 2]]))
    (should-error (a2ui-canvas-paint target 10 10 1 [[clip 0 0 5 5] [untranslate]]))
    (should-error (a2ui-canvas-paint target 10 10 1 [[unclip]]))
    (should-error (a2ui-canvas-paint "not a target" 10 10 1 []))
    (should-error (a2ui-canvas-buffer 0 10))
    (should-error (a2ui-canvas-pixel target 10 0))
    ;; The ops of charts check their fields too.
    (should-error (a2ui-canvas-paint target 10 10 1 [[marks star 0 1 [1 1]]]))
    (should-error (a2ui-canvas-paint target 10 10 1 [[marks dot 0 1 [1 1 1]]]))
    (should-error (a2ui-canvas-paint target 10 10 1 [[marks bar 0 0 [1 1 1]]]))
    (should-error (a2ui-canvas-paint target 10 10 1 [[gradient 0 0 5 5 [0 1 0.5]]]))
    (should-error (a2ui-canvas-paint target 10 10 1 [[image 0 0 5 5 nil 0]]))
    (should-error (a2ui-canvas-paint target 10 10 1 [[svg 0 0 5 5 nil]]))
    (should-error (a2ui-canvas-buffer 2 2 [1 2 3]))))

(ert-deftest a2ui-canvas-paint-chart-ops ()
  ;; The ops of section 9 of the design: marks, gradient, image and
  ;; turned text.
  (skip-unless (a2ui-canvas-test--module-p))
  (let ((target (a2ui-canvas-test--paint
                 60 40 1
                 (vector `[marks dot ,a2ui-canvas-test--red 3 [5 5 15 5]]
                         `[marks bar ,a2ui-canvas-test--blue 0 [0 20 10 10 20 20 5 5]]
                         `[marks dot nil 4 [5 32] ,a2ui-canvas-test--black 1]
                         `[gradient 30 0 10 40 [0 ,a2ui-canvas-test--black 1 ,a2ui-canvas-test--white]
                                    0 1 0 0]))))
    ;; Dots and bars, filled once each.
    (should (= (a2ui-canvas-pixel target 5 5) a2ui-canvas-test--red))
    (should (= (a2ui-canvas-pixel target 15 5) a2ui-canvas-test--red))
    (should (= (a2ui-canvas-pixel target 10 5) a2ui-canvas-test--white))
    (should (= (a2ui-canvas-pixel target 5 25) a2ui-canvas-test--blue))
    (should (= (a2ui-canvas-pixel target 22 22) a2ui-canvas-test--blue))
    (should (= (a2ui-canvas-pixel target 15 25) a2ui-canvas-test--white))
    ;; A stroked dot without a fill is a ring.
    (should (a2ui-canvas-test--dark-p (a2ui-canvas-pixel target 1 32)))
    (should (= (a2ui-canvas-pixel target 5 32) a2ui-canvas-test--white))
    ;; The gradient runs from black at the bottom to white at the top.
    (should (a2ui-canvas-test--dark-p (a2ui-canvas-pixel target 35 39)))
    (should-not (a2ui-canvas-test--dark-p (a2ui-canvas-pixel target 35 0))))
  ;; An image op scales a buffer by nearest neighbour; the size is
  ;; its own, and its pixels may be given.
  (let* ((image (a2ui-canvas-buffer 2 1 (vector a2ui-canvas-test--red a2ui-canvas-test--blue)))
         (target (a2ui-canvas-test--paint 20 10 2 (vector `[image 0 0 10 5 ,image 0]))))
    (should (equal (a2ui-canvas-image-size image) '(2.0 . 1.0)))
    (should (= (a2ui-canvas-pixel target 9 5) a2ui-canvas-test--red))
    (should (= (a2ui-canvas-pixel target 10 5) a2ui-canvas-test--blue))
    (should (= (a2ui-canvas-pixel target 19 9) a2ui-canvas-test--blue)))
  ;; Text turned by -90 degrees about its corner reads upwards: its
  ;; ink is above and right of the corner, not below it.
  (let ((target (a2ui-canvas-test--paint
                 40 60 1 (vector `[text 10 50 0 ,a2ui-canvas-test--font ,a2ui-canvas-test--black
                                   "WWW" -90]))))
    (should (cl-loop for y from 20 below 50 thereis
                     (cl-loop for x from 10 below 30 thereis
                              (a2ui-canvas-test--dark-p (a2ui-canvas-pixel target x y)))))
    (should-not (cl-loop for y from 51 below 60 thereis
                         (cl-loop for x below 40 thereis
                                  (a2ui-canvas-test--dark-p (a2ui-canvas-pixel target x y)))))))

(ert-deftest a2ui-canvas-paint-svg ()
  ;; With librsvg, SVG text parses to a handle that paints fitted to
  ;; its rect at the device scale.
  (skip-unless (and (a2ui-canvas-test--module-p) (a2ui-canvas-module-svg-supported)))
  (let* ((svg (a2ui-canvas-svg "<svg xmlns='http://www.w3.org/2000/svg' width='10pt' height='20pt' viewBox='0 0 10 20'><rect width='10' height='10' fill='#ff0000'/><rect y='10' width='10' height='10' fill='#0000ff'/></svg>"))
         (target (a2ui-canvas-test--paint 40 80 2 (vector `[svg 0 0 20 40 ,svg]))))
    (should (equal (a2ui-canvas-image-size svg) (cons (/ 40.0 3) (/ 80.0 3))))
    (should (= (a2ui-canvas-pixel target 20 10) a2ui-canvas-test--red))
    (should (= (a2ui-canvas-pixel target 20 70) a2ui-canvas-test--blue)))
  (should-error (a2ui-canvas-svg "not svg")))

(ert-deftest a2ui-canvas-write-png ()
  (skip-unless (a2ui-canvas-test--module-p))
  (let ((target (a2ui-canvas-test--paint
                 8 8 1 (vector `[rect 0 0 4 4 ,a2ui-canvas-test--red])))
        (file (make-temp-file "a2ui-canvas-test" nil ".png")))
    (unwind-protect
        (progn
          (should (eq t (a2ui-canvas-write-png target 8 8 file)))
          (with-temp-buffer
            (set-buffer-multibyte nil)
            (insert-file-contents-literally file)
            (should (string-prefix-p "\x89PNG" (buffer-string)))))
      (delete-file file))))

;;;; Measuring

(ert-deftest a2ui-canvas-measure-lines ()
  (skip-unless (a2ui-canvas-test--module-p))
  (let* ((text "The quick brown fox jumps over the lazy dog")
         (one (a2ui-canvas-measure text a2ui-canvas-test--font 0))
         (wrapped (a2ui-canvas-measure text a2ui-canvas-test--font 80)))
    (should (= (length one) 4))
    (should (> (aref one 0) 0))
    (should (> (aref one 1) 0))
    (should (< 0 (aref one 2) (aref one 1)))
    (should (= (aref one 3) 1))
    (should (> (aref wrapped 3) 1))
    (should (<= (aref wrapped 0) 80))
    (should (> (aref wrapped 1) (aref one 1)))))

(ert-deftest a2ui-canvas-caret-and-index ()
  (skip-unless (a2ui-canvas-test--module-p))
  (let* ((font a2ui-canvas-test--font)
         (text "héllo wörld")
         (w (aref (a2ui-canvas-measure text font 0) 0))
         (start (a2ui-canvas-caret text font 0 0))
         (end (a2ui-canvas-caret text font 0 (length text))))
    (should (= (aref start 0) 0))
    (should (> (aref start 2) 0))
    (should (<= (abs (- (aref end 0) w)) 1))
    ;; INDEX is clamped to the text.
    (should (equal (a2ui-canvas-caret text font 0 999) end))
    ;; Character indexes, not bytes: the caret after index 2 is past
    ;; the "é".
    (let ((x (aref (a2ui-canvas-caret text font 0 2) 0)))
      (should (= (a2ui-canvas-index-at text font 0 x 2) 2)))
    (should (= (a2ui-canvas-index-at text font 0 0 2) 0))
    (should (= (a2ui-canvas-index-at text font 0 (+ w 50) 2) (length text)))))

(provide 'a2ui-canvas-test)
;;; a2ui-canvas-test.el ends here
