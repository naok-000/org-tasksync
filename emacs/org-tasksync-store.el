;;; org-tasksync-store.el --- Event store and its git implementation  -*- lexical-binding: t -*-

;;; Commentary:

;; DESIGN section 5: a store holds events and shares them between devices.
;; `org-tasksync-git-store' keeps one `<device>.jsonl' file per device in a
;; git clone (DESIGN section 5.1).

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'org-tasksync-event)

(define-error 'org-tasksync-store-rewritten
  "An org-tasksync store file lost content")

(defconst org-tasksync-store--push-attempts 5
  "How many times `org-tasksync-store-add' pushes before it gives up.")

(cl-defgeneric org-tasksync-store-list (store)
  "Return every event in STORE, each ID once.")

(cl-defgeneric org-tasksync-store-add (store events)
  "Keep EVENTS in STORE.  Events STORE already has, by ID, change nothing.")

(cl-defstruct (org-tasksync-git-store (:constructor org-tasksync-git-store-create))
  "A git clone at DIRECTORY, written by the device named DEVICE."
  directory device)

(defun org-tasksync-store--git (store &rest args)
  "Run git with ARGS in the clone of STORE.  Return (STATUS STDOUT STDERR)."
  (let ((default-directory (file-name-as-directory
                            (org-tasksync-git-store-directory store)))
        (errfile (make-temp-file "org-tasksync-git"))
        (coding-system-for-read 'utf-8-unix))
    (unwind-protect
        (with-temp-buffer
          (let ((status (apply #'process-file "git" nil (list t errfile) nil args)))
            (list status (buffer-string)
                  (with-temp-buffer
                    (insert-file-contents errfile)
                    (string-trim (buffer-string))))))
      (delete-file errfile))))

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

(defun org-tasksync-store--read-events (store)
  "Return the events in every .jsonl file of STORE, each ID once.
Lines that do not parse are skipped and counted in a message."
  (let ((seen (make-hash-table :test #'equal))
        (skipped 0)
        events)
    (dolist (file (directory-files (org-tasksync-git-store-directory store)
                                   t "\\.jsonl\\'"))
      (with-temp-buffer
        (insert-file-contents file)
        (dolist (line (split-string (buffer-string) "\n" t))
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
  (org-tasksync-store--read-events store))

(defun org-tasksync-store--push (store branch)
  "Push BRANCH of STORE.  Return t, or nil if another device pushed first."
  (pcase-let ((`(,status ,_ ,err) (org-tasksync-store--git
                                   store "push" "--quiet" "origin" branch)))
    (cond ((eq status 0) t)
          ((string-match-p "\\[rejected\\]\\|\\[remote rejected\\]" err) nil)
          (t (error "git push failed: %s" err)))))

(defun org-tasksync-store--ahead-p (store branch)
  "Return non-nil if BRANCH of STORE has commits origin lacks."
  (let ((remote-ref (concat "refs/remotes/origin/" branch)))
    (and (org-tasksync-store--rev store "HEAD")
         (or (null (org-tasksync-store--rev store remote-ref))
             (> (string-to-number
                 (org-tasksync-store--git-ok
                  store "rev-list" "--count" (concat remote-ref "..HEAD")))
                0)))))

(cl-defmethod org-tasksync-store-add ((store org-tasksync-git-store) events)
  (let* ((have (make-hash-table :test #'equal))
         (branch (org-tasksync-store--branch store))
         (file (expand-file-name (concat (org-tasksync-git-store-device store) ".jsonl")
                                 (org-tasksync-git-store-directory store)))
         new)
    (dolist (e (org-tasksync-store-list store))
      (puthash (org-tasksync-event-id e) t have))
    (dolist (e events)
      (unless (gethash (org-tasksync-event-id e) have)
        (puthash (org-tasksync-event-id e) t have)
        (push e new)))
    (when new
      (setq new (nreverse new))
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
               (org-tasksync-git-store-device store))))
    ;; Commits left by an earlier failed push are pushed too.
    (when (org-tasksync-store--ahead-p store branch)
      (let ((attempts 0))
        (while (not (org-tasksync-store--push store branch))
          (when (>= (cl-incf attempts) org-tasksync-store--push-attempts)
            (error "Push rejected %d times" attempts))
          (org-tasksync-store--pull store))))
    nil))

(provide 'org-tasksync-store)
;;; org-tasksync-store.el ends here
