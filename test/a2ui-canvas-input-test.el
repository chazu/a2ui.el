;;; a2ui-canvas-input-test.el --- Tests for focus, keys and the mouse on canvas surfaces -*- lexical-binding: t; -*-

;;; Commentary:

;; Tests for the input part of `a2ui-canvas' (docs/canvas-renderer.md,
;; sections 5.1 and 5.2): the focus order, the keys, click hit
;; testing, hover and the strips' image maps.  They run without the
;; native module and without a display, with the stubs of
;; test/a2ui-canvas-view-test.el.  Mouse events are made by hand: a
;; posn holds the strip's spec as its image and the pixel in the strip
;; as its object x-y, as Emacs gives them on a GUI frame.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'a2ui)
(require 'a2ui-canvas)
(require 'a2ui-canvas-view-test)

(defconst a2ui-canvas-input-test--dir
  (file-name-directory (or load-file-name buffer-file-name)))

(defvar a2ui-canvas-input-test--sent nil
  "The messages the test session sent, newest first.")

(defconst a2ui-canvas-input-test--form
  "[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"intro\",\"card\",\"items\",\"send\"]},
    {\"id\":\"intro\",\"component\":\"Text\",\"text\":\"A form to fill in.\"},
    {\"id\":\"card\",\"component\":\"Card\",\"child\":\"inner\"},
    {\"id\":\"inner\",\"component\":\"Column\",\"children\":[\"name\",\"agree\"]},
    {\"id\":\"name\",\"component\":\"TextField\",\"label\":\"Name\",\"value\":{\"path\":\"/name\"}},
    {\"id\":\"agree\",\"component\":\"CheckBox\",\"label\":\"I agree\",\"value\":{\"path\":\"/agree\"}},
    {\"id\":\"items\",\"component\":\"Column\",\"children\":{\"path\":\"/items\",\"componentId\":\"item\"}},
    {\"id\":\"item\",\"component\":\"Button\",\"child\":\"item_l\",
     \"action\":{\"event\":{\"name\":\"pick\",\"context\":{\"label\":{\"path\":\"label\"}}}}},
    {\"id\":\"item_l\",\"component\":\"Text\",\"text\":{\"path\":\"label\"}},
    {\"id\":\"send\",\"component\":\"Button\",\"child\":\"send_l\",\"variant\":\"primary\",
     \"action\":{\"event\":{\"name\":\"send\",\"context\":{\"name\":{\"path\":\"/name\"},\"agree\":{\"path\":\"/agree\"}}}}},
    {\"id\":\"send_l\",\"component\":\"Text\",\"text\":\"Send\"}]"
  "The components of the test form: a field, a check box, a Button
per item of /items, and a Send Button.")

(defconst a2ui-canvas-input-test--form-data
  "{\"name\":\"Ada\",\"agree\":false,\"items\":[{\"label\":\"Apple\"},{\"label\":\"Pear\"}]}"
  "The data model of the test form.")

(defun a2ui-canvas-input-test--session ()
  "Return a session that records the messages it sends."
  (a2ui-session-create :name "test"
                       :send-action-fn (lambda (m _meta) (push m a2ui-canvas-input-test--sent))))

(defun a2ui-canvas-input-test--form-messages ()
  "Return the messages that build the test form as surface \"s\"."
  (list (a2ui-canvas-view-test--message
         "createSurface" (format "\"catalogId\":%S" a2ui-basic-catalog-id))
        (a2ui-canvas-view-test--message
         "updateComponents" (concat "\"components\":" a2ui-canvas-input-test--form))
        (a2ui-canvas-view-test--message
         "updateDataModel" (concat "\"value\":" a2ui-canvas-input-test--form-data))))

(defun a2ui-canvas-input-test--catalog (name)
  "Return the messages of fixture catalog/NAME.jsonl."
  (a2ui-read-jsonl (expand-file-name (format "fixtures/catalog/%s.jsonl" name)
                                     a2ui-canvas-input-test--dir)))

(defmacro a2ui-canvas-input-test--with-view (spec &rest body)
  "Run BODY with a canvas view of surface \"s\", shown in the selected window.
SPEC is (VIEW MESSAGES-FORM).  The view's buffer is current, and the
module is stubbed as in `a2ui-canvas-view-test--with-stubs'."
  (declare (indent 1) (debug t))
  `(a2ui-canvas-view-test--with-stubs
     (let ((a2ui-canvas-input-test--sent nil)
           (a2ui-log-messages nil)
           (session (a2ui-canvas-input-test--session)))
       (dolist (m ,(nth 1 spec)) (a2ui-apply-message session m))
       (save-window-excursion
         (let ((,(car spec) (a2ui-canvas-view-test--mount session)))
           (set-window-buffer (selected-window) (a2ui-canvas-view-buffer ,(car spec)))
           (with-current-buffer (a2ui-canvas-view-buffer ,(car spec))
             ,@body))))))

(defun a2ui-canvas-input-test--actions ()
  "Return the action objects sent, oldest first."
  (delq nil (mapcar (lambda (m) (gethash "action" m)) (reverse a2ui-canvas-input-test--sent))))

(defun a2ui-canvas-input-test--buffers ()
  "Return the live buffers a user sees, not hidden ones.
A focused TextField has a hidden buffer, which does not count."
  (seq-remove (lambda (b) (string-prefix-p " " (buffer-name b))) (buffer-list)))

(defun a2ui-canvas-input-test--box (view key)
  "Return the box of interactive node KEY of VIEW."
  (nth 2 (assoc key (plist-get (a2ui-canvas-view-layout view) :interactive))))

(defun a2ui-canvas-input-test--event (view kind x y)
  "Return a mouse event of KIND at surface pixel X Y of VIEW.
Its posn is on the strip that holds Y, in the selected window."
  (let* ((strip (seq-find (lambda (s) (and (<= (nth 1 s) y)
                                           (< y (+ (nth 1 s) a2ui-canvas-strip-height))))
                          (a2ui-canvas-view-strips view)))
         (spec (car strip)))
    (should strip)
    (list kind (list (selected-window) (point-min) (cons x 0) 0 nil (point-min) '(0 . 0)
                     spec (cons x (- y (nth 1 strip)))
                     (cons (plist-get (cdr spec) :data-width) (plist-get (cdr spec) :data-height))))))

(defun a2ui-canvas-input-test--centre (box)
  "Return the (X . Y) centre of BOX."
  (cons (+ (aref box 0) (/ (aref box 2) 2)) (+ (aref box 1) (/ (aref box 3) 2))))

(defun a2ui-canvas-input-test--strips-meeting (view box)
  "Return the specs of VIEW's strips that BOX meets, in order."
  (let ((top (aref box 1)) (bottom (+ (aref box 1) (aref box 3))))
    (cl-loop for strip across (a2ui-canvas-view-strips view)
             when (and (< (nth 1 strip) bottom)
                       (> (+ (nth 1 strip) a2ui-canvas-strip-height) top))
             collect (car strip))))

;;;; Focus order

(defun a2ui-canvas-input-test--vui-order (session)
  "Return the keys of the vui view of SESSION's \"s\" in TAB order."
  (let ((buffer (car (a2ui-vui--view session "s"))))
    (should (buffer-live-p buffer))
    (with-current-buffer buffer
      (let ((root (vui-get-instance buffer))
            (deadline (+ (float-time) 5)))
        (while (and root (vui-instance-render-timer root) (< (float-time) deadline))
          (sleep-for 0.01)))
      ;; Go round the buffer with vui's TAB command once.
      (goto-char (point-min))
      (let (seen)
        (catch 'round
          (dotimes (_ 200)
            (vui-forward 1)
            (when (memq (point) seen) (throw 'round nil))
            (push (point) seen)))
        (mapcar #'vui-key-at (sort seen #'<))))))

(ert-deftest a2ui-canvas-input-focus-order-matches-vui ()
  ;; The basic fixtures with more than one control, and a form with
  ;; nesting and a template.
  (dolist (messages (append (mapcar #'a2ui-canvas-input-test--catalog
                                    '("Button" "CheckBox" "TextField" "Row" "DateTimeInput"
                                      "ChoicePicker" "Slider" "Tabs" "Modal" "AudioPlayer"))
                            (list (a2ui-canvas-input-test--form-messages))))
    (a2ui-canvas-view-test--with-stubs
      (let ((a2ui-vui-auto-show t)
            (a2ui-log-messages nil)
            (session (a2ui-vui-attach (a2ui-canvas-input-test--session))))
        (save-window-excursion
          (dolist (m messages) (a2ui-apply-message session m))
          (let* ((vui-buffer (car (a2ui-vui--view session "s")))
                 (vui-keys (a2ui-canvas-input-test--vui-order session))
                 (view (a2ui-canvas-view-test--mount session)))
            (unwind-protect
                (with-current-buffer (a2ui-canvas-view-buffer view)
                  (should (> (length vui-keys) 1))
                  (should (equal (a2ui-canvas-focus-keys view) vui-keys))
                  ;; TAB visits the same keys in the same order, and wraps.
                  (let (visited)
                    (dotimes (_ (1+ (length vui-keys)))
                      (a2ui-canvas-focus-next)
                      (push (a2ui-canvas-view-focus view) visited))
                    (should (equal (nreverse visited)
                                   (append vui-keys (list (car vui-keys))))))
                  ;; S-TAB goes back, and from no focus to the last.
                  (a2ui-canvas-focus-previous)
                  (should (equal (a2ui-canvas-view-focus view) (car (last vui-keys))))
                  (setf (a2ui-canvas-view-focus view) nil)
                  (a2ui-canvas-focus-previous)
                  (should (equal (a2ui-canvas-view-focus view) (car (last vui-keys)))))
              (kill-buffer vui-buffer))))))))

(ert-deftest a2ui-canvas-input-focus-ring-and-point ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-input-test--form-messages))
    (should (equal (a2ui-canvas-focus-keys view)
                   '("name@" "agree@" "item@/items/0" "item@/items/1" "send@")))
    (should-not (a2ui-canvas-view-focus view))
    (a2ui-canvas-view-test--reset)
    (dotimes (_ 5) (a2ui-canvas-focus-next))
    (should (equal (a2ui-canvas-view-focus view) "send@"))
    (let* ((box (a2ui-canvas-input-test--box view "send@"))
           (accent (plist-get (a2ui-canvas-view-theme view) :accent))
           (ring (vector 'rrect (- (aref box 0) 2) (- (aref box 1) 2)
                         (+ (aref box 2) 4) (+ (aref box 3) 4)
                         (+ 2 (a2ui-canvas-layout--metric :button-radius)) nil accent 2))
           (line (floor (aref box 1) a2ui-canvas-strip-height)))
      ;; The ring is in the `link' colour (the default accent in a
      ;; batch frame), painted into the strips it meets.
      (should (equal accent (or (a2ui-canvas--face-colour 'link :foreground)
                                (plist-get a2ui-canvas-layout-default-theme :accent))))
      (cl-loop for strip across (a2ui-canvas-view-strips view)
               for meets = (and (< (nth 1 strip) (+ (aref box 1) (aref box 3) 3))
                                (> (+ (nth 1 strip) a2ui-canvas-strip-height) (- (aref box 1) 3)))
               do (should (eq meets (and (seq-contains-p (nth 2 strip) ring) t))))
      ;; Point is on the line of the strip that holds the Send button.
      (should (= (1- (line-number-at-pos)) line))
      (should (= (window-point (selected-window)) (point)))
      ;; Only one ring: the strips of the old focus lost theirs.
      (should (equal (delete-dups
                      (cl-loop for strip across (a2ui-canvas-view-strips view)
                               append (seq-filter (lambda (op) (and (eq (aref op 0) 'rrect)
                                                                    (eql (aref op 7) accent)
                                                                    (null (aref op 6))))
                                                  (nth 2 strip))))
                     (list ring))))
    ;; Focus is kept by key when the agent changes the surface: two
    ;; more Texts at the top move the Send button down a strip.
    (let ((before (a2ui-canvas-input-test--box view "send@")))
      (a2ui-apply-message
       session (a2ui-canvas-view-test--message
                "updateComponents"
                "\"components\":[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"new1\",\"new2\",\"intro\",\"card\",\"items\",\"send\"]},{\"id\":\"new1\",\"component\":\"Text\",\"text\":\"New one\"},{\"id\":\"new2\",\"component\":\"Text\",\"text\":\"New two\"}]"))
      (a2ui-canvas-render view)
      (let ((after (a2ui-canvas-input-test--box view "send@")))
        (should (> (aref after 1) (aref before 1)))
        (should (equal (a2ui-canvas-view-focus view) "send@"))
        (should (= (1- (line-number-at-pos)) (floor (aref after 1) a2ui-canvas-strip-height)))))))

