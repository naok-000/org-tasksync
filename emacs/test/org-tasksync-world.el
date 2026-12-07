;;; org-tasksync-world.el --- Two devices sharing a store, for tests  -*- lexical-binding: t -*-

;;; Code:

(require 'ert)
(require 'org-tasksync)
(require 'cl-lib)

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

(defun org-tasksync-test--end-job ()
  "End a sync that a failed test left running, so it cannot fail later tests."
  (when-let* ((job org-tasksync--job))
    (setq org-tasksync--job nil)
    (when-let* ((process (org-tasksync--job-process job)))
      (when (process-live-p process) (kill-process process))
      (when (buffer-live-p (process-buffer process))
        (kill-buffer (process-buffer process))))
    (when-let* ((file (org-tasksync--job-events-file job)))
      (ignore-errors (delete-file file))))
  (setq org-tasksync--again nil))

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
       (org-tasksync-test--end-job)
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

(defun org-tasksync-test--stopped-p ()
  "Return non-nil when the last sync ended without a write: stopped or unsent."
  (and (memq (car org-tasksync-status) '(stopped unsent)) t))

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

(provide 'org-tasksync-world)
;;; org-tasksync-world.el ends here
