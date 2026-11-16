;;; a2ui-raster-test.el --- Tests for the pixel-buffer library -*- lexical-binding: t; -*-

;;; Commentary:

;; Each primitive draws into an 8 by 8 raster, and the whole pixel
;; vector is compared with a picture: one string per row, "." for the
;; background (pixel value 0), "#" for ink 1 and "o" for ink 2.  Larger
;; scenes are compared with binary PPM files under golden/raster/.  Set
;; A2UI_UPDATE_GOLDEN=1 to rewrite them.

;;; Code:

(require 'ert)
(require 'a2ui-raster)

(defconst a2ui-raster-test--dir
  (file-name-directory (or load-file-name buffer-file-name))
  "Directory holding this test file.")

(defconst a2ui-raster-test--inks '((?. . 0) (?# . 1) (?o . 2))
  "The picture characters and the pixel values they stand for.")

(defun a2ui-raster-test--picture (raster)
  "Return RASTER as a list of strings, one per row.
Pixel values outside `a2ui-raster-test--inks' show as \"?\"."
  (let ((w (a2ui-raster-width raster)) (pixels (a2ui-raster-pixels raster)))
    (cl-loop for y below (a2ui-raster-height raster)
             collect (cl-loop for x below w
                              concat (string (or (car (rassq (aref pixels (+ x (* y w)))
                                                             a2ui-raster-test--inks))
                                                 ??))))))

(defun a2ui-raster-test--vector (picture)
  "Return the pixel vector PICTURE, a list of row strings, stands for."
  (apply #'vector (mapcan (lambda (row)
                            (mapcar (lambda (c) (cdr (assq c a2ui-raster-test--inks))) row))
                          picture)))

(defmacro a2ui-raster-test--draws (picture &rest body)
  "Check that BODY, drawing into the 8 by 8 raster `r', makes PICTURE."
  (declare (indent 1))
  `(let ((r (a2ui-raster-create 8 8 0)))
     ,@body
     (should (equal (a2ui-raster-test--picture r) ',picture))
     (should (equal (a2ui-raster-pixels r) (a2ui-raster-test--vector ',picture)))))

;;;; Creating, clearing and colours

(ert-deftest a2ui-raster-create-and-clear ()
  (let ((r (a2ui-raster-create 3 2)))
    (should (a2ui-raster-p r))
    (should (= (a2ui-raster-width r) 3))
    (should (= (a2ui-raster-height r) 2))
    (should (equal (a2ui-raster-pixels r) (make-vector 6 #xFF000000)))
    (should (eq (a2ui-raster-clear r #xFF123456) r))
    (should (equal (a2ui-raster-pixels r) (make-vector 6 #xFF123456))))
  (should (equal (a2ui-raster-pixels (a2ui-raster-create 2 2 7)) [7 7 7 7]))
  (should (equal (a2ui-raster-pixels (a2ui-raster-create 0 5)) []))
  (should-error (a2ui-raster-create -1 4) :type 'wrong-type-argument))

(ert-deftest a2ui-raster-colour ()
  (should (= (a2ui-raster-colour "#336699") #xFF336699))
  (should (= (a2ui-raster-colour "#fff") #xFFFFFFFF))
  (should (= (a2ui-raster-colour #x00ABCDEF) #xFFABCDEF))
  ;; Opacity mixes with the background once; the result is opaque.
  (should (= (a2ui-raster-colour "#ff0000" 0.5 "#ffffff") #xFFFF8080))
  (should (= (a2ui-raster-colour "#ff0000" 0.5) #xFF800000))
  (should (= (a2ui-raster-colour "#ffffff" 0.25 #xFF000000) #xFF404040))
  (should (= (a2ui-raster-colour "#ff0000" 0 "#00ff00") #xFF00FF00))
  (should (= (a2ui-raster-colour "#ff0000" 1 "#00ff00") #xFFFF0000))
  ;; Opacity is clamped to 0..1.
  (should (= (a2ui-raster-colour "#ff0000" 2 "#00ff00") #xFFFF0000))
  (should-error (a2ui-raster-colour "red-ish"))
  (should-error (a2ui-raster-colour nil)))

;;;; Rectangles and straight lines

(ert-deftest a2ui-raster-fill-rect-clips ()
  (a2ui-raster-test--draws
      ("##.##..."
       "...##..."
       "...##..."
       "...##..."
       "...##..."
       "...##.oo"
       "...##.oo"
       "...##.oo")
    (a2ui-raster-fill-rect r -2 -2 4 3 1)
    (a2ui-raster-fill-rect r 6 5 10 10 2)
    (a2ui-raster-fill-rect r 3 -5 2 30 1)
    ;; Wholly outside, or empty.
    (a2ui-raster-fill-rect r -9 0 3 3 2)
    (a2ui-raster-fill-rect r 0 8 3 3 2)
    (a2ui-raster-fill-rect r 0 0 0 3 2)
    (a2ui-raster-fill-rect r 0 0 3 -3 2)))

(ert-deftest a2ui-raster-fill-rect-covers-pixel-centres ()
  (a2ui-raster-test--draws
      ("###....."
       "###....."
       "###....."
       "........"
       "........"
       "........"
       "........"
       "........")
    (a2ui-raster-fill-rect r 0.5 0.4 3.0 2.2 1)))

(ert-deftest a2ui-raster-hline-and-vline-clip ()
  (a2ui-raster-test--draws
      ("###....o"
       ".......o"
       "........"
       "........"
       "........"
       "#......."
       "#......."
       "#....ooo")
    (a2ui-raster-hline r -3 2 0 1)
    (a2ui-raster-hline r 9 5 7 2)
    (a2ui-raster-vline r 0 9 5 1)
    (a2ui-raster-vline r 7 -4 1 2)
    (a2ui-raster-hline r 0 7 -1 1)
    (a2ui-raster-hline r 0 7 8 1)
    (a2ui-raster-vline r -1 0 7 1)
    (a2ui-raster-vline r 8 0 7 1)))

(defconst a2ui-raster-test--octants
  '(((7 . 5) "........" "........" "........" "...#...." "....##.." "......##" "........" "........")
    ((5 . 7) "........" "........" "........" "...#...." "....#..." "....#..." ".....#.." ".....#..")
    ((1 . 7) "........" "........" "........" "...#...." "..#....." "..#....." ".#......" ".#......")
    ((0 . 5) "........" "........" "........" "...#...." ".##....." "#......." "........" "........")
    ((0 . 1) "........" "#......." ".##....." "...#...." "........" "........" "........" "........")
    ((1 . 0) ".#......" "..#....." "..#....." "...#...." "........" "........" "........" "........")
    ((5 . 0) ".....#.." "....#..." "....#..." "...#...." "........" "........" "........" "........")
    ((7 . 1) "........" "......##" "....##.." "...#...." "........" "........" "........" "........"))
  "A line from (3, 3) to an end in each octant, and its picture.")

(ert-deftest a2ui-raster-line-octants ()
  (dolist (case a2ui-raster-test--octants)
    (ert-info ((format "%S" (car case)) :prefix "To: ")
      (let ((r (a2ui-raster-create 8 8 0)))
        (a2ui-raster-line r 3 3 (caar case) (cdar case) 1)
        (should (equal (a2ui-raster-test--picture r) (cdr case))))
      ;; Drawn the other way, the line has the same ends and length.
      (let ((r (a2ui-raster-create 8 8 0)))
        (a2ui-raster-line r (caar case) (cdar case) 3 3 1)
        (should (= (aref (a2ui-raster-pixels r) (+ 3 (* 3 8))) 1))
        (should (= (aref (a2ui-raster-pixels r) (+ (caar case) (* (cdar case) 8))) 1))
        (should (= (cl-count 1 (a2ui-raster-pixels r))
                   (cl-count ?# (apply #'concat (cdr case)))))))))

(ert-deftest a2ui-raster-line-straight-and-single ()
  (a2ui-raster-test--draws
      ("........"
       ".######."
       ".#......"
       ".#......"
       ".#......"
       ".#......"
       "......o."
       "........")
    (a2ui-raster-line r 1 1 6 1 1)
    (a2ui-raster-line r 1 5 1 1 1)
    (a2ui-raster-line r 6.7 6.2 6.1 6.9 2)))

(ert-deftest a2ui-raster-line-width ()
  (a2ui-raster-test--draws
      ("##......"
       "####...."
       ".#####.."
       "...####."
       ".....##."
       "........"
       "........"
       "........")
    (a2ui-raster-line r 1 1 6 4 1 2))
  (a2ui-raster-test--draws
      (".....###"
       "....####"
       "...#####"
       "..#####."
       ".#####.."
       "#####..."
       "####...."
       "###.....")
    (a2ui-raster-line r 1 6 6 1 1 3)))

(ert-deftest a2ui-raster-line-clips ()
  (a2ui-raster-test--draws
      ("...o...."
       "...o...."
       "##.o...."
       "..#o####"
       "...o...."
       "...o...."
       "...o...."
       "...o....")
    (a2ui-raster-line r -5 2 20 4 1)
    (a2ui-raster-line r 2 -10 4 30 2)
    ;; Wholly outside.
    (a2ui-raster-line r -5 -1 20 -1 1)
    (a2ui-raster-line r 9 -5 30 20 1))
  (a2ui-raster-test--draws
      ("######oo"
       "......oo"
       "......oo"
       "......oo"
       "......oo"
       "......oo"
       "......oo"
       "......oo")
    (a2ui-raster-line r -3 0 12 0 1 2)
    (a2ui-raster-line r 7 -3 7 12 2 2)))

(ert-deftest a2ui-raster-line-far-ends-are-cheap ()
  ;; A line a billion pixels long only walks the part near the raster.
  (let ((r (a2ui-raster-create 8 8 0)))
    (should (< (car (benchmark-run 1
                      (a2ui-raster-line r -1000000000 4 1000000000 4 1)
                      (a2ui-raster-line r 4 1000000000 4 -1000000000 1 3)))
               0.5))
    (should (equal (a2ui-raster-test--picture r)
                   '("...###.." "...###.." "...###.." "...###.."
                     "########" "...###.." "...###.." "...###..")))))

(ert-deftest a2ui-raster-polyline-breaks ()
  (a2ui-raster-test--draws
      ("####...#"
       "...#...#"
       "...#...#"
       "...#...#"
       ".......#"
       ".....#.#"
       ".......#"
       ".....###")
    (a2ui-raster-polyline r '((0 . 0) (3 . 0) (3 . 3) nil (5 . 5) nil (7 . 0) (7 . 7) (5 . 7)) 1)
    (a2ui-raster-polyline r nil 2)
    (a2ui-raster-polyline r '(nil nil) 2)))

;;;; Discs and rings

(defconst a2ui-raster-test--discs
  '((1 "........" "........" "..###..." "..###..." "..###..." "........" "........" "........")
    (2 "........" "..###..." ".#####.." ".#####.." ".#####.." "..###..." "........" "........")
    (3 "..###..." ".#####.." "#######." "#######." "#######." ".#####.." "..###..." "........")
    (4 "#######." "########" "########" "########" "########" "########" "#######." ".#####..")
    (5 "########" "########" "########" "########" "########" "########" "########" "#######."))
  "A disc of each radius centred on (3, 3), and its picture.")

(ert-deftest a2ui-raster-disc-radii ()
  (dolist (case a2ui-raster-test--discs)
    (ert-info ((format "%d" (car case)) :prefix "Radius: ")
      (let ((r (a2ui-raster-create 8 8 0)))
        (a2ui-raster-disc r 3 3 (car case) 1)
        (should (equal (a2ui-raster-test--picture r) (cdr case))))))
  (a2ui-raster-test--draws
      ("........" "........" "........" "...#...." "........" "........" "........" "........")
    (a2ui-raster-disc r 3.9 3.1 0 1)))

(ert-deftest a2ui-raster-disc-clips ()
  (a2ui-raster-test--draws
      ("###....#"
       "###....#"
       "##......"
       "........"
       "........"
       "......oo"
       "o....ooo"
       "o....ooo")
    (a2ui-raster-disc r 0 0 2 1)
    (a2ui-raster-disc r 7 7 2 2)
    (a2ui-raster-disc r 8 0 1 1)
    (a2ui-raster-disc r -1 7 1 2)
    (a2ui-raster-disc r -5 -5 2 1)
    (a2ui-raster-disc r 12 3 3 1)))

(ert-deftest a2ui-raster-ring ()
  (a2ui-raster-test--draws
      ("..###..."
       ".#...#.."
       "#.....#."
       "#.....#."
       "#.....#."
       ".#...#.."
       "..###..."
       "........")
    (a2ui-raster-ring r 3 3 3 1))
  (a2ui-raster-test--draws
      ("........"
       "...###.."
       "..#####."
       ".##...##"
       ".##...##"
       ".##...##"
       "..#####."
       "...###..")
    (a2ui-raster-ring r 4 4 3 1 2))
  ;; A ring as wide as its radius is a disc.
  (let ((ring (a2ui-raster-create 8 8 0)) (disc (a2ui-raster-create 8 8 0)))
    (a2ui-raster-ring ring 3 3 3 1 4)
    (a2ui-raster-disc disc 3 3 3 1)
    (should (equal (a2ui-raster-pixels ring) (a2ui-raster-pixels disc)))))

(ert-deftest a2ui-raster-ring-clips ()
  (a2ui-raster-test--draws
      ("........"
       "##......"
       "..#...oo"
       "...#.o.."
       "...#.o.."
       "...#.o.."
       "..#...oo"
       "##......")
    (a2ui-raster-ring r 0 4 3 1)
    (a2ui-raster-ring r 7 4 2 2)
    (a2ui-raster-ring r 4 -9 3 1)))

;;;; Polygons

(ert-deftest a2ui-raster-polygon-even-odd ()
  ;; Three squares wound the same way: a nonzero fill would fill the
  ;; middle one too.
  (a2ui-raster-test--draws
      ("########"
       "########"
       "##....##"
       "##.##.##"
       "##.##.##"
       "##....##"
       "########"
       "########")
    (a2ui-raster-polygon r '((0 . 0) (8 . 0) (8 . 8) (0 . 8) nil
                             (2 . 2) (6 . 2) (6 . 6) (2 . 6) nil
                             (3 . 3) (5 . 3) (5 . 5) (3 . 5))
                         1))
  ;; A pentagram's middle crosses two edges each way, so it is empty.
  (a2ui-raster-test--draws
      ("........"
       "........"
       "...##..."
       ".##..##."
       "..#..#.."
       "..####.."
       "..#..#.."
       "........")
    (a2ui-raster-polygon r '((4 . 0) (6.4 . 7.6) (0 . 2.8) (8 . 2.8) (1.6 . 7.6)) 1)))

(ert-deftest a2ui-raster-polygon-covers-pixel-centres ()
  (a2ui-raster-test--draws
      ("#######."
       "######.."
       "#####..."
       "####...."
       "###....."
       "##......"
       "#......."
       "........")
    (a2ui-raster-polygon r '((0.5 . 0.5) (7.5 . 0.5) (0.5 . 7.5)) 1)))

(ert-deftest a2ui-raster-polygon-clips ()
  (a2ui-raster-test--draws
      (".#####.."
       "#######."
       "########"
       "########"
       "########"
       "########"
       "#######."
       ".#####..")
    (a2ui-raster-polygon r '((-2 . 4) (4 . -2) (10 . 4) (4 . 10)) 1)
    (a2ui-raster-polygon r '((10 . 0) (20 . 0) (20 . 8)) 2)
    (a2ui-raster-polygon r '((0 . -10) (8 . -10) (8 . -1)) 2)
    ;; Degenerate: a point, a line, nothing.
    (a2ui-raster-polygon r '((1 . 1)) 2)
    (a2ui-raster-polygon r '((1 . 1) (6 . 1)) 2)
    (a2ui-raster-polygon r nil 2)))

;;;; Regions

(ert-deftest a2ui-raster-save-and-restore-region ()
  (let* ((r (a2ui-raster-create 8 8 0))
         (_ (a2ui-raster-polygon r '((0 . 0) (8 . 0) (0 . 8)) 1))
         (before (copy-sequence (a2ui-raster-pixels r)))
         (inside (a2ui-raster-save-region r 2 1 4 3))
         (corner (a2ui-raster-save-region r -2 5 5 9)))
    (a2ui-raster-ring r 4 2 2 2)
    (a2ui-raster-fill-rect r -5 -5 20 20 2)
    (a2ui-raster-restore-region r inside)
    (should (equal (a2ui-raster-test--picture r)
                   '("oooooooo" "oo####oo" "oo###.oo" "oo##..oo"
                     "oooooooo" "oooooooo" "oooooooo" "oooooooo")))
    (a2ui-raster-restore-region r corner)
    (should (equal (a2ui-raster-test--picture r)
                   '("oooooooo" "oo####oo" "oo###.oo" "oo##..oo"
                     "oooooooo" "##.ooooo" "#..ooooo" "...ooooo")))
    ;; A whole-raster save round-trips.
    (let ((all (a2ui-raster-save-region (a2ui-raster-create 8 8 0) -1 -1 10 10)))
      (a2ui-raster-restore-region r all)
      (should (equal (a2ui-raster-pixels r) (make-vector 64 0))))
    ;; Saving wholly outside saves nothing, and restores nothing.
    (let ((none (a2ui-raster-save-region r 9 9 3 3)))
      (a2ui-raster-polygon r '((0 . 0) (8 . 0) (0 . 8)) 1)
      (a2ui-raster-restore-region r none)
      (should (equal (a2ui-raster-pixels r) before)))))

(ert-deftest a2ui-raster-restore-region-clips ()
  (let ((saved (a2ui-raster-save-region (a2ui-raster-create 8 8 1) 4 4 4 4))
        (small (a2ui-raster-create 6 6 0)))
    (a2ui-raster-restore-region small saved)
    (should (equal (a2ui-raster-test--picture small)
                   '("......" "......" "......" "......" "....##" "....##")))))

;;;; PPM

(ert-deftest a2ui-raster-to-ppm ()
  (let* ((r (a2ui-raster-create 2 1 #xFFFF8000))
         (_ (aset (a2ui-raster-pixels r) 1 #xFF0080FF))
         (ppm (a2ui-raster-to-ppm r)))
    (should-not (multibyte-string-p ppm))
    (should (equal ppm (concat "P6\n2 1\n255\n" (unibyte-string 255 128 0 0 128 255))))))

(defun a2ui-raster-test--golden (name raster)
  "Compare RASTER with golden/raster/NAME.ppm, or rewrite it on request."
  (let ((file (expand-file-name (format "golden/raster/%s.ppm" name) a2ui-raster-test--dir))
        (ppm (a2ui-raster-to-ppm raster)))
    (if (getenv "A2UI_UPDATE_GOLDEN")
        (progn (make-directory (file-name-directory file) t)
               (let ((coding-system-for-write 'binary))
                 (write-region ppm nil file nil 'silent)))
      (should (equal ppm (with-temp-buffer
                           (set-buffer-multibyte nil)
                           (insert-file-contents-literally file)
                           (buffer-string)))))))

(defun a2ui-raster-test--palette ()
  "Return a background and inks as pixel values, in a plist."
  (let ((bg "#fdf6e3"))
    (list :bg (a2ui-raster-colour bg)
          :grid (a2ui-raster-colour "#93a1a1" 0.3 bg)
          :axis (a2ui-raster-colour "#586e75")
          :inks (mapcar #'a2ui-raster-colour
                        '("#268bd2" "#dc322f" "#859900" "#b58900" "#6c71c4" "#2aa198"))
          :faint (a2ui-raster-colour "#268bd2" 0.35 bg))))

(ert-deftest a2ui-raster-golden-plot ()
  ;; A small chart plot: grid, axes, an area, a line, points, bars and
  ;; a focus ring, as the Chart painter will draw them.
  (let* ((p (a2ui-raster-test--palette))
         (inks (plist-get p :inks))
         (r (a2ui-raster-create 96 64 (plist-get p :bg)))
         (xs '(8 20 32 44 56 68 80 92))
         (ys '(50 34 40 22 28 12 18 6))
         (points (cl-mapcar #'cons xs ys)))
    (dolist (y '(12 24 36 48)) (a2ui-raster-hline r 6 95 y (plist-get p :grid)))
    (dolist (x '(30 54 78)) (a2ui-raster-vline r x 0 57 (plist-get p :grid)))
    (a2ui-raster-polygon r (append points '((92 . 58) (8 . 58))) (plist-get p :faint))
    (a2ui-raster-polyline r (append (seq-take points 4) '(nil) (seq-drop points 4))
                          (nth 0 inks) 2)
    (dolist (pt points) (a2ui-raster-disc r (car pt) (cdr pt) 2 (nth 1 inks)))
    (cl-loop for x from 10 by 9 for h in '(6 10 4 12 8 3 9 5 11 7)
             do (a2ui-raster-fill-rect r x (- 58 h) 6 h (nth 2 inks)))
    (a2ui-raster-ring r 56 28 5 (nth 4 inks) 2)
    (a2ui-raster-hline r 6 95 58 (plist-get p :axis))
    (a2ui-raster-vline r 6 0 58 (plist-get p :axis))
    (a2ui-raster-test--golden "plot" r)))

(ert-deftest a2ui-raster-golden-shapes ()
  ;; Discs and rings of radius 1 to 5, a fan of lines for each width
  ;; from 1 to 4, and an even-odd star with a square hole, the last fan
  ;; and the star clipped at the edges.
  (let* ((p (a2ui-raster-test--palette))
         (inks (plist-get p :inks))
         (r (a2ui-raster-create 128 96 (plist-get p :bg))))
    (cl-loop for radius from 1 to 5 for x from 4 by 14
             do (a2ui-raster-disc r x 6 radius (nth 0 inks))
             (a2ui-raster-ring r x 20 radius (nth 1 inks)))
    (cl-loop for width from 1 to 4
             for (cx . cy) in '((14 . 46) (42 . 46) (70 . 46) (4 . 86))
             do (cl-loop for angle from 0 below 360 by 30
                         do (let ((a (degrees-to-radians (+ angle 10))))
                              (a2ui-raster-line r cx cy (+ cx (* 12 (cos a))) (+ cy (* 12 (sin a)))
                                                (nth width inks) width))))
    (a2ui-raster-polygon r (append (cl-loop for k below 5
                                            collect (let ((a (degrees-to-radians (- (* k 144) 90))))
                                                      (cons (+ 108 (* 26 (cos a))) (+ 74 (* 26 (sin a))))))
                                   '(nil (103 . 69) (113 . 69) (113 . 79) (103 . 79)))
                         (nth 5 inks))
    (a2ui-raster-test--golden "shapes" r)))

(provide 'a2ui-raster-test)
;;; a2ui-raster-test.el ends here
