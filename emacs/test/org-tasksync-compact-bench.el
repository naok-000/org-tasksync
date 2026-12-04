;;; org-tasksync-compact-bench.el --- Measurements of log compaction  -*- lexical-binding: t; -*-

;; The corpus and the 20000 iPhone ops of org-tasksync-bench.el, without and
;; with encryption.  Once with compaction left to the automatic rule, once
;; with it run by hand, so that its own time shows.
;;
;;   emacs --batch -Q -L emacs -L emacs/test -l emacs/test/org-tasksync-compact-bench.el \
;;     -f org-tasksync-compact-bench-run 2>&1 | grep COMPACT

;;; Code:

(require 'org-tasksync-bench)

(defun org-tasksync-compact-bench--report (label value unit)
  (princ (format "COMPACT %-46s %10.2f %s\n" label value unit) #'external-debugging-output))

(defun org-tasksync-compact-bench--iphone-ops ()
  "Write 20000 iPhone ops on the tasks of the current state, encrypted if a key is set."
  (let* ((state (org-tasksync-test--state))
         (tasks (cl-loop for n being the hash-values of (org-tasksync-state-nodes state)
                         when (org-tasksync-node-get n "todo") collect (org-tasksync-node-id n)))
         (ms (org-tasksync--now-ms))
         (lines nil))
    (dotimes (i 20000)
      (push (org-tasksync--encode-line
             (json-serialize `((v . 3) (op . "set") (id . ,(nth (% i (length tasks)) tasks))
                               (field . "todo") (value . ,(if (= 0 (% i 2)) "DONE" "TODO"))
                               (ts . ,(org-tasksync--ms-to-ts (+ ms (* 1000 i))))
                               (dev . ,org-tasksync-test--iphone-writer) (seq . ,(1+ i))))
             (org-tasksync--key))
            lines))
    (write-region (concat (string-join (nreverse lines) "\n") "\n") nil
                  (org-tasksync--log-file org-tasksync-test--iphone-writer (org-tasksync--ms-to-ts ms))
                  nil 'silent)))

(defun org-tasksync-compact-bench--case (key auto)
  (let ((tag (concat (if key "encrypted" "plain") (if auto ", auto" ", by hand")))
        (report #'org-tasksync-compact-bench--report))
    (org-tasksync-test--with-sandbox
      (let ((org-tasksync-encryption-key key)
            (inhibit-message t))
        (org-tasksync-test--as "mac"
          (org-tasksync-bench--corpus)
          (org-tasksync-sync-local))
        (org-tasksync-compact-bench--iphone-ops)
        (org-tasksync-test--as "mac"
          (if auto
              (funcall report (concat tag ": sync after 20000 ops")
                       (org-tasksync-bench--time #'org-tasksync-sync-local) "s")
            (let ((org-tasksync-compact-threshold nil))
              (org-tasksync-sync-local)
              (clrhash org-tasksync--log-cache)
              (funcall report (concat tag ": sync at startup before")
                       (org-tasksync-bench--time #'org-tasksync-sync-local) "s")
              (funcall report (concat tag ": log before") (/ (org-tasksync-bench--log-bytes) 1024.0) "KiB")
              (funcall report (concat tag ": compaction")
                       (org-tasksync-bench--time #'org-tasksync-compact) "s")))
          (funcall report (concat tag ": snapshot")
                   (/ (file-attribute-size (file-attributes (caar (org-tasksync--snapshot-files)))) 1024.0)
                   "KiB")
          (org-tasksync-test--iphone-delete-covered)
          (funcall report (concat tag ": log after iPhone deletes")
                   (/ (org-tasksync-bench--log-bytes) 1024.0) "KiB")
          (clrhash org-tasksync--log-cache)
          (clrhash org-tasksync--snapshot-cache)
          (funcall report (concat tag ": sync at startup after")
                   (org-tasksync-bench--time #'org-tasksync-sync-local) "s"))))))

(defun org-tasksync-compact-bench-run ()
  (dolist (key (list nil (base64-encode-string (make-string 32 ?k) t)))
    (dolist (auto '(t nil))
      (org-tasksync-compact-bench--case key auto))))

(provide 'org-tasksync-compact-bench)
;;; org-tasksync-compact-bench.el ends here
