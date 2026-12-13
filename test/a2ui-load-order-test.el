;;; a2ui-load-order-test.el --- Each entry point works when loaded alone -*- lexical-binding: t; -*-

;;; Commentary:

;; A user can load one adapter, such as a2ui-agent-shell, before
;; anything loads a2ui.el.  The hosts it makes must still have the
;; renderer attached and offer the Emacs catalog.  These tests start a
;; clean batch Emacs that loads only that one file, because the test
;; Emacs has every file loaded already.

;;; Code:

(require 'ert)

(defconst a2ui-load-order-test--root
  (file-name-directory
   (directory-file-name (file-name-directory (or load-file-name buffer-file-name))))
  "The directory of the a2ui sources.")

(defconst a2ui-load-order-test--json
  "{\"surfaceId\":\"s\",\"components\":[{\"id\":\"root\",\"component\":\"Column\",\"children\":[\"t\",\"p\"]},{\"id\":\"t\",\"component\":\"Text\",\"text\":\"Copying\"},{\"id\":\"p\",\"component\":\"Progress\",\"value\":0.5}]}"
  "render_a2ui arguments with a Progress, which only the Emacs catalog has.")

(defun a2ui-load-order-test--run (feature hook make-host)
  "Load only FEATURE in a clean Emacs and draw a surface on a new host.
MAKE-HOST is a form that returns the host the way the entry point
makes it.  HOOK is the hook that announces the new session.  Return a
plist: :attached, :catalogs, :result and :shown."
  (let* ((vui (file-name-directory (locate-library "vui")))
         (script
          `(progn
             (setq load-prefer-newer t)
             (require ',feature)
             ;; `a2ui-vui-auto-show' is t by default.  Do not bind it
             ;; here: --eval binds it lexically before a2ui-vui loads.
             (let* ((shown nil)
                    (result nil)
                    (host ,make-host)
                    (session (a2ui-tools-host-session host)))
               ;; Record the display call, and draw nothing.
               (cl-letf (((symbol-function 'a2ui-show-surface)
                          (lambda (_session id) (push id shown))))
                 (a2ui-tools-call host "render_a2ui" (a2ui-json-parse ,a2ui-load-order-test--json)
                                  (lambda (r) (setq result r))))
               (princ (format "\nA2UI-RESULT:%S\n"
                              (list :attached (and (memq 'a2ui-vui-attach ,hook) t)
                                    :catalogs (a2ui-session-catalog-ids session)
                                    :result result
                                    :shown shown)))
               (kill-emacs 0))))
         (default-directory (make-temp-file "a2ui-load-order" t)))
    (unwind-protect
        (with-temp-buffer
          (let ((status (call-process (expand-file-name invocation-name invocation-directory)
                                      nil t nil "-Q" "--batch"
                                      "-L" a2ui-load-order-test--root "-L" vui
                                      "--eval" (prin1-to-string script))))
            (goto-char (point-min))
            (unless (and (eql status 0) (search-forward "\nA2UI-RESULT:" nil t))
              (ert-fail (list "The batch Emacs failed" status
                              (substring (buffer-string) (max 0 (- (buffer-size) 1500))))))
            (read (current-buffer))))
      (delete-directory default-directory t))))

(defun a2ui-load-order-test--check (outcome)
  "Check OUTCOME of `a2ui-load-order-test--run'."
  (should (plist-get outcome :attached))
  (should (member "https://github.com/chazu/a2ui.el/catalogs/emacs/v0.1"
                  (plist-get outcome :catalogs)))
  (should (string-match-p "shown" (plist-get outcome :result)))
  ;; The stub shows nothing, so each later message asks again.
  (should (member "s" (plist-get outcome :shown))))

(ert-deftest a2ui-load-order-agent-shell ()
  (a2ui-load-order-test--check
   (a2ui-load-order-test--run
    'a2ui-agent-shell 'a2ui-tools-host-functions
    '(with-current-buffer (generate-new-buffer "*agent-shell test*")
       (let ((url (a2ui-agent-shell-url)))
         (gethash (car (last (split-string url "/"))) a2ui-mcp--hosts))))))

(ert-deftest a2ui-load-order-mcp ()
  (a2ui-load-order-test--check
   (a2ui-load-order-test--run
    'a2ui-mcp 'a2ui-tools-host-functions
    '(progn (a2ui-mcp-start) a2ui-mcp-host))))

(ert-deftest a2ui-load-order-gptel ()
  (a2ui-load-order-test--check
   (a2ui-load-order-test--run
    'a2ui-gptel 'a2ui-tools-host-functions
    '(with-current-buffer (generate-new-buffer "*gptel test*")
       (a2ui-gptel-host)))))

(ert-deftest a2ui-load-order-agui ()
  (a2ui-load-order-test--check
   (a2ui-load-order-test--run
    'a2ui-agui 'a2ui-agui-session-functions
    '(a2ui-agui-agent-host (a2ui-agui-create "test" nil)))))

(provide 'a2ui-load-order-test)
;;; a2ui-load-order-test.el ends here
