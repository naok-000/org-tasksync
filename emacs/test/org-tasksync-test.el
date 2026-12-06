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
  "Run BODY with a bare repository and one clone per device in DEVICES.
Each element of DEVICES is (VAR NAME): VAR is bound to a plist of the device's
:name, :org, :state, :store and :root."
  (declare (indent 1))
  `(let* ((root (make-temp-file "org-tasksync-sync" t))
          (process-environment (append org-tasksync-test--git-env process-environment))
          (remote (expand-file-name "remote.git" root))
          (org-tags-column 0)
          ,@(mapcar
             (lambda (d)
               `(,(car d) (list :name ,(cadr d)
                                :root (expand-file-name ,(symbol-name (car d)) root)
                                :org (expand-file-name ,(concat (symbol-name (car d)) "/org/") root)
                                :state (expand-file-name ,(concat (symbol-name (car d)) "/state/") root)
                                :store (expand-file-name ,(concat (symbol-name (car d)) "/store") root))))
             devices))
     (unwind-protect
         (progn
           (org-tasksync-test--git root "init" "--quiet" "--bare" "-b" "main" remote)
           ,@(mapcar
              (lambda (d)
                `(progn (make-directory (plist-get ,(car d) :org) t)
                        (org-tasksync-test--git root "clone" "--quiet" remote
                                                (plist-get ,(car d) :store))))
              devices)
           ,@body)
       (org-tasksync-test--kill-org-buffers)
       (delete-directory root t))))

(defmacro org-tasksync-test--as (device &rest body)
  "Run BODY as DEVICE, with every variable of the package bound to its own."
  (declare (indent 1))
  `(let ((org-tasksync-device-name (plist-get ,device :name))
         (org-directory (plist-get ,device :org))
         (org-agenda-files (list (plist-get ,device :org)))
         (org-tasksync-state-directory (plist-get ,device :state))
         (org-tasksync-store-directory (plist-get ,device :store)))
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
  (org-tasksync-test--quiet #'org-tasksync-sync))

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

(defun org-tasksync-test--events (field)
  "Return the local events of FIELD."
  (cl-remove-if-not (lambda (e) (eq (org-tasksync-event-field e) field))
                    (org-tasksync-local-events)))

(defun org-tasksync-test--later ()
  "Wait so the next event has a later `at'."
  (sleep-for 0.01))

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
        (let ((backups (directory-files org-tasksync-state-directory t "\\`backup-")))
          (should (= (length backups) 1))
          (should (equal (org-tasksync-test--slurp (expand-file-name "mine.org" (car backups)))
                         "* Unrelated\n")))
        (should-not (cl-find "Unrelated" (org-tasksync-local-events)
                             :key #'org-tasksync-event-value :test #'equal))))))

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

(ert-deftest org-tasksync-sync-keeps-both-sides-of-a-conflict ()
  (org-tasksync-test--with-two
    (cl-flet ((sync-both ()
                (org-tasksync-test--as mac (org-tasksync-test--sync))
                (org-tasksync-test--as linux (org-tasksync-test--sync)))
              (conflict ()
                (let (found)
                  (maphash (lambda (key cands)
                             (when (and (eq (cdr key) 'title) (org-tasksync-conflict-p cands))
                               (setq found cands)))
                           (org-tasksync-candidates (org-tasksync-local-events)))
                  found)))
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
          (should (equal (sort (mapcar #'org-tasksync-event-value (conflict)) #'string<)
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
        (should (cl-find-if (lambda (e) (and (equal (org-tasksync-event-task e) task)
                                             (eq (org-tasksync-event-value e) t)))
                            (org-tasksync-test--events 'archived))))
      (org-tasksync-test--as linux
        (org-tasksync-test--sync)
        (should (string-match-p "\\*\\*\\* Sub" (org-tasksync-test--slurp (org-tasksync-test--file "todo.org"))))
        (should (cl-find-if (lambda (e) (and (equal (org-tasksync-event-task e) task)
                                             (eq (org-tasksync-event-value e) t)))
                            (org-tasksync-test--events 'archived)))))))

(ert-deftest org-tasksync-sync-works-offline-and-delivers-later ()
  (org-tasksync-test--with-two
    (org-tasksync-test--as mac
      (let ((url (string-trim (org-tasksync-test--git org-tasksync-store-directory
                                                       "remote" "get-url" "origin"))))
        (org-tasksync-test--git org-tasksync-store-directory
                                "remote" "set-url" "origin" "/nonexistent/remote.git")
        (org-tasksync-test--edit "todo.org" "TODO Write" "TODO Write offline" t)
        (should (cl-some (lambda (m) (string-match-p "store failed" m))
                         (org-tasksync-test--sync)))
        (should (cl-find "Write offline" (org-tasksync-test--events 'title)
                         :key #'org-tasksync-event-value :test #'equal))
        (org-tasksync-test--git org-tasksync-store-directory "remote" "set-url" "origin" url)
        (should-not (cl-some (lambda (m) (string-match-p "store failed" m))
                             (org-tasksync-test--sync)))))
    (org-tasksync-test--as linux
      (org-tasksync-test--sync)
      (should (string-match-p "Write offline"
                              (org-tasksync-test--slurp (org-tasksync-test--file "todo.org")))))))

(ert-deftest org-tasksync-sync-does-not-overwrite-or-record-unsaved-files ()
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
        (let ((before (length (org-tasksync-local-events))))
          (org-tasksync-test--sync)
          (should (= before (length (org-tasksync-local-events)))))
        (should (string-match-p "DONE Write report\n"
                                (org-tasksync-test--slurp (org-tasksync-test--file "todo.org"))))
        (should (= 1 (cl-count "DONE" (org-tasksync-test--events 'todo)
                               :key #'org-tasksync-event-value :test #'equal)))))
    (org-tasksync-test--as mac
      (org-tasksync-test--sync)
      (should (string-match-p "DONE Write report\n"
                              (org-tasksync-test--slurp (org-tasksync-test--file "todo.org")))))))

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
  "Return the number of local `archived' events with value t."
  (cl-count t (org-tasksync-test--events 'archived)
            :key #'org-tasksync-event-value))

(ert-deftest org-tasksync-sync-unsynced-file-is-not-archived-or-written ()
  (org-tasksync-test--with-two-files
    (let (count before)
      (org-tasksync-test--as mac
        (let ((b (org-tasksync-test--file "b.org"))
              (saved (make-temp-file "tasksync-b")))
          (copy-file b saved t)
          (setq org-agenda-files (list (org-tasksync-test--file "a.org")))
          (delete-file b)
          (org-tasksync-test--sync)
          (org-tasksync-test--sync)
          (should-not (file-exists-p b))
          (should (= 0 (org-tasksync-test--archive-count)))
          (should (string-match-p "Alpha child"
                                  (org-tasksync-test--slurp (org-tasksync-test--file "a.org"))))
          (setq before (length (org-tasksync-local-events)))
          (copy-file saved b t)
          (setq org-agenda-files (list org-directory))
          (org-tasksync-test--sync)
          (should (= before (length (org-tasksync-local-events))))
          (should (equal (org-tasksync-test--slurp b) (org-tasksync-test--slurp saved)))))
      (org-tasksync-test--as linux
        (org-tasksync-test--sync)
        (setq count (org-tasksync-test--archive-count))
        (should (= 0 count))
        (should (string-match-p "Beta child"
                                (org-tasksync-test--slurp (org-tasksync-test--file "b.org"))))))))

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

(provide 'org-tasksync-test)
;;; org-tasksync-test.el ends here
