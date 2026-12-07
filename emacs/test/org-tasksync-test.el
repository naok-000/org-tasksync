;;; org-tasksync-test.el --- Tests for sync and setup with two devices  -*- lexical-binding: t -*-

;;; Code:

(require 'ert)
(require 'org-tasksync)

(defconst org-tasksync-test--git-env
  '("GIT_CONFIG_GLOBAL=/dev/null" "GIT_CONFIG_NOSYSTEM=1"
    "GIT_AUTHOR_NAME=t" "GIT_AUTHOR_EMAIL=t@example.com"
    "GIT_COMMITTER_NAME=t" "GIT_COMMITTER_EMAIL=t@example.com"))

(defconst org-tasksync-test--tasks "* Projects\n** TODO Write\nBody text\n*** Sub\n* Inbox\n"
  "The org file the first device starts with.")

(defun org-tasksync-test--git (dir &rest args)
  "Run git with ARGS in DIR and return stdout; fail the test on error."
  (let ((default-directory (file-name-as-directory dir)))
    (with-temp-buffer
      (unless (eq 0 (apply #'process-file "git" nil t nil args))
        (error "git %s: %s" args (buffer-string)))
      (buffer-string))))

(defun org-tasksync-test--kill-org-buffers ()
  "Kill every buffer visiting a file, so no device reads another's buffer."
  (dolist (b (buffer-list))
    (when (buffer-file-name b)
      (with-current-buffer b (set-buffer-modified-p nil))
      (kill-buffer b))))

(defmacro org-tasksync-test--world (devices &rest body)
  "Run BODY with a bare repository as the remote and the DEVICES.
Each element of DEVICES is (VAR NAME): VAR is bound to a plist of the device's
:name and :org.  All devices share one `user-emacs-directory' and one
`org-tasksync-cache-directory', as two Emacs of one user would."
  (declare (indent 1))
  `(let* ((root (make-temp-file "org-tasksync-sync" t))
          (process-environment (append org-tasksync-test--git-env process-environment))
          (remote (expand-file-name "remote.git" root))
          (user-emacs-directory (expand-file-name "emacs.d/" root))
          (org-tasksync-cache-directory (expand-file-name "cache/" root))
          (org-tasksync-store (list 'git remote))
          (org-tags-column 0)
          ,@(mapcar
             (lambda (d)
               `(,(car d) (list :name ,(cadr d)
                                :org (expand-file-name ,(concat (symbol-name (car d)) "/org/") root))))
             devices))
     (unwind-protect
         (progn
           (org-tasksync-test--git root "init" "--quiet" "--bare" "-b" "main" remote)
           ,@(mapcar (lambda (d) `(make-directory (plist-get ,(car d) :org) t)) devices)
           ,@body)
       (org-tasksync-test--kill-org-buffers)
       (delete-directory root t))))

(defmacro org-tasksync-test--as (device &rest body)
  "Run BODY as DEVICE, with every variable of the package bound to its own."
  (declare (indent 1))
  `(let ((org-tasksync-device-name (plist-get ,device :name))
         (org-directory (plist-get ,device :org))
         (org-agenda-files (list (plist-get ,device :org))))
     (org-tasksync-test--kill-org-buffers)
     (unwind-protect (progn ,@body)
       (org-tasksync-test--kill-org-buffers))))

(defun org-tasksync-test--quiet (fn)
  "Call FN, return the messages it printed as a list of strings."
  (let (messages)
    (cl-letf (((symbol-function 'message)
               (lambda (fmt &rest args)
                 (when fmt (push (apply #'format fmt args) messages)))))
      (funcall fn))
    (nreverse messages)))

(defun org-tasksync-test--sync ()
  "Sync, and return the messages."
  (org-tasksync-test--quiet
   (lambda () (org-tasksync-sync) (org-tasksync-wait))))

(defun org-tasksync-test--file (name)
  "Return the path of NAME in the current device's org directory."
  (expand-file-name name org-directory))

(defun org-tasksync-test--slurp (file)
  "Return the contents of FILE on disk."
  (with-temp-buffer (insert-file-contents file) (buffer-string)))

(defun org-tasksync-test--write (name text)
  "Write TEXT to the org file NAME of the current device."
  (write-region text nil (org-tasksync-test--file name) nil 'silent))

(defun org-tasksync-test--edit (name from to &optional save)
  "In the buffer of org file NAME replace FROM with TO; save when SAVE."
  (with-current-buffer (find-file-noselect (org-tasksync-test--file name))
    (goto-char (point-min))
    (search-forward from)
    (replace-match to t t)
    (when save (let ((inhibit-message t)) (save-buffer)))))

(defun org-tasksync-test--ids (text)
  "Return the `:ID:' values in TEXT, in order."
  (let ((start 0) ids)
    (while (string-match ":ID: +\\([^ \n]+\\)" text start)
      (push (match-string 1 text) ids)
      (setq start (match-end 0)))
    (nreverse ids)))

(defun org-tasksync-test--sorted-headings (text)
  "Return the heading lines and IDs of TEXT, sorted: sibling order is not synced."
  (sort (cl-remove-if-not (lambda (l) (string-match-p "\\`\\*\\|:ID:" l))
                          (split-string text "\n"))
        #'string<))

(defun org-tasksync-test--all-events ()
  "Return every event of the store."
  (car (org-tasksync-store-list (org-tasksync--store))))

(defun org-tasksync-test--events (field)
  "Return the events of FIELD in the store."
  (cl-remove-if-not (lambda (e) (eq (org-tasksync-event-field e) field))
                    (org-tasksync-test--all-events)))

(defun org-tasksync-test--later ()
  "Wait so the next event has a later `at'."
  (sleep-for 0.01))

(defun org-tasksync-test--stopped-p (messages)
  "Return non-nil when MESSAGES say the sync stopped."
  (cl-some (lambda (m) (string-match-p "sync stopped" m)) messages))

(defun org-tasksync-test--remote-head (root)
  "Return the commit the remote's main branch points at, given ROOT."
  (string-trim (org-tasksync-test--git (expand-file-name "remote.git" root)
                                       "rev-parse" "main")))

(defun org-tasksync-test--strip-version (text)
  "Return TEXT without its `#+TASKSYNC:' line."
  (replace-regexp-in-string "^#\\+TASKSYNC:.*\n" "" text))

(defun org-tasksync-test--conflicts (field)
  "Return the candidate lists of FIELD that are in conflict."
  (let (found)
    (maphash (lambda (key cands)
               (when (and (eq (cdr key) field) (org-tasksync-conflict-p cands))
                 (push cands found)))
             (org-tasksync-candidates (org-tasksync-test--all-events)))
    found))

(defmacro org-tasksync-test--with-two (&rest body)
  "Run BODY with devices `mac' and `linux', where mac has set up with tasks."
  (declare (indent 0))
  `(org-tasksync-test--world ((mac "mac") (linux "linux"))
     (org-tasksync-test--as mac
       (org-tasksync-test--write "todo.org" org-tasksync-test--tasks)
       (org-tasksync-test--quiet #'org-tasksync-setup))
     (org-tasksync-test--as linux
       (org-tasksync-test--quiet #'org-tasksync-setup))
     ,@body))

(ert-deftest org-tasksync-setup-joining-device-backs-up-and-gets-the-tasks ()
  (org-tasksync-test--world ((mac "mac") (linux "linux"))
    (let (mac-text)
      (org-tasksync-test--as mac
        (org-tasksync-test--write "todo.org" org-tasksync-test--tasks)
        (org-tasksync-test--quiet #'org-tasksync-setup)
        (setq mac-text (org-tasksync-test--slurp (org-tasksync-test--file "todo.org")))
        (should (= 4 (length (org-tasksync-test--ids mac-text)))))
      (org-tasksync-test--as linux
        (org-tasksync-test--write "mine.org" "* Unrelated\n")
        (org-tasksync-test--quiet #'org-tasksync-setup)
        (should-not (file-exists-p (org-tasksync-test--file "mine.org")))
        (should (equal (org-tasksync-test--sorted-headings
                        (org-tasksync-test--slurp (org-tasksync-test--file "todo.org")))
                       (org-tasksync-test--sorted-headings mac-text)))
        (let ((backups (directory-files org-directory t "\\`org-tasksync-backup-" t)))
          (should (= (length backups) 1))
          (should (equal (org-tasksync-test--slurp (expand-file-name "mine.org" (car backups)))
                         "* Unrelated\n")))
        (should-not (cl-find "Unrelated" (org-tasksync-test--all-events)
                             :key #'org-tasksync-event-value :test #'equal))
        (should (equal (org-tasksync-org-versions (list (org-tasksync-test--file "todo.org")))
                       `(("file:todo.org" . ,(org-tasksync-test--remote-head root)))))))))

(ert-deftest org-tasksync-setup-refuses-a-name-the-store-has ()
  (org-tasksync-test--world ((mac "mac") (again "mac"))
    (org-tasksync-test--as mac
      (org-tasksync-test--write "todo.org" org-tasksync-test--tasks)
      (org-tasksync-test--quiet #'org-tasksync-setup))
    (org-tasksync-test--as again
      (org-tasksync-test--write "other.org" "* Other\n")
      (should-error (org-tasksync-test--quiet #'org-tasksync-setup) :type 'user-error)
      (should (file-exists-p (org-tasksync-test--file "other.org"))))))

(ert-deftest org-tasksync-sync-carries-edits-both-ways ()
  (org-tasksync-test--with-two
    (org-tasksync-test--as mac
      (org-tasksync-test--edit "todo.org" "TODO Write" "TODO Write report" t)
      (org-tasksync-test--sync))
    (org-tasksync-test--as linux
      (org-tasksync-test--sync)
      (should (string-match-p "TODO Write report"
                              (org-tasksync-test--slurp (org-tasksync-test--file "todo.org"))))
      (org-tasksync-test--edit "todo.org" "** Sub" "** Sub two" t)
      (org-tasksync-test--sync))
    (org-tasksync-test--as mac
      (org-tasksync-test--sync)
      (should (string-match-p "Sub two"
                              (org-tasksync-test--slurp (org-tasksync-test--file "todo.org")))))))

(ert-deftest org-tasksync-two-devices-sharing-emacs-and-cache-directories-do-not-revert-each-other ()
  (org-tasksync-test--with-two
    (org-tasksync-test--as mac
      (org-tasksync-test--edit "todo.org" "TODO Write" "TODO Write mac" t)
      (with-current-buffer (find-file-noselect (org-tasksync-test--file "todo.org"))
        (goto-char (point-min))
        (re-search-forward "^\\* Inbox")
        (org-end-of-subtree t t)
        (insert "** Mac new\n")
        (let ((inhibit-message t)) (save-buffer)))
      (org-tasksync-test--sync))
    (org-tasksync-test--as linux
      (org-tasksync-test--sync)
      (let ((text (org-tasksync-test--slurp (org-tasksync-test--file "todo.org"))))
        (should (string-match-p "TODO Write mac\n" text))
        (should (string-match-p "\\*\\* Mac new\n" text)))
      (org-tasksync-test--edit "todo.org" "** Sub" "** Sub linux" t)
      (org-tasksync-test--sync))
    (org-tasksync-test--as mac
      (org-tasksync-test--sync)
      (let ((text (org-tasksync-test--slurp (org-tasksync-test--file "todo.org"))))
        (should (string-match-p "TODO Write mac\n" text))
        (should (string-match-p "\\*\\* Mac new\n" text))
        (should (string-match-p "\\*\\*\\* Sub linux\n" text))))
    (org-tasksync-test--as linux
      (org-tasksync-test--sync)
      (let ((text (org-tasksync-test--slurp (org-tasksync-test--file "todo.org"))))
        (should (string-match-p "TODO Write mac\n" text))
        (should (string-match-p "\\*\\*\\* Sub linux\n" text))
        (should (string-match-p "\\*\\* Mac new\n" text))))
    (should-not (org-tasksync-test--conflicts 'title))
    (should (= 1 (length (cl-remove-if-not
                          (lambda (e) (equal (org-tasksync-event-value e) "Mac new"))
                          (org-tasksync-test--events 'title)))))))

(ert-deftest org-tasksync-sync-keeps-both-sides-of-a-conflict ()
  (org-tasksync-test--with-two
    (cl-flet ((sync-both ()
                (org-tasksync-test--as mac (org-tasksync-test--sync))
                (org-tasksync-test--as linux (org-tasksync-test--sync))))
      (org-tasksync-test--as mac
        (org-tasksync-test--edit "todo.org" "TODO Write" "TODO Write mac" t))
      (org-tasksync-test--later)
      (org-tasksync-test--as linux
        (org-tasksync-test--edit "todo.org" "TODO Write" "TODO Write linux" t))
      (sync-both)
      (sync-both)
      (dolist (device (list mac linux))
        (org-tasksync-test--as device
          (should (string-match-p "TODO Write linux\n"
                                  (org-tasksync-test--slurp (org-tasksync-test--file "todo.org"))))
          (should (equal (sort (mapcar #'org-tasksync-event-value
                                       (car (org-tasksync-test--conflicts 'title)))
                               #'string<)
                         '("Write linux" "Write mac"))))))))

(ert-deftest org-tasksync-sync-puts-a-new-heading-under-its-parent ()
  (org-tasksync-test--with-two
    (org-tasksync-test--as linux
      (with-current-buffer (find-file-noselect (org-tasksync-test--file "todo.org"))
        (goto-char (point-min))
        (re-search-forward "^\\* Projects")
        (org-end-of-subtree t t)
        (insert "** New child\n")
        (let ((inhibit-message t)) (save-buffer)))
      (org-tasksync-test--sync))
    (org-tasksync-test--as mac
      (org-tasksync-test--sync)
      (with-current-buffer (find-file-noselect (org-tasksync-test--file "todo.org"))
        (goto-char (point-min))
        (re-search-forward "^\\*\\* New child")
        (org-up-heading-safe)
        (should (equal (org-get-heading t t t t) "Projects"))))))

(ert-deftest org-tasksync-sync-archives-a-deleted-heading ()
  (org-tasksync-test--with-two
    (let (task)
      (cl-flet ((archived ()
                  (cl-find-if (lambda (e) (and (equal (org-tasksync-event-task e) task)
                                               (eq (org-tasksync-event-value e) t)))
                              (org-tasksync-test--events 'archived))))
        (org-tasksync-test--as mac
          (with-current-buffer (find-file-noselect (org-tasksync-test--file "todo.org"))
            (goto-char (point-min))
            (re-search-forward "^\\*\\*\\* Sub")
            (beginning-of-line)
            (setq task (org-entry-get nil "ID"))
            (delete-region (point) (progn (org-end-of-subtree t t) (point)))
            (let ((inhibit-message t)) (save-buffer)))
          (org-tasksync-test--sync)
          (org-tasksync-test--sync)
          (should-not (string-match-p "Sub" (org-tasksync-test--slurp (org-tasksync-test--file "todo.org"))))
          (should (archived)))
        (org-tasksync-test--as linux
          (org-tasksync-test--sync)
          (should-not (string-match-p "Sub" (org-tasksync-test--slurp (org-tasksync-test--file "todo.org"))))
          (should (string-match-p "^\\* Sub" (org-tasksync-test--slurp (org-tasksync-test--file "todo.org_archive"))))
          (should (archived))
          (let ((before (length (org-tasksync-test--all-events))))
            (org-tasksync-test--sync)
            (should (= before (length (org-tasksync-test--all-events))))))))))

(ert-deftest org-tasksync-sync-offline-reports-writes-nothing-and-delivers-later ()
  (org-tasksync-test--with-two
    (org-tasksync-test--as mac
      (org-tasksync-test--edit "todo.org" "TODO Write" "TODO Write offline" t)
      (let ((disk (org-tasksync-test--slurp (org-tasksync-test--file "todo.org")))
            (head (org-tasksync-test--remote-head root))
            (away (expand-file-name "away.git" root)))
        (rename-file remote away)
        (should (org-tasksync-test--stopped-p (org-tasksync-test--sync)))
        (should (equal (org-tasksync-test--slurp (org-tasksync-test--file "todo.org")) disk))
        (rename-file away remote)
        (should (equal head (org-tasksync-test--remote-head root)))
        (should-not (org-tasksync-test--stopped-p (org-tasksync-test--sync)))
        (should (= 1 (cl-count "Write offline" (org-tasksync-test--events 'title)
                               :key #'org-tasksync-event-value :test #'equal)))
        (should (string-match-p "TODO Write offline\n"
                                (org-tasksync-test--slurp (org-tasksync-test--file "todo.org"))))))
    (org-tasksync-test--as linux
      (org-tasksync-test--sync)
      (should (string-match-p "Write offline"
                              (org-tasksync-test--slurp (org-tasksync-test--file "todo.org")))))))

(ert-deftest org-tasksync-sync-leaves-out-files-with-unsaved-changes ()
  (org-tasksync-test--with-two
    (org-tasksync-test--as mac
      (org-tasksync-test--edit "todo.org" "TODO Write" "TODO Write report" t)
      (org-tasksync-test--sync))
    (org-tasksync-test--as linux
      (let ((disk (org-tasksync-test--slurp (org-tasksync-test--file "todo.org"))))
        (org-tasksync-test--edit "todo.org" "TODO Write" "DONE Write")
        (should (cl-some (lambda (m) (string-match-p "unsaved" m)) (org-tasksync-test--sync)))
        (should (equal (org-tasksync-test--slurp (org-tasksync-test--file "todo.org")) disk))
        (with-current-buffer (find-file-noselect (org-tasksync-test--file "todo.org"))
          (should (string-match-p "DONE Write\n" (buffer-string)))
          (should-not (string-match-p "report" (buffer-string)))
          (let ((inhibit-message t)) (save-buffer)))
        (org-tasksync-test--sync)
        (should (string-match-p "DONE Write report\n"
                                (org-tasksync-test--slurp (org-tasksync-test--file "todo.org"))))
        (should (= 1 (cl-count "DONE" (org-tasksync-test--events 'todo)
                               :key #'org-tasksync-event-value :test #'equal)))))
    (org-tasksync-test--as mac
      (org-tasksync-test--sync)
      (should (string-match-p "DONE Write report\n"
                              (org-tasksync-test--slurp (org-tasksync-test--file "todo.org")))))))

(ert-deftest org-tasksync-sync-sets-the-version-line-of-every-file ()
  (org-tasksync-test--world ((mac "mac"))
    (org-tasksync-test--as mac
      (org-tasksync-test--write "a.org" "* Alpha\n")
      (org-tasksync-test--write "b.org" "* Beta\n")
      (org-tasksync-test--sync)
      (org-tasksync-test--edit "a.org" "Alpha" "Alpha two" t)
      (org-tasksync-test--sync)
      (dolist (name '("a.org" "b.org"))
        (should (string-prefix-p
                 (format "#+TASKSYNC: %s\n" (org-tasksync-test--remote-head root))
                 (org-tasksync-test--slurp (org-tasksync-test--file name))))))))

(ert-deftest org-tasksync-sync-after-deleting-the-version-line-makes-no-spurious-conflict ()
  (org-tasksync-test--with-two
    (cl-flet ((drop-line ()
                (with-current-buffer (find-file-noselect (org-tasksync-test--file "todo.org"))
                  (goto-char (point-min))
                  (should (looking-at "#\\+TASKSYNC:"))
                  (delete-line)
                  (let ((inhibit-message t)) (save-buffer)))))
      (org-tasksync-test--as mac
        (drop-line)
        (org-tasksync-test--sync)
        (should-not (org-tasksync-test--conflicts 'title))
        (should (string-prefix-p "#+TASKSYNC: "
                                 (org-tasksync-test--slurp (org-tasksync-test--file "todo.org")))))
      (should-not (cl-some (lambda (f) (org-tasksync-test--conflicts f))
                           '(title body todo priority tags scheduled deadline parent archived)))
      (org-tasksync-test--as linux
        (org-tasksync-test--edit "todo.org" "TODO Write" "TODO Write linux" t)
        (org-tasksync-test--sync))
      (org-tasksync-test--as mac
        (drop-line)
        (org-tasksync-test--edit "todo.org" "TODO Write" "TODO Write changed" t)
        (org-tasksync-test--sync)
        (should (equal (sort (delete-dups
                              (mapcar #'org-tasksync-event-value
                                      (car (org-tasksync-test--conflicts 'title))))
                             #'string<)
                       '("Write changed" "Write linux")))
        (should (string-match-p "TODO Write changed\n"
                                (org-tasksync-test--slurp (org-tasksync-test--file "todo.org"))))))))

(ert-deftest org-tasksync-sync-export-writes-nothing-when-a-file-changed-on-disk ()
  (org-tasksync-test--with-two
    (org-tasksync-test--as mac
      (org-tasksync-test--edit "todo.org" "TODO Write" "TODO Write report" t)
      (org-tasksync-test--sync))
    (org-tasksync-test--as linux
      (let* ((file (org-tasksync-test--file "todo.org"))
             (versions (org-tasksync-org-versions (list file)))
             late)
        (let ((org-tasksync-before-export-hook
               (list (lambda ()
                       (write-region "* Late\n" nil file t 'silent)
                       (setq late (org-tasksync-test--slurp file))))))
          (should (cl-some (lambda (m) (string-match-p "nothing written" m))
                           (org-tasksync-test--sync))))
        (should (equal (org-tasksync-test--slurp file) late))
        (should-not (string-match-p "report" late))
        (should (equal (org-tasksync-org-versions (list file)) versions))
        (org-tasksync-test--sync)
        (let ((text (org-tasksync-test--slurp file)))
          (should (string-match-p "TODO Write report\n" text))
          (should (string-match-p "^\\* Late\n" text))
          (should (equal (org-tasksync-org-versions (list file))
                         `(("file:todo.org" . ,(org-tasksync-test--remote-head root))))))))))

(ert-deftest org-tasksync-sync-export-writes-nothing-when-a-buffer-gains-unsaved-changes ()
  (org-tasksync-test--with-two
    (org-tasksync-test--as mac
      (org-tasksync-test--edit "todo.org" "TODO Write" "TODO Write report" t)
      (org-tasksync-test--sync))
    (org-tasksync-test--as linux
      (let* ((file (org-tasksync-test--file "todo.org"))
             (disk (org-tasksync-test--slurp file))
             (org-tasksync-before-export-hook
              (list (lambda () (org-tasksync-test--edit "todo.org" "Inbox" "Inbox typed")))))
        (should (cl-some (lambda (m) (string-match-p "nothing written" m))
                         (org-tasksync-test--sync)))
        (setq org-tasksync-before-export-hook nil)
        (should (equal (org-tasksync-test--slurp file) disk))
        (with-current-buffer (find-buffer-visiting file)
          (should (buffer-modified-p))
          (should (string-match-p "Inbox typed" (buffer-string)))
          (let ((inhibit-message t)) (save-buffer)))
        (org-tasksync-test--sync)
        (let ((text (org-tasksync-test--slurp file)))
          (should (string-match-p "TODO Write report\n" text))
          (should (string-match-p "Inbox typed\n" text))
          (should (equal (org-tasksync-org-versions (list file))
                         `(("file:todo.org" . ,(org-tasksync-test--remote-head root))))))))
    (org-tasksync-test--as mac
      (org-tasksync-test--sync)
      (should (string-match-p "Inbox typed\n"
                              (org-tasksync-test--slurp (org-tasksync-test--file "todo.org")))))))

(ert-deftest org-tasksync-sync-clones-again-after-the-clone-is-deleted ()
  (org-tasksync-test--with-two
    (org-tasksync-test--as mac
      (org-tasksync-test--sync)
      (delete-directory (org-tasksync-git-store-directory (org-tasksync--store)) t)
      (org-tasksync-test--edit "todo.org" "TODO Write" "TODO Write cloned" t)
      (should-not (org-tasksync-test--stopped-p (org-tasksync-test--sync)))
      (should (file-directory-p (org-tasksync-git-store-directory (org-tasksync--store)))))
    (org-tasksync-test--as linux
      (org-tasksync-test--sync)
      (should (string-match-p "Write cloned"
                              (org-tasksync-test--slurp (org-tasksync-test--file "todo.org")))))))

(ert-deftest org-tasksync-sync-failed-push-leaves-no-commit-and-nothing-written ()
  (org-tasksync-test--with-two
    (org-tasksync-test--as mac
      (org-tasksync-test--edit "todo.org" "TODO Write" "TODO Write lost" t)
      (let ((disk (org-tasksync-test--slurp (org-tasksync-test--file "todo.org"))))
        (let ((hook (expand-file-name "hooks/pre-receive" remote)))
          (with-temp-file hook (insert "#!/bin/sh\nexit 1\n"))
          (set-file-modes hook #o755)
          (should (org-tasksync-test--stopped-p (org-tasksync-test--sync)))
          (should (eq 'unsent (car org-tasksync-status)))
          (delete-file hook))
        (should (equal (org-tasksync-test--slurp (org-tasksync-test--file "todo.org")) disk))
        (let ((dir (org-tasksync-git-store-directory (org-tasksync--store))))
          (should (equal "0" (string-trim (org-tasksync-test--git
                                           dir "rev-list" "--count" "origin/main..HEAD")))))
        (org-tasksync-test--sync)
        (should (= 1 (cl-count "Write lost" (org-tasksync-test--events 'title)
                               :key #'org-tasksync-event-value :test #'equal)))))))

(defmacro org-tasksync-test--with-two-files (&rest body)
  "Like `org-tasksync-test--with-two', but mac starts with a.org and b.org."
  (declare (indent 0))
  `(org-tasksync-test--world ((mac "mac") (linux "linux"))
     (org-tasksync-test--as mac
       (org-tasksync-test--write "a.org" "* Alpha\n** Alpha child\n")
       (org-tasksync-test--write "b.org" "* Beta\n** Beta child\n")
       (org-tasksync-test--quiet #'org-tasksync-setup))
     (org-tasksync-test--as linux
       (org-tasksync-test--quiet #'org-tasksync-setup))
     ,@body))

(defun org-tasksync-test--archive-count ()
  "Return the number of `archived' events with value t in the store."
  (cl-count t (org-tasksync-test--events 'archived)
            :key #'org-tasksync-event-value))

(ert-deftest org-tasksync-sync-unsynced-file-is-not-archived-or-written ()
  (org-tasksync-test--with-two-files
    (org-tasksync-test--as mac
      (let ((b (org-tasksync-test--file "b.org"))
            (saved (make-temp-file "tasksync-b"))
            before)
        (copy-file b saved t)
        (setq org-agenda-files (list (org-tasksync-test--file "a.org")))
        (delete-file b)
        (org-tasksync-test--sync)
        (org-tasksync-test--sync)
        (should-not (file-exists-p b))
        (should (= 0 (org-tasksync-test--archive-count)))
        (should (string-match-p "Alpha child"
                                (org-tasksync-test--slurp (org-tasksync-test--file "a.org"))))
        (setq before (length (org-tasksync-test--all-events)))
        (copy-file saved b t)
        (setq org-agenda-files (list org-directory))
        (org-tasksync-test--sync)
        (should (= before (length (org-tasksync-test--all-events))))
        (should (equal (org-tasksync-test--strip-version (org-tasksync-test--slurp b))
                       (org-tasksync-test--strip-version (org-tasksync-test--slurp saved))))))
    (org-tasksync-test--as linux
      (org-tasksync-test--sync)
      (should (= 0 (org-tasksync-test--archive-count)))
      (should (string-match-p "Beta child"
                              (org-tasksync-test--slurp (org-tasksync-test--file "b.org")))))))

(ert-deftest org-tasksync-sync-deleting-a-heading-archives-only-it-with-two-files ()
  (org-tasksync-test--with-two-files
    (org-tasksync-test--as mac
      (with-current-buffer (find-file-noselect (org-tasksync-test--file "b.org"))
        (goto-char (point-min))
        (re-search-forward "^\\*\\* Beta child")
        (beginning-of-line)
        (delete-region (point) (progn (org-end-of-subtree t t) (point)))
        (let ((inhibit-message t)) (save-buffer)))
      (org-tasksync-test--sync)
      (should (= 1 (org-tasksync-test--archive-count))))))

(ert-deftest org-tasksync-sync-does-not-insert-tasks-of-an-unsynced-file ()
  (org-tasksync-test--with-two-files
    (org-tasksync-test--as mac
      (setq org-agenda-files (list (org-tasksync-test--file "a.org")))
      (delete-file (org-tasksync-test--file "b.org"))
      (org-tasksync-test--sync))
    (org-tasksync-test--as linux
      (org-tasksync-test--edit "b.org" "** Beta child" "** Beta child two" t)
      (org-tasksync-test--sync)
      (with-current-buffer (find-file-noselect (org-tasksync-test--file "b.org"))
        (goto-char (point-max))
        (insert "* Beta new top\n")
        (let ((inhibit-message t)) (save-buffer)))
      (org-tasksync-test--sync))
    (org-tasksync-test--as mac
      (setq org-agenda-files (list (org-tasksync-test--file "a.org")))
      (org-tasksync-test--sync)
      (should-not (file-exists-p (org-tasksync-test--file "b.org")))
      (should-not (string-match-p "Beta"
                                  (org-tasksync-test--slurp (org-tasksync-test--file "a.org")))))))

(defun org-tasksync-test--id-of (name title)
  "Return the `:ID:' of the heading TITLE in org file NAME."
  (with-current-buffer (find-file-noselect (org-tasksync-test--file name))
    (goto-char (point-min))
    (re-search-forward (format "^\\*+ %s$" title))
    (org-entry-get nil "ID")))

(defun org-tasksync-test--shift (text delta)
  "Return TEXT with DELTA stars added to the start of every heading line."
  (replace-regexp-in-string
   "^\\(\\*+\\)" (lambda (m) (if (> delta 0) (concat (make-string delta ?*) m)
                                  (substring m (- delta))))
   text t t))

(defun org-tasksync-test--move-heading (from title to under)
  "Move the subtree TITLE of org file FROM to org file TO, as the user would.
It becomes the last child of the heading UNDER, or a top-level heading when
UNDER is nil.  Both files are saved."
  (let (text level)
    (with-current-buffer (find-file-noselect (org-tasksync-test--file from))
      (goto-char (point-min))
      (re-search-forward (format "^\\*+ %s$" title))
      (beginning-of-line)
      (setq level (org-outline-level))
      (let ((beg (point)))
        (org-end-of-subtree t t)
        (setq text (buffer-substring beg (point)))
        (delete-region beg (point)))
      (let ((inhibit-message t)) (save-buffer)))
    (with-current-buffer (find-file-noselect (org-tasksync-test--file to))
      (if under
          (progn (goto-char (point-min))
                 (re-search-forward (format "^\\*+ %s$" under))
                 (beginning-of-line)
                 (let ((depth (org-outline-level)))
                   (org-end-of-subtree t t)
                   (insert (org-tasksync-test--shift text (- (1+ depth) level)))))
        (goto-char (point-max))
        (insert (org-tasksync-test--shift text (- 1 level))))
      (let ((inhibit-message t)) (save-buffer)))))

(defun org-tasksync-test--layout (&rest names)
  "Return the sorted headings and IDs of each org file in NAMES, by file."
  (mapcar (lambda (name)
            (cons name (org-tasksync-test--sorted-headings
                        (org-tasksync-test--slurp (org-tasksync-test--file name)))))
          names))

(defun org-tasksync-test--sync-twice-each (first second)
  "Sync FIRST, SECOND, FIRST, SECOND, where each is a device plist."
  (dolist (device (list first second first second))
    (org-tasksync-test--as device (org-tasksync-test--sync))))

(defun org-tasksync-test--should-hold-move (device task parent)
  "As DEVICE, check that TASK has PARENT in the store, no conflict, no revert.
The task has its first `parent' event and the move, and nothing after."
  (org-tasksync-test--as device
   (let ((events (cl-remove-if-not (lambda (e) (equal (org-tasksync-event-task e) task))
                                  (org-tasksync-test--events 'parent))))
    (should (= (length events) 2))
    (should (equal (org-tasksync-event-value (car (last events))) parent))
    (should-not (org-tasksync-test--conflicts 'parent)))))

(ert-deftest org-tasksync-move-under-another-heading-holds-on-both-devices ()
  (org-tasksync-test--with-two
    (let (task parent layout)
      (org-tasksync-test--as mac
        (setq task (org-tasksync-test--id-of "todo.org" "Sub")
              parent (org-tasksync-test--id-of "todo.org" "Inbox"))
        (org-tasksync-test--move-heading "todo.org" "Sub" "todo.org" "Inbox"))
      (org-tasksync-test--sync-twice-each mac linux)
      (org-tasksync-test--should-hold-move mac task parent)
      (org-tasksync-test--as mac
        (setq layout (org-tasksync-test--layout "todo.org")))
      (should (string-match-p "^\\*\\* Sub$"
                              (org-tasksync-test--slurp (expand-file-name "todo.org" (plist-get mac :org)))))
      (org-tasksync-test--as linux
        (should (equal (org-tasksync-test--layout "todo.org") layout))))))

(ert-deftest org-tasksync-move-to-another-file-holds-on-both-devices ()
  (org-tasksync-test--with-two-files
    (let (task parent layout)
      (org-tasksync-test--as mac
        (setq task (org-tasksync-test--id-of "b.org" "Beta child")
              parent (org-tasksync-test--id-of "a.org" "Alpha"))
        (org-tasksync-test--move-heading "b.org" "Beta child" "a.org" "Alpha"))
      (org-tasksync-test--sync-twice-each mac linux)
      (org-tasksync-test--should-hold-move mac task parent)
      (org-tasksync-test--as mac
        (setq layout (org-tasksync-test--layout "a.org" "b.org")))
      (org-tasksync-test--as linux
        (should (equal (org-tasksync-test--layout "a.org" "b.org") layout))
        (should (string-match-p "^\\*\\* Beta child$"
                                (org-tasksync-test--slurp (org-tasksync-test--file "a.org"))))
        (should-not (string-match-p "Beta child"
                                    (org-tasksync-test--slurp (org-tasksync-test--file "b.org")))))
      (should (= 0 (org-tasksync-test--archive-count))))))

(ert-deftest org-tasksync-move-to-top-level-holds-on-both-devices ()
  (org-tasksync-test--with-two
    (let (task layout)
      (org-tasksync-test--as mac
        (setq task (org-tasksync-test--id-of "todo.org" "TODO Write"))
        (org-tasksync-test--move-heading "todo.org" "TODO Write" "todo.org" nil))
      (org-tasksync-test--sync-twice-each mac linux)
      (org-tasksync-test--should-hold-move mac task "file:todo.org")
      (org-tasksync-test--as mac
        (setq layout (org-tasksync-test--layout "todo.org")))
      (org-tasksync-test--as linux
        (should (equal (org-tasksync-test--layout "todo.org") layout))
        (should (string-match-p "^\\* TODO Write$"
                                (org-tasksync-test--slurp (org-tasksync-test--file "todo.org"))))
        (should (string-match-p "^\\*\\* Sub$"
                                (org-tasksync-test--slurp (org-tasksync-test--file "todo.org"))))))))

(ert-deftest org-tasksync-move-into-a-file-the-other-device-does-not-sync-removes-it-there ()
  (org-tasksync-test--with-two-files
    (org-tasksync-test--as linux
      (setq org-agenda-files (list (org-tasksync-test--file "a.org"))))
    (let (task)
      (org-tasksync-test--as mac
        (setq task (org-tasksync-test--id-of "a.org" "Alpha child"))
        (org-tasksync-test--move-heading "a.org" "Alpha child" "b.org" nil))
      (dolist (device (list mac linux mac linux))
        (org-tasksync-test--as device
          (when (eq device linux) (setq org-agenda-files (list (org-tasksync-test--file "a.org"))))
          (org-tasksync-test--sync)))
      (org-tasksync-test--as linux
        (setq org-agenda-files (list (org-tasksync-test--file "a.org")))
        (should-not (string-match-p "Alpha child"
                                    (org-tasksync-test--slurp (org-tasksync-test--file "a.org"))))
        (should (string-match-p "Beta child"
                                (org-tasksync-test--slurp (org-tasksync-test--file "b.org")))))
      (org-tasksync-test--as mac
        (should (string-match-p "^\\* Alpha child$"
                                (org-tasksync-test--slurp (org-tasksync-test--file "b.org"))))
        (should-not (string-match-p "Alpha child"
                                    (org-tasksync-test--slurp (org-tasksync-test--file "a.org")))))
      (should (= 0 (org-tasksync-test--archive-count)))
      (should (equal "file:b.org"
                     (org-tasksync-event-value
                      (car (last (cl-remove-if-not
                                  (lambda (e) (equal (org-tasksync-event-task e) task))
                                  (org-tasksync-test--events 'parent))))))))))

;;; Archive copies and archive locations

(ert-deftest org-tasksync-deleted-heading-is-copied-even-when-export-is-refused ()
  (org-tasksync-test--with-two
    (org-tasksync-test--as mac
      (org-tasksync-test--delete-heading "Sub")
      (let ((org-tasksync-before-export-hook
             (list (lambda () (org-tasksync-test--edit "todo.org" "Inbox" "Inbox typed")))))
        (should (cl-some (lambda (m) (string-match-p "nothing written" m))
                         (org-tasksync-test--sync))))
      (setq org-tasksync-before-export-hook nil)
      (should (string-match-p "^\\* Sub" (org-tasksync-test--archive-text)))
      (should (= 1 (length (org-tasksync-test--ids (org-tasksync-test--archive-text)))))
      (with-current-buffer (find-buffer-visiting (org-tasksync-test--file "todo.org"))
        (let ((inhibit-message t)) (save-buffer)))
      (org-tasksync-test--sync)
      (should (= 1 (length (org-tasksync-test--ids (org-tasksync-test--archive-text))))))))

(ert-deftest org-tasksync-sync-refuses-an-archive-location-inside-a-synced-file ()
  (org-tasksync-test--with-two
    (org-tasksync-test--as mac
      (let ((org-archive-location "::* Archive")
            (events (length (org-tasksync-test--all-events)))
            (text (org-tasksync-test--todo)))
        (org-tasksync-test--delete-heading "Sub")
        (setq text (org-tasksync-test--todo))
        (let ((err (should-error (org-tasksync-test--sync) :type 'user-error)))
          (should (string-match-p "todo.org" (cadr err)))
          (should (string-match-p "another file" (cadr err))))
        (should (= events (length (org-tasksync-test--all-events))))
        (should (equal text (org-tasksync-test--todo)))
        (should-error (org-tasksync-test--quiet #'org-tasksync-setup) :type 'user-error)))))


(defun org-tasksync-test--todo ()
  "Return the text of todo.org of the current device."
  (org-tasksync-test--slurp (org-tasksync-test--file "todo.org")))

(defun org-tasksync-test--drawer (text)
  "Return the CONFLICT drawer of TEXT, or nil."
  (and (string-match "^:CONFLICT:\n\\(?:.*\n\\)*?:END:\n" text) (match-string 0 text)))

(defun org-tasksync-test--item (field value)
  "Return the drawer item line of the store's candidate of FIELD with VALUE."
  (let ((e (cl-find value (org-tasksync-test--events field)
                    :key #'org-tasksync-event-value :test #'equal)))
    (format "- %s (%s, %s) :: " field (org-tasksync-event-device e)
            (format-time-string "%Y-%m-%d %H:%M" (date-to-time (org-tasksync-event-at e))))))

(defun org-tasksync-test--delete-line (regexp)
  "Delete the line matching REGEXP in todo.org of the current device and save."
  (with-current-buffer (find-file-noselect (org-tasksync-test--file "todo.org"))
    (goto-char (point-min))
    (re-search-forward regexp)
    (delete-region (line-beginning-position) (1+ (line-end-position)))
    (let ((inhibit-message t)) (save-buffer))))

(defmacro org-tasksync-test--sync-both ()
  "Sync `mac' then `linux'."
  '(progn (org-tasksync-test--as mac (org-tasksync-test--sync))
          (org-tasksync-test--as linux (org-tasksync-test--sync))))

(defmacro org-tasksync-test--with-title-conflict (&rest body)
  "Run BODY after both devices edited the title of Write and synced twice.
The edit of `linux' is the later one, so both files show `Write linux'."
  (declare (indent 0))
  `(org-tasksync-test--with-two
     (org-tasksync-test--as mac
       (org-tasksync-test--edit "todo.org" "TODO Write" "TODO Write mac" t))
     (org-tasksync-test--later)
     (org-tasksync-test--as linux
       (org-tasksync-test--edit "todo.org" "TODO Write" "TODO Write linux" t))
     (org-tasksync-test--sync-both)
     (org-tasksync-test--sync-both)
     ,@body))

(defun org-tasksync-test--candidate-ids (field)
  "Return the IDs of the conflicting candidates of FIELD, sorted."
  (sort (mapcar #'org-tasksync-event-id (car (org-tasksync-test--conflicts field))) #'string<))

(ert-deftest org-tasksync-sync-shows-a-conflict-in-a-drawer-on-both-devices ()
  (org-tasksync-test--with-title-conflict
    (let ((item (concat (org-tasksync-test--item 'title "Write mac") "Write mac\n")))
      (dolist (device (list mac linux))
        (org-tasksync-test--as device
          (let ((text (org-tasksync-test--todo)))
            (should (string-match-p "^\\*\\* TODO Write linux\n" text))
            (should (equal (org-tasksync-test--drawer text) (concat ":CONFLICT:\n" item ":END:\n")))
            (should (string-match-p "^\\*\\* TODO Write linux\n:PROPERTIES:\n:ID: [^\n]+\n:END:\n:CONFLICT:\n" text))))))))

(ert-deftest org-tasksync-sync-resolves-a-conflict-by-editing-the-field ()
  (org-tasksync-test--with-title-conflict
    (let ((candidates (org-tasksync-test--candidate-ids 'title)))
      (should (= 2 (length candidates)))
      (org-tasksync-test--as linux
        (should (org-tasksync-test--drawer (org-tasksync-test--todo)))
        (org-tasksync-test--edit "todo.org" "TODO Write linux" "TODO Write both" t))
      (org-tasksync-test--sync-both)
      (org-tasksync-test--sync-both)
      (dolist (device (list mac linux))
        (org-tasksync-test--as device
          (should (string-match-p "^\\*\\* TODO Write both\n" (org-tasksync-test--todo)))
          (should-not (string-match-p ":CONFLICT:" (org-tasksync-test--todo)))))
      (should-not (org-tasksync-test--conflicts 'title))
      (let ((new (cl-find "Write both" (org-tasksync-test--events 'title)
                          :key #'org-tasksync-event-value :test #'equal)))
        (should (equal (sort (copy-sequence (org-tasksync-event-replaces new)) #'string<)
                       candidates))))))

(ert-deftest org-tasksync-sync-resolves-a-conflict-by-deleting-the-item ()
  (org-tasksync-test--with-title-conflict
    (let ((candidates (org-tasksync-test--candidate-ids 'title)))
      (org-tasksync-test--as mac
        (org-tasksync-test--delete-line "^- title ("))
      (org-tasksync-test--sync-both)
      (org-tasksync-test--sync-both)
      (dolist (device (list mac linux))
        (org-tasksync-test--as device
          (should (string-match-p "^\\*\\* TODO Write linux\n" (org-tasksync-test--todo)))
          (should-not (string-match-p ":CONFLICT:" (org-tasksync-test--todo)))))
      (should-not (org-tasksync-test--conflicts 'title))
      (let ((new (cl-find-if (lambda (e) (and (equal (org-tasksync-event-value e) "Write linux")
                                              (= 2 (length (org-tasksync-event-replaces e)))))
                             (org-tasksync-test--events 'title))))
        (should (equal (sort (copy-sequence (org-tasksync-event-replaces new)) #'string<)
                       candidates))))))

(ert-deftest org-tasksync-sync-an-untouched-drawer-changes-nothing ()
  (org-tasksync-test--with-title-conflict
    (let ((events (length (org-tasksync-test--all-events))) texts)
      (dolist (device (list mac linux))
        (org-tasksync-test--as device
          (should (org-tasksync-test--drawer (org-tasksync-test--todo)))
          (push (org-tasksync-test--todo) texts)))
      (org-tasksync-test--sync-both)
      (org-tasksync-test--sync-both)
      (should (= events (length (org-tasksync-test--all-events))))
      (dolist (device (list linux mac))
        (org-tasksync-test--as device
          (should (equal (org-tasksync-test--todo) (pop texts))))))))

(ert-deftest org-tasksync-sync-renders-a-body-conflict-and-resolves-it ()
  (org-tasksync-test--with-two
    (org-tasksync-test--as mac
      (org-tasksync-test--edit "todo.org" "Body text\n" "mac one\nmac two\n" t))
    (org-tasksync-test--later)
    (org-tasksync-test--as linux
      (org-tasksync-test--edit "todo.org" "Body text\n" "linux body\n" t))
    (org-tasksync-test--sync-both)
    (org-tasksync-test--sync-both)
    (dolist (device (list mac linux))
      (org-tasksync-test--as device
        (let ((text (org-tasksync-test--todo)))
          (should (string-match-p "^linux body\n" text))
          (should (equal (org-tasksync-test--drawer text)
                         (concat ":CONFLICT:\n" (org-tasksync-test--item 'body "mac one\nmac two\n")
                                 "mac one\n  | mac two\n:END:\n"))))))
    (let ((candidates (org-tasksync-test--candidate-ids 'body)))
      (org-tasksync-test--as mac
        (org-tasksync-test--edit "todo.org" "linux body" "merged body" t))
      (org-tasksync-test--sync-both)
      (org-tasksync-test--sync-both)
      (dolist (device (list mac linux))
        (org-tasksync-test--as device
          (should (string-match-p "^merged body\n" (org-tasksync-test--todo)))
          (should-not (string-match-p ":CONFLICT:" (org-tasksync-test--todo)))))
      (should-not (org-tasksync-test--conflicts 'body))
      (should (equal (sort (copy-sequence
                            (org-tasksync-event-replaces
                             (cl-find "merged body\n" (org-tasksync-test--events 'body)
                                      :key #'org-tasksync-event-value :test #'equal)))
                           #'string<)
                     candidates)))))

(ert-deftest org-tasksync-sync-resolves-a-body-conflict-with-awkward-lines-by-deleting-the-item ()
  (org-tasksync-test--with-two
    (org-tasksync-test--as mac
      (org-tasksync-test--edit "todo.org" "Body text\n"
                               "mac\n:END:\n*bold* not a heading\n\n:LOGBOOK:\nlast\n" t))
    (org-tasksync-test--later)
    (org-tasksync-test--as linux
      (org-tasksync-test--edit "todo.org" "Body text\n" "linux body\n" t))
    (org-tasksync-test--sync-both)
    (org-tasksync-test--sync-both)
    (dolist (device (list mac linux))
      (org-tasksync-test--as device
        (let ((text (org-tasksync-test--todo)))
          (should (string-match-p "^linux body\n" text))
          (should (string-match-p "^  | :END:\n  | \\*bold\\* not a heading\n  |\n  | :LOGBOOK:\n  | last\n:END:\n"
                                  (org-tasksync-test--drawer text))))))
    (should-not (cl-find-if (lambda (e) (and (stringp (org-tasksync-event-value e))
                                             (string-match-p "linux body" (org-tasksync-event-value e))
                                             (string-match-p "CONFLICT\\|bold"
                                                             (org-tasksync-event-value e))))
                            (org-tasksync-test--events 'body)))
    (let ((candidates (org-tasksync-test--candidate-ids 'body)))
      (org-tasksync-test--as mac
        (with-current-buffer (find-file-noselect (org-tasksync-test--file "todo.org"))
          (goto-char (point-min))
          (re-search-forward "^- body (")
          (let ((beg (line-beginning-position)))
            (re-search-forward "^:END:\n")
            (delete-region beg (match-beginning 0)))
          (let ((inhibit-message t)) (save-buffer))))
      (org-tasksync-test--sync-both)
      (org-tasksync-test--sync-both)
      (dolist (device (list mac linux))
        (org-tasksync-test--as device
          (should (string-match-p "^linux body\n" (org-tasksync-test--todo)))
          (should-not (string-match-p ":CONFLICT:\\|bold" (org-tasksync-test--todo)))))
      (should-not (org-tasksync-test--conflicts 'body))
      (should (= 2 (length candidates))))))

(ert-deftest org-tasksync-sync-deleting-one-item-resolves-only-its-field ()
  (org-tasksync-test--with-two
    (org-tasksync-test--as mac
      (org-tasksync-test--edit "todo.org" "TODO Write" "TODO [#A] Write mac" t))
    (org-tasksync-test--later)
    (org-tasksync-test--as linux
      (org-tasksync-test--edit "todo.org" "TODO Write" "TODO [#B] Write linux" t))
    (org-tasksync-test--sync-both)
    (org-tasksync-test--sync-both)
    (let ((priority (org-tasksync-test--candidate-ids 'priority))
          (title (org-tasksync-test--candidate-ids 'title)))
      (should (= 2 (length priority)))
      (org-tasksync-test--as linux
        (should (string-match-p "\\`:CONFLICT:\n- title (.*\n- priority (.*\n:END:\n\\'"
                                (org-tasksync-test--drawer (org-tasksync-test--todo)))))
      (org-tasksync-test--as mac
        (org-tasksync-test--delete-line "^- title ("))
      (org-tasksync-test--sync-both)
      (org-tasksync-test--sync-both)
      (dolist (device (list mac linux))
        (org-tasksync-test--as device
          (let ((drawer (org-tasksync-test--drawer (org-tasksync-test--todo))))
            (should (string-match-p "^- priority (mac, [^)]*) :: A$" drawer))
            (should-not (string-match-p "^- title" drawer)))))
      (should-not (org-tasksync-test--conflicts 'title))
      (should (equal (org-tasksync-test--candidate-ids 'priority) priority))
      (should (equal (sort (copy-sequence
                            (org-tasksync-event-replaces
                             (cl-find-if (lambda (e) (and (equal (org-tasksync-event-value e) "Write linux")
                                                          (= 2 (length (org-tasksync-event-replaces e)))))
                                         (org-tasksync-test--events 'title))))
                           #'string<)
                     title)))))

(ert-deftest org-tasksync-sync-keeps-the-drawer-out-of-the-body ()
  (org-tasksync-test--with-title-conflict
    (dolist (device (list mac linux))
      (org-tasksync-test--as device
        (should (string-match-p ":CONFLICT:" (org-tasksync-test--todo)))))
    (should-not (cl-find-if (lambda (e) (and (stringp (org-tasksync-event-value e))
                                             (string-match-p "CONFLICT" (org-tasksync-event-value e))))
                            (org-tasksync-test--all-events)))
    (org-tasksync-test--as mac
      (org-tasksync-test--edit "todo.org" "Body text" "Body edited" t))
    (org-tasksync-test--sync-both)
    (org-tasksync-test--sync-both)
    (dolist (device (list mac linux))
      (org-tasksync-test--as device
        (let ((text (org-tasksync-test--todo)))
          (should (string-match-p ":CONFLICT:\n- title" text))
          (should (string-match-p "^Body edited\n" text)))))
    (should-not (cl-find-if (lambda (e) (and (stringp (org-tasksync-event-value e))
                                             (string-match-p "CONFLICT" (org-tasksync-event-value e))))
                            (org-tasksync-test--all-events)))))

(ert-deftest org-tasksync-sync-without-a-conflict-writes-no-drawer ()
  (org-tasksync-test--with-two
    (org-tasksync-test--as mac
      (org-tasksync-test--edit "todo.org" "TODO Write" "TODO Write mac" t))
    (org-tasksync-test--sync-both)
    (org-tasksync-test--sync-both)
    (dolist (device (list mac linux))
      (org-tasksync-test--as device
        (should-not (string-match-p "CONFLICT" (org-tasksync-test--todo)))))))

(ert-deftest org-tasksync-sync-candidates-with-the-same-value-make-no-drawer ()
  (org-tasksync-test--with-two
    (org-tasksync-test--as mac
      (org-tasksync-test--edit "todo.org" "TODO Write" "TODO Write same" t))
    (org-tasksync-test--as linux
      (org-tasksync-test--edit "todo.org" "TODO Write" "TODO Write same" t))
    (org-tasksync-test--sync-both)
    (org-tasksync-test--sync-both)
    (should (= 2 (cl-count "Write same" (org-tasksync-test--events 'title)
                           :key #'org-tasksync-event-value :test #'equal)))
    (let ((events (length (org-tasksync-test--all-events))))
      (dolist (device (list mac linux))
        (org-tasksync-test--as device
          (should-not (string-match-p "CONFLICT" (org-tasksync-test--todo)))
          (should (string-match-p "^\\*\\* TODO Write same\n" (org-tasksync-test--todo)))))
      (org-tasksync-test--sync-both)
      (should (= events (length (org-tasksync-test--all-events)))))))

(defun org-tasksync-test--headings ()
  "Return the heading lines of todo.org of the current device, in order."
  (cl-remove-if-not (lambda (l) (string-match-p "\\`\\*" l))
                    (split-string (org-tasksync-test--todo) "\n")))

(defun org-tasksync-test--parent-drawers ()
  "Return the `parent' items of the CONFLICT drawers of todo.org, by heading."
  (let (found)
    (with-temp-buffer
      (insert (org-tasksync-test--todo))
      (goto-char (point-min))
      (while (re-search-forward "^\\*+ \\(.*\\)$" nil t)
        (let ((title (match-string 1))
              (end (save-excursion (or (and (re-search-forward "^\\*" nil t) (match-beginning 0))
                                       (point-max)))))
          (when (re-search-forward "^- parent (.*$" end t)
            (push (cons title (match-string 0)) found)))))
    (nreverse found)))

(ert-deftest org-tasksync-concurrent-moves-into-each-other-show-one-outline-and-a-conflict ()
  (org-tasksync-test--world ((mac "mac") (linux "linux"))
    (org-tasksync-test--as mac
      (org-tasksync-test--write "todo.org" "* X\n* Y\n* Z\n")
      (org-tasksync-test--quiet #'org-tasksync-setup))
    (org-tasksync-test--as linux
      (org-tasksync-test--quiet #'org-tasksync-setup))
    (org-tasksync-test--as mac
      (org-tasksync-test--move-heading "todo.org" "X" "todo.org" "Y"))
    (org-tasksync-test--later)
    (org-tasksync-test--as linux
      (org-tasksync-test--move-heading "todo.org" "Y" "todo.org" "X"))
    (org-tasksync-test--sync-twice-each mac linux)
    (dolist (device (list mac linux))
      (org-tasksync-test--as device
        (should (equal (sort (org-tasksync-test--headings) #'string<)
                       '("* Y" "* Z" "** X")))
        (should (equal (mapcar #'car (org-tasksync-test--parent-drawers)) '("Y")))
        (should (string-match-p ":: under: X\\'" (cdar (org-tasksync-test--parent-drawers))))))
    (org-tasksync-test--as mac
      (org-tasksync-test--move-heading "todo.org" "Y" "todo.org" "Z"))
    (org-tasksync-test--sync-twice-each mac linux)
    (dolist (device (list mac linux))
      (org-tasksync-test--as device
        (should (equal (sort (org-tasksync-test--headings) #'string<)
                       '("* Z" "** Y" "*** X")))
        (should-not (string-match-p ":CONFLICT:" (org-tasksync-test--todo)))))))

(provide 'org-tasksync-test)
;;; org-tasksync-test.el ends here

;;; Archiving

(defun org-tasksync-test--archive (heading)
  "Archive the subtree of HEADING in todo.org with `org-archive-subtree'."
  (with-current-buffer (find-file-noselect (org-tasksync-test--file "todo.org"))
    (goto-char (point-min))
    (re-search-forward (concat "^\\*+ \\(?:TODO \\)?" heading))
    (beginning-of-line)
    (let ((inhibit-message t))
      (org-archive-subtree)
      (save-buffer))))

(defun org-tasksync-test--delete-heading (heading)
  "Delete the heading HEADING of todo.org, with its subtree, and save."
  (with-current-buffer (find-file-noselect (org-tasksync-test--file "todo.org"))
    (goto-char (point-min))
    (re-search-forward (concat "^\\*+ \\(?:TODO \\)?" heading))
    (beginning-of-line)
    (delete-region (point) (progn (org-end-of-subtree t t) (point)))
    (let ((inhibit-message t)) (save-buffer))))

(defun org-tasksync-test--todo ()
  "Return the text of todo.org of the current device."
  (org-tasksync-test--slurp (org-tasksync-test--file "todo.org")))

(defun org-tasksync-test--archive-text (&optional name)
  "Return the text of the archive file NAME, default todo.org_archive, or \"\"."
  (let ((file (org-tasksync-test--file (or name "todo.org_archive"))))
    (if (file-exists-p file) (org-tasksync-test--slurp file) "")))

(defun org-tasksync-test--picked (task field)
  "Return the picked value of FIELD of TASK in the store."
  (cdr (assq field (gethash task (car (org-tasksync-picked-view
                                       (org-tasksync-test--all-events)))))))

(defun org-tasksync-test--archived-id (heading &optional archive)
  "Return the ID of the heading HEADING in todo.org or the file ARCHIVE."
  (let ((text (concat (org-tasksync-test--todo) (org-tasksync-test--archive-text archive))))
    (when (string-match (concat "^\\*+ \\(?:TODO \\)?" heading "\n\\(?:.*\n\\)*?:ID: +\\([^ \n]+\\)") text)
      (match-string 1 text))))

(ert-deftest org-tasksync-archive-on-one-device-moves-the-heading-on-the-other ()
  (org-tasksync-test--with-two
    (org-tasksync-test--as mac
      (org-tasksync-test--archive "Sub")
      (org-tasksync-test--sync))
    (org-tasksync-test--as linux
      (org-tasksync-test--sync)
      (should-not (string-match-p "Sub" (org-tasksync-test--todo)))
      (should (string-match-p "^\\* Sub" (org-tasksync-test--archive-text)))
      (should (= 1 (length (org-tasksync-test--ids (org-tasksync-test--archive-text))))))
    (org-tasksync-test--as mac
      (should (= 1 (length (org-tasksync-test--ids (org-tasksync-test--archive-text)))))
      (org-tasksync-test--sync)
      (should (= 1 (length (org-tasksync-test--ids (org-tasksync-test--archive-text))))))))

(ert-deftest org-tasksync-deleting-a-heading-copies-it-to-the-archive-file ()
  (let ((org-tasksync-test--tasks "* Projects\n** TODO [#B] Write report :work:\nBody text\n* Inbox\n"))
    (org-tasksync-test--with-two
      (org-tasksync-test--as mac
        (org-tasksync-test--delete-heading "\\[#B\\] Write report")
        (org-tasksync-test--sync)
        (let ((archive (org-tasksync-test--archive-text)))
          (should-not (string-match-p "Write report" (org-tasksync-test--todo)))
          (should (string-match-p "^\\* TODO \\[#B\\] Write report +:work:$" archive))
          (should (string-match-p "^Body text$" archive))
          (should (= 1 (length (org-tasksync-test--ids archive)))))
        (org-tasksync-test--sync)
        (should (= 1 (length (org-tasksync-test--ids (org-tasksync-test--archive-text))))))
      (org-tasksync-test--as linux
        (org-tasksync-test--sync)
        (should-not (string-match-p "Write report" (org-tasksync-test--todo)))
        (should (string-match-p "^\\* TODO \\[#B\\] Write report" (org-tasksync-test--archive-text)))))))

(ert-deftest org-tasksync-archiving-a-parent-archives-its-child-everywhere ()
  (org-tasksync-test--with-two
    (let (parent child)
      (org-tasksync-test--as mac
        (org-tasksync-test--archive "Write")
        (org-tasksync-test--sync)
        (org-tasksync-test--sync)
        (setq parent (org-tasksync-test--archived-id "Write")
              child (org-tasksync-test--archived-id "Sub")))
      (should (eq t (org-tasksync-test--picked parent 'archived)))
      (should (eq t (org-tasksync-test--picked child 'archived)))
      (org-tasksync-test--as linux
        (org-tasksync-test--sync)
        (should-not (string-match-p "Write\\|Sub" (org-tasksync-test--todo)))
        (let ((archive (org-tasksync-test--archive-text)))
          (should (string-match-p "^\\* TODO Write$" archive))
          (should (string-match-p "^\\*\\* Sub$" archive))
          (should (= 2 (length (org-tasksync-test--ids archive)))))))))

(ert-deftest org-tasksync-moving-a-heading-back-from-the-archive-un-archives-it ()
  (org-tasksync-test--with-two
    (let (task)
      (org-tasksync-test--as mac
        (org-tasksync-test--archive "Sub")
        (org-tasksync-test--sync)
        (setq task (org-tasksync-test--archived-id "Sub")))
      (org-tasksync-test--as linux
        (org-tasksync-test--sync)
        (should-not (string-match-p "Sub" (org-tasksync-test--todo))))
      (org-tasksync-test--as mac
        (let ((archive (org-tasksync-test--archive-text)))
          (org-tasksync-test--edit
           "todo.org" "Body text\n"
           (concat "Body text\n" (org-tasksync-org--shift-levels
                                  (substring archive (string-match "^\\* Sub" archive)) 2))
           t)
          (write-region "" nil (org-tasksync-test--file "todo.org_archive") nil 'silent))
        (org-tasksync-test--later)
        (org-tasksync-test--sync)
        (should (string-match-p "^\\*\\*\\* Sub" (org-tasksync-test--todo)))
        (should-not (org-tasksync-test--picked task 'archived))
        (org-tasksync-test--sync)
        (should (string-match-p "^\\*\\*\\* Sub" (org-tasksync-test--todo))))
      (org-tasksync-test--as linux
        (org-tasksync-test--sync)
        (with-current-buffer (find-file-noselect (org-tasksync-test--file "todo.org"))
          (goto-char (point-min))
          (re-search-forward "^\\*\\*\\* Sub")
          (org-up-heading-safe)
          (should (equal (org-get-heading t t t t) "Write")))
        (should (string-match-p "^\\* Sub" (org-tasksync-test--archive-text)))))))

(ert-deftest org-tasksync-un-archive-from-the-store-puts-the-heading-back ()
  (org-tasksync-test--with-two
    (let (task)
      (org-tasksync-test--as mac
        (org-tasksync-test--archive "Sub")
        (org-tasksync-test--sync)
        (setq task (org-tasksync-test--archived-id "Sub")))
      (org-tasksync-test--as linux
        (org-tasksync-test--sync)
        (should-not (string-match-p "Sub" (org-tasksync-test--todo))))
      (let* ((org-tasksync-device-name "phone")
             (store (org-tasksync--store))
             (archived (cl-find-if (lambda (e) (equal (org-tasksync-event-task e) task))
                                   (org-tasksync-test--events 'archived))))
        (org-tasksync-test--later)
        (org-tasksync-store-add
         store (list (org-tasksync-event-new task 'archived nil
                                             (list (org-tasksync-event-id archived))))))
      (org-tasksync-test--as linux
        (org-tasksync-test--sync)
        (with-current-buffer (find-file-noselect (org-tasksync-test--file "todo.org"))
          (goto-char (point-min))
          (re-search-forward "^\\*\\*\\* Sub")
          (org-up-heading-safe)
          (should (equal (org-get-heading t t t t) "Write")))
        (should (string-match-p "^\\* Sub" (org-tasksync-test--archive-text))))
      (org-tasksync-test--as mac
        (org-tasksync-test--sync)
        (should (string-match-p "^\\*\\*\\* Sub" (org-tasksync-test--todo)))))))

(ert-deftest org-tasksync-archive-file-in-the-synced-folder-is-not-synced ()
  (let ((org-archive-location "archive.org::"))
    (org-tasksync-test--with-two
      (let (task)
        (org-tasksync-test--as mac
          (org-tasksync-test--archive "Sub")
          (setq task (org-tasksync-test--archived-id "Sub" "archive.org"))
          (should (member (org-tasksync-test--file "archive.org") (org-agenda-files)))
          (org-tasksync-test--sync)
          (should-not (member (org-tasksync-test--file "archive.org") (org-tasksync-org-files)))
          (should-not (string-match-p "#\\+TASKSYNC" (org-tasksync-test--archive-text "archive.org")))
          (let ((before (length (org-tasksync-test--all-events))))
            (org-tasksync-test--sync)
            (should (= before (length (org-tasksync-test--all-events)))))
          (should (eq t (org-tasksync-test--picked task 'archived)))
          (should (string-match-p "^\\* Sub" (org-tasksync-test--archive-text "archive.org")))
          (should-not (string-match-p "Sub" (org-tasksync-test--todo))))
        (org-tasksync-test--as linux
          (org-tasksync-test--sync)
          (should-not (string-match-p "Sub" (org-tasksync-test--todo)))
          (should (= 1 (length (org-tasksync-test--ids (org-tasksync-test--archive-text "archive.org")))))
          (should-not (string-match-p "#\\+TASKSYNC" (org-tasksync-test--archive-text "archive.org"))))))))

(ert-deftest org-tasksync-a-device-that-joins-later-gets-no-archive-copy ()
  (org-tasksync-test--world ((mac "mac") (late "late"))
    (org-tasksync-test--as mac
      (org-tasksync-test--write "todo.org" org-tasksync-test--tasks)
      (org-tasksync-test--quiet #'org-tasksync-setup)
      (org-tasksync-test--archive "Sub")
      (org-tasksync-test--sync))
    (org-tasksync-test--as late
      (org-tasksync-test--quiet #'org-tasksync-setup)
      (should-not (string-match-p "Sub" (org-tasksync-test--todo)))
      (should (string-match-p "Write" (org-tasksync-test--todo)))
      (org-tasksync-test--sync)
      (should-not (file-exists-p (org-tasksync-test--file "todo.org_archive"))))))

(ert-deftest org-tasksync-archive-while-the-other-device-edits-the-title-loses-nothing ()
  (org-tasksync-test--with-two
    (let (task)
      (org-tasksync-test--as mac
        (setq task (progn (org-tasksync-test--sync) nil))
        (org-tasksync-test--archive "Sub")
        (setq task (org-tasksync-test--archived-id "Sub")))
      (org-tasksync-test--as linux
        (org-tasksync-test--edit "todo.org" "*** Sub" "*** Sub renamed" t))
      (dotimes (_ 2)
        (org-tasksync-test--as mac (org-tasksync-test--sync))
        (org-tasksync-test--as linux (org-tasksync-test--sync)))
      (should (eq t (org-tasksync-test--picked task 'archived)))
      (should (equal (org-tasksync-test--picked task 'title) "Sub renamed"))
      (should-not (org-tasksync-test--conflicts 'title))
      (dolist (device (list mac linux))
        (org-tasksync-test--as device
          (should-not (string-match-p "Sub" (org-tasksync-test--todo)))
          (should (= 1 (length (org-tasksync-test--ids (org-tasksync-test--archive-text))))))))))
