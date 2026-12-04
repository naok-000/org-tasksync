;;; org-tasksync-scope-measure.el --- How much the sync scope keeps out of the logs  -*- lexical-binding: t; -*-

;; Prints IDs added and operations written for the bench corpus and for a
;; notes-only file.  It uses only functions every branch has, so that it can
;; also be run against an older org-tasksync.el:
;;
;;   emacs --batch -Q -L emacs -L emacs/test -l emacs/test/org-tasksync-scope-measure.el \
;;     -f org-tasksync-scope-measure-run

;;; Code:

(require 'org-tasksync-bench)

(defun org-tasksync-scope-measure--count-ids ()
  (let ((n 0) (total 0))
    (dolist (f (directory-files org-directory t "\\.org\\'"))
      (with-current-buffer (find-file-noselect f)
        (revert-buffer t t t)
        (org-tasksync--do-headings
          (cl-incf total)
          (when (org-entry-get nil "ID") (cl-incf n)))))
    (cons n total)))

(defun org-tasksync-scope-measure--report (label v) (princ (format "MEASURE %-44s %s\n" label v) #'external-debugging-output))

(defun org-tasksync-scope-measure--ops-by-kind (ops)
  (let (alist)
    (dolist (op ops)
      (let ((k (if (org-tasksync--internal-id-p (org-tasksync-op-id op)) "config"
                 (org-tasksync-op-op op))))
        (setf (alist-get k alist 0 nil #'equal) (1+ (alist-get k alist 0 nil #'equal)))))
    alist))

(defun org-tasksync-scope-measure-run ()
  (let ((inhibit-message t))
    ;; 1. Bench corpus.
    (org-tasksync-test--with-sandbox
      (org-tasksync-test--as "mac"
        (org-tasksync-bench--corpus)
        (org-tasksync-sync-local)
        (let ((ids (org-tasksync-scope-measure--count-ids)) (ops (org-tasksync--read-all-ops)))
          (org-tasksync-scope-measure--report "corpus: headings with :ID: / all headings" (format "%d / %d" (car ids) (cdr ids)))
          (org-tasksync-scope-measure--report "corpus: ops of first sync" (length ops))
          (org-tasksync-scope-measure--report "corpus: ops by kind" (org-tasksync-scope-measure--ops-by-kind ops))
          (org-tasksync-scope-measure--report "corpus: op lines containing note text"
                     (cl-count-if (lambda (op) (string-match-p "A paragraph of notes" (prin1-to-string op))) ops))
          ;; Editing 100 notes.
          (dolist (f (directory-files org-directory t "\\.org\\'"))
            (with-current-buffer (find-file-noselect f)
              (goto-char (point-min))
              (let ((n 0))
                (while (and (< n 34) (re-search-forward "^Line two\\.$" nil t))
                  (replace-match "Line two, edited.") (cl-incf n)))
              (save-buffer)))
          (org-tasksync-scope-measure--report "corpus: ops after editing 102 note bodies" (let ((org-tasksync-bulk-limit nil)) (org-tasksync-sync-local))))))
    ;; 2. A notes-only file.
    (org-tasksync-test--with-sandbox
      (org-tasksync-test--as "mac"
        (let ((text (with-temp-buffer
                      (dotimes (i 200)
                        (insert (format "* Note %d\nSome text.\n** Detail %d\nMore text.\n" i i)))
                      (buffer-string))))
          (org-tasksync-test--write-org "notes.org" text)
          (set-file-times (org-tasksync-test--file "notes.org") 0)
          (let ((secs (org-tasksync-bench--time #'org-tasksync-sync-local)))
            (org-tasksync-scope-measure--report "notes-only file: first sync" (format "%.2f s" secs)))
          (let ((ids (org-tasksync-scope-measure--count-ids)) (ops (org-tasksync--read-all-ops)))
            (org-tasksync-scope-measure--report "notes-only file: headings with :ID: / all" (format "%d / %d" (car ids) (cdr ids)))
            (org-tasksync-scope-measure--report "notes-only file: ops" (org-tasksync-scope-measure--ops-by-kind ops))
            (org-tasksync-scope-measure--report "notes-only file: content unchanged"
                       (equal text (org-tasksync-test--read-org "notes.org")))
            (org-tasksync-scope-measure--report "notes-only file: mtime unchanged"
                       (time-equal-p 0 (file-attribute-modification-time
                                        (file-attributes (org-tasksync-test--file "notes.org")))))))))))

(provide 'org-tasksync-scope-measure)
;;; org-tasksync-scope-measure.el ends here
