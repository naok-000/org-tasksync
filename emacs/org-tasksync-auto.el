;;; org-tasksync-auto.el --- Sync by itself after saves, on a timer and on focus  -*- lexical-binding: t -*-

;;; Commentary:

;; `org-tasksync-auto-sync-mode' starts `org-tasksync-sync' without a command:
;; a few seconds after a synced file is saved, every few minutes, and when a
;; frame gets focus.  The send step runs in the background, so Emacs stays
;; usable.  The mode line shows the status (docs/EMACS.md, unit 9).

;;; Code:

(require 'cl-lib)
(require 'org-tasksync)

(defcustom org-tasksync-auto-sync-delay 3
  "Seconds to wait after a save or a focus change before a sync starts.
Each further trigger restarts the wait, so a burst of saves makes one sync."
  :type 'number
  :group 'org-tasksync)

(defcustom org-tasksync-auto-sync-interval 300
  "Seconds between the syncs that a timer starts."
  :type 'number
  :group 'org-tasksync)

(defvar org-tasksync-auto--delay-timer nil
  "The timer that starts the sync after `org-tasksync-auto-sync-delay'.")

(defvar org-tasksync-auto--repeat-timer nil
  "The timer that asks for a sync every `org-tasksync-auto-sync-interval'.")

(defconst org-tasksync-auto--mode-line
  '(:eval (org-tasksync-status-string))
  "The mode-line construct that shows the status.")

(defun org-tasksync-auto--request ()
  "Start a sync after the delay.  A request that is waiting starts over."
  (when (timerp org-tasksync-auto--delay-timer)
    (cancel-timer org-tasksync-auto--delay-timer))
  (setq org-tasksync-auto--delay-timer
        (run-with-timer org-tasksync-auto-sync-delay nil
                        (lambda ()
                          (setq org-tasksync-auto--delay-timer nil)
                          (org-tasksync--start nil)))))

(defun org-tasksync-auto--synced-file-p (file)
  "Return non-nil when FILE is one of the synced files."
  (let ((inhibit-message t) (message-log-max nil))
    (cl-member file (org-tasksync-org-files) :test #'file-equal-p)))

(defun org-tasksync-auto--after-save ()
  "Request a sync when a synced file was saved by someone other than the sync."
  (when (and (not org-tasksync--saving)
             buffer-file-name
             (org-tasksync-auto--synced-file-p buffer-file-name))
    (org-tasksync-auto--request)))

(defun org-tasksync-auto--focus ()
  "Request a sync when a frame has gained focus."
  (when (cl-some (lambda (frame) (eq (frame-focus-state frame) t)) (frame-list))
    (org-tasksync-auto--request)))

;;;###autoload
(define-minor-mode org-tasksync-auto-sync-mode
  "Sync org TODOs by themselves: after a save, on a timer and on focus."
  :global t
  :group 'org-tasksync
  (when (timerp org-tasksync-auto--delay-timer) (cancel-timer org-tasksync-auto--delay-timer))
  (when (timerp org-tasksync-auto--repeat-timer) (cancel-timer org-tasksync-auto--repeat-timer))
  (setq org-tasksync-auto--delay-timer nil org-tasksync-auto--repeat-timer nil)
  (remove-hook 'after-save-hook #'org-tasksync-auto--after-save)
  (remove-function after-focus-change-function #'org-tasksync-auto--focus)
  (setq global-mode-string (delete org-tasksync-auto--mode-line global-mode-string))
  (when org-tasksync-auto-sync-mode
    (add-hook 'after-save-hook #'org-tasksync-auto--after-save)
    (add-function :after after-focus-change-function #'org-tasksync-auto--focus)
    (setq global-mode-string
          (append (if (listp global-mode-string) global-mode-string (list global-mode-string))
                  (list org-tasksync-auto--mode-line)))
    (setq org-tasksync-auto--repeat-timer
          (run-with-timer org-tasksync-auto-sync-interval org-tasksync-auto-sync-interval
                          (lambda () (org-tasksync--start nil))))
    (org-tasksync--start nil)))

(provide 'org-tasksync-auto)
;;; org-tasksync-auto.el ends here
