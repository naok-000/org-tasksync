;;; org-tasksync-review-test.el --- Reproductions of issues found in review  -*- lexical-binding: t; -*-

;; Run with:
;;   emacs --batch -Q -L emacs -L emacs/test -l emacs/test/org-tasksync-review-test.el \
;;     -f ert-run-tests-batch-and-exit
;;
;; Each test asserts the behaviour we want.  Tests marked
;; `:expected-result :failed' reproduce a problem that is not fixed yet.

;;; Code:

(require 'org-tasksync-test)

(defun org-tasksync-review--ops-for (id)
  (cl-remove-if-not (lambda (op) (equal (org-tasksync-op-id op) id))
                    (org-tasksync--read-all-ops)))

(defun org-tasksync-review--state ()
  (car (org-tasksync-reduce (org-tasksync--read-all-ops))))

;;;; 1. Devices with different TODO keywords keep rewriting #config

(ert-deftest org-tasksync-review-keywords-ping-pong ()
  :expected-result :failed
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--as "mac"
      (org-tasksync-test--write-org "inbox.org" "* TODO x\n")
      (org-tasksync-sync-local))
    (dotimes (_ 3)
      (let ((org-todo-keywords '((sequence "TODO" "|" "DONE"))))
        (org-tasksync-test--as "linux" (org-tasksync-sync-local)))
      (org-tasksync-test--as "mac" (org-tasksync-sync-local)))
    ;; Each sync of each device appends one more keywords op (and, with
    ;; the git transport, one more commit), forever.
    (should (<= (length (org-tasksync-review--ops-for org-tasksync-config-id)) 2))))

;;;; 2. A stale copy of the org files on a new device wins over newer state

(ert-deftest org-tasksync-review-stale-copy-overrides-newer-state ()
  :expected-result :failed
  (org-tasksync-test--with-sandbox
    (let (stale id)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO 共有\n")
        (org-tasksync-test--sync)
        (setq stale (org-tasksync-test--read-org "inbox.org")
              id (org-tasksync-test--id-of "inbox.org" "共有"))
        ;; Later the Mac changes the task.
        (org-tasksync-test--edit "inbox.org"
          (re-search-forward "共有") (org-todo "DONE"))
        (org-tasksync-test--sync))
      ;; Linux starts from last week's copy (setup.md 2.3 says copies are fine).
      (org-tasksync-test--as "linux"
        (org-tasksync-test--write-org "inbox.org" stale)
        (org-tasksync-sync-local)
        (should (equal "DONE" (org-tasksync-node-get
                               (gethash id (org-tasksync-review--state)) "todo")))))))

;;;; 3. Deleting the state cache (setup.md "困ったとき") reverts remote changes

(ert-deftest org-tasksync-review-deleting-cache-reverts-remote-change ()
  :expected-result :failed
  (org-tasksync-test--with-sandbox
    (let (id)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO 元のタイトル\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "inbox.org" "元のタイトル")))
      (org-tasksync-test--iphone `((op . "set") (id . ,id) (field . "title")
                                   (value . "iPhone で直したタイトル")))
      (org-tasksync-test--as "mac"
        (delete-file org-tasksync-state-file)
        (org-tasksync-sync-local)
        (should (equal "iPhone で直したタイトル"
                       (org-tasksync-node-get (gethash id (org-tasksync-review--state))
                                              "title")))))))

