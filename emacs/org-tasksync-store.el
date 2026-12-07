;;; org-tasksync-store.el --- Event store and its git implementation  -*- lexical-binding: t -*-

;;; Commentary:

;; DESIGN section 5: a store holds events and shares them between devices.
;; `org-tasksync-git-store' keeps one `<device>.jsonl' file per device in a
;; git clone that the package manages in `org-tasksync-cache-directory'
;; (DESIGN section 5.1).

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'org-tasksync-event)

(defcustom org-tasksync-store nil
  "Where the events are kept: (METHOD ADDRESS).
For now the only method is `git', whose address is the URL of a git
repository, as in (git \"git@example.com:me/tasks.git\")."
  :type '(choice (const :tag "None" nil)
                 (list :tag "Git" (const git) (string :tag "URL")))
  :group 'org-tasksync)

(defcustom org-tasksync-cache-directory
  (expand-file-name "org-tasksync/"
                    (or (getenv "XDG_CACHE_HOME") (expand-file-name "~/.cache")))
  "Directory for what the package can recreate: clones of the store, and backups.
Deleting a clone is harmless; the next sync clones again."
  :type 'directory
  :group 'org-tasksync)

(define-error 'org-tasksync-store-rewritten
  "An org-tasksync store file lost content")

(defconst org-tasksync-store--push-attempts 5
  "How many times `org-tasksync-store-add' pushes before it gives up.")

(cl-defgeneric org-tasksync-store-open (spec device &optional local)
  "Return the store that the store spec SPEC names, for the device DEVICE.
With LOCAL non-nil, never reach the remote, and return nil when the store
needs the remote to open.")

(cl-defgeneric org-tasksync-store-known (store)
  "Return (EVENTS . VERSION) as of the last `list' or `add' of STORE.
Never reach the remote.")

(cl-defgeneric org-tasksync-store-list (store)
  "Return (EVENTS . VERSION): every event in STORE, each ID once, and its version.")

(cl-defgeneric org-tasksync-store-add (store events)
  "Keep EVENTS in STORE and return the new version.
Events STORE already has, by ID, change nothing.  Signal an error, having
kept none of EVENTS, if that fails.")

(cl-defgeneric org-tasksync-store-at (store version)
  "Return the events STORE had at VERSION; nil if it does not know VERSION.")

(cl-defstruct (org-tasksync-git-store (:constructor org-tasksync-git-store-create))
  "A git clone at DIRECTORY of the repository at URL, written by DEVICE."
  directory url device)

(defun org-tasksync-store--run (dir &rest args)
  "Run git with ARGS in DIR.  Return (STATUS STDOUT STDERR)."
  (let ((default-directory (file-name-as-directory dir))
        (errfile (make-temp-file "org-tasksync-git"))
        (coding-system-for-read (or coding-system-for-read 'utf-8-unix)))
    (unwind-protect
        (with-temp-buffer
          (let ((status (apply #'process-file "git" nil (list t errfile) nil args)))
            (list status (buffer-string)
                  (with-temp-buffer
                    (insert-file-contents errfile)
                    (string-trim (buffer-string))))))
      (delete-file errfile))))

(cl-defmethod org-tasksync-store-open ((spec (head git)) device &optional local)
  (let* ((url (cadr spec))
         (dir (expand-file-name
               (format "%s-%s" (replace-regexp-in-string "[^[:alnum:]._-]" "_" device)
                       (substring (sha1 url) 0 8))
               org-tasksync-cache-directory)))
    (unless (or local (file-directory-p (expand-file-name ".git" dir)))
      (make-directory org-tasksync-cache-directory t)
      (pcase-let ((`(,status ,_ ,err)
                   (org-tasksync-store--run org-tasksync-cache-directory
                                            "clone" "--quiet" url dir)))
        (unless (eq status 0) (error "git clone failed: %s" err))))
    (when (file-directory-p (expand-file-name ".git" dir))
      (org-tasksync-store--use-main-if-empty dir)
      (org-tasksync-git-store-create :directory dir :url url :device device))))

(defun org-tasksync-store--use-main-if-empty (dir)
  "Point the clone at DIR to `main' if its remote has no branch yet.
The remote's unborn HEAD and the global git config are ignored, so every
device writes to the same branch."
  (when (string-empty-p
         (nth 1 (org-tasksync-store--run
                 dir "for-each-ref" "--count=1" "refs/remotes/origin")))
    (org-tasksync-store--run dir "symbolic-ref" "HEAD" "refs/heads/main")))

(defun org-tasksync-store--git (store &rest args)
  "Run git with ARGS in the clone of STORE.  Return (STATUS STDOUT STDERR)."
  (apply #'org-tasksync-store--run (org-tasksync-git-store-directory store) args))

(defun org-tasksync-store--git-ok (store &rest args)
  "Run git with ARGS in STORE and return stdout; signal an error on failure."
  (pcase-let ((`(,status ,out ,err) (apply #'org-tasksync-store--git store args)))
    (unless (eq status 0)
      (error "git %s failed (%s): %s" (string-join args " ") status err))
    out))

(defun org-tasksync-store--rev (store ref)
  "Return the commit REF names in STORE, or nil if it names none."
  (pcase-let ((`(,status ,out) (org-tasksync-store--git
                                store "rev-parse" "--verify" "--quiet"
                                (concat ref "^{commit}"))))
    (and (eq status 0) (string-trim out))))

(defun org-tasksync-store--branch (store)
  "Return the branch checked out in the clone of STORE."
  (string-trim
   (org-tasksync-store--git-ok store "symbolic-ref" "--short" "HEAD")))

(defun org-tasksync-store--blob (store rev file)
  "Return FILE as committed in REV, or nil if REV has no such file."
  (pcase-let ((`(,status ,out) (let ((coding-system-for-read 'no-conversion))
                                 (org-tasksync-store--git
                                  store "show" (format "%s:%s" rev file)))))
    (and (eq status 0) out)))

(defun org-tasksync-store--check-grew (store old new remote-ref)
  "Check that every .jsonl file of commit OLD only grew in commit NEW.
If not, put REMOTE-REF back at OLD and signal `org-tasksync-store-rewritten'."
  (dolist (file (split-string
                 (org-tasksync-store--git-ok store "ls-tree" "-r" "--name-only" old)
                 "\n" t))
    (when (string-suffix-p ".jsonl" file)
      (let ((before (org-tasksync-store--blob store old file))
            (after (org-tasksync-store--blob store new file)))
        (unless (and after (string-prefix-p before after))
          (org-tasksync-store--git-ok store "update-ref" remote-ref old)
          (signal 'org-tasksync-store-rewritten
                  (list (format "%s %s in the store"
                                file (if after "lost content" "disappeared")))))))))

(defun org-tasksync-store--pull (store)
  "Fetch and rebase the clone of STORE onto its upstream.
Signal `org-tasksync-store-rewritten', leaving the clone as it was, if the
upstream dropped content from any .jsonl file."
  (let* ((branch (org-tasksync-store--branch store))
         (remote-ref (concat "refs/remotes/origin/" branch))
         (old (org-tasksync-store--rev store remote-ref)))
    (org-tasksync-store--git-ok store "fetch" "--quiet" "origin")
    (when-let* ((new (org-tasksync-store--rev store remote-ref)))
      (when old (org-tasksync-store--check-grew store old new remote-ref))
      (if (org-tasksync-store--rev store "HEAD")
          (pcase-let ((`(,status ,_ ,err)
                       (org-tasksync-store--git store "rebase" new)))
            (unless (eq status 0)
              (org-tasksync-store--git store "rebase" "--abort")
              (error "git rebase failed: %s" err)))
        (org-tasksync-store--git-ok store "reset" "--hard" new)))))

(defun org-tasksync-store--version (store)
  "Return the version of STORE: the commit `origin/<branch>' points at, or nil."
  (org-tasksync-store--rev
   store (concat "refs/remotes/origin/" (org-tasksync-store--branch store))))

(defun org-tasksync-store--events-at (store version)
  "Return the events in every .jsonl file of STORE at the commit VERSION.
Each ID is once.  Lines that do not parse are skipped and counted in a message."
  (let ((seen (make-hash-table :test #'equal))
        (skipped 0)
        events)
    (dolist (file (split-string
                   (org-tasksync-store--git-ok store "ls-tree" "--name-only" version)
                   "\n" t))
      (when (string-suffix-p ".jsonl" file)
        (dolist (line (split-string
                       (decode-coding-string
                        (or (org-tasksync-store--blob store version file) "") 'utf-8)
                       "\n" t))
          (condition-case nil
              (let ((event (org-tasksync-event-read line)))
                (unless (gethash (org-tasksync-event-id event) seen)
                  (puthash (org-tasksync-event-id event) t seen)
                  (push event events)))
            (org-tasksync-bad-event (cl-incf skipped))))))
    (when (> skipped 0)
      (message "org-tasksync: skipped %d line(s) this version cannot read" skipped))
    (nreverse events)))

(cl-defmethod org-tasksync-store-list ((store org-tasksync-git-store))
  (org-tasksync-store--pull store)
  (let ((version (org-tasksync-store--version store)))
    (cons (and version (org-tasksync-store--events-at store version)) version)))

(cl-defmethod org-tasksync-store-known ((store org-tasksync-git-store))
  (let ((version (org-tasksync-store--version store)))
    (cons (and version (org-tasksync-store--events-at store version)) version)))

(cl-defmethod org-tasksync-store-at ((store org-tasksync-git-store) version)
  (and (stringp version)
       (string-match-p "\\`[0-9a-f]\\{7,64\\}\\'" version)
       (org-tasksync-store--rev store version)
       (org-tasksync-store--events-at store version)))

(defun org-tasksync-store--push (store branch)
  "Push BRANCH of STORE.  Return t, or nil if another device pushed first."
  (pcase-let ((`(,status ,_ ,err) (org-tasksync-store--git
                                   store "push" "--quiet" "origin" branch)))
    (cond ((eq status 0) t)
          ((string-match-p "\\[rejected\\]\\|\\[remote rejected\\]" err) nil)
          (t (error "git push failed: %s" err)))))

(defun org-tasksync-store--drop (store branch)
  "Drop what the clone of STORE holds beyond `origin/BRANCH'."
  (let ((remote-ref (concat "refs/remotes/origin/" branch)))
    (if (org-tasksync-store--rev store remote-ref)
        (org-tasksync-store--git store "reset" "--quiet" "--hard" remote-ref)
      (org-tasksync-store--git store "update-ref" "-d" "HEAD")
      (org-tasksync-store--git store "read-tree" "--empty"))
    (org-tasksync-store--git store "clean" "--quiet" "-fd")))

(cl-defmethod org-tasksync-store-add ((store org-tasksync-git-store) events)
  (let* ((have (make-hash-table :test #'equal))
         (branch (org-tasksync-store--branch store))
         (file (expand-file-name (concat (org-tasksync-git-store-device store) ".jsonl")
                                 (org-tasksync-git-store-directory store)))
         new)
    (dolist (e (car (org-tasksync-store-list store)))
      (puthash (org-tasksync-event-id e) t have))
    (dolist (e events)
      (unless (gethash (org-tasksync-event-id e) have)
        (puthash (org-tasksync-event-id e) t have)
        (push e new)))
    (when new
      (setq new (nreverse new))
      (condition-case err
          (progn
            (with-temp-buffer
              (when (file-exists-p file)
                (insert-file-contents file)
                (goto-char (point-max))
                (unless (or (bobp) (eq (char-before) ?\n)) (insert "\n")))
              (goto-char (point-max))
              (dolist (e new) (insert (org-tasksync-event-write e) "\n"))
              (let ((coding-system-for-write 'utf-8-unix))
                (write-region nil nil file)))
            (org-tasksync-store--git-ok store "add" (file-name-nondirectory file))
            (org-tasksync-store--git-ok
             store "commit" "--quiet" "-m"
             (format "Add %d event(s) from %s" (length new)
                     (org-tasksync-git-store-device store)))
            (let ((attempts 0))
              (while (not (org-tasksync-store--push store branch))
                (when (>= (cl-incf attempts) org-tasksync-store--push-attempts)
                  (error "Push rejected %d times" attempts))
                (org-tasksync-store--pull store))))
        (error (org-tasksync-store--drop store branch)
               (signal (car err) (cdr err)))))
    (org-tasksync-store--version store)))

;;; The child Emacs of a background sync

(defun org-tasksync-store--send (spec device file)
  "Send the events in FILE to the store SPEC names, for DEVICE.
FILE has one event per line.  List the store instead when FILE has none.
Return the exit status for the child: 0, 3 when the store lost content, or 1."
  (condition-case err
      (let ((events (with-temp-buffer
                      (insert-file-contents file)
                      (mapcar #'org-tasksync-event-read
                              (split-string (buffer-string) "\n" t))))
            (store (org-tasksync-store-open spec device)))
        (if events
            (org-tasksync-store-add store events)
          (org-tasksync-store-list store))
        0)
    (org-tasksync-store-rewritten
     (message "%s" (error-message-string err)) 3)
    (error (message "%s" (error-message-string err)) 1)))

(defun org-tasksync-store-batch-send ()
  "Entry point of the child Emacs of a background sync, run with `emacs --batch'.
The command line after `-f org-tasksync-store-batch-send' holds four arguments:
the store spec as printed Lisp, the device name, the cache directory and the
events file.  Exit with 0 on success, 3 when the store lost content, and 1 on
any other failure, with the message on stderr."
  (pcase-let ((`(,spec ,device ,cache ,file) command-line-args-left))
    (setq command-line-args-left nil)
    (let ((org-tasksync-cache-directory cache))
      (kill-emacs (org-tasksync-store--send (car (read-from-string spec))
                                            device file)))))

(provide 'org-tasksync-store)
;;; org-tasksync-store.el ends here