;;;; Keys

(ert-deftest a2ui-canvas-input-keys-activate ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-input-test--form-messages))
    (let ((surface (a2ui-session-surface session "s")))
      ;; The mode's keys.
      (dolist (binding '(("TAB" . a2ui-canvas-focus-next)
                         ("<backtab>" . a2ui-canvas-focus-previous)
                         ("RET" . a2ui-canvas-activate)
                         ("SPC" . a2ui-canvas-press)
                         ("<left>" . a2ui-canvas-left)
                         ("<right>" . a2ui-canvas-right)
                         ("<up>" . a2ui-canvas-up)
                         ("<down>" . a2ui-canvas-down)
                         ("<escape>" . a2ui-canvas-close-modal)
                         ("M-w" . a2ui-canvas-copy)
                         ("C-c '" . a2ui-canvas-edit-text)
                         ("C-c C-t" . a2ui-surface-toggle-renderer)
                         ("<mouse-1>" . a2ui-canvas-mouse-click)
                         ("<mouse-movement>" . a2ui-canvas-mouse-move)
                         ("<a2ui-canvas-area> <mouse-1>" . a2ui-canvas-mouse-click)))
        (should (eq (key-binding (key-parse (car binding))) (cdr binding))))
      (should track-mouse)
      ;; RET toggles the focused check box, and SPC toggles it back.
      (a2ui-canvas-set-focus view "agree@")
      (a2ui-canvas-activate)
      (should (eq (a2ui-get surface "/agree") t))
      (a2ui-canvas-press)
      (should (eq (a2ui-get surface "/agree") :false))
      (a2ui-canvas-activate)
      (a2ui-canvas-render view)
      ;; SPC presses the focused Button, with its context resolved.
      (a2ui-canvas-set-focus view "send@")
      (a2ui-canvas-press)
      (let ((action (car (a2ui-canvas-input-test--actions))))
        (should (equal (gethash "name" action) "send"))
        (should (equal (gethash "sourceComponentId" action) "send"))
        (should (equal (gethash "name" (gethash "context" action)) "Ada"))
        (should (eq (gethash "agree" (gethash "context" action)) t)))
      ;; RET presses a templated Button, in its item's scope.
      (a2ui-canvas-set-focus view "item@/items/1")
      (a2ui-canvas-activate)
      (let ((action (car (last (a2ui-canvas-input-test--actions)))))
        (should (equal (gethash "name" action) "pick"))
        (should (equal (gethash "label" (gethash "context" action)) "Pear")))
      ;; A focused field is edited in place: RET there is the field's
      ;; own (see test/a2ui-canvas-field-test.el), and activating it
      ;; sends nothing.
      (a2ui-canvas-set-focus view "name@")
      (should (eq (key-binding (kbd "RET")) #'a2ui-canvas-field-submit))
      (a2ui-canvas-activate)
      (should (= (length (a2ui-canvas-input-test--actions)) 2)))))