;;;; 4. `file' of descendants is not updated by an iPhone move

(ert-deftest org-tasksync-review-child-of-moved-subtree-loses-parent ()
  :expected-result :failed
  (org-tasksync-test--with-sandbox
    (let (p k q (c "cccccccc-0000-0000-0000-000000000000"))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "a.org" "* P\n** K\n")
        (org-tasksync-test--write-org "b.org" "* Q\n")
        (org-tasksync-test--sync)
        (setq p (org-tasksync-test--id-of "a.org" "P")
              k (org-tasksync-test--id-of "a.org" "K")
              q (org-tasksync-test--id-of "b.org" "Q")))
      ;; What TaskActions.move / TaskActions.create produce on the iPhone:
      ;; P goes under Q (file b.org); K keeps file a.org in the iPhone's
      ;; state, so a new child of K is created with file a.org.
      (org-tasksync-test--iphone
       `((op . "move") (id . ,p) (parent . ,q) (file . "b.org"))
       `((op . "create") (id . ,c) (parent . ,k) (file . "a.org")
         (fields . ((title . "C") (todo . "TODO")))))
      (org-tasksync-test--as "mac"
        (org-tasksync-sync-local)
        (org-tasksync-sync-local)
        (should (equal k (org-tasksync-node-parent
                          (gethash c (org-tasksync-review--state)))))))))

;;;; 5. Duplicated :ID: (copying a subtree with yank) is silently ignored

(ert-deftest org-tasksync-review-duplicate-id-copy-is-lost ()
  :expected-result :failed
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--as "mac"
      (org-tasksync-test--write-org "inbox.org" "* TODO 元\n")
      (org-tasksync-test--sync)
      (org-tasksync-test--edit "inbox.org"
        (org-copy-subtree)
        (goto-char (point-max))
        (org-paste-subtree 1)
        (goto-char (point-max))
        (re-search-backward "元")
        (replace-match "コピー"))
      (org-tasksync-sync-local)
      ;; The copy should become its own task (or at least be reported).
      (should (cl-some (lambda (n) (equal "コピー" (org-tasksync-node-get n "title")))
                       (hash-table-values (org-tasksync-review--state)))))))

;;;; 6. Deleting a whole org file resurrects it (deleting a heading archives it)

(ert-deftest org-tasksync-review-deleted-file-is-recreated ()
  :expected-result :failed
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--as "mac"
      (org-tasksync-test--write-org "old.org" "* TODO 古いファイルのタスク\n")
      (org-tasksync-test--sync)
      (kill-buffer (find-buffer-visiting (org-tasksync-test--file "old.org")))
      (delete-file (org-tasksync-test--file "old.org"))
      (org-tasksync-sync-local)
      (should-not (file-exists-p (org-tasksync-test--file "old.org"))))))

;;;; 7. A remote refile into a file with unsaved changes waits for the save
;; (suspected in review, but the code handles it; kept as a regression test)

(ert-deftest org-tasksync-review-refile-into-unsaved-file-waits ()
  (org-tasksync-test--with-sandbox
    (let (id)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "a.org" "* TODO 移すもの\n")
        (org-tasksync-test--write-org "inbox.org" "* メモ\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "a.org" "移すもの"))
        ;; inbox.org is being edited and not saved yet.
        (with-current-buffer (find-file-noselect (org-tasksync-test--file "inbox.org"))
          (goto-char (point-max))
          (insert "書きかけ\n")))
      (org-tasksync-test--iphone `((op . "move") (id . ,id) (parent . :null) (file . "inbox.org")))
      (org-tasksync-test--as "mac"
        (org-tasksync-sync-local)          ; skipped: inbox.org is unsaved
        (with-current-buffer (find-file-noselect (org-tasksync-test--file "inbox.org"))
          (save-buffer))
        (org-tasksync-sync-local)
        (should (equal "inbox.org" (org-tasksync-node-file
                                    (gethash id (org-tasksync-review--state)))))))))

;;;; 8. Ops of an unknown future format version are applied as v1

(ert-deftest org-tasksync-review-future-version-is-applied ()
  :expected-result :failed
  (should-not (org-tasksync--json-to-op
               '((v . 2) (op . "set") (id . "x") (field . "title") (value . "?")
                 (ts . "2026-01-01T00:00:00.000Z") (dev . "future") (seq . 1)))))

(provide 'org-tasksync-review-test)
;;; org-tasksync-review-test.el ends here
