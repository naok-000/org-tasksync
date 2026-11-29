;;; org-tasksync-test.el --- Tests for org-tasksync  -*- lexical-binding: t; -*-

;; Run with:  emacs --batch -L emacs -l emacs/test/org-tasksync-test.el -f ert-run-tests-batch-and-exit

;;; Code:

(require 'ert)
(require 'json)
(require 'org-tasksync)

(defconst org-tasksync-test--root
  (expand-file-name "../.." (file-name-directory (or load-file-name buffer-file-name))))

(defun org-tasksync-test--testdata (name)
  (with-temp-buffer
    (let ((coding-system-for-read 'utf-8))
      (insert-file-contents (expand-file-name (concat "testdata/" name) org-tasksync-test--root)))
    (json-parse-string (buffer-string) :object-type 'alist :array-type 'list
                       :null-object nil :false-object nil)))

;;;; Fake clock

(defvar org-tasksync-test--now nil)

(defun org-tasksync-test--fill-nil (args positions)
  (let ((args (copy-sequence args)))
    (dolist (i positions)
      (when (and (< i (length args)) (null (nth i args)))
        (setf (nth i args) org-tasksync-test--now))
      (when (>= i (length args))
        (setq args (append args (make-list (- (1+ i) (length args)) nil)))
        (setf (nth i args) org-tasksync-test--now)))
    args))

(defconst org-tasksync-test--clock-functions
  '((float-time 0) (decode-time 0) (format-time-string 1) (time-convert 0)
    (time-less-p 0 1) (time-equal-p 0 1) (time-subtract 0 1) (time-add 0 1)
    (time-to-days 0)))

(defmacro org-tasksync-test--at (time-string &rest body)
  "Run BODY with the clock at local TIME-STRING (\"YYYY-MM-DD HH:MM\")."
  (declare (indent 1))
  `(let* ((org-tasksync-test--now
           (let ((p (parse-time-string ,time-string)))
             (encode-time (list 0 (nth 1 p) (nth 2 p) (nth 3 p) (nth 4 p) (nth 5 p) nil -1 nil))))
          (advices
           (cons (cons 'current-time (lambda (&rest _) org-tasksync-test--now))
                 (mapcar (lambda (spec)
                           (cons (car spec)
                                 (lambda (args)
                                   (if (eq (car spec) 'format-time-string)
                                       (if (< (length args) 2)
                                           (list (car args) org-tasksync-test--now)
                                         (org-tasksync-test--fill-nil args '(1)))
                                     (let ((positions (cdr spec)))
                                       (if (memq (car spec) '(float-time decode-time time-convert time-to-days))
                                           (if (and args (car args)) args
                                             (cons org-tasksync-test--now (cdr args)))
                                         (org-tasksync-test--fill-nil args positions)))))))
                         org-tasksync-test--clock-functions))))
     (unwind-protect
         (progn
           (advice-add 'current-time :override (cdar advices))
           (dolist (a (cdr advices)) (advice-add (car a) :filter-args (cdr a)))
           ,@body)
       (advice-remove 'current-time (cdar advices))
       (dolist (a (cdr advices)) (advice-remove (car a) (cdr a))))))

;;;; Unit tests

(ert-deftest org-tasksync-test-timestamps ()
  (should (equal (org-tasksync-ts-normalize "<2026-12-05 Sat>") "2026-12-05"))
  (should (equal (org-tasksync-ts-normalize "<2026-12-05 土 9:00 +1w>") "2026-12-05 09:00 +1w"))
  (should (equal (org-tasksync-ts-normalize "<2026-12-05 Sat 10:00-11:30 -2d .+1d>")
                 "2026-12-05 10:00-11:30 .+1d -2d"))
  (should (equal (org-tasksync-ts-normalize "2026-12-05 .+2d/3d") "2026-12-05 .+2d/3d"))
  (should (null (org-tasksync-ts-normalize nil)))
  (let ((system-time-locale "C"))
    (should (equal (org-tasksync-ts-to-org "2026-12-05 10:00 +1w") "<2026-12-05 Sat 10:00 +1w>"))
    (should (equal (org-tasksync-ts-to-org "2026-11-29") "<2026-11-29 Sun>"))))

(ert-deftest org-tasksync-test-crypto-vectors ()
  (let* ((data (org-tasksync-test--testdata "crypto.json"))
         (org-tasksync-encryption-key (cdr (assq 'key data))))
    (dolist (c (cdr (assq 'cases data)))
      (should (equal (org-tasksync--decode-line (cdr (assq 'line c)))
                     (cdr (assq 'plaintext c)))))
    ;; Round trip and tamper detection.
    (let* ((line (org-tasksync--encode-line "{\"a\":\"日本語\"}"))
           (bad (concat (substring line 0 10)
                        (if (eq (aref line 10) ?A) "B" "A")
                        (substring line 11))))
      (should (string-prefix-p "E1:" line))
      (should (equal (org-tasksync--decode-line line) "{\"a\":\"日本語\"}"))
      (should (null (org-tasksync--decode-line bad))))))

(ert-deftest org-tasksync-test-chacha-elisp-matches-gnutls ()
  (skip-unless (org-tasksync--gnutls-chacha-p))
  (let ((key (apply #'unibyte-string (number-sequence 0 31)))
        (nonce (apply #'unibyte-string (number-sequence 100 111))))
    (should (equal (org-tasksync--chacha20-stream key nonce 3 64)
                   (org-tasksync--chacha20-block-elisp key 3 nonce)))))

(defun org-tasksync-test--json-op (alist)
  (org-tasksync--json-to-op
   (json-parse-string (json-serialize alist) :object-type 'alist :array-type 'list
                      :null-object nil :false-object nil)))

(defun org-tasksync-test--alist-to-json (v)
  "Turn a parsed (list based) JSON value back into something json-serialize takes."
  (cond ((and (consp v) (consp (car v)) (symbolp (caar v)))
         (mapcar (lambda (p) (cons (car p) (org-tasksync-test--alist-to-json (cdr p)))) v))
        ((consp v) (vconcat (mapcar #'org-tasksync-test--alist-to-json v)))
        ((null v) :null)
        (t v)))

(ert-deftest org-tasksync-test-reduce-vectors ()
  (dolist (c (cdr (assq 'cases (org-tasksync-test--testdata "reduce.json"))))
    (let* ((raw (with-temp-buffer
                  (insert-file-contents (expand-file-name "testdata/reduce.json" org-tasksync-test--root))
                  (json-parse-string (buffer-string) :object-type 'alist :array-type 'array
                                     :null-object :null :false-object :false)))
           (case (cl-find (cdr (assq 'name c))
                          (append (cdr (assq 'cases raw)) nil)
                          :key (lambda (x) (cdr (assq 'name x))) :test #'equal))
           (ops (mapcar (lambda (o) (org-tasksync--json-to-op
                                     (json-parse-string (json-serialize o)
                                                        :object-type 'alist :array-type 'list
                                                        :null-object nil :false-object nil)))
                        (append (cdr (assq 'ops case)) nil)))
           (state (car (org-tasksync-reduce ops))))
      (dolist (exp (cdr (assq 'expect c)))
        (let* ((id (symbol-name (car exp)))
               (node (gethash id state)))
          (should node)
          (dolist (kv (cdr exp))
            (let ((k (symbol-name (car kv))) (v (cdr kv)))
              (ert-info ((format "%s / %s / %s" (cdr (assq 'name c)) id k))
                (pcase k
                  ("created" (should (eq (and v t) (and (org-tasksync-node-created node) t))))
                  ("parent" (should (equal v (org-tasksync-node-parent node))))
                  ("file" (should (equal v (org-tasksync-node-file node))))
                  ("effective_archived"
                   (should (eq (and v t) (and (org-tasksync-effectively-archived-p state id) t))))
                  ("conflicts"
                   (should (equal v (mapcar (lambda (x) (plist-get x :value))
                                            (org-tasksync-node-conflicts node)))))
                  (_ (should (equal (org-tasksync--normalize k v)
                                    (org-tasksync-node-get node k))))))))))))
  ;; The helper above is unused when everything goes through raw JSON.
  (ignore #'org-tasksync-test--json-op #'org-tasksync-test--alist-to-json))

(ert-deftest org-tasksync-test-repeat-vectors-match-org ()
  "testdata/repeat.json describes what org-mode itself does."
  (dolist (c (cdr (assq 'cases (org-tasksync-test--testdata "repeat.json"))))
    (let ((ts (cdr (assq 'ts c)))
          (now (cdr (assq 'now c)))
          (expect (cdr (assq 'expect c))))
      (ert-info ((format "%s at %s" ts now))
        (with-temp-buffer
          (org-mode)
          (insert "* TODO task\nSCHEDULED: " (org-tasksync-ts-to-org ts) "\n")
          (goto-char (point-min))
          (let ((org-log-repeat nil) (org-log-done nil) (org-todo-repeat-to-state nil))
            (org-tasksync-test--at now
              (org-todo "DONE")))
          (goto-char (point-min))
          (should (equal (org-get-todo-state) "TODO"))
          (should (equal (org-tasksync-ts-normalize (org-entry-get nil "SCHEDULED")) expect)))))))

;;;; Multi-device scenarios

(defvar org-tasksync-test--base nil)

(defmacro org-tasksync-test--with-sandbox (&rest body)
  (declare (indent 0))
  `(let* ((org-tasksync-test--base (make-temp-file "org-tasksync-test" t))
          (org-tasksync-directory (expand-file-name "sync" org-tasksync-test--base))
          (org-tasksync-transport nil)
          (org-tasksync-encryption-key nil)
          (org-tasksync-archive-method 'tag)
          (org-id-locations-file (expand-file-name "org-id-locations" org-tasksync-test--base))
          (org-id-track-globally nil)
          (org-todo-keywords '((sequence "TODO" "NEXT" "|" "DONE" "CANCELLED")))
          (org-log-done nil)
          (org-log-repeat nil)
          (org-adapt-indentation nil)
          (org-tags-column 0)
          (system-time-locale "C")
          (org-tasksync--log-cache (make-hash-table :test 'equal)))
     (make-directory (expand-file-name "log" org-tasksync-directory) t)
     (unwind-protect (progn ,@body)
       (dolist (b (buffer-list))
         (when (and (buffer-file-name b)
                    (string-prefix-p org-tasksync-test--base (buffer-file-name b)))
           (with-current-buffer b (set-buffer-modified-p nil))
           (kill-buffer b)))
       (delete-directory org-tasksync-test--base t))))

(defmacro org-tasksync-test--as (device &rest body)
  "Run BODY as DEVICE (each device has its own org directory and state)."
  (declare (indent 1))
  `(let* ((org-tasksync-device ,device)
          (org-directory (expand-file-name (concat "org-" ,device) org-tasksync-test--base))
          (org-tasksync-org-directory org-directory)
          (org-agenda-files (list org-directory))
          (org-tasksync-files nil)
          (org-tasksync-state-file (expand-file-name (concat "state-" ,device ".eld")
                                                     org-tasksync-test--base))
          (org-tasksync--cache nil))
     (make-directory org-directory t)
     ,@body))

(defun org-tasksync-test--file (name)
  (expand-file-name name org-directory))

(defun org-tasksync-test--write-org (name content)
  (with-current-buffer (find-file-noselect (org-tasksync-test--file name))
    (erase-buffer)
    (insert content)
    (save-buffer)))

(defun org-tasksync-test--read-org (name)
  (with-current-buffer (find-file-noselect (org-tasksync-test--file name))
    (revert-buffer t t t)
    (buffer-substring-no-properties (point-min) (point-max))))

(defmacro org-tasksync-test--edit (name &rest body)
  "Edit org file NAME of the current device with BODY and save it."
  (declare (indent 1))
  `(with-current-buffer (find-file-noselect (org-tasksync-test--file ,name))
     (goto-char (point-min))
     ,@body
     (save-buffer)))

(defun org-tasksync-test--sync ()
  "Sync the current device and check that a second sync is a no-op."
  (prog1 (org-tasksync-sync-local)
    (should (= 0 (org-tasksync-sync-local)))))

(defun org-tasksync-test--id-of (name title)
  (with-current-buffer (find-file-noselect (org-tasksync-test--file name))
    (goto-char (point-min))
    (re-search-forward (concat "^\\*+ .*" (regexp-quote title)))
    (org-entry-get nil "ID")))

(defun org-tasksync-test--iphone (&rest ops)
  "Append OPS (alists without dev/seq/ts) to log/iphone.jsonl."
  (let* ((file (expand-file-name "log/iphone.jsonl" org-tasksync-directory))
         (seq (if (file-exists-p file)
                  (with-temp-buffer (insert-file-contents file)
                                    (count-lines (point-min) (point-max)))
                0)))
    (dolist (op ops)
      (cl-incf seq)
      (write-region
       (concat (json-serialize
                (append '((v . 1)) op
                        `((ts . ,(org-tasksync--ms-to-ts (+ (org-tasksync--now-ms) 60000 seq)))
                          (dev . "iphone") (seq . ,seq))))
               "\n")
       nil file t 'silent))))

(ert-deftest org-tasksync-test-capture-reaches-other-device ()
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--as "mac"
      (org-tasksync-test--write-org
       "work.org"
       "* Projects\n** TODO [#A] 見積もりを送る :仕事:\nDEADLINE: <2026-12-05 Sat>\n本文の一行目\n二行目\n")
      (should (> (org-tasksync-test--sync) 0)))
    (org-tasksync-test--as "linux"
      (org-tasksync-test--sync)
      (let ((text (org-tasksync-test--read-org "work.org")))
        (should (string-match-p "^\\* Projects" text))
        (should (string-match-p "^\\*\\* TODO \\[#A\\] 見積もりを送る :仕事:" text))
        (should (string-match-p "^DEADLINE: <2026-12-05 Sat>" text))
        (should (string-match-p "本文の一行目\n二行目" text))))))

(ert-deftest org-tasksync-test-done-and-deadline-roundtrip ()
  (org-tasksync-test--with-sandbox
    (let (id)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO 牛乳を買う\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "inbox.org" "牛乳")))
      (org-tasksync-test--as "linux"
        (org-tasksync-test--sync)
        (org-tasksync-test--edit "inbox.org"
          (re-search-forward "牛乳") (org-todo "DONE"))
        (org-tasksync-test--sync))
      (org-tasksync-test--iphone
       `((op . "set") (id . ,id) (field . "deadline") (value . "2026-12-01")))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--sync)
        (let ((text (org-tasksync-test--read-org "inbox.org")))
          (should (string-match-p "^\\* DONE 牛乳を買う" text))
          (should (string-match-p "^DEADLINE: <2026-12-01 Tue>" text)))))))

(ert-deftest org-tasksync-test-concurrent-body-and-state ()
  (org-tasksync-test--with-sandbox
    (let (id)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO 原稿\n古い本文\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "inbox.org" "原稿"))
        ;; Mac edits the body; before Mac syncs, the iPhone marks it DONE.
        (org-tasksync-test--edit "inbox.org"
          (re-search-forward "古い本文") (replace-match "Mac の新しい本文")))
      (org-tasksync-test--iphone `((op . "set") (id . ,id) (field . "todo") (value . "DONE")))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--sync)
        (let ((text (org-tasksync-test--read-org "inbox.org")))
          (should (string-match-p "^\\* DONE 原稿" text))
          (should (string-match-p "Mac の新しい本文" text))
          (should-not (string-match-p "古い本文" text)))))))

(ert-deftest org-tasksync-test-body-conflict-is-kept ()
  (org-tasksync-test--with-sandbox
    (let (id base)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO メモ\n元の本文\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "inbox.org" "メモ"))
        (setq base (gethash "body" (org-tasksync-node-stamps
                                    (gethash id (car (org-tasksync-reduce
                                                      (org-tasksync--read-all-ops)))))))
        ;; Mac edits and records its edit; the iPhone edits the old body.
        (org-tasksync-test--edit "inbox.org"
          (re-search-forward "元の本文") (replace-match "Mac 版"))
        (org-tasksync-test--sync))
      (org-tasksync-test--iphone `((op . "set") (id . ,id) (field . "body")
                                   (value . "iPhone 版") (base . ,base)))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--sync)
        (let ((text (org-tasksync-test--read-org "inbox.org")))
          (should (string-match-p ":CONFLICT:\n- .*\nMac 版\n:END:" text))
          (should (string-match-p "^iPhone 版" text)))))))

(ert-deftest org-tasksync-test-iphone-capture-with-parent-and-repeat ()
  (org-tasksync-test--with-sandbox
    (let (pid)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org
         "home.org" "* 家事\n** TODO ゴミ出し\nSCHEDULED: <2026-11-27 Fri +1w>\n")
        (org-tasksync-test--sync)
        (setq pid (org-tasksync-test--id-of "home.org" "家事"))
        (let ((gid (org-tasksync-test--id-of "home.org" "ゴミ出し")))
          ;; iPhone: new child task, and completes the repeating task
          ;; (it writes the next date itself; todo stays TODO).
          (org-tasksync-test--iphone
           `((op . "create") (id . "11111111-2222-3333-4444-555555555555") (parent . ,pid)
             (file . "home.org")
             (fields . ((title . "電球を替える") (todo . "TODO") (tags . ["買い物"])
                        (scheduled . "2026-11-30 10:00") (body . "* 見出しに見える行\n普通の行"))))
           `((op . "set") (id . ,gid) (field . "scheduled") (value . "2026-12-04 +1w"))))
        (org-tasksync-test--sync)
        (let ((text (org-tasksync-test--read-org "home.org")))
          (should (string-match-p
                   "^\\*\\* TODO 電球を替える :買い物:\nSCHEDULED: <2026-11-30 Mon 10:00>\n:PROPERTIES:\n:ID: +11111111-2222-3333-4444-555555555555\n:END:\n \\* 見出しに見える行\n普通の行"
                   text))
          (should (string-match-p "^\\*\\* TODO ゴミ出し\nSCHEDULED: <2026-12-04 Fri \\+1w>" text))
          ;; The new task is a child of 家事.
          (with-current-buffer (find-file-noselect (org-tasksync-test--file "home.org"))
            (org-tasksync--goto-id "11111111-2222-3333-4444-555555555555")
            (should (equal (save-excursion (org-up-heading-safe) (org-entry-get nil "ID")) pid))))))))

(ert-deftest org-tasksync-test-archive-tag-and-move ()
  (org-tasksync-test--with-sandbox
    (let (id1 id2)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO 一つ目\n* TODO 二つ目\n")
        (org-tasksync-test--sync)
        (setq id1 (org-tasksync-test--id-of "inbox.org" "一つ目")
              id2 (org-tasksync-test--id-of "inbox.org" "二つ目")))
      (org-tasksync-test--as "linux" (org-tasksync-test--sync))
      (org-tasksync-test--iphone
       `((op . "set") (id . ,id1) (field . "archived") (value . t))
       `((op . "set") (id . ,id2) (field . "todo") (value . "CANCELLED")))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--sync)
        (let ((text (org-tasksync-test--read-org "inbox.org")))
          (should (string-match-p "^\\* TODO 一つ目 :ARCHIVE:" text))
          (should (string-match-p "^\\* CANCELLED 二つ目" text))))
      (let ((org-tasksync-archive-method 'move))
        (org-tasksync-test--as "linux"
          (org-tasksync-test--sync)
          (should-not (string-match-p "一つ目" (org-tasksync-test--read-org "inbox.org")))
          (should (string-match-p "一つ目" (org-tasksync-test--read-org "inbox.org_archive")))
          ;; Unarchive from the iPhone brings it back.
          (org-tasksync-test--iphone `((op . "set") (id . ,id1) (field . "archived") (value . :false)))
          (org-tasksync-test--sync)
          (should (string-match-p "^\\* TODO 一つ目" (org-tasksync-test--read-org "inbox.org")))
          (should-not (string-match-p "一つ目" (org-tasksync-test--read-org "inbox.org_archive"))))))))

(ert-deftest org-tasksync-test-emacs-archive-is-recorded ()
  (org-tasksync-test--with-sandbox
    (let (id)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* DONE 終わった\n** TODO 子\n* TODO 残る\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "inbox.org" "終わった"))
        (org-tasksync-test--edit "inbox.org"
          (re-search-forward "終わった") (org-archive-subtree))
        (with-current-buffer (find-file-noselect (org-tasksync-test--file "inbox.org_archive"))
          (save-buffer))
        (should (= 1 (org-tasksync-test--sync)))
        (let ((state (car (org-tasksync-reduce (org-tasksync--read-all-ops)))))
          (should (org-tasksync-node-get (gethash id state) "archived")))))))

(ert-deftest org-tasksync-test-unsaved-buffer-is-not-touched ()
  (org-tasksync-test--with-sandbox
    (let (id)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO 書きかけ\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "inbox.org" "書きかけ"))
        (with-current-buffer (find-file-noselect (org-tasksync-test--file "inbox.org"))
          (goto-char (point-max))
          (insert "編集中の文章\n")))
      (org-tasksync-test--iphone `((op . "set") (id . ,id) (field . "priority") (value . "A")))
      (org-tasksync-test--as "mac"
        (org-tasksync-sync-local)
        (with-current-buffer (find-file-noselect (org-tasksync-test--file "inbox.org"))
          (should (buffer-modified-p))
          (should-not (string-match-p "\\[#A\\]" (buffer-string)))
          (save-buffer))
        (org-tasksync-sync-local)
        (should (string-match-p "^\\* TODO \\[#A\\] 書きかけ\n\\(?:.*\n\\)*編集中の文章"
                                (org-tasksync-test--read-org "inbox.org")))))))

(ert-deftest org-tasksync-test-refile-in-emacs ()
  (org-tasksync-test--with-sandbox
    (let (id)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "a.org" "* 親A\n* 親B\n* TODO 移すもの\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "a.org" "移すもの")))
      (org-tasksync-test--as "linux" (org-tasksync-test--sync))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--edit "a.org"
          (re-search-forward "移すもの")
          (org-cut-subtree)
          (goto-char (point-min))
          (re-search-forward "親A")
          (org-end-of-subtree t t)
          (org-paste-subtree 2))
        (org-tasksync-test--sync))
      (org-tasksync-test--as "linux"
        (org-tasksync-test--sync)
        (with-current-buffer (find-file-noselect (org-tasksync-test--file "a.org"))
          (org-tasksync--goto-id id)
          (should (= 2 (org-current-level)))
          (should (equal (save-excursion (org-up-heading-safe) (org-get-heading t t t t)) "親A")))))))

(ert-deftest org-tasksync-test-encrypted-logs ()
  (org-tasksync-test--with-sandbox
    (let ((org-tasksync-encryption-key (base64-encode-string (make-string 32 ?k) t)))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO 秘密\n")
        (org-tasksync-test--sync)
        (let ((log (with-temp-buffer
                     (insert-file-contents (org-tasksync--own-log-file)) (buffer-string))))
          (should (string-prefix-p "E1:" log))
          (should-not (string-match-p "秘密" log))))
      (org-tasksync-test--as "linux"
        (org-tasksync-test--sync)
        (should (string-match-p "^\\* TODO 秘密" (org-tasksync-test--read-org "inbox.org")))))))

(ert-deftest org-tasksync-test-partial-line-after-crash ()
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--as "mac"
      (org-tasksync-test--write-org "inbox.org" "* TODO 一\n")
      (org-tasksync-test--sync)
      ;; Simulate a crash in the middle of writing a line.
      (write-region "{\"v\":1,\"op\":\"set\",\"id\":\"x" nil (org-tasksync--own-log-file) t 'silent)
      (org-tasksync-test--edit "inbox.org" (goto-char (point-max)) (insert "* TODO 二\n"))
      (should (= 1 (org-tasksync-test--sync)))
      (let ((ops (org-tasksync--read-all-ops)))
        ;; #config keywords, create 一, create 二.
        (should (= 3 (length ops)))
        (should (equal '(1 2 3) (mapcar #'org-tasksync-op-seq ops)))))
    (org-tasksync-test--as "linux"
      (org-tasksync-test--sync)
      (should (string-match-p "\\* TODO 一\n\\(?:.*\n\\)*\\* TODO 二"
                              (org-tasksync-test--read-org "inbox.org"))))))

