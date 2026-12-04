;;; org-tasksync-bench-scope.el --- Measurements for syncing only opted-in files  -*- lexical-binding: t; -*-

;; The corpus of org-tasksync-bench.el with all three files opted in, then
;; with only notes0.org opted in:
;;
;;   emacs --batch -Q -L emacs -L emacs/test -l emacs/test/org-tasksync-bench-scope.el \
;;     -f org-tasksync-bench-scope-run
;;
;; The opt-in line is written literally, so that the same file also runs
;; against a version without opt-in, where every file is synced and the
;; line is an unknown keyword.

;;; Code:

(require 'org-tasksync-bench)

(defvar org-tasksync-bench-scope--opted nil
  "Files of the corpus that opt in; t means all.")

(defun org-tasksync-bench-scope--write (name content &rest _)
  (with-current-buffer (find-file-noselect (org-tasksync-test--file name))
    (erase-buffer)
    (when (or (eq org-tasksync-bench-scope--opted t)
              (member name org-tasksync-bench-scope--opted))
      (insert "#+TASKSYNC: t\n"))
    (insert content)
    (save-buffer)))

(defun org-tasksync-bench-scope--ids (name)
  (with-temp-buffer
    (insert-file-contents (org-tasksync-test--file name))
    (how-many "^:ID:" (point-min) (point-max))))

(defun org-tasksync-bench-scope--measure (opted)
  (let ((org-tasksync-bench-scope--opted opted)
        (label (if (eq opted t) "all 3 files" (format "%d of 3 files" (length opted)))))
    (advice-add 'org-tasksync-test--write-org :override #'org-tasksync-bench-scope--write)
    (unwind-protect
        (org-tasksync-test--with-sandbox
          (org-tasksync-test--as "mac"
            (org-tasksync-bench--corpus)
            (let* ((first (org-tasksync-bench--time #'org-tasksync-sync-local))
                   (ops (length (org-tasksync--read-all-ops)))
                   (noop (sort (cl-loop repeat 5 collect
                                        (org-tasksync-bench--time #'org-tasksync-sync-local))
                               #'<))
                   (inhibit-message nil))
              (org-tasksync-bench--report (concat label ": first sync") first "s")
              (org-tasksync-bench--report (concat label ": ops after first sync") ops "ops")
              (dotimes (f 3)
                (let ((name (format "notes%d.org" f)))
                  (org-tasksync-bench--report (format "%s: IDs in %s" label name)
                                              (org-tasksync-bench-scope--ids name) "")))
              (org-tasksync-bench--report (concat label ": no-op sync (median of 5)")
                                          (nth 2 noop) "s"))))
      (advice-remove 'org-tasksync-test--write-org #'org-tasksync-bench-scope--write))))

(defun org-tasksync-bench-scope-run ()
  (let ((inhibit-message t))
    (org-tasksync-bench-scope--measure t)
    (org-tasksync-bench-scope--measure '("notes0.org"))))

(provide 'org-tasksync-bench-scope)
;;; org-tasksync-bench-scope.el ends here
