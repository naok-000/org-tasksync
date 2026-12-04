;;; org-tasksync-bench.el --- Shared measurements for comparing designs  -*- lexical-binding: t; -*-

;; Prints one line per measurement, the same on every branch, so that design
;; experiments can be compared:
;;
;;   emacs --batch -Q -L emacs -L emacs/test -l emacs/test/org-tasksync-bench.el \
;;     -f org-tasksync-bench-run
;;
;; Corpus: 3 files, 300 TODO headings among 1700 note headings (bodies of a
;; few lines), as an agenda directory that also holds notes.
;; History: an iPhone that toggled TODO/DONE and edited titles 20000 times.

;;; Code:

(require 'org-tasksync-test)

(defun org-tasksync-bench--corpus ()
  "Write the corpus into the current device's org directory."
  (dotimes (f 3)
    (org-tasksync-test--write-org
     (format "notes%d.org" f)
     (with-temp-buffer
       (dotimes (p 40)
         (insert (format "* Project %d-%d\n" f p))
         (dotimes (k 15)
           (if (= 0 (% k 6))
               (insert (format "** TODO Task %d-%d-%d\nDEADLINE: <2026-12-%02d Sat>\nSome detail.\n"
                               f p k (1+ (% k 28))))
             (insert (format "** Note %d-%d-%d\nA paragraph of notes, line one.\nLine two.\nLine three.\n"
                             f p k)))))
       (buffer-string)))))

(defun org-tasksync-bench--log-bytes ()
  (apply #'+ (mapcar (lambda (f) (file-attribute-size (file-attributes f)))
                     (directory-files (org-tasksync--log-dir) t "\\`[^.]"))))

(defun org-tasksync-bench--time (fn)
  (let ((start (float-time)))
    (funcall fn)
    (- (float-time) start)))

(defun org-tasksync-bench--report (label value unit)
  (message "BENCH %-38s %10.2f %s" label value unit))

(defun org-tasksync-bench-run ()
  (let ((inhibit-message t))
    (org-tasksync-test--with-sandbox
      (org-tasksync-test--as "mac"
        (org-tasksync-bench--corpus)
        (let ((ops-before (length (org-tasksync--read-all-ops))))
          (let ((inhibit-message nil))
            (org-tasksync-bench--report "first sync" (org-tasksync-bench--time #'org-tasksync-sync-local) "s")
            (org-tasksync-bench--report "ops after first sync"
                                        (- (length (org-tasksync--read-all-ops)) ops-before) "ops")
            (org-tasksync-bench--report "log after first sync" (/ (org-tasksync-bench--log-bytes) 1024.0) "KiB")
            (org-tasksync-bench--report "no-op sync" (org-tasksync-bench--time #'org-tasksync-sync-local) "s"))))
      ;; Long use: many iPhone edits on the tasks.
      (let* ((state (org-tasksync-test--state))
             (tasks (cl-loop for n being the hash-values of (org-tasksync-state-nodes state)
                             when (org-tasksync-node-get n "todo") collect (org-tasksync-node-id n)))
             (lines nil)
             (ms (org-tasksync--now-ms)))
        (when tasks
          (dotimes (i 20000)
            (let ((id (nth (% i (length tasks)) tasks)))
              (push (json-serialize
                     `((v . 2) (op . "set") (id . ,id)
                       ,@(if (= 0 (% i 2))
                             `((field . "todo") (value . ,(if (= 0 (% i 4)) "DONE" "TODO")))
                           `((field . "title") (value . ,(format "Task edited %d" i))))
                       (ts . ,(org-tasksync--ms-to-ts (+ ms (* 1000 i))))
                       (dev . ,org-tasksync-test--iphone-writer) (seq . ,(1+ i))))
                    lines)))
          (write-region (concat (string-join (nreverse lines) "\n") "\n") nil
                        (org-tasksync--log-file org-tasksync-test--iphone-writer
                                                (org-tasksync--ms-to-ts ms))
                        nil 'silent)))
      (org-tasksync-test--as "mac"
        (let ((inhibit-message nil))
          (org-tasksync-bench--report "sync after 20000 iPhone ops" (org-tasksync-bench--time #'org-tasksync-sync-local) "s")
          (clrhash org-tasksync--log-cache)
          (org-tasksync-bench--report "sync at startup (log re-read)" (org-tasksync-bench--time #'org-tasksync-sync-local) "s")
          ;; A branch that compacts logs does it here, through its own entry point.
          (when (fboundp 'org-tasksync-compact)
            (org-tasksync-bench--report "compaction" (org-tasksync-bench--time #'org-tasksync-compact) "s")
            (clrhash org-tasksync--log-cache)
            (org-tasksync-bench--report "sync at startup after compaction"
                                        (org-tasksync-bench--time #'org-tasksync-sync-local) "s"))
          (org-tasksync-bench--report "log total" (/ (org-tasksync-bench--log-bytes) 1024.0) "KiB")))
      ;; compact-rewrite only: each device compacts its own files, so the
      ;; iPhone's 20000 ops shrink only when the iPhone compacts.  Its rules
      ;; are the ones `org-tasksync--compact' applies (testdata/compact.json).
      (when (fboundp 'org-tasksync--compact)
        (let ((org-tasksync-device "iphone")
              (org-tasksync--bases (make-hash-table :test 'equal))
              (org-tasksync--writer-id org-tasksync-test--iphone-writer)
              (org-tasksync-state-file (expand-file-name "state-iphone.eld" org-tasksync-test--base))
              (inhibit-message nil))
          (org-tasksync-bench--report "iPhone compacts its 20000 ops" (org-tasksync-bench--time #'org-tasksync--compact) "s"))
        (org-tasksync-test--as "mac"
          (let ((inhibit-message nil))
            (clrhash org-tasksync--log-cache)
            (org-tasksync-bench--report "sync at startup after iPhone compacts"
                                        (org-tasksync-bench--time #'org-tasksync-sync-local) "s")
            (org-tasksync-bench--report "log total after iPhone compacts"
                                        (/ (org-tasksync-bench--log-bytes) 1024.0) "KiB")))))))

(provide 'org-tasksync-bench)
;;; org-tasksync-bench.el ends here