(ert-deftest org-tasksync-test-keywords-config ()
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--as "mac"
      (org-tasksync-test--write-org "inbox.org" "* TODO x\n")
      (org-tasksync-test--sync)
      (let* ((state (car (org-tasksync-reduce (org-tasksync--read-all-ops))))
             (kw (org-tasksync-node-get (gethash org-tasksync-config-id state) "keywords")))
        (should (equal (cdr (assq 'active kw)) '("TODO" "NEXT")))
        (should (equal (cdr (assq 'done kw)) '("DONE" "CANCELLED")))))))

(ert-deftest org-tasksync-test-same-files-on-both-devices ()
  "Starting a second device from a copy of the same org files creates no duplicates."
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--as "mac"
      (org-tasksync-test--write-org "inbox.org" "* TODO 共有\n")
      (org-tasksync-test--sync))
    (let ((content (org-tasksync-test--as "mac" (org-tasksync-test--read-org "inbox.org"))))
      (org-tasksync-test--as "linux"
        (org-tasksync-test--write-org "inbox.org" content)
        (should (= 0 (org-tasksync-test--sync)))
        (should (= 1 (with-temp-buffer
                       (insert (org-tasksync-test--read-org "inbox.org"))
                       (count-matches "共有" (point-min) (point-max)))))))))

