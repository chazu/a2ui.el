;;; a2ui-canvas-widgets-test.el --- Tests for the input widgets on canvas surfaces -*- lexical-binding: t; -*-

;;; Commentary:

;; The canvas counterparts of the interaction tests of
;; test/a2ui-vui-test.el for ChoicePicker, Slider, DateTimeInput,
;; Tabs, Modal, Image and the media links (story R7 of
;; docs/canvas-renderer.md).  They run without the native module and
;; without a display, with the stubs of test/a2ui-canvas-view-test.el.
;; Each test presses a control by focusing its key and running the
;; command its key binds, so the keys and the focus are tested too.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'a2ui)
(require 'a2ui-canvas)
(require 'a2ui-canvas-view-test)
(require 'a2ui-canvas-input-test)
;; Loaded now, so that loading it later does not undo a stub.
(require 'org)

(defun a2ui-canvas-widgets-test--press (view key &optional command)
  "Focus KEY of VIEW and run COMMAND (default RET's), then render VIEW.
The render does at once what the zero-delay timer would do."
  (a2ui-canvas-set-focus view key)
  (should (equal (a2ui-canvas-view-focus view) key))
  (funcall (or command #'a2ui-canvas-activate))
  (a2ui-canvas-render view))

(defun a2ui-canvas-widgets-test--texts (view)
  "Return the strings of the text ops of VIEW's last layout."
  (cl-loop for (_box . op) across (plist-get (a2ui-canvas-view-layout view) :ops)
           when (memq (aref op 0) '(text rich)) collect (aref op 6)))

(defun a2ui-canvas-widgets-test--surface-messages (components &optional data)
  "Return the messages of surface \"s\" with COMPONENTS and DATA, JSON strings."
  (delq nil
        (list (a2ui-canvas-view-test--message
               "createSurface" (format "\"catalogId\":%S" a2ui-basic-catalog-id))
              (a2ui-canvas-view-test--message "updateComponents" (concat "\"components\":" components))
              (and data (a2ui-canvas-view-test--message "updateDataModel" (concat "\"value\":" data))))))

;;;; ChoicePicker

(ert-deftest a2ui-canvas-widgets-choice-picker-single ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-input-test--catalog "ChoicePicker"))
    (let ((surface (a2ui-session-surface session "s"))
          (asked nil))
      ;; The menu shows the chosen option's label.
      (should (member "Large" (a2ui-canvas-widgets-test--texts view)))
      (should (member "Choose…" (a2ui-canvas-widgets-test--texts view)))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (prompt collection &rest _)
                   (setq asked (list prompt (all-completions "" collection)))
                   "Small")))
        (a2ui-canvas-widgets-test--press view "single@"))
      (should (equal asked '("Size: " ("Small" "Large"))))
      (should (equal (a2ui-get surface "/size") ["s"]))
      (should (member "Small" (a2ui-canvas-widgets-test--texts view)))
      ;; Down chooses the next option, and stops at the last.
      (a2ui-canvas-widgets-test--press view "single@" #'a2ui-canvas-down)
      (should (equal (a2ui-get surface "/size") ["l"]))
      (a2ui-canvas-widgets-test--press view "single@" #'a2ui-canvas-down)
      (should (equal (a2ui-get surface "/size") ["l"]))
      (a2ui-canvas-widgets-test--press view "single@" #'a2ui-canvas-up)
      (should (equal (a2ui-get surface "/size") ["s"]))
      ;; A click opens the menu too.
      (let ((centre (a2ui-canvas-input-test--centre (a2ui-canvas-input-test--box view "none@")))
            (asked nil))
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (prompt &rest _) (setq asked prompt) "Red")))
          (a2ui-canvas-mouse-click (a2ui-canvas-input-test--event
                                    view 'mouse-1 (car centre) (cdr centre))))
        (should (equal asked "Colour: "))
        (should (equal (a2ui-get surface "/colour") ["r"])))
      (should-not (a2ui-canvas-input-test--actions)))))

(ert-deftest a2ui-canvas-widgets-choice-picker-multiple ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-input-test--catalog "ChoicePicker"))
    (let ((surface (a2ui-session-surface session "s")))
      (a2ui-canvas-widgets-test--press view "multi@/olives")
      (should (equal (a2ui-get surface "/toppings") ["cheese" "olives" "basil"]))
      (a2ui-canvas-widgets-test--press view "multi@/cheese" #'a2ui-canvas-press)
      (should (equal (a2ui-get surface "/toppings") ["olives" "basil"]))
      ;; Chips work the same, by click.
      (let ((centre (a2ui-canvas-input-test--centre (a2ui-canvas-input-test--box view "chips@/u"))))
        (a2ui-canvas-mouse-click (a2ui-canvas-input-test--event view 'mouse-1 (car centre) (cdr centre))))
      (should (equal (a2ui-get surface "/tags") ["u" "l"]))
      (should (equal (a2ui-canvas-view-focus view) "chips@/u"))
      ;; A selected chip is filled with the accent colour.
      (a2ui-canvas-render view)
      (let ((accent (plist-get (a2ui-canvas-view-theme view) :accent))
            (box (a2ui-canvas-input-test--box view "chips@/u")))
        (should (cl-loop for (b . op) across (plist-get (a2ui-canvas-view-layout view) :ops)
                         thereis (and (equal b box) (eq (aref op 0) 'rrect)
                                      (eql (aref op 6) accent)))))
      ;; The arrows move between the options of one picker.
      (a2ui-canvas-set-focus view "multi@/cheese")
      (a2ui-canvas-down)
      (should (equal (a2ui-canvas-view-focus view) "multi@/olives"))
      (a2ui-canvas-right)
      (a2ui-canvas-right)
      (should (equal (a2ui-canvas-view-focus view) "multi@/basil"))
      (a2ui-canvas-up)
      (should (equal (a2ui-canvas-view-focus view) "multi@/olives"))
      (should-not (a2ui-canvas-input-test--actions)))))

(ert-deftest a2ui-canvas-widgets-choice-picker-filter ()
  (a2ui-canvas-input-test--with-view
      (view (a2ui-canvas-widgets-test--surface-messages
             "[{\"id\":\"root\",\"component\":\"ChoicePicker\",\"label\":\"Fruit\",\"variant\":\"multipleSelection\",\"filterable\":true,
                \"options\":[{\"label\":\"Apple\",\"value\":\"a\"},{\"label\":\"Pear\",\"value\":\"p\"},{\"label\":\"Grape\",\"value\":\"g\"}],
                \"value\":{\"path\":\"/fruit\"}}]"))
    (should (equal (a2ui-canvas-focus-keys view)
                   '("root@/filter" "root@/a" "root@/p" "root@/g")))
    (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "P")))
      (a2ui-canvas-widgets-test--press view "root@/filter"))
    ;; The filter ignores case, and keeps the options that match.
    (should (equal (a2ui-canvas-focus-keys view) '("root@/filter" "root@/a" "root@/p" "root@/g")))
    (cl-letf (((symbol-function 'read-string) (lambda (&rest _) " ap ")))
      (a2ui-canvas-widgets-test--press view "root@/filter"))
    (should (equal (a2ui-canvas-focus-keys view) '("root@/filter" "root@/a" "root@/g")))
    (should (member "ap" (a2ui-canvas-widgets-test--texts view)))
    (should-not (member "Pear" (a2ui-canvas-widgets-test--texts view)))))

;;;; Slider

(ert-deftest a2ui-canvas-widgets-slider ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-input-test--catalog "Slider"))
    (let ((surface (a2ui-session-surface session "s")))
      (a2ui-canvas-widgets-test--press view "int@+")
      (should (equal (a2ui-get surface "/volume") 8))
      ;; The arrows step it with focus on the track.
      (a2ui-canvas-widgets-test--press view "int@" #'a2ui-canvas-left)
      (should (equal (a2ui-get surface "/volume") 7))
      (a2ui-canvas-widgets-test--press view "int@" #'a2ui-canvas-up)
      (should (equal (a2ui-get surface "/volume") 8))
      (a2ui-canvas-widgets-test--press view "int@" #'a2ui-canvas-down)
      (should (equal (a2ui-get surface "/volume") 7))
      ;; RET on the track asks for a value, clamped to the range.
      (cl-letf (((symbol-function 'read-number) (lambda (&rest _) 99)))
        (a2ui-canvas-widgets-test--press view "int@"))
      (should (equal (a2ui-get surface "/volume") 10))
      (a2ui-canvas-widgets-test--press view "dec@+")
      (should (= (a2ui-get surface "/opacity") 0.3))
      (a2ui-canvas-widgets-test--press view "dec@-" #'a2ui-canvas-press)
      (should (= (a2ui-get surface "/opacity") 0.25))
      (should (member "0.25" (a2ui-canvas-widgets-test--texts view)))
      (should-not (a2ui-canvas-input-test--actions)))))

(ert-deftest a2ui-canvas-widgets-slider-click-sets-value ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-input-test--catalog "Slider"))
    (let* ((surface (a2ui-session-surface session "s"))
           (track (a2ui-canvas-input-test--box view "int@"))
           (y (cdr (a2ui-canvas-input-test--centre track)))
           (click (lambda (x)
                    (a2ui-canvas-mouse-click (a2ui-canvas-input-test--event view 'mouse-1 x y))
                    (a2ui-canvas-render view)
                    (a2ui-get surface "/volume"))))
      (should (equal (funcall click (aref track 0)) 0))
      (should (equal (a2ui-canvas-view-focus view) "int@"))
      (should (equal (funcall click (+ (aref track 0) (aref track 2) -1)) 10))
      (should (equal (funcall click (car (a2ui-canvas-input-test--centre track))) 5))
      ;; The thumb follows the value.
      (let* ((node (gethash "int@" (a2ui-canvas-view-nodes view)))
             (r (a2ui-canvas-layout--metric :slider-thumb))
             (thumb (cl-loop for (box . op) across (plist-get (a2ui-canvas-view-layout view) :ops)
                             when (and (equal box track) (eq (aref op 0) 'rrect) (eql (aref op 5) r))
                             return op)))
        (should (equal (a2ui-canvas-layout--prop node :value) 5))
        (should (< (abs (- (+ (aref thumb 1) r) (car (a2ui-canvas-input-test--centre track)))) 2)))
      ;; A decimal slider snaps to twentieths.
      (let ((dec (a2ui-canvas-input-test--box view "dec@")))
        (a2ui-canvas-mouse-click (a2ui-canvas-input-test--event
                                  view 'mouse-1 (car (a2ui-canvas-input-test--centre dec))
                                  (cdr (a2ui-canvas-input-test--centre dec))))
        (should (= (a2ui-get surface "/opacity") 0.5))))))

;;;; DateTimeInput

(ert-deftest a2ui-canvas-widgets-date-time-input ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-input-test--catalog "DateTimeInput"))
    (let ((surface (a2ui-session-surface session "s"))
          (picked (encode-time '(0 45 9 3 3 2026 nil -1 nil)))
          (with-time nil))
      (should (member "Pick…" (a2ui-canvas-widgets-test--texts view)))
      (cl-letf (((symbol-function 'org-read-date)
                 (lambda (time-p &rest _) (push time-p with-time) picked)))
        (a2ui-canvas-widgets-test--press view "date@")
        (a2ui-canvas-widgets-test--press view "time@")
        (let ((centre (a2ui-canvas-input-test--centre (a2ui-canvas-input-test--box view "dt@"))))
          (a2ui-canvas-mouse-click (a2ui-canvas-input-test--event view 'mouse-1 (car centre) (cdr centre)))))
      (should (equal (reverse with-time) '(nil t t)))
      (should (equal (a2ui-get surface "/day") "2026-03-03"))
      (should (equal (a2ui-get surface "/alarm") "09:45:00"))
      (should (equal (a2ui-get surface "/meeting") "2026-03-03T09:45:00"))
      (a2ui-canvas-render view)
      (should (member (format-time-string "%a %b %-d, %Y" picked)
                      (a2ui-canvas-widgets-test--texts view))))))

(ert-deftest a2ui-canvas-widgets-date-time-input-range ()
  (a2ui-canvas-input-test--with-view
      (view (a2ui-canvas-widgets-test--surface-messages
             "[{\"id\":\"root\",\"component\":\"DateTimeInput\",\"enableDate\":true,\"min\":\"2026-01-01\",\"max\":\"2026-12-31\",\"value\":{\"path\":\"/d\"}}]"))
    (let ((surface (a2ui-session-surface session "s")))
      (cl-letf (((symbol-function 'org-read-date)
                 (lambda (&rest _) (encode-time '(0 0 12 1 1 2027 nil -1 nil)))))
        (a2ui-canvas-widgets-test--press view "root@"))
      (should-not (a2ui-get surface "/d")))))

;;;; Tabs

(ert-deftest a2ui-canvas-widgets-tabs-switch ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-input-test--catalog "Tabs"))
    (let ((texts (lambda () (a2ui-canvas-widgets-test--texts view))))
      (should (member "The first tab is selected at first." (funcall texts)))
      (should-not (member "Name:" (funcall texts)))
      ;; RET on a title shows its child; the title came from the data.
      (a2ui-canvas-widgets-test--press view "root@/tab/1")
      (should (member "Details" (funcall texts)))
      (should (member "Name:" (funcall texts)))
      (should (member "Ada" (funcall texts)))
      (should-not (member "The first tab is selected at first." (funcall texts)))
      ;; The field of the shown tab takes focus in turn.
      (should (equal (a2ui-canvas-focus-keys view)
                     '("root@/tab/0" "root@/tab/1" "root@/tab/2" "details@")))
      ;; The selected title has the accent bar under it.
      (let ((box (a2ui-canvas-input-test--box view "root@/tab/1"))
            (accent (plist-get (a2ui-canvas-view-theme view) :accent)))
        (should (cl-loop for (_b . op) across (plist-get (a2ui-canvas-view-layout view) :ops)
                         thereis (and (eq (aref op 0) 'rect) (eql (aref op 5) accent)
                                      (= (aref op 1) (aref box 0))))))
      ;; Right moves on and takes the focus along, wrapping at the end.
      (a2ui-canvas-right)
      (should (equal (a2ui-canvas-view-focus view) "root@/tab/2"))
      (should (member "Only one tab's child is drawn." (funcall texts)))
      (a2ui-canvas-right)
      (should (equal (a2ui-canvas-view-focus view) "root@/tab/0"))
      (should (member "The first tab is selected at first." (funcall texts)))
      (a2ui-canvas-left)
      (should (equal (a2ui-canvas-view-focus view) "root@/tab/2"))
      ;; A click on a title shows it.
      (let ((centre (a2ui-canvas-input-test--centre (a2ui-canvas-input-test--box view "root@/tab/1"))))
        (a2ui-canvas-mouse-click (a2ui-canvas-input-test--event view 'mouse-1 (car centre) (cdr centre))))
      (should (member "Ada" (funcall texts)))
      ;; Switching tabs is view state: nothing goes to the agent.
      (should-not (a2ui-canvas-input-test--actions)))))

;;;; Modal

(defun a2ui-canvas-widgets-test--card-texts (view)
  "Return the strings of the text ops inside VIEW's open Modal card."
  (let ((card (a2ui-canvas-node-box (plist-get (a2ui-canvas-view-layout view) :modal))))
    (cl-loop for (box . op) across (plist-get (a2ui-canvas-view-layout view) :ops)
             when (and (memq (aref op 0) '(text rich))
                       (>= (aref box 0) (aref card 0)) (>= (aref box 1) (aref card 1))
                       (<= (+ (aref box 1) (aref box 3)) (+ (aref card 1) (aref card 3))))
             collect (aref op 6))))

(ert-deftest a2ui-canvas-widgets-modal-opens-and-binds ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-input-test--catalog "Modal"))
    (let ((surface (a2ui-session-surface session "s"))
          (buffers (a2ui-canvas-input-test--buffers)))
      (should-not (member "Name:" (a2ui-canvas-widgets-test--texts view)))
      (a2ui-canvas-widgets-test--press view "open@")
      ;; The trigger opens the modal in the canvas and sends nothing.
      (should-not (a2ui-canvas-input-test--actions))
      (should (equal (a2ui-canvas-input-test--buffers) buffers))
      (let* ((layout (a2ui-canvas-view-layout view))
             (card (plist-get layout :modal))
             (scrim (aref (plist-get layout :ops)
                          (cl-position-if (lambda (e) (equal (car e) (vector 0 0 (plist-get layout :width)
                                                                             (plist-get layout :height))))
                                          (plist-get layout :ops)))))
        (should card)
        (should (member "Name:" (a2ui-canvas-widgets-test--card-texts view)))
        ;; The scrim covers the whole surface, under a centred card.
        (should (equal (cdr scrim) (vector 'rect 0 0 (plist-get layout :width) (plist-get layout :height)
                                           (plist-get a2ui-canvas-layout-default-theme :scrim))))
        (let ((box (a2ui-canvas-node-box card)))
          (should (<= (abs (- (aref box 0) (- (plist-get layout :width) (aref box 0) (aref box 2)))) 1)))
        ;; Focus is in the card and stays there.
        (should (equal (a2ui-canvas-focus-keys view) '("name@" "save@" "modal@/close")))
        (should (equal (a2ui-canvas-view-focus view) "name@"))
        (dotimes (_ 3) (a2ui-canvas-focus-next))
        (should (equal (a2ui-canvas-view-focus view) "name@")))
      ;; The content edits the data model, and its Button sends its action.
      (a2ui-render-write surface "/name" "Grace")
      (a2ui-canvas-render view)
      (should (member "Grace" (a2ui-canvas-widgets-test--card-texts view)))
      (a2ui-canvas-widgets-test--press view "save@")
      (let ((action (car (a2ui-canvas-input-test--actions))))
        (should (equal (gethash "name" action) "save"))
        (should (equal (gethash "name" (gethash "context" action)) "Grace")))
      ;; An agent's update shows in the open modal.
      (a2ui-apply-message session "{\"version\":\"v0.9\",\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"save_l\",\"component\":\"Text\",\"text\":\"Saved\"}]}}")
      (a2ui-canvas-render view)
      (should (member "Saved" (a2ui-canvas-widgets-test--card-texts view)))
      ;; The close button closes it, and focus goes back to the trigger.
      (a2ui-canvas-widgets-test--press view "modal@/close")
      (should-not (a2ui-canvas-view-modal view))
      (should-not (plist-get (a2ui-canvas-view-layout view) :modal))
      (should (equal (a2ui-canvas-view-focus view) "open@"))
      (should (equal (a2ui-canvas-focus-keys view) '("open@" "other@/open"))))))

(ert-deftest a2ui-canvas-widgets-modal-other-trigger ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-input-test--catalog "Modal"))
    (a2ui-canvas-widgets-test--press view "other@/open")
    (should (member "A modal whose trigger is not a Button."
                    (a2ui-canvas-widgets-test--card-texts view)))
    ;; A click on the scrim, outside the card, closes it.
    (a2ui-canvas-mouse-click (a2ui-canvas-input-test--event view 'mouse-1 2 2))
    (should-not (a2ui-canvas-view-modal view))
    (should-not (a2ui-canvas-input-test--actions))))

(ert-deftest a2ui-canvas-widgets-modal-per-item ()
  ;; A Modal templated over a list shows the item whose trigger was pressed.
  (a2ui-canvas-input-test--with-view
      (view (a2ui-canvas-widgets-test--surface-messages
             (concat "[{\"id\":\"root\",\"component\":\"List\",\"children\":{\"path\":\"/people\",\"componentId\":\"modal\"}},"
                     "{\"id\":\"modal\",\"component\":\"Modal\",\"trigger\":\"open\",\"content\":\"who\"},"
                     "{\"id\":\"open_l\",\"component\":\"Text\",\"text\":{\"path\":\"name\"}},"
                     "{\"id\":\"open\",\"component\":\"Button\",\"child\":\"open_l\",\"action\":{\"event\":{\"name\":\"open\"}}},"
                     "{\"id\":\"who\",\"component\":\"Text\",\"text\":{\"path\":\"name\"}}]")
             "{\"people\":[{\"name\":\"Alice\"},{\"name\":\"Bob\"}]}"))
    (dolist (item '(("/people/0" . "Alice") ("/people/1" . "Bob")))
      (a2ui-canvas-widgets-test--press view (concat "open@" (car item)))
      (should (equal (a2ui-canvas-widgets-test--card-texts view) (list (cdr item) "✕")))
      (a2ui-canvas-close-modal))
    (should-not (a2ui-canvas-input-test--actions))))

(ert-deftest a2ui-canvas-widgets-modal-goes-with-its-component ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-input-test--catalog "Modal"))
    (a2ui-canvas-widgets-test--press view "open@")
    (should (a2ui-canvas-view-modal view))
    ;; The agent replaces the Modal with a Text: the card goes.
    (a2ui-apply-message session "{\"version\":\"v0.9\",\"updateComponents\":{\"surfaceId\":\"s\",\"components\":[{\"id\":\"modal\",\"component\":\"Text\",\"text\":\"gone\"}]}}")
    (a2ui-canvas-render view)
    (should-not (a2ui-canvas-view-modal view))
    (should-not (plist-get (a2ui-canvas-view-layout view) :modal))))

;;;; Media and images

(ert-deftest a2ui-canvas-widgets-media-links-ask-first ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-input-test--catalog "Video"))
    (let ((opened nil) (asked nil))
      (should (equal (a2ui-canvas-focus-keys view) '("v@")))
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (prompt) (setq asked prompt) t))
                (browse-url-browser-function (lambda (url &rest _) (setq opened url))))
        (a2ui-canvas-widgets-test--press view "v@"))
      (should (string-match-p "example.com/clip.mp4" asked))
      (should (equal opened "https://example.com/clip.mp4"))
      (should-not (a2ui-canvas-input-test--actions))))
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-input-test--catalog "AudioPlayer"))
    (should (equal (cl-subseq (a2ui-canvas-widgets-test--texts view) 0 2) '("♪ Episode 1" "♪ Audio")))))

(defconst a2ui-canvas-widgets-test--png "\x89PNG\r\n\x1a\n\0\0\0\rIHDR"
  "The start of a PNG file, enough for `image-type-from-data'.")

(defmacro a2ui-canvas-widgets-test--with-decoder (&rest body)
  "Run BODY with the module's image functions faked.
Any bytes decode to a 400 by 200 image whose handle is the symbol
`fake-image'."
  `(cl-letf (((symbol-function 'a2ui-canvas-image) (lambda (_bytes) 'fake-image))
             ((symbol-function 'a2ui-canvas-image-size) (lambda (_h) '(400 . 200))))
     (clrhash a2ui-canvas--images)
     (clrhash a2ui-vui--images)
     (unwind-protect (progn ,@body)
       (clrhash a2ui-canvas--images)
       (clrhash a2ui-vui--images))))

(defun a2ui-canvas-widgets-test--image (url &optional variant)
  "Return the messages of a surface showing an Image of URL and VARIANT."
  (a2ui-canvas-widgets-test--surface-messages
   (format "[{\"id\":\"root\",\"component\":\"Image\",\"url\":%S,\"description\":\"Logo\"%s}]"
           url (if variant (format ",\"variant\":%S" variant) ""))))

(defun a2ui-canvas-widgets-test--image-op (view)
  "Return the image op of VIEW's layout, or nil."
  (cl-loop for (_box . op) across (plist-get (a2ui-canvas-view-layout view) :ops)
           when (eq (aref op 0) 'image) return op))

(ert-deftest a2ui-canvas-widgets-image-data-url ()
  (a2ui-canvas-widgets-test--with-decoder
   (a2ui-canvas-input-test--with-view
       (view (a2ui-canvas-widgets-test--image
              (concat "data:image/png;base64," (base64-encode-string a2ui-canvas-widgets-test--png))))
     ;; The picture keeps its aspect ratio, at most the variant's height.
     (should (equal (a2ui-canvas-widgets-test--image-op view)
                    [image 12 12 400 200 fake-image 4]))
     (should-not (a2ui-canvas-focus-keys view))))
  (a2ui-canvas-widgets-test--with-decoder
   (a2ui-canvas-input-test--with-view
       (view (a2ui-canvas-widgets-test--image
              (concat "data:image/png;base64," (base64-encode-string a2ui-canvas-widgets-test--png))
              "avatar"))
     (should (equal (a2ui-canvas-widgets-test--image-op view)
                    [image 12 12 80 40 fake-image 20.0]))))
  ;; Bytes over the size limit are not decoded: a link shows.
  (a2ui-canvas-widgets-test--with-decoder
   (let ((a2ui-vui-image-max-bytes 4))
     (a2ui-canvas-input-test--with-view
         (view (a2ui-canvas-widgets-test--image
                (concat "data:image/png;base64," (base64-encode-string a2ui-canvas-widgets-test--png))))
       (should-not (a2ui-canvas-widgets-test--image-op view))
       (should (equal (a2ui-canvas-focus-keys view) '("root@")))))))

(ert-deftest a2ui-canvas-widgets-image-asks-before-fetching ()
  (a2ui-canvas-widgets-test--with-decoder
   (a2ui-canvas-input-test--with-view (view (a2ui-canvas-widgets-test--image "https://example.com/logo.png"))
     (should (equal (a2ui-canvas-focus-keys view) '("root@" "root@/show")))
     (should (member "▣ Logo" (a2ui-canvas-widgets-test--texts view)))
     (should-not (a2ui-canvas-widgets-test--image-op view))
     (let ((fetched nil) (asked nil))
       (cl-letf (((symbol-function 'y-or-n-p) (lambda (prompt) (setq asked prompt) t))
                 ((symbol-function 'url-retrieve)
                  (lambda (url callback &rest _)
                    (setq fetched url)
                    (with-current-buffer (generate-new-buffer " *http*")
                      (insert "HTTP/1.1 200 OK\r\nContent-Type: image/png\r\n\r\n"
                              a2ui-canvas-widgets-test--png)
                      (funcall callback nil)))))
         (a2ui-canvas-widgets-test--press view "root@/show"))
       (should (string-match-p "example.com/logo.png" asked))
       (should (equal fetched "https://example.com/logo.png"))
       ;; The canvas shows the fetched picture.
       (should (equal (a2ui-canvas-widgets-test--image-op view) [image 12 12 400 200 fake-image 4]))))))

(ert-deftest a2ui-canvas-widgets-image-allowed-host-and-links ()
  (a2ui-canvas-widgets-test--with-decoder
   ;; An allowed host is fetched without asking; a failure leaves the link.
   (let ((a2ui-vui-image-hosts '("img.example.com"))
         (fetched nil))
     (cl-letf (((symbol-function 'url-retrieve)
                (lambda (url callback &rest _)
                  (setq fetched url)
                  (with-current-buffer (generate-new-buffer " *http*")
                    (funcall callback '(:error (error http 404)))))))
       (a2ui-canvas-input-test--with-view (view (a2ui-canvas-widgets-test--image "https://img.example.com/a.png"))
         (should (equal fetched "https://img.example.com/a.png"))
         (a2ui-canvas-render view)
         (should (equal (a2ui-canvas-focus-keys view) '("root@")))
         (should (member "▣ Logo" (a2ui-canvas-widgets-test--texts view))))))
   ;; With inline images off, only the link.
   (let ((a2ui-vui-inline-images nil))
     (a2ui-canvas-input-test--with-view (view (a2ui-canvas-widgets-test--image "https://example.com/logo.png"))
       (should (equal (a2ui-canvas-focus-keys view) '("root@")))))))

(ert-deftest a2ui-canvas-widgets-image-arrival-renders ()
  (a2ui-canvas-input-test--with-view (view (a2ui-canvas-widgets-test--image "https://example.com/logo.png"))
    (should-not (a2ui-canvas-view-timer view))
    (a2ui-canvas--image-arrived (a2ui-session-surface session "s"))
    (should (a2ui-canvas-view-timer view))))

(provide 'a2ui-canvas-widgets-test)
;;; a2ui-canvas-widgets-test.el ends here