(ert-deftest a2ui-canvas-input-blocked-button ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-input-test--catalog "Button"))
    (a2ui-canvas-set-focus view "b5@")
    (a2ui-canvas-activate)
    ;; A Button whose checks fail sends nothing.
    (should-not (a2ui-canvas-input-test--actions))
    (a2ui-canvas-set-focus view "b1@")
    (a2ui-canvas-activate)
    (should (equal (mapcar (lambda (a) (gethash "name" a)) (a2ui-canvas-input-test--actions))
                   '("default")))))

(ert-deftest a2ui-canvas-input-copy ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-input-test--catalog "TextField"))
    (let ((kill-ring nil))
      (should-error (a2ui-canvas-copy) :type 'user-error)
      (a2ui-canvas-set-focus view "short@")
      (a2ui-canvas-copy)
      (should (equal (car kill-ring) "Ada"))
      ;; An obscured field keeps its value.
      (a2ui-canvas-set-focus view "secret@")
      (should-error (a2ui-canvas-copy) :type 'user-error)
      (should (equal kill-ring '("Ada")))))
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-input-test--catalog "CheckBox"))
    (let ((kill-ring nil))
      (a2ui-canvas-set-focus view "off@")
      (a2ui-canvas-copy)
      (should (equal (car kill-ring) "Unsubscribed")))))

(ert-deftest a2ui-canvas-input-escape-closes-modal ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-input-test--catalog "Modal"))
    (let ((buffers (a2ui-canvas-input-test--buffers)))
      (a2ui-canvas-set-focus view "open@")
      (a2ui-canvas-activate)
      ;; The trigger opens the Modal in the canvas, and sends nothing.
      (should-not (a2ui-canvas-input-test--actions))
      (should (equal (plist-get (a2ui-canvas-view-modal view) :id) "modal"))
      (should (equal (a2ui-canvas-input-test--buffers) buffers))
      (should (eq (key-binding (kbd "<escape>")) #'a2ui-canvas-close-modal))
      (a2ui-canvas-close-modal)
      (should-not (a2ui-canvas-view-modal view))
      (should-not (plist-get (a2ui-canvas-view-layout view) :modal))
      ;; Focus goes back to the trigger.
      (should (equal (a2ui-canvas-view-focus view) "open@"))
      ;; With no Modal open, ESC does nothing.
      (a2ui-canvas-close-modal)
      (should-not (a2ui-canvas-view-modal view)))))

(ert-deftest a2ui-canvas-input-toggle-renderer ()
  ;; C-c C-t shows the surface with vui, in the same buffer.  The
  ;; tests in test/a2ui-renderer-test.el cover the rest.
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-input-test--catalog "Button"))
    (let ((buffer (current-buffer)))
      (should (commandp #'a2ui-surface-toggle-renderer))
      (should (eq (lookup-key a2ui-surface-mode-map (kbd "C-c C-t"))
                  #'a2ui-surface-toggle-renderer))
      (unwind-protect
          (progn
            (a2ui-surface-toggle-renderer)
            (should-not a2ui-canvas--view)
            (should-not (a2ui-canvas-view (a2ui-canvas-view-session view) "s"))
            (should (eq (car (a2ui-vui--view (a2ui-canvas-view-session view) "s")) buffer))
            (should (derived-mode-p 'vui-mode)))
        (kill-buffer buffer)))))

;;;; Mouse

(ert-deftest a2ui-canvas-input-click ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-input-test--form-messages))
    (let* ((send (a2ui-canvas-input-test--centre (a2ui-canvas-input-test--box view "send@")))
           (item (a2ui-canvas-input-test--centre (a2ui-canvas-input-test--box view "item@/items/0")))
           (width (a2ui-canvas-view-width view)))
      ;; A click on empty space sends nothing and moves no focus: the
      ;; right of the Send row, and the top margin.
      (a2ui-canvas-mouse-click (a2ui-canvas-input-test--event view 'mouse-1 (- width 5) (cdr send)))
      (a2ui-canvas-mouse-click (a2ui-canvas-input-test--event view 'mouse-1 3 3))
      (should-not a2ui-canvas-input-test--sent)
      (should-not (a2ui-canvas-view-focus view))
      ;; A click on a Button focuses it and sends its action, with the
      ;; context resolved.
      (a2ui-canvas-mouse-click (a2ui-canvas-input-test--event view 'mouse-1 (car send) (cdr send)))
      (should (equal (a2ui-canvas-view-focus view) "send@"))
      (let ((actions (a2ui-canvas-input-test--actions)))
        (should (= (length actions) 1))
        (should (equal (gethash "name" (car actions)) "send"))
        (should (equal (gethash "name" (gethash "context" (car actions))) "Ada")))
      ;; A templated Button resolves its context in its item's scope.
      (a2ui-canvas-mouse-click (a2ui-canvas-input-test--event view 'mouse-1 (car item) (cdr item)))
      (should (equal (gethash "label" (gethash "context" (cadr (a2ui-canvas-input-test--actions))))
                     "Apple"))
      ;; A click on the check box's label toggles it.
      (let ((box (a2ui-canvas-input-test--box view "agree@")))
        (a2ui-canvas-mouse-click (a2ui-canvas-input-test--event
                                  view 'mouse-1 (+ (aref box 0) (aref box 2) -2) (1+ (aref box 1))))
        (should (eq (a2ui-get (a2ui-session-surface session "s") "/agree") t))
        (should (equal (a2ui-canvas-view-focus view) "agree@")))
      ;; A click on a field focuses it and sends nothing.
      (let ((box (a2ui-canvas-input-test--box view "name@")))
        (a2ui-canvas-mouse-click (a2ui-canvas-input-test--event
                                  view 'mouse-1 (1+ (aref box 0)) (1+ (aref box 1))))
        (should (equal (a2ui-canvas-view-focus view) "name@"))
        (should (= (length (a2ui-canvas-input-test--actions)) 2))))))

(ert-deftest a2ui-canvas-input-hit-deepest ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-input-test--catalog "Button"))
    ;; Two boxes hold the pixel: the later one in document order is
    ;; the deeper one, and it wins.
    (setf (a2ui-canvas-view-layout view)
          (list :interactive '(("outer" "Button" [0 0 100 100]) ("inner" "Button" [10 10 20 20]))))
    (should (equal (a2ui-canvas-hit view 15 15) "inner"))
    (should (equal (a2ui-canvas-hit view 50 50) "outer"))
    (should (equal (a2ui-canvas-hit view 100 50) nil))))

(ert-deftest a2ui-canvas-input-hover-repaints-its-strips ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-input-test--form-messages))
    (let* ((box (a2ui-canvas-input-test--box view "send@"))
           (centre (a2ui-canvas-input-test--centre box))
           (meeting (a2ui-canvas-input-test--strips-meeting view box))
           (move (lambda (x y)
                   (a2ui-canvas-view-test--reset)
                   (a2ui-canvas-mouse-move (a2ui-canvas-input-test--event view 'mouse-movement x y)))))
      (should meeting)
      ;; Hover on the Send button repaints exactly the strips it meets.
      (funcall move (car centre) (cdr centre))
      (should (equal (a2ui-canvas-view-hover view) "send@"))
      (should (equal (reverse a2ui-canvas-view-test--refreshed) meeting))
      (should (equal (reverse a2ui-canvas-view-test--painted) meeting))
      ;; Moving inside the same button repaints nothing.
      (funcall move (1+ (aref box 0)) (1+ (aref box 1)))
      (should-not a2ui-canvas-view-test--painted)
      ;; Leaving it for empty space repaints the same strips again.
      (funcall move (- (a2ui-canvas-view-width view) 2) (cdr centre))
      (should-not (a2ui-canvas-view-hover view))
      (should (equal (reverse a2ui-canvas-view-test--painted) meeting))
      ;; Moving there again repaints nothing.
      (funcall move (- (a2ui-canvas-view-width view) 3) (cdr centre))
      (should-not a2ui-canvas-view-test--painted)
      ;; A movement off the strips clears the hover too.
      (funcall move (car centre) (cdr centre))
      (a2ui-canvas-view-test--reset)
      (a2ui-canvas-mouse-move (list 'mouse-movement
                                    (list (selected-window) (point-min) '(0 . 0) 0)))
      (should-not (a2ui-canvas-view-hover view))
      (should (equal (reverse a2ui-canvas-view-test--painted) meeting)))))

(ert-deftest a2ui-canvas-input-strip-maps ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-input-test--form-messages))
    (let ((interactive (plist-get (a2ui-canvas-view-layout view) :interactive))
          (areas 0))
      ;; Every strip that an interactive box meets has a hot spot for
      ;; it, in strip pixels, with the hand pointer and a tooltip.
      (cl-loop
       for strip across (a2ui-canvas-view-strips view)
       for y0 = (nth 1 strip)
       for map = (plist-get (cdar strip) :map)
       do (let ((expected
                 (cl-loop for (_key _type box) in interactive
                          when (and (< (aref box 1) (+ y0 a2ui-canvas-strip-height))
                                    (> (+ (aref box 1) (aref box 3)) y0))
                          collect box)))
            (should (= (length map) (length expected)))
            (cl-loop for area in map
                     for box in expected
                     do (pcase-let ((`((rect . ((,x0 . ,ay0) . (,x1 . ,ay1))) ,id ,props) area))
                          (cl-incf areas)
                          (should (eq id 'a2ui-canvas-area))
                          (should (= x0 (aref box 0)))
                          (should (= x1 (+ (aref box 0) (aref box 2))))
                          (should (= ay0 (max 0 (- (aref box 1) y0))))
                          (should (= ay1 (min a2ui-canvas-strip-height
                                              (- (+ (aref box 1) (aref box 3)) y0))))
                          (should (eq (plist-get props 'pointer) 'hand))
                          (should (stringp (plist-get props 'help-echo)))))))
      (should (>= areas (length interactive)))
      ;; The tooltip of a Button is its label.
      (should (member "Send" (cl-loop for strip across (a2ui-canvas-view-strips view)
                                      append (mapcar (lambda (area) (plist-get (nth 2 area) 'help-echo))
                                                     (plist-get (cdar strip) :map)))))
      ;; Hover and focus change no map, so they keep every spec.
      (let ((specs (a2ui-canvas-view-test--specs view)))
        (a2ui-canvas-focus-next)
        (a2ui-canvas-render view)
        (should (equal (a2ui-canvas-view-test--specs view) specs))
        ;; A new label changes the map of the strips that show it: they
        ;; get new specs, and the other strips keep theirs.
        (let ((box (a2ui-canvas-input-test--box view "item@/items/1")))
          (a2ui-apply-message
           session (a2ui-canvas-view-test--message
                    "updateDataModel" "\"path\":\"/items/1/label\",\"value\":\"Plum\""))
          (a2ui-canvas-render view)
          (let ((changed (cl-loop for old in specs
                                  for new in (a2ui-canvas-view-test--specs view)
                                  for strip across (a2ui-canvas-view-strips view)
                                  unless (eq old new) collect (nth 1 strip))))
            (should changed)
            (dolist (y0 changed)
              (should (< y0 (+ (aref box 1) (aref box 3))))
              (should (> (+ y0 a2ui-canvas-strip-height) (aref box 1))))))))))

;;;; Mouse events over hot spots

;; Emacs puts `a2ui-canvas-area' before each mouse event over a hot
;; spot.  The wheel and the other mouse events that the canvas does
;; not use must run what they run without that prefix.

(defconst a2ui-canvas-input-test--wheel-events
  (cl-loop for base in '(wheel-up wheel-down wheel-left wheel-right)
           nconc (cl-loop for repeat in '(() (double) (triple))
                          nconc (cl-loop for mods in '(() (control) (meta) (shift) (control meta))
                                         collect (event-convert-list
                                                  (append mods repeat (list base))))))
  "The wheel events that a canvas keymap must bind after the prefix.")

(defconst a2ui-canvas-input-test--other-events
  '(mouse-2 down-mouse-2 mouse-3 down-mouse-3 C-mouse-3 S-down-mouse-1
    drag-mouse-1 double-mouse-1 triple-mouse-1 drag-mouse-3 mouse-8)
  "Mouse events the canvas does not use, which must not be undefined.")

(defun a2ui-canvas-input-test--check-area-keys (map)
  "Check the keys of keymap MAP after the `a2ui-canvas-area' prefix."
  (dolist (event a2ui-canvas-input-test--wheel-events)
    (should (eq (lookup-key map (vector 'a2ui-canvas-area event))
                #'a2ui-canvas-mouse-pass-through)))
  (dolist (event a2ui-canvas-input-test--other-events)
    (should (eq (lookup-key map (vector 'a2ui-canvas-area event) t)
                #'a2ui-canvas-mouse-pass-through)))
  ;; The canvas's own mouse keys stay as they were.
  (should (eq (lookup-key map [a2ui-canvas-area mouse-1]) #'a2ui-canvas-mouse-click))
  (should (eq (lookup-key map [a2ui-canvas-area down-mouse-1]) #'ignore))
  (should (eq (lookup-key map [a2ui-canvas-area mouse-movement]) #'a2ui-canvas-mouse-move)))

(defmacro a2ui-canvas-input-test--recording (spec &rest body)
  "Run BODY with a keymap that records the commands it runs.
SPEC is (CALLS KEYS).  KEYS is a list of key strings.  Each key runs a
command that pushes (KEY . EVENT) onto CALLS.  The keymap is active as
a minor mode keymap, as that of `pixel-scroll-precision-mode' is."
  (declare (indent 1) (debug t))
  (let ((map (make-symbol "map")))
    `(let ((,(car spec) nil)
           (,map (make-sparse-keymap)))
       (dolist (key ,(nth 1 spec))
         (keymap-set ,map key (lambda (event)
                                (interactive "e")
                                (push (cons key event) ,(car spec)))))
       (let ((minor-mode-map-alist (cons (cons t ,map) minor-mode-map-alist)))
         ,@body))))

(ert-deftest a2ui-canvas-input-area-keys ()
  ;; The canvas buffer's keymap, also with a focused field or chart,
  ;; and the base of the keymap of inline views.
  (a2ui-canvas-input-test--check-area-keys a2ui-canvas-mode-map)
  (a2ui-canvas-input-test--check-area-keys (a2ui-canvas--inline-base-map))
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-input-test--form-messages))
    (a2ui-canvas-input-test--check-area-keys (current-local-map))
    (a2ui-canvas-set-focus view "name@")
    (should a2ui-canvas-field-mode)
    (dolist (event '(wheel-down C-wheel-up S-double-wheel-down mouse-3))
      (should (eq (key-binding (vector 'a2ui-canvas-area event) t)
                  #'a2ui-canvas-mouse-pass-through)))))

(ert-deftest a2ui-canvas-input-wheel-over-control ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-input-test--form-messages))
    (let* ((xy (a2ui-canvas-input-test--centre (a2ui-canvas-input-test--box view "send@")))
           (event-of (lambda (type)
                       (a2ui-canvas-input-test--event view type (car xy) (cdr xy)))))
      ;; Over Send, each wheel event finds the pass-through command,
      ;; and that runs the command of the event without the prefix.
      (a2ui-canvas-input-test--recording
          (calls '("<wheel-down>" "<wheel-up>" "<wheel-left>" "<wheel-right>"
                   "S-<wheel-down>" "C-<wheel-up>"))
        (dolist (type '(wheel-down wheel-up wheel-left wheel-right S-wheel-down C-wheel-up))
          (let* ((event (funcall event-of type))
                 (command (key-binding (vector 'a2ui-canvas-area type) nil nil
                                       (event-start event))))
            (should (eq command #'a2ui-canvas-mouse-pass-through))
            (setq calls nil)
            (call-interactively command nil (vector event))
            (should (equal calls (list (cons (key-description (vector type)) event))))))
        ;; A double or triple event with no binding of its own runs the
        ;; plain event's command, as Emacs does next to a control.
        (dolist (type '(double-wheel-down triple-wheel-down))
          (setq calls nil)
          (a2ui-canvas-mouse-pass-through (funcall event-of type))
          (should (equal (mapcar #'car calls) '("<wheel-down>")))
          (should (eq (car (cdar calls)) 'wheel-down))
          (should (equal (cdr (cdar calls)) (cdr (funcall event-of type))))))
      ;; Without other bindings, the wheel runs what it runs in the
      ;; global map, here `mwheel-scroll'.
      (let (scrolled)
        (cl-letf (((symbol-function 'mwheel-scroll)
                   (lambda (event &rest _) (interactive (list last-input-event))
                     (push event scrolled))))
          (should (eq (key-binding [wheel-down]) #'mwheel-scroll))
          (let ((event (funcall event-of 'wheel-down)))
            (a2ui-canvas-mouse-pass-through event)
            (should (equal scrolled (list event)))))))))

(ert-deftest a2ui-canvas-input-wheel-scrolls-window ()
  ;; A long surface: a Button for each of 60 items.
  (a2ui-canvas-input-test--with-view
      (view (append (a2ui-canvas-input-test--form-messages)
                    (list (a2ui-canvas-view-test--message
                           "updateDataModel"
                           (format "\"path\":\"/items\",\"value\":[%s]"
                                   (mapconcat (lambda (i) (format "{\"label\":\"Item %d\"}" i))
                                              (number-sequence 1 60) ","))))))
    (should (> (count-lines (point-min) (point-max)) (* 2 (window-height))))
    (goto-char (point-min))
    (set-window-start (selected-window) (point-min))
    (let* ((xy (a2ui-canvas-input-test--centre
                (a2ui-canvas-input-test--box view "item@/items/0")))
           ;; wheel-down shows later text.
           (event (a2ui-canvas-input-test--event view 'wheel-down (car xy) (cdr xy))))
      (should (eq (key-binding [a2ui-canvas-area wheel-down])
                  #'a2ui-canvas-mouse-pass-through))
      (a2ui-canvas-mouse-pass-through event)
      (should (> (window-start) (point-min))))))

(ert-deftest a2ui-canvas-input-other-mouse-events ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-input-test--form-messages))
    (let* ((xy (a2ui-canvas-input-test--centre (a2ui-canvas-input-test--box view "send@")))
           (event-of (lambda (type)
                       (a2ui-canvas-input-test--event view type (car xy) (cdr xy)))))
      ;; A drag or a double click with mouse-1 is a click on the
      ;; control, as Emacs made it before the default binding.
      (dolist (type '(drag-mouse-1 double-mouse-1 triple-mouse-1))
        (should (equal (a2ui-canvas--pass-through-binding (funcall event-of type))
                       (cons #'a2ui-canvas-mouse-click
                             (cons 'mouse-1 (cdr (funcall event-of type)))))))
      ;; Another event runs its command without the prefix.
      (a2ui-canvas-input-test--recording (calls '("<mouse-3>" "<mouse-2>"))
        (a2ui-canvas-mouse-pass-through (funcall event-of 'mouse-3))
        (a2ui-canvas-mouse-pass-through (funcall event-of 'mouse-2))
        (should (equal (mapcar #'car calls) '("<mouse-2>" "<mouse-3>"))))
      ;; An event without a command does nothing, and the last command
      ;; stays as it was.
      (let ((last-command 'previous)
            (this-command 'a2ui-canvas-mouse-pass-through))
        (should-not (a2ui-canvas--pass-through-binding (funcall event-of 'S-down-mouse-9)))
        (a2ui-canvas-mouse-pass-through (funcall event-of 'S-down-mouse-9))
        (should (eq this-command 'previous))))))

(ert-deftest a2ui-canvas-input-no-undefined-mouse-events ()
  ;; Through the command loop, as Emacs reads a mouse event over a hot
  ;; spot: no event over Send runs `undefined'.
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-input-test--form-messages))
    (let* ((xy (a2ui-canvas-input-test--centre (a2ui-canvas-input-test--box view "send@")))
           (undefined nil)
           (scrolled nil)
           (clicks 0))
      ;; The global commands of mouse-2 and mouse-3 act on the
      ;; selection, so the test gives those events commands that only
      ;; record them.
      (a2ui-canvas-input-test--recording
          (calls '("<mouse-2>" "<down-mouse-2>" "<mouse-3>" "<down-mouse-3>"
                   "C-<mouse-3>" "S-<down-mouse-1>" "<drag-mouse-3>" "<mouse-8>"))
        (cl-letf (((symbol-function 'undefined)
                   (lambda () (interactive) (push (this-single-command-keys) undefined)))
                  ((symbol-function 'mwheel-scroll)
                   (lambda (event &rest _) (interactive (list last-input-event))
                     (push (car event) scrolled)))
                  ((symbol-function 'a2ui-canvas-mouse-click)
                   (lambda (_event) (interactive "e") (cl-incf clicks))))
          (dolist (type (append '(wheel-down double-wheel-down triple-wheel-down
                                             wheel-up S-wheel-down)
                                a2ui-canvas-input-test--other-events
                                '(S-down-mouse-9)))
            (execute-kbd-macro
             (vector 'a2ui-canvas-area
                     (a2ui-canvas-input-test--event view type (car xy) (cdr xy))))))
        (should-not undefined)
        (should (equal (reverse scrolled)
                       '(wheel-down wheel-down wheel-down wheel-up S-wheel-down)))
        ;; drag-mouse-1, double-mouse-1 and triple-mouse-1 click Send.
        (should (= clicks 3))
        (should (equal (reverse (mapcar #'car calls))
                       '("<mouse-2>" "<down-mouse-2>" "<mouse-3>" "<down-mouse-3>"
                         "C-<mouse-3>" "S-<down-mouse-1>" "<drag-mouse-3>" "<mouse-8>")))))))

(ert-deftest a2ui-canvas-style-default-and-palettes ()
  (should (eq (default-value 'a2ui-canvas-style) 'relay))
  (dolist (style '(relay afterburn proof-sheet))
    (let* ((a2ui-canvas-style style)
           (theme (a2ui-canvas-theme))
           (chart (plist-get theme :chart)))
      (should (equal (plist-get chart :bg)
                     (format "#%06x" (logand #xFFFFFF (plist-get theme :background)))))
      (pcase-dolist (`(,ink ,paper)
                     '((:foreground :background) (:shadow :surface) (:on-accent :accent)
                       (:warning :surface) (:success :background) (:error :background)
                       (:focus :surface)))
        (should (>= (a2ui-chart--contrast
                     (a2ui-canvas-layout--rgb (plist-get theme ink))
                     (a2ui-canvas-layout--rgb (plist-get theme paper)))
                    4.5)))
      (when (eq style 'afterburn)
        (should (= (plist-get theme :accent) #xFFFF781E))
        (should (= (plist-get theme :focus) #xFF54F9FF))
        (should (equal (car (plist-get chart :categories)) "#ff781e"))))))

(ert-deftest a2ui-canvas-style-font-lock-contrast ()
  (let* ((a2ui-canvas-style 'relay)
         (a2ui-canvas-layout--theme (a2ui-canvas-theme))
         (dark (a2ui-canvas-layout-face-attrs '(:foreground "#111111" :weight bold)))
         (light (a2ui-canvas-layout-face-attrs '(:foreground "#eeeeee"))))
    (should (eq (plist-get dark :weight) 'bold))
    (should-not (plist-get dark :colour))
    (should (= (plist-get light :colour) #xFFEEEEEE))))

(ert-deftest a2ui-canvas-style-switch-preserves-focus ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-input-test--form-messages))
    (let ((keys (a2ui-canvas-focus-keys view)))
      (a2ui-canvas-set-focus view "name@")
      (dolist (style '(relay afterburn margin proof-sheet emacs))
        (a2ui-canvas-set-style style)
        (should (timerp (a2ui-canvas-view-timer view)))
        (a2ui-canvas-render view)
        (should (equal keys (a2ui-canvas-focus-keys view)))
        (should (equal "name@" (a2ui-canvas-view-focus view)))
        (should (equal "Ada" (with-current-buffer (a2ui-canvas-view-field view) (buffer-string))))
        (let* ((theme (a2ui-canvas-view-theme view))
               (ring (cdr (car (last (a2ui-canvas--decorations view))))))
          (should (eq style (or (plist-get theme :style) 'emacs)))
          (should (= (aref ring 7) (or (plist-get theme :focus) (plist-get theme :accent))))))
      (should-error (a2ui-canvas-set-style 'unknown) :type 'user-error))))

(provide 'a2ui-canvas-input-test)
;;; a2ui-canvas-input-test.el ends here