(defun org-tasksync-test--git-wait ()
  "Run the git transport and wait for it.  Return non-nil on success."
  (let ((result 'pending))
    (org-tasksync--git (lambda (ok) (setq result ok)))
    (with-timeout (30 (error "git timed out"))
      (while (eq result 'pending) (accept-process-output nil 0.05)))
    result))

(ert-deftest org-tasksync-test-git-transport ()
  (skip-unless (executable-find "git"))
  (org-tasksync-test--with-sandbox
    (let* ((bare (expand-file-name "remote.git" org-tasksync-test--base))
           (process-environment (append '("GIT_AUTHOR_NAME=t" "GIT_AUTHOR_EMAIL=t@example.com"
                                          "GIT_COMMITTER_NAME=t" "GIT_COMMITTER_EMAIL=t@example.com")
                                        process-environment))
           (clone (lambda (name)
                    (let ((dir (expand-file-name name org-tasksync-test--base)))
                      (should (zerop (call-process "git" nil nil nil "clone" "-q" bare dir)))
                      dir))))
      (should (zerop (call-process "git" nil nil nil "init" "-q" "--bare" "-b" "main" bare)))
      (let ((org-tasksync-transport 'git))
        (org-tasksync-test--as "mac"
          (let ((org-tasksync-directory (funcall clone "sync-mac")))
            (org-tasksync-test--write-org "inbox.org" "* TODO Git で運ぶ\n")
            (org-tasksync-test--sync)
            ;; First push to an empty remote.
            (should (org-tasksync-test--git-wait))))
        (org-tasksync-test--as "linux"
          (let ((org-tasksync-directory (funcall clone "sync-linux")))
            (org-tasksync-test--sync)
            (should (string-match-p "Git で運ぶ" (org-tasksync-test--read-org "inbox.org")))
            (org-tasksync-test--edit "inbox.org" (re-search-forward "Git") (org-todo "DONE"))
            (org-tasksync-test--sync)
            (should (org-tasksync-test--git-wait))))
        (org-tasksync-test--as "mac"
          (let ((org-tasksync-directory (expand-file-name "sync-mac" org-tasksync-test--base)))
            ;; The mac has a new local change too: pull --rebase must merge both.
            (org-tasksync-test--edit "inbox.org" (goto-char (point-max)) (insert "* TODO 二つ目\n"))
            (org-tasksync-test--sync)
            (should (org-tasksync-test--git-wait))
            (org-tasksync-test--sync)
            (let ((text (org-tasksync-test--read-org "inbox.org")))
              (should (string-match-p "^\\* DONE Git で運ぶ" text))
              (should (string-match-p "^\\* TODO 二つ目" text)))))
        (org-tasksync-test--as "linux"
          (let ((org-tasksync-directory (expand-file-name "sync-linux" org-tasksync-test--base)))
            (should (org-tasksync-test--git-wait))
            (org-tasksync-test--sync)
            (should (string-match-p "^\\* TODO 二つ目" (org-tasksync-test--read-org "inbox.org")))))))))

(provide 'org-tasksync-test)
;;; org-tasksync-test.el ends here
