;;; org-tasksync-interop.el --- Emacs steps of the end-to-end test with the iPhone code  -*- lexical-binding: t; -*-

;; Run by scripts/interop.sh, which alternates these steps with the Swift
;; steps in ios/TaskSyncCore/Tests/TaskSyncCoreTests/InteropTests.swift on
;; the same log directory.  The Swift side writes exactly what the app
;; writes, so this checks the two implementations against each other.

;;; Code:

(require 'ert)
(require 'org-tasksync)

(defvar org-tasksync-interop-dir (getenv "INTEROP_DIR"))

(defmacro org-tasksync-interop--as-mac (&rest body)
  (declare (indent 0))
  `(let* ((org-tasksync-directory org-tasksync-interop-dir)
          (org-tasksync-device "mac")
          (org-tasksync-transport nil)
          (org-tasksync-encryption-key (getenv "INTEROP_KEY"))
          (org-directory (expand-file-name "org-mac" org-tasksync-interop-dir))
          (org-tasksync-org-directory org-directory)
          (org-agenda-files (list org-directory))
          (org-tasksync-state-file (expand-file-name "state-mac.eld" org-tasksync-interop-dir))
          (org-id-locations-file (expand-file-name "org-id-locations" org-tasksync-interop-dir))
          (org-id-track-globally nil)
          (org-todo-keywords '((sequence "TODO" "NEXT" "|" "DONE" "CANCELLED")))
          (org-log-done nil)
          (org-log-repeat nil)
          (org-adapt-indentation nil)
          (org-tags-column 0)
          (system-time-locale "C")
          (org-tasksync--bases nil)
          (org-tasksync--writer-id nil)
          (org-tasksync--last-seq 0))
     (make-directory org-directory t)
     (make-directory (expand-file-name "log" org-tasksync-directory) t)
     ,@body))

(defun org-tasksync-interop--file (name)
  (expand-file-name name org-directory))

(defun org-tasksync-interop--write (name content)
  (with-temp-file (org-tasksync-interop--file name) (insert content)))

(defun org-tasksync-interop--read (name)
  (with-current-buffer (find-file-noselect (org-tasksync-interop--file name))
    (revert-buffer t t t)
    (buffer-substring-no-properties (point-min) (point-max))))

(ert-deftest org-tasksync-interop-step-0 ()
  "The Mac starts from existing org files."
  (skip-unless (equal (getenv "INTEROP_STEP") "0"))
  (org-tasksync-interop--as-mac
    (org-tasksync-interop--write "inbox.org" "* TODO 牛乳を買う\n元のメモ\n* TODO 古いタスク\n")
    (org-tasksync-interop--write "home.org" "* 家事\n** TODO ゴミ出し\nSCHEDULED: <2026-11-27 Fri +1w>\n")
    (org-tasksync-interop--write "work.org" "* 仕事\n")
    (should (> (org-tasksync-sync-local) 0))))

(ert-deftest org-tasksync-interop-step-2 ()
  "The Mac applies what the iPhone did, then edits a title and adds a task.
Before syncing it edits the memo the iPhone also edited: a conflict."
  (skip-unless (equal (getenv "INTEROP_STEP") "2"))
  (org-tasksync-interop--as-mac
    (with-current-buffer (find-file-noselect (org-tasksync-interop--file "inbox.org"))
      (goto-char (point-min))
      (re-search-forward "元のメモ")
      (replace-match "Mac で直したメモ")
      (save-buffer))
    (org-tasksync-sync-local)
    (should (null (plist-get org-tasksync--last-report :deferred)))
    ;; With a key, every line both sides wrote is encrypted.
    (when (getenv "INTEROP_KEY")
      (dolist (f (directory-files (expand-file-name "log" org-tasksync-directory) t "\\.jsonl\\'"))
        (with-temp-buffer
          (insert-file-contents f)
          (dolist (line (split-string (buffer-string) "\n" t))
            (should (string-prefix-p "E1:" line))))))
    (should (= 0 (+ (plist-get org-tasksync--last-report :undecryptable)
                    (plist-get org-tasksync--last-report :unsupported)
                    (plist-get org-tasksync--last-report :invalid))))
    (let ((inbox (org-tasksync-interop--read "inbox.org"))
          (work (org-tasksync-interop--read "work.org"))
          (home (org-tasksync-interop--read "home.org")))
      (should (string-match-p "^\\* DONE 牛乳を買う\nDEADLINE: <2026-12-05 Sat>" inbox))
      ;; The Mac's edit came later and wins; the iPhone's is kept.
      (should (string-match-p "^Mac で直したメモ$" inbox))
      (should (string-match-p ":CONFLICT:\n- .*\\[iphone@[a-z0-9]+:[0-9]+\\]\niPhone で書いたメモ\n:END:"
                              inbox))
      (should (string-match-p "^\\* TODO 古いタスク :ARCHIVE:" inbox))
      (should (string-match-p
               (concat "^\\* 仕事\n\\(?:.*\n\\)*"
                       "\\*\\* 家事\n\\(?:.*\n\\)*"
                       "\\*\\*\\* TODO ゴミ出し\nSCHEDULED: <2026-12-04 Fri \\+1w>\n\\(?:.*\n\\)*"
                       "\\*\\*\\* TODO 電球を替える :買い物:\n\\(?:.*\n\\)*"
                       " \\* 見出しに見える行\n普通の行")
               work))
      (should-not (string-match-p "家事" home)))
    ;; Deal with the conflict, edit a title and add a task.
    (with-current-buffer (find-file-noselect (org-tasksync-interop--file "inbox.org"))
      (goto-char (point-min))
      (re-search-forward "^:CONFLICT:")
      (delete-region (line-beginning-position) (progn (re-search-forward "^:END:\n") (point)))
      (save-buffer))
    (with-current-buffer (find-file-noselect (org-tasksync-interop--file "work.org"))
      (goto-char (point-min))
      (re-search-forward "電球を替える")
      (replace-match "電球を替える（LED）")
      (goto-char (point-min))
      (re-search-forward "^\\* 仕事")
      (org-end-of-subtree t t)
      (insert "** TODO Mac で足したタスク\n")
      (save-buffer))
    (should (= 3 (org-tasksync-sync-local)))
    (should (= 0 (org-tasksync-sync-local)))
    ;; Two body edits, then compaction makes the first a stub.
    (dolist (text '("下書き" "清書"))
      (with-current-buffer (find-file-noselect (org-tasksync-interop--file "work.org"))
        (goto-char (point-min))
        (re-search-forward "Mac で足したタスク")
        (org-end-of-meta-data t)
        (delete-region (point) (save-excursion (outline-next-heading) (point)))
        (insert text "\n")
        (save-buffer))
      (should (= 1 (org-tasksync-sync-local))))
    (let ((before (org-tasksync-interop--read "work.org")))
      (should (= 1 (org-tasksync-compact)))
      (clrhash org-tasksync--log-cache)
      (should (= 0 (org-tasksync-sync-local)))
      (should (equal before (org-tasksync-interop--read "work.org"))))))

(ert-deftest org-tasksync-interop-step-4 ()
  "The Mac reads the iPhone's compacted file."
  (skip-unless (equal (getenv "INTEROP_STEP") "4"))
  (org-tasksync-interop--as-mac
    (should (= 0 (org-tasksync-sync-local)))
    (should (= 0 (+ (plist-get org-tasksync--last-report :undecryptable)
                    (plist-get org-tasksync--last-report :unsupported)
                    (plist-get org-tasksync--last-report :invalid))))
    (should (string-match-p "^\\* TODO 牛乳を買う" (org-tasksync-interop--read "inbox.org")))
    (should (string-match-p "Mac で足したタスク\n\\(?:.*\n\\)*清書" (org-tasksync-interop--read "work.org")))))

(provide 'org-tasksync-interop)
;;; org-tasksync-interop.el ends here
