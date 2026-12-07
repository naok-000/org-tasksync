;;; org-tasksync-auto-test.el --- Tests for the background sync  -*- lexical-binding: t -*-

;;; Commentary:

;; Each test of the base rule matches a broken variant of model/autosync, and
;; fails when the code breaks that rule.

;;; Code:

(require 'ert)
(require 'org-tasksync-auto)
(require 'org-tasksync-world)

(defmacro org-tasksync-auto-test--counting (var &rest body)
  "Run BODY with VAR counting the syncs that start.
A sync starting shows as the status becoming `(syncing)'."
  (declare (indent 1))
  `(let* ((,var 0)
          (watcher (lambda (_symbol new operation _where)
                     (when (and (eq operation 'set) (equal new '(syncing)))
                       (cl-incf ,var)))))
     (add-variable-watcher 'org-tasksync-status watcher)
     (unwind-protect (progn ,@body)
       (remove-variable-watcher 'org-tasksync-status watcher))))

(defmacro org-tasksync-auto-test--with-mode (&rest body)
  "Run BODY with the auto-sync mode on, a short delay and no timer interval."
  (declare (indent 0))
  `(let ((org-tasksync-auto-sync-delay 0.05)
         (org-tasksync-auto-sync-interval 3600))
     (unwind-protect (progn ,@body)
       (org-tasksync-auto-sync-mode -1))))

(defun org-tasksync-auto-test--quiet-wait ()
  "Wait for the sync and for the syncs that the mode starts after it."
  (org-tasksync-test--quiet
   (lambda ()
     (sleep-for 0.3)
     (org-tasksync-wait)
     (sleep-for 0.3)
     (org-tasksync-wait))))

(defun org-tasksync-auto-test--title-values ()
  "Return the values of the title events in the store, in store order."
  (mapcar #'org-tasksync-event-value (org-tasksync-test--events 'title)))

;;; The base rule: broken variants of model/autosync

(ert-deftest org-tasksync-auto-an-edit-before-a-refused-write-and-the-next-edit-do-not-conflict ()
  "Model variant `stale-base': the two edits of one user showed as a conflict."
  (org-tasksync-test--with-two
    (org-tasksync-test--as mac
      (org-tasksync-test--edit "todo.org" "TODO Write" "TODO Write 1" t)
      (org-tasksync-test--quiet
       (lambda ()
         (org-tasksync-sync)
         (org-tasksync-test--edit "todo.org" "Write 1" "Write 2")
         (org-tasksync-wait)))
      (should (string-match-p "Write 1\n" (org-tasksync-test--slurp (org-tasksync-test--file "todo.org"))))
      (with-current-buffer (find-buffer-visiting (org-tasksync-test--file "todo.org"))
        (let ((inhibit-message t)) (save-buffer)))
      (org-tasksync-test--sync)
      (should-not (org-tasksync-test--conflicts 'title))
      (should-not (string-match-p ":CONFLICT:" (org-tasksync-test--slurp (org-tasksync-test--file "todo.org"))))
      (should (string-match-p "TODO Write 2\n" (org-tasksync-test--slurp (org-tasksync-test--file "todo.org")))))
    (org-tasksync-test--as linux
      (org-tasksync-test--sync)
      (should (string-match-p "TODO Write 2\n" (org-tasksync-test--slurp (org-tasksync-test--file "todo.org")))))))

(ert-deftest org-tasksync-auto-an-edit-is-not-sent-twice-after-a-sync-stopped-before-the-write ()
  "Model variant `stale-base-dup': Emacs stopped after the send, and the edit went again."
  (org-tasksync-test--with-two
    (org-tasksync-test--as mac
      (org-tasksync-test--edit "todo.org" "TODO Write" "TODO Write 1" t)
      (let ((version (car (org-tasksync-org-versions (list (org-tasksync-test--file "todo.org")))))
            (org-tasksync-before-export-hook (list (lambda () (error "Stopped here")))))
        (org-tasksync-test--sync)
        (should (eq 'stopped (car org-tasksync-status)))
        (should (equal version (car (org-tasksync-org-versions
                                     (list (org-tasksync-test--file "todo.org")))))))
      (let ((events (length (org-tasksync-test--all-events))))
        (org-tasksync-test--sync)
        (should (= events (length (org-tasksync-test--all-events)))))
      (should (= 1 (cl-count "Write 1" (org-tasksync-auto-test--title-values) :test #'equal)))
      (should-not (org-tasksync-test--conflicts 'title)))))

(ert-deftest org-tasksync-auto-typing-during-the-send-leaves-the-buffer-untouched ()
  "Model variant `write-unsaved': the write went over what the user typed."
  (org-tasksync-test--with-two
    (org-tasksync-test--as linux
      (org-tasksync-test--edit "todo.org" "TODO Write" "TODO Write linux" t)
      (org-tasksync-test--sync))
    (org-tasksync-test--as mac
      (org-tasksync-test--edit "todo.org" "Body text" "Body text typed" t)
      (org-tasksync-test--quiet
       (lambda ()
         (org-tasksync-sync)
         (org-tasksync-test--edit "todo.org" "Body text typed" "Body text typed more")
         (org-tasksync-wait)))
      (with-current-buffer (find-buffer-visiting (org-tasksync-test--file "todo.org"))
        (should (buffer-modified-p))
        (should (string-match-p "TODO Write\n" (buffer-string)))
        (should-not (string-match-p "linux" (buffer-string)))
        (should (string-match-p "Body text typed more" (buffer-string))))
      (should-not (string-match-p "linux" (org-tasksync-test--slurp (org-tasksync-test--file "todo.org")))))))

;;; Triggers

(ert-deftest org-tasksync-auto-a-save-during-a-sync-makes-exactly-one-more-sync ()
  (org-tasksync-test--with-two
    (org-tasksync-test--as mac
      (org-tasksync-auto-test--with-mode
        (org-tasksync-auto-test--counting n
          (org-tasksync-test--quiet (lambda () (org-tasksync-auto-sync-mode 1)))
          (should org-tasksync--job)
          (org-tasksync-test--edit "todo.org" "TODO Write" "TODO Write 1" t)
          (org-tasksync-test--edit "todo.org" "Write 1" "Write 2" t)
          (org-tasksync-auto-test--quiet-wait)
          (should (= 2 n))
          (should (string-match-p "TODO Write 2\n" (org-tasksync-test--slurp (org-tasksync-test--file "todo.org"))))
          (should-not (org-tasksync-test--conflicts 'title)))))))

(ert-deftest org-tasksync-auto-the-syncs-own-saves-start-no-sync ()
  (org-tasksync-test--with-two
    (org-tasksync-test--as linux
      (org-tasksync-test--edit "todo.org" "TODO Write" "TODO Write linux" t)
      (org-tasksync-test--sync))
    (org-tasksync-test--as mac
      (org-tasksync-test--edit "todo.org" "* Inbox" "* Inbox\n** Fresh" t)
      (org-tasksync-auto-test--with-mode
        (org-tasksync-auto-test--counting n
          (org-tasksync-test--quiet (lambda () (org-tasksync-auto-sync-mode 1)))
          (org-tasksync-auto-test--quiet-wait)
          (let ((text (org-tasksync-test--slurp (org-tasksync-test--file "todo.org"))))
            (should (string-match-p "TODO Write linux\n" text))
            (should (= 5 (length (org-tasksync-test--ids text)))))
          (should (= 1 n)))))))

(ert-deftest org-tasksync-auto-saving-a-file-that-is-not-synced-starts-no-sync ()
  (org-tasksync-test--with-two
    (org-tasksync-test--as mac
      (org-tasksync-auto-test--with-mode
        (org-tasksync-auto-test--counting n
          (org-tasksync-test--quiet (lambda () (org-tasksync-auto-sync-mode 1)))
          (org-tasksync-auto-test--quiet-wait)
          (let ((other (expand-file-name "elsewhere.txt" (make-temp-file "ots" t))))
            (with-current-buffer (find-file-noselect other)
              (insert "x")
              (let ((inhibit-message t)) (save-buffer))))
          (org-tasksync-auto-test--quiet-wait)
          (should (= 1 n)))))))

(ert-deftest org-tasksync-auto-a-burst-of-saves-makes-one-sync ()
  (org-tasksync-test--with-two
    (org-tasksync-test--as mac
      (org-tasksync-auto-test--with-mode
        (org-tasksync-auto-test--counting n
          (org-tasksync-test--quiet (lambda () (org-tasksync-auto-sync-mode 1)))
          (org-tasksync-auto-test--quiet-wait)
          (should (= 1 n))
          (dotimes (i 3)
            (org-tasksync-test--edit "todo.org" (if (= i 0) "Body text" (format "Body %d" (1- i)))
                                     (format "Body %d" i) t))
          (org-tasksync-auto-test--quiet-wait)
          (should (= 2 n)))))))

(ert-deftest org-tasksync-auto-gaining-focus-starts-a-sync ()
  (org-tasksync-test--with-two
    (org-tasksync-test--as mac
      (org-tasksync-auto-test--with-mode
        (org-tasksync-auto-test--counting n
          (org-tasksync-auto-sync-mode 1)
          (org-tasksync-wait)
          (should (= 1 n))
          (cl-letf (((symbol-function 'frame-focus-state) (lambda (&optional _) nil)))
            (org-tasksync-auto--focus))
          (org-tasksync-auto-test--quiet-wait)
          (should (= 1 n))
          (cl-letf (((symbol-function 'frame-focus-state) (lambda (&optional _) t)))
            (org-tasksync-auto--focus))
          (org-tasksync-auto-test--quiet-wait)
          (should (= 2 n)))))))

(ert-deftest org-tasksync-auto-the-timer-asks-for-syncs-until-the-mode-is-off ()
  "The interval timer starts syncs while the mode is on, and none once it is off.
A tick that comes while a sync runs makes one more sync after it, so the
count reaches 3 however long a sync takes."
  (org-tasksync-test--with-two
    (org-tasksync-test--as mac
      (let ((org-tasksync-auto-sync-delay 0.05)
            (org-tasksync-auto-sync-interval 0.2))
        (unwind-protect
            (org-tasksync-auto-test--counting n
              (org-tasksync-test--quiet
               (lambda ()
                 ;; Turning the mode on makes one sync; the timer makes the rest.
                 (org-tasksync-auto-sync-mode 1)
                 (let ((deadline (+ (float-time) 30)))
                   (while (and (< n 3) (< (float-time) deadline))
                     (accept-process-output nil 0.05)))
                 (should (>= n 3))
                 (org-tasksync-auto-sync-mode -1)
                 ;; A timer left running keeps a sync going, so this errors.
                 (org-tasksync-wait 30)
                 (let ((off n))
                   (sleep-for (* 5 org-tasksync-auto-sync-interval))
                   (org-tasksync-wait)
                   (should (= off n))))))
          (org-tasksync-auto-sync-mode -1))))))

(ert-deftest org-tasksync-auto-turning-the-mode-off-starts-no-more-syncs ()
  (org-tasksync-test--with-two
    (org-tasksync-test--as mac
      (let ((org-tasksync-auto-sync-delay 0.05)
            (org-tasksync-auto-sync-interval 0.2))
        (unwind-protect
            (org-tasksync-auto-test--counting n
              (org-tasksync-test--quiet
               (lambda ()
                 (org-tasksync-auto-sync-mode 1)
                 ;; A request that waits for its delay is cancelled too.
                 (org-tasksync-auto--request)
                 (org-tasksync-auto-sync-mode -1)
                 (let ((off n))
                   (org-tasksync-test--edit "todo.org" "TODO Write" "TODO Write off" t)
                   (cl-letf (((symbol-function 'frame-focus-state) (lambda (&optional _) t)))
                     (funcall after-focus-change-function))
                   (sleep-for (* 4 org-tasksync-auto-sync-interval))
                   (org-tasksync-wait 10)
                   (should (= off n))))))
          (org-tasksync-auto-sync-mode -1))))))

;;; Restoring an old backup (docs/EMACS.md, unit 9: changes not yet accepted)

(ert-deftest org-tasksync-auto-restoring-a-backup-replaces-own-later-edits-and-conflicts-with-others ()
  "The restored value wins over this device's own later edit, not over another device's."
  (org-tasksync-test--with-two
    (let (backup)
      (org-tasksync-test--as mac
        (setq backup (org-tasksync-test--slurp (org-tasksync-test--file "todo.org")))
        (org-tasksync-test--edit "todo.org" "TODO Write" "TODO Write mac" t)
        (org-tasksync-test--sync))
      (org-tasksync-test--as linux
        (org-tasksync-test--sync)
        (org-tasksync-test--later)
        (org-tasksync-test--edit "todo.org" "TODO Write mac" "TODO Write linux" t)
        (org-tasksync-test--sync))
      (org-tasksync-test--as mac
        (org-tasksync-test--kill-org-buffers)
        (org-tasksync-test--write "todo.org" backup)
        (org-tasksync-test--sync)
        (let ((values (mapcar (lambda (cands) (sort (mapcar #'org-tasksync-event-value cands) #'string<))
                              (org-tasksync-test--conflicts 'title))))
          ;; mac's own "Write mac" is replaced by the restored "Write"; linux's edit conflicts with it.
          (should (equal values '(("Write" "Write linux")))))))))

;;; Outcomes

(ert-deftest org-tasksync-auto-a-failed-send-shows-unsent-with-the-count-and-writes-nothing ()
  (org-tasksync-test--with-two
    (org-tasksync-test--as linux
      (org-tasksync-test--edit "todo.org" "TODO Write" "TODO Write linux" t)
      (org-tasksync-test--sync))
    (org-tasksync-test--as mac
      (org-tasksync-test--edit "todo.org" "Body text" "Body text mac" t)
      (let ((disk (org-tasksync-test--slurp (org-tasksync-test--file "todo.org")))
            (away (expand-file-name "away.git" root)))
        (rename-file remote away)
        (org-tasksync-test--sync)
        (pcase org-tasksync-status
          (`(unsent ,_ 1 ,message) (should (stringp message)))
          (other (ert-fail (list "not unsent with one edit" other))))
        (should (string-prefix-p "TS↑1" (org-tasksync-status-string)))
        (should (equal disk (org-tasksync-test--slurp (org-tasksync-test--file "todo.org"))))
        (rename-file away remote)
        (org-tasksync-test--sync)
        (should (eq 'synced (car org-tasksync-status)))
        (should (string-match-p "Write linux\n" (org-tasksync-test--slurp (org-tasksync-test--file "todo.org"))))))))

(ert-deftest org-tasksync-auto-a-stale-index-lock-shows-in-the-unsent-message ()
  (org-tasksync-test--with-two
    (org-tasksync-test--as mac
      (org-tasksync-test--edit "todo.org" "TODO Write" "TODO Write mac" t)
      (org-tasksync-test--sync)
      (let ((clone (car (cl-remove-if-not #'file-directory-p
                                          (directory-files org-tasksync-cache-directory t "mac" t)))))
        (write-region "" nil (expand-file-name ".git/index.lock" clone) nil 'silent)
        (org-tasksync-test--edit "todo.org" "Write mac" "Write mac 2" t)
        (org-tasksync-test--sync)
        (pcase org-tasksync-status
          (`(unsent ,_ 1 ,message) (should (string-match-p "index\\.lock" message)))
          (other (ert-fail (list "not unsent with one edit" other))))))))

(ert-deftest org-tasksync-auto-the-status-follows-the-sync ()
  (org-tasksync-test--with-two
    (org-tasksync-test--as mac
      (org-tasksync-test--edit "todo.org" "TODO Write" "TODO Write mac" t)
      (org-tasksync-test--quiet
       (lambda ()
         (org-tasksync-sync)
         (should (equal org-tasksync-status '(syncing)))
         (should (string-prefix-p "TS↻" (org-tasksync-status-string)))
         (org-tasksync-wait)))
      (pcase org-tasksync-status
        (`(synced ,time 0) (should (consp time)))
        (other (ert-fail (list "not synced" other))))
      (should (string-prefix-p "TS✓" (org-tasksync-status-string))))
    (org-tasksync-test--as linux
      (org-tasksync-test--edit "todo.org" "TODO Write" "TODO Write linux" t)
      (org-tasksync-test--sync))
    (org-tasksync-test--as mac
      (org-tasksync-test--sync)
      (pcase org-tasksync-status
        (`(synced ,_ 1) t)
        (other (ert-fail (list "not synced with one conflict" other))))
      (should (string-prefix-p "TS⚠1" (org-tasksync-status-string))))))

(ert-deftest org-tasksync-auto-the-status-string-has-a-form-for-every-tag ()
  (let ((time (current-time)))
    (dolist (case `((nil . "") ((syncing) . "TS↻") ((synced ,time 0) . "TS✓")
                    ((synced ,time 2) . "TS⚠2") ((unsent ,time 3 "offline") . "TS↑3")
                    ((unsent nil 0 "offline") . "TS↑") ((stopped "boom") . "TS!")))
      (let ((org-tasksync-status (car case)))
        (should (equal (substring-no-properties (org-tasksync-status-string)) (cdr case)))
        (unless (string-empty-p (cdr case))
          (should (stringp (get-text-property 0 'help-echo (org-tasksync-status-string)))))))))

(ert-deftest org-tasksync-auto-a-sync-asked-for-while-one-runs-waits-its-turn ()
  (org-tasksync-test--with-two
    (org-tasksync-test--as mac
      (org-tasksync-auto-test--counting n
        (org-tasksync-test--quiet
         (lambda ()
           (org-tasksync-sync)
           (org-tasksync-sync)
           (org-tasksync-sync)
           (should (= 1 n))
           (org-tasksync-wait)))
        (should (= 2 n))))))

(ert-deftest org-tasksync-auto-setup-refuses-while-a-sync-runs ()
  "A device the store does not know yet is refused only because a sync runs."
  (org-tasksync-test--with-two
    (let ((third (list :name "third" :org (expand-file-name "third/org/" root))))
      (make-directory (plist-get third :org) t)
      (org-tasksync-test--as third
        (org-tasksync-test--quiet
         (lambda ()
           (org-tasksync-sync)
           (should-error (org-tasksync-setup) :type 'user-error)
           (org-tasksync-wait)
           (org-tasksync-setup)))
        (should (file-exists-p (org-tasksync-test--file "todo.org")))))))

(ert-deftest org-tasksync-auto-a-missing-clone-is-made-by-the-child-and-one-more-sync-follows ()
  (org-tasksync-test--with-two
    (org-tasksync-test--as mac
      (delete-directory (org-tasksync-git-store-directory (org-tasksync--store)) t)
      (org-tasksync-test--edit "todo.org" "TODO Write" "TODO Write cloned" t)
      (org-tasksync-auto-test--counting n
        (org-tasksync-test--sync)
        (should (= 2 n)))
      (should (= 1 (cl-count "Write cloned" (org-tasksync-auto-test--title-values) :test #'equal))))))

(provide 'org-tasksync-auto-test)
;;; org-tasksync-auto-test.el ends here
