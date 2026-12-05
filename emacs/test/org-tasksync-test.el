;;; org-tasksync-test.el --- Tests for org-tasksync  -*- lexical-binding: t; -*-

;; Run with:  emacs --batch -L emacs -l emacs/test/org-tasksync-test.el -f ert-run-tests-batch-and-exit

;;; Code:

(require 'ert)
(require 'json)
(require 'org-tasksync)

(defconst org-tasksync-test--root
  (expand-file-name "../.." (file-name-directory (or load-file-name buffer-file-name))))

(defun org-tasksync-test--testdata (name &rest options)
  "Parse testdata/NAME.  OPTIONS replace the defaults given to `json-parse-string'."
  (with-temp-buffer
    (let ((coding-system-for-read 'utf-8))
      (insert-file-contents (expand-file-name (concat "testdata/" name) org-tasksync-test--root)))
    (apply #'json-parse-string (buffer-string)
           (append options '(:object-type alist :array-type list
                             :null-object nil :false-object nil)))))

;;;; Fake clock

(defvar org-tasksync-test--now nil)

(defconst org-tasksync-test--clock-functions
  '((float-time 0) (decode-time 0) (time-convert 0) (time-to-days 0)
    (format-time-string 1) (time-less-p 0 1) (time-equal-p 0 1)
    (time-subtract 0 1) (time-add 0 1))
  "Time functions and the positions of their time arguments; nil there means now.")

(defun org-tasksync-test--fill-nil (args positions)
  "ARGS with the time arguments at POSITIONS, when nil or missing, set to the fake now."
  (let ((args (copy-sequence args)))
    (dolist (i positions)
      (when (>= i (length args))
        (setq args (append args (make-list (- (1+ i) (length args)) nil))))
      (unless (nth i args)
        (setf (nth i args) org-tasksync-test--now)))
    args))

(defmacro org-tasksync-test--at (time-string &rest body)
  "Run BODY with the clock at local TIME-STRING (\"YYYY-MM-DD HH:MM\")."
  (declare (indent 1))
  `(let* ((org-tasksync-test--now
           (let ((p (parse-time-string ,time-string)))
             (encode-time (list 0 (nth 1 p) (nth 2 p) (nth 3 p) (nth 4 p) (nth 5 p) nil -1 nil))))
          (now (lambda (&rest _) org-tasksync-test--now))
          (fillers (mapcar (lambda (spec)
                             (cons (car spec)
                                   (lambda (args) (org-tasksync-test--fill-nil args (cdr spec)))))
                           org-tasksync-test--clock-functions)))
     (unwind-protect
         (progn
           (advice-add 'current-time :override now)
           (dolist (f fillers) (advice-add (car f) :filter-args (cdr f)))
           ,@body)
       (advice-remove 'current-time now)
       (dolist (f fillers) (advice-remove (car f) (cdr f))))))

;;;; Two devices in one Emacs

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
          (org-tasksync--log-cache (make-hash-table :test 'equal))
          (org-tasksync--cache-data nil))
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
          (org-tasksync-cache-file (expand-file-name (concat "state-" ,device ".eld")
                                                     org-tasksync-test--base))
          (org-tasksync--cache-data nil))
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

(defconst org-tasksync-test--iphone-writer "iphone@test01")

(defvar org-tasksync-test--iphone-seq nil)

(defun org-tasksync-test--iphone (&rest ops)
  "Append OPS (alists without dev/seq/ts) to the iPhone's log."
  (let ((seq (or (plist-get org-tasksync-test--iphone-seq (intern org-tasksync-test--base)) 0)))
    (dolist (op ops)
      (cl-incf seq)
      (let ((ts (org-tasksync--ms-to-ts (+ (org-tasksync--now-ms) 60000 seq))))
        (write-region
         (concat (json-serialize
                  (append '((v . 2)) op
                          `((ts . ,ts) (dev . ,org-tasksync-test--iphone-writer) (seq . ,seq))))
                 "\n")
         nil (org-tasksync--log-file org-tasksync-test--iphone-writer ts) t 'silent)))
    (setq org-tasksync-test--iphone-seq
          (plist-put org-tasksync-test--iphone-seq (intern org-tasksync-test--base) seq))))

(defun org-tasksync-test--own-log-files ()
  (directory-files (org-tasksync--log-dir) t (concat "\\`" (regexp-quote (org-tasksync--writer)))))

(defun org-tasksync-test--state ()
  (org-tasksync-reduce (org-tasksync--read-all-ops)))

(defun org-tasksync-test--get (id field)
  (org-tasksync-node-get (org-tasksync--node (org-tasksync-test--state) id) field))

;;;; Shared vectors (testdata/, also used by the iPhone tests)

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
         (org-tasksync-encryption-key (cdr (assq 'key data)))
         (key (org-tasksync--encryption-key)))
    (dolist (c (cdr (assq 'cases data)))
      (should (equal (org-tasksync--decode-line (cdr (assq 'line c)) key)
                     (cdr (assq 'plaintext c)))))
    ;; Round trip and tamper detection.
    (let* ((line (org-tasksync--encode-line "{\"a\":\"日本語\"}" key))
           (bad (concat (substring line 0 10)
                        (if (eq (aref line 10) ?A) "B" "A")
                        (substring line 11))))
      (should (string-prefix-p "E1:" line))
      (should (equal (org-tasksync--decode-line line key) "{\"a\":\"日本語\"}"))
      (should (eq 'undecryptable (org-tasksync--decode-line bad key)))
      (should (eq 'undecryptable (org-tasksync--decode-line line nil))))))

(ert-deftest org-tasksync-test-chacha-elisp-matches-gnutls ()
  (skip-unless (org-tasksync--gnutls-chacha-p))
  (let ((key (apply #'unibyte-string (number-sequence 0 31)))
        (nonce (apply #'unibyte-string (number-sequence 100 111))))
    (should (equal (org-tasksync--chacha20-stream key nonce 3 64)
                   (org-tasksync--chacha20-block-elisp key 3 nonce)))))

(ert-deftest org-tasksync-test-reduce-vectors ()
  "testdata/reduce.json: the merge rules, shared with the iPhone app."
  (let ((cases (cdr (assq 'cases (org-tasksync-test--testdata
                                  "reduce.json" :array-type 'array
                                  :null-object :null :false-object :false)))))
    (seq-doseq (c cases)
      (let* ((name (cdr (assq 'name c)))
             (ops (mapcar (lambda (o)
                            (org-tasksync--json-to-op
                             (org-tasksync--parse-json (json-serialize o))))
                          (cdr (assq 'ops c))))
             (state (org-tasksync-reduce ops)))
        (pcase-dolist (`(,id-sym . ,expect) (cdr (assq 'expect c)))
          (let* ((id (symbol-name id-sym))
                 (node (org-tasksync--node state id)))
            (ert-info ((format "%s / %s" name id))
              (should node)
              (pcase-dolist (`(,k-sym . ,raw) expect)
                (let ((k (symbol-name k-sym))
                      (v (pcase raw (:null nil) (:false nil) (_ raw))))
                  (ert-info ((format "%s / %s / %s" name id k))
                    (pcase k
                      ("created" (should (eq (and v t) (and (org-tasksync-node-created node) t))))
                      ("parent" (should (equal v (org-tasksync-node-parent node))))
                      ("file" (should (equal v (org-tasksync-node-file node))))
                      ("effective_parent" (should (equal v (org-tasksync-effective-parent state id))))
                      ("effective_file" (should (equal v (org-tasksync-effective-file state id))))
                      ("effective_archived"
                       (should (eq (and v t) (and (org-tasksync-effectively-archived-p state id) t))))
                      ("conflicts"
                       (should (equal (append v nil)
                                      (mapcar (lambda (x) (plist-get x :value))
                                              (org-tasksync-node-conflicts node)))))
                      (_ (should (equal (org-tasksync--normalize
                                         k (aref (org-tasksync--parse-json (json-serialize (vector raw))) 0))
                                        (org-tasksync-node-get node k)))))))))))))))

(ert-deftest org-tasksync-test-duplicate-key-content ()
  "Copies of one (dev, seq) that differ only in what the protocol ignores count once.
The iPhone test testDuplicateKeyContent reads the same lines."
  (dolist (c (cdr (assq 'duplicate_lines (org-tasksync-test--testdata "format.json"))))
    (let* ((log (org-tasksync--log-make))
           (ops (mapcar (lambda (l) (org-tasksync--parse-line l "iphone@bbbbbb" nil log))
                        (append (cdr (assq 'lines c)) nil))))
      (ert-info ((cdr (assq 'name c)))
        (should (= (cdr (assq 'dropped c))
                   (org-tasksync-state-duplicate-key-ops (org-tasksync-reduce ops))))))))

(ert-deftest org-tasksync-test-constants ()
  "Constants shared with the iPhone app (testdata/constants.json)."
  (let ((c (org-tasksync-test--testdata "constants.json"))
        (day (* 24 3600 1000)))
    (should (equal (append (cdr (assq 'fields c)) nil) org-tasksync-fields))
    (should (equal (cdr (assq 'inbox_file c)) org-tasksync-inbox-file))
    (should (equal (cdr (assq 'config_prefix c)) org-tasksync-config-prefix))
    (should (equal (cdr (assq 'resolved c)) org-tasksync--resolved))
    (should (equal (cdr (assq 'encrypted_prefix c)) org-tasksync--encrypted-prefix))
    (should (= (* day (cdr (assq 'config_refresh_days c))) org-tasksync--config-refresh-ms))
    (should (< (cdr (assq 'config_refresh_days c)) (cdr (assq 'config_lifetime_days c))))
    (let ((org-tasksync-device "mac"))
      (should (= (cdr (assq 'install_id_length c))
                 (length (cadr (split-string (org-tasksync--new-writer) "@"))))))))

(ert-deftest org-tasksync-test-format-vectors ()
  "testdata/format.json: text rules and line parsing, shared with the iPhone app."
  (let ((data (org-tasksync-test--testdata "format.json")))
    (pcase-dolist (`(,in ,out) (cdr (assq 'sanitize_title data)))
      (should (equal (org-tasksync-sanitize-title in) out)))
    (pcase-dolist (`(,in ,out) (cdr (assq 'sanitize_body data)))
      (should (equal (org-tasksync-sanitize-body in) out)))
    (pcase-dolist (`(,in ,out) (cdr (assq 'timestamps data)))
      (should (equal (org-tasksync-ts-normalize in) out)))
    (pcase-dolist (`(,name ,writer) (cdr (assq 'file_names data)))
      (ert-info (name)
        (should (equal (let ((case-fold-search nil))
                         (and (string-match org-tasksync--log-file-re name) (match-string 1 name)))
                       writer))))
    (let* ((c (cdr (assq 'crlf_log data)))
           (file (make-temp-file "crlf")))
      (unwind-protect
          (progn
            (with-temp-file file (insert (cdr (assq 'text c))))
            (let ((org-tasksync--log-cache (make-hash-table :test 'equal)))
              (should (= (cdr (assq 'ops c))
                         (length (org-tasksync--log-ops
                                  (org-tasksync--read-log-file file (cdr (assq 'writer c)) nil)))))))
        (delete-file file)))
    (dolist (c (cdr (assq 'lines data)))
      (let* ((log (org-tasksync--log-make))
             (op (org-tasksync--parse-line (cdr (assq 'line c)) (cdr (assq 'writer c)) nil log))
             (result (cond (op "op")
                           ((> (org-tasksync--log-unsupported log) 0) "unsupported")
                           ((> (org-tasksync--log-invalid log) 0) "invalid"))))
        (ert-info ((cdr (assq 'line c)))
          (should (equal result (cdr (assq 'result c)))))))))

(ert-deftest org-tasksync-test-org-drops-one-off-schedule-of-repeating-task ()
  "The iPhone app copies this org behaviour (TaskActions.complete)."
  (with-temp-buffer
    (org-mode)
    (insert "* TODO t\nSCHEDULED: <2026-11-28 Sat> DEADLINE: <2026-11-30 Mon +1w>\n")
    (goto-char (point-min))
    (let ((org-log-repeat nil) (org-log-done nil)) (org-todo "DONE"))
    (should-not (org-entry-get nil "SCHEDULED"))
    (should (equal "2026-12-07 +1w" (org-tasksync-ts-normalize (org-entry-get nil "DEADLINE"))))
    (erase-buffer)
    (insert "* TODO t\nSCHEDULED: <2026-11-28 Sat +1d> DEADLINE: <2026-11-30 Mon>\n")
    (goto-char (point-min))
    (let ((org-log-repeat nil) (org-log-done nil)) (org-todo "DONE"))
    (should (equal "2026-11-30" (org-tasksync-ts-normalize (org-entry-get nil "DEADLINE"))))))

(ert-deftest org-tasksync-test-repeat-vectors-match-org ()
  "testdata/repeat.json describes what org-mode itself does."
  (dolist (c (cdr (assq 'cases (org-tasksync-test--testdata "repeat.json"))))
    (let ((ts (cdr (assq 'ts c)))
          (now (cdr (assq 'now c)))
          (expect (cdr (assq 'expect c)))
          (min-org (cdr (assq 'org c)))
          (keyword (or (cdr (assq 'keyword c)) "SCHEDULED")))
      (ert-info ((format "%s %s at %s" keyword ts now))
       (unless (and min-org (version< org-version min-org))
        (with-temp-buffer
          (org-mode)
          (insert "* TODO task\n" keyword ": " (org-tasksync-ts-to-org ts) "\n")
          (goto-char (point-min))
          (let ((org-log-repeat nil) (org-log-done nil) (org-todo-repeat-to-state nil))
            (org-tasksync-test--at now
              (org-todo "DONE")))
          (goto-char (point-min))
          (should (equal (org-get-todo-state) "TODO"))
          (should (equal (org-tasksync-ts-normalize (org-entry-get nil keyword)) expect))))))))

;;;; Exchanging changes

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


(ert-deftest org-tasksync-test-failed-move-keeps-the-heading ()
  "A move into a read-only buffer that fails leaves the heading where it was."
  (org-tasksync-test--with-sandbox
    (let (id)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "a.org" "* TODO 移すもの\n* TODO 残す\n")
        (org-tasksync-test--write-org "b.org" "* 行き先\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "a.org" "移すもの")))
      (org-tasksync-test--iphone `((op . "move") (id . ,id) (parent . :null) (file . "b.org")))
      (org-tasksync-test--as "mac"
        (with-current-buffer (find-file-noselect (org-tasksync-test--file "b.org"))
          (read-only-mode 1))
        (should-error (org-tasksync-sync-local))
        (with-current-buffer (find-file-noselect (org-tasksync-test--file "a.org"))
          (should (string-match-p "^\\* TODO 移すもの" (buffer-string)))
          (save-buffer))
        (with-current-buffer (find-file-noselect (org-tasksync-test--file "b.org"))
          (read-only-mode -1))
        (org-tasksync-test--sync)
        (should (string-match-p "^\\* TODO 移すもの" (org-tasksync-test--read-org "b.org")))
        (should-not (string-match-p "移すもの" (org-tasksync-test--read-org "a.org")))
        (should-not (org-tasksync-test--get id "archived"))))))


(ert-deftest org-tasksync-test-failed-unarchive-keeps-the-archived-heading ()
  "Bringing a heading back into a read-only buffer that fails leaves it in the archive file."
  (org-tasksync-test--with-sandbox
    (let ((org-tasksync-archive-method 'move)
          id)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO しまう\n* TODO 残す\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "inbox.org" "しまう")))
      (org-tasksync-test--iphone `((op . "set") (id . ,id) (field . "archived") (value . t)))
      (org-tasksync-test--as "mac" (org-tasksync-test--sync))
      (org-tasksync-test--iphone `((op . "set") (id . ,id) (field . "archived") (value . :false)))
      (org-tasksync-test--as "mac"
        (with-current-buffer (find-file-noselect (org-tasksync-test--file "inbox.org"))
          (read-only-mode 1))
        (should-error (org-tasksync-sync-local))
        (with-current-buffer (find-file-noselect (org-tasksync-test--file "inbox.org_archive"))
          (should (string-match-p "^\\* TODO しまう" (buffer-string))))
        (with-current-buffer (find-file-noselect (org-tasksync-test--file "inbox.org"))
          (read-only-mode -1))
        (org-tasksync-test--sync)
        (should (string-match-p "^\\* TODO しまう" (org-tasksync-test--read-org "inbox.org")))
        (should-not (string-match-p "しまう" (org-tasksync-test--read-org "inbox.org_archive")))))))

(ert-deftest org-tasksync-test-remote-change-cannot-be-undone ()
  "Undo in a buffer does not reverse a change written from another device."
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--as "mac"
      (org-tasksync-test--write-org "inbox.org" "* TODO 牛乳\n")
      (org-tasksync-test--sync)
      (let ((id (org-tasksync-test--id-of "inbox.org" "牛乳")))
        (with-current-buffer (find-file-noselect (org-tasksync-test--file "inbox.org"))
          (buffer-enable-undo)
          (org-tasksync-test--iphone `((op . "set") (id . ,id) (field . "todo") (value . "DONE")))
          (org-tasksync-test--sync)
          (should (string-match-p "^\\* DONE 牛乳" (buffer-string)))
          (undo-boundary)
          (should-error (undo) :type 'user-error))))))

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

(ert-deftest org-tasksync-test-unsaved-file-is-not-reported-as-waiting ()
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--as "mac"
      (org-tasksync-test--write-org "inbox.org" "* TODO 一\n* TODO 二\n* TODO 三\n")
      (org-tasksync-test--sync)
      (with-current-buffer (find-file-noselect (org-tasksync-test--file "inbox.org"))
        (goto-char (point-max))
        (insert "* TODO 書きかけ\n"))
      (org-tasksync-sync-local)
      (should (equal '("inbox.org") (plist-get org-tasksync--last-report :deferred)))
      (should (= 0 (plist-get org-tasksync--last-report :waiting))))))

(ert-deftest org-tasksync-test-refile-into-unsaved-file-waits ()
  (org-tasksync-test--with-sandbox
    (let (id)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "a.org" "* TODO 移すもの\n")
        (org-tasksync-test--write-org "inbox.org" "* メモ\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "a.org" "移すもの"))
        (with-current-buffer (find-file-noselect (org-tasksync-test--file "inbox.org"))
          (goto-char (point-max))
          (insert "書きかけ\n")))
      (org-tasksync-test--iphone `((op . "move") (id . ,id) (parent . :null) (file . "inbox.org")))
      (org-tasksync-test--as "mac"
        (org-tasksync-sync-local)
        (with-current-buffer (find-file-noselect (org-tasksync-test--file "inbox.org"))
          (save-buffer))
        (org-tasksync-test--sync)
        (should (equal "inbox.org" (org-tasksync-node-file (org-tasksync--node (org-tasksync-test--state) id))))
        (should (string-match-p "移すもの" (org-tasksync-test--read-org "inbox.org")))))))

(ert-deftest org-tasksync-test-cut-and-paste-into-unsaved-file ()
  "Cutting a heading and pasting it into another unsaved file moves it once."
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--as "mac"
      (org-tasksync-test--write-org "a.org" "* TODO 移すもの\n* 残る\n")
      (org-tasksync-test--write-org "b.org" "* 先\n")
      (org-tasksync-test--sync)
      (org-tasksync-test--edit "a.org" (re-search-forward "移すもの") (org-cut-subtree))
      (with-current-buffer (find-file-noselect (org-tasksync-test--file "b.org"))
        (goto-char (point-max))
        (org-paste-subtree 1))
      (org-tasksync-sync-local)            ; b.org is not saved yet
      (should-not (string-match-p "移すもの" (org-tasksync-test--read-org "a.org")))
      (with-current-buffer (find-file-noselect (org-tasksync-test--file "b.org")) (save-buffer))
      (org-tasksync-test--sync)
      (let ((nodes (cl-remove-if-not (lambda (n) (equal "移すもの" (org-tasksync-node-get n "title")))
                                     (hash-table-values (org-tasksync-state-nodes (org-tasksync-test--state))))))
        (should (= 1 (length nodes)))
        (should (equal "b.org" (org-tasksync-node-file (car nodes))))
        (should-not (org-tasksync-node-get (car nodes) "archived"))))))

(ert-deftest org-tasksync-test-folded-heading-at-buffer-start ()
  "Rewriting a folded heading at the start of a buffer does not fail."
  (org-tasksync-test--with-sandbox
    (let (id)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO 畳まれた見出し\n本文\n** 子\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "inbox.org" "畳まれた"))
        ;; Tagging ARCHIVE folds the subtree.
        (org-tasksync-test--edit "inbox.org" (org-toggle-archive-tag)))
      (org-tasksync-test--iphone `((op . "set") (id . ,id) (field . "title") (value . "変えた見出し")))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--sync)
        (should (string-match-p "^\\* TODO 変えた見出し +:ARCHIVE:"
                                (org-tasksync-test--read-org "inbox.org")))))))

(ert-deftest org-tasksync-test-archive-while-file-unsaved ()
  "An iPhone archive in a file with unsaved changes is not undone after saving."
  (org-tasksync-test--with-sandbox
    (let (id)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO しまうもの\n* メモ\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "inbox.org" "しまうもの"))
        (with-current-buffer (find-file-noselect (org-tasksync-test--file "inbox.org"))
          (goto-char (point-max))
          (insert "関係のない編集\n")))
      (org-tasksync-test--iphone
       `((op . "set") (id . ,id) (field . "title") (value . "新しい名前"))
       `((op . "set") (id . ,id) (field . "archived") (value . t)))
      (org-tasksync-test--as "mac"
        (org-tasksync-sync-local)
        (with-current-buffer (find-file-noselect (org-tasksync-test--file "inbox.org")) (save-buffer))
        (org-tasksync-test--sync)
        (should (org-tasksync-test--get id "archived"))
        (should (equal "新しい名前" (org-tasksync-test--get id "title")))
        (should (string-match-p "^\\* TODO 新しい名前 +:ARCHIVE:" (org-tasksync-test--read-org "inbox.org")))))))

(ert-deftest org-tasksync-test-unsaved-buffers-are-saved-before-syncing ()
  "With `org-tasksync-save-buffers', a change made from org-agenda is sent."
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--as "mac"
      (org-tasksync-test--write-org "inbox.org" "* TODO 予定\n")
      (org-tasksync-test--sync)
      (with-current-buffer (find-file-noselect (org-tasksync-test--file "inbox.org"))
        (goto-char (point-min))
        (org-todo "DONE"))
      (let ((this-command 'org-tasksync-sync)) (org-tasksync--save-synced-buffers))
      (org-tasksync-sync-local)
      (should (equal "DONE" (org-tasksync-test--get (org-tasksync-test--id-of "inbox.org" "予定")
                                                   "todo"))))))

;; Mac moves P into a file it has not saved yet; meanwhile the iPhone
;; archives P.  P is in no saved file, so the sync does not know where it
;; is, and once the file is saved P must not look unarchived here.
(ert-deftest org-tasksync-test-archive-while-moved-into-unsaved-file ()
  (org-tasksync-test--with-sandbox
    (let (p text)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* P\n** C\n")
        (org-tasksync-test--sync)
        (setq p (org-tasksync-test--id-of "inbox.org" "P"))
        (org-tasksync-test--edit "inbox.org"
          (re-search-forward "^\\* P") (org-cut-subtree) (setq text (current-kill 0)))
        (with-current-buffer (find-file-noselect (org-tasksync-test--file "a.org"))
          (insert text)))
      (org-tasksync-test--iphone `((op . "set") (id . ,p) (field . "archived") (value . t)))
      (org-tasksync-test--as "mac"
        (should (= 0 (org-tasksync-sync-local)))
        (with-current-buffer (find-file-noselect (org-tasksync-test--file "a.org"))
          (save-buffer))
        ;; Only the move is recorded.
        (should (= 1 (org-tasksync-sync-local)))
        (should (org-tasksync-test--get p "archived"))
        (should (equal "a.org" (org-tasksync-node-file
                                (org-tasksync--node (org-tasksync-test--state) p))))))))

(ert-deftest org-tasksync-test-numeric-priority ()
  (org-tasksync-test--with-sandbox
    (let ((org-priority-highest 1) (org-priority-lowest 20) (org-priority-default 10))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO [#10] 数の優先度\n")
        (org-tasksync-test--sync))
      (org-tasksync-test--as "linux"
        (org-tasksync-test--sync)
        (should (string-match-p "^\\* TODO \\[#10\\] 数の優先度$"
                                (org-tasksync-test--read-org "inbox.org")))))))

(ert-deftest org-tasksync-test-indirect-buffer-draft-is-not-saved ()
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--as "mac"
      (org-tasksync-test--write-org "inbox.org" "* TODO 一\n")
      (org-tasksync-test--sync)
      (let* ((base (find-file-noselect (org-tasksync-test--file "inbox.org")))
             (indirect (make-indirect-buffer base "inbox.org-indirect" t)))
        (unwind-protect
            (save-window-excursion
              (switch-to-buffer indirect)
              (goto-char (point-max))
              (insert "書きかけ\n")
              (let ((this-command nil)) (org-tasksync--save-synced-buffers))
              (should (buffer-modified-p base)))
          (kill-buffer indirect))))))

(ert-deftest org-tasksync-test-sync-keeps-narrowing ()
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--as "mac"
      (org-tasksync-test--write-org "inbox.org" "* TODO 一\n* TODO 二\n")
      (org-tasksync-test--sync)
      (let ((id (org-tasksync-test--id-of "inbox.org" "二")))
        (with-current-buffer (find-file-noselect (org-tasksync-test--file "inbox.org"))
          (goto-char (point-min))
          (org-narrow-to-subtree)
          (let ((narrowed (cons (point-min) (point-max))))
            (org-tasksync-test--iphone `((op . "set") (id . ,id) (field . "todo") (value . "DONE")))
            (org-tasksync-sync-local)
            (should (buffer-narrowed-p))
            (should (equal narrowed (cons (point-min) (point-max))))))))))

(ert-deftest org-tasksync-test-move-back-after-deferred-write ()
  "A heading read while its target file is unsaved is cached as read."
  (org-tasksync-test--with-sandbox
    (let (p q)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* P\n")
        (org-tasksync-test--write-org "a.org" "* Q\n")
        (org-tasksync-test--sync)
        (setq p (org-tasksync-test--id-of "inbox.org" "P")
              q (org-tasksync-test--id-of "a.org" "Q"))
        ;; Q under P; a.org is left unsaved.
        (let (text)
          (with-current-buffer (find-file-noselect (org-tasksync-test--file "a.org"))
            (goto-char (point-min)) (re-search-forward "^\\* Q") (org-cut-subtree)
            (setq text (current-kill 0)))
          (org-tasksync-test--edit "inbox.org" (goto-char (point-max)) (org-paste-subtree 2 text))))
      (org-tasksync-test--iphone `((op . "move") (id . ,p) (parent . :null) (file . "a.org")))
      (org-tasksync-test--as "mac"
        (should (= 1 (org-tasksync-sync-local)))      ; move Q under P
        ;; Q back to the top of a.org; a.org saved, inbox.org left unsaved.
        (let (text)
          (with-current-buffer (find-file-noselect (org-tasksync-test--file "inbox.org"))
            (goto-char (point-min)) (re-search-forward "^\\*\\* Q") (org-cut-subtree)
            (setq text (current-kill 0)))
          (org-tasksync-test--edit "a.org" (goto-char (point-max)) (org-paste-subtree 1 text)))
        ;; Expected: the move of Q back to the top of a.org is recorded.
        (should (= 1 (org-tasksync-sync-local)))
        (should-not (org-tasksync-node-parent (org-tasksync--node (org-tasksync-test--state) q)))))))

(ert-deftest org-tasksync-test-remote-title-after-deferred-local-rename ()
  "A remote title over a rename recorded while the heading's move was deferred is written."
  (org-tasksync-test--with-sandbox
    (let (id)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "a.org" "* TODO 旧\n")
        (org-tasksync-test--write-org "b.org" "* 行き先\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "a.org" "旧")))
      (org-tasksync-test--iphone `((op . "move") (id . ,id) (parent . :null) (file . "b.org")))
      (org-tasksync-test--as "mac"
        (with-current-buffer (find-file-noselect (org-tasksync-test--file "b.org"))
          (goto-char (point-max)) (insert "書きかけ\n"))
        (org-tasksync-test--edit "a.org" (re-search-forward "旧") (replace-match "新"))
        (should (= 1 (org-tasksync-sync-local))))
      (org-tasksync-test--iphone `((op . "move") (id . ,id) (parent . :null) (file . "a.org"))
                                 `((op . "set") (id . ,id) (field . "title") (value . "旧")))
      (org-tasksync-test--as "mac"
        (org-tasksync-sync-local)
        (should (string-match-p "^\\* TODO 旧$" (org-tasksync-test--read-org "a.org")))))))

(ert-deftest org-tasksync-test-opened-org-file-stays-out-of-sync ()
  "Opening an existing org file in the org directory that no setting names does not sync it."
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--as "mac"
      (let ((org-tasksync-files (list (org-tasksync-test--file "inbox.org"))))
        (org-tasksync-test--write-org "inbox.org" "* TODO 一\n")
        (org-tasksync-test--write-org "private.org" "* TODO 私用\n")
        (org-tasksync-test--sync)
        (should (= 1 (cl-count "create" (org-tasksync--read-all-ops)
                               :key #'org-tasksync-op-op :test #'equal)))
        (should-not (string-match-p ":ID:" (org-tasksync-test--read-org "private.org")))
        (with-current-buffer (find-file-noselect (org-tasksync-test--file "private.org"))
          (should-not (org-tasksync--synced-buffer-p)))
        (with-current-buffer (find-file-noselect (org-tasksync-test--file "inbox.org"))
          (should (org-tasksync--synced-buffer-p)))))))

(ert-deftest org-tasksync-test-saving-the-inbox-queues-a-sync ()
  "The inbox file is synced even when no setting, log or cache names it."
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--as "mac"
      (let ((org-tasksync-files (list (org-tasksync-test--file "work.org"))))
        (org-tasksync-test--write-org "work.org" "* TODO 仕事\n")
        (org-tasksync-test--sync)
        (org-tasksync-test--write-org "inbox.org" "* TODO 最初の一件\n")
        (with-current-buffer (find-file-noselect (org-tasksync-test--file "inbox.org"))
          (should (org-tasksync--synced-buffer-p)))))))

;;;; Body conflicts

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
        (setq base (org-tasksync--op-key
                    (gethash "body" (org-tasksync-node-set-by
                                     (org-tasksync--node (org-tasksync-reduce
                                                          (org-tasksync--read-all-ops))
                                                         id)))))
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

(ert-deftest org-tasksync-test-conflict-drawer-can-be-dealt-with ()
  "Deleting a CONFLICT drawer is recorded and removes it on other devices too."
  (org-tasksync-test--with-sandbox
    (let (id base)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO メモ\n元の本文\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "inbox.org" "メモ")
              base (org-tasksync-cached-body-key (gethash id (org-tasksync--cache))))
        (org-tasksync-test--edit "inbox.org"
          (re-search-forward "元の本文") (replace-match "Mac 版"))
        (org-tasksync-test--sync))
      (org-tasksync-test--as "linux" (org-tasksync-test--sync))
      (org-tasksync-test--iphone `((op . "set") (id . ,id) (field . "body")
                                   (value . "iPhone 版") (base . ,base)))
      (dolist (dev '("mac" "linux"))
        (org-tasksync-test--as dev
          (org-tasksync-test--sync)
          (should (string-match-p ":CONFLICT:\n- .*\\[mac@[a-z0-9]+:[0-9]+\\]\nMac 版\n:END:"
                                  (org-tasksync-test--read-org "inbox.org")))))
      ;; The Mac deletes the drawer.
      (org-tasksync-test--as "mac"
        (org-tasksync-test--edit "inbox.org"
          (re-search-forward "^:CONFLICT:")
          (delete-region (line-beginning-position)
                         (progn (re-search-forward "^:END:\n") (point))))
        (should (= 1 (org-tasksync-test--sync)))
        (should-not (string-match-p ":CONFLICT:" (org-tasksync-test--read-org "inbox.org"))))
      ;; Linux removes its copy of the drawer.
      (org-tasksync-test--as "linux"
        (org-tasksync-test--sync)
        (let ((text (org-tasksync-test--read-org "inbox.org")))
          (should-not (string-match-p ":CONFLICT:" text))
          (should (string-match-p "^iPhone 版" text)))))))

(ert-deftest org-tasksync-test-conflict-arriving-while-archived-keeps-drawer ()
  "A conflict that arrives while a heading is in an archive file gets a drawer later."
  (org-tasksync-test--with-sandbox
    (let ((org-tasksync-archive-method 'move) id key)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO 原稿\n元の本文\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "inbox.org" "原稿")
              key (org-tasksync--body-key (org-tasksync--node (org-tasksync-test--state) id))))
      (org-tasksync-test--iphone `((op . "set") (id . ,id) (field . "archived") (value . t)))
      (org-tasksync-test--as "mac" (org-tasksync-test--sync))
      (org-tasksync-test--iphone `((op . "set") (id . ,id) (field . "body") (value . "一つ目") (base . ,key))
                                 `((op . "set") (id . ,id) (field . "body") (value . "二つ目") (base . ,key)))
      (org-tasksync-test--as "mac" (org-tasksync-test--sync))
      (org-tasksync-test--iphone `((op . "set") (id . ,id) (field . "archived") (value . :false)))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--sync)
        (should (string-match-p ":CONFLICT:" (org-tasksync-test--read-org "inbox.org")))
        (should (org-tasksync--open-conflicts (org-tasksync--node (org-tasksync-test--state) id)))))))

(ert-deftest org-tasksync-test-conflict-with-a-drawer-stays-in-its-drawer ()
  (org-tasksync-test--with-sandbox
    (let (id key)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO 原稿\n元の本文\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "inbox.org" "原稿")
              key (org-tasksync--body-key (org-tasksync--node (org-tasksync-test--state) id))))
      (org-tasksync-test--iphone `((op . "set") (id . ,id) (field . "body") (value . "前\n:NOTES:\nメモ\n:END:\n後") (base . ,key))
                                 `((op . "set") (id . ,id) (field . "body") (value . "勝つ本文") (base . ,key)))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--sync)
        (should (equal "勝つ本文"
                       (with-current-buffer (find-file-noselect (org-tasksync-test--file "inbox.org"))
                         (goto-char (point-min))
                         (org-tasksync-entry-get (org-tasksync--read-entry "inbox.org") "body"))))
        (org-tasksync-test--edit "inbox.org"
          (re-search-forward ":CONFLICT:") (beginning-of-line)
          (delete-region (point) (progn (re-search-forward "^:END:\n") (point))))
        (org-tasksync-test--sync)
        (should-not (string-match-p "後\\|:NOTES:" (org-tasksync-test--read-org "inbox.org")))))))

(ert-deftest org-tasksync-test-edit-of-body-shown-while-move-is-deferred ()
  "Editing the body shown, while a remote body waits behind an unsaved file, keeps both."
  (org-tasksync-test--with-sandbox
    (let (id key)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "a.org" "* TODO 原稿\n元の本文\n")
        (org-tasksync-test--write-org "b.org" "* 行き先\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "a.org" "原稿")
              key (org-tasksync--body-key (org-tasksync--node (org-tasksync-test--state) id))))
      (org-tasksync-test--iphone `((op . "move") (id . ,id) (parent . :null) (file . "b.org"))
                                 `((op . "set") (id . ,id) (field . "body") (value . "iPhone の本文") (base . ,key)))
      (org-tasksync-test--as "mac"
        (with-current-buffer (find-file-noselect (org-tasksync-test--file "b.org"))
          (goto-char (point-max)) (insert "書きかけ\n"))
        (org-tasksync-sync-local)
        (org-tasksync-test--edit "a.org" (re-search-forward "元の本文") (replace-match "Mac の本文"))
        (org-tasksync-sync-local)
        (let ((node (org-tasksync--node (org-tasksync-test--state) id)))
          (should (equal "Mac の本文" (org-tasksync-node-get node "body")))
          (should (cl-find "iPhone の本文" (org-tasksync--open-conflicts node)
                           :key (lambda (c) (plist-get c :value)) :test #'equal)))))))

(ert-deftest org-tasksync-test-conflict-not-shown-while-move-is-deferred ()
  "A conflict that waits with its heading behind an unsaved file is not sent as resolved."
  (org-tasksync-test--with-sandbox
    (let (id key)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "a.org" "* TODO 原稿\n元の本文\n")
        (org-tasksync-test--write-org "b.org" "* 行き先\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "a.org" "原稿")
              key (org-tasksync-cached-body-key (gethash id (org-tasksync--cache)))))
      (org-tasksync-test--iphone `((op . "set") (id . ,id) (field . "body") (value . "一の本文") (base . ,key))
                                 `((op . "set") (id . ,id) (field . "body") (value . "二の本文") (base . ,key))
                                 `((op . "move") (id . ,id) (parent . :null) (file . "b.org")))
      (org-tasksync-test--as "mac"
        (with-current-buffer (find-file-noselect (org-tasksync-test--file "b.org"))
          (goto-char (point-max)) (insert "書きかけ\n"))
        (should (= 0 (org-tasksync-sync-local)))
        (should (= 0 (org-tasksync-sync-local)))
        (with-current-buffer (find-file-noselect (org-tasksync-test--file "b.org")) (save-buffer))
        (org-tasksync-test--sync)
        (should (string-match-p ":CONFLICT:\n- .*\n一の本文\n:END:" (org-tasksync-test--read-org "b.org")))))))

;;;; Starting without a cache

(ert-deftest org-tasksync-test-crash-during-first-import ()
  "IDs reach the disk before the creates that carry them."
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--as "mac"
      (org-tasksync-test--write-org "inbox.org" "* TODO 一\n* TODO 二\n")
      (cl-letf (((symbol-function 'org-tasksync--append-ops)
                 (lambda (&rest _) (error "Simulated crash"))))
        (should-error (org-tasksync-sync-local)))
      ;; Emacs restarts: the buffer is gone, the cache was not saved.
      (kill-buffer (find-buffer-visiting (org-tasksync-test--file "inbox.org")))
      (setq org-tasksync--cache-data nil)
      (should (= 2 (with-temp-buffer
                     (insert-file-contents (org-tasksync-test--file "inbox.org"))
                     (count-matches "^:ID:" (point-min) (point-max)))))
      (org-tasksync-test--sync)
      (should (= 2 (cl-count "create" (org-tasksync--read-all-ops)
                             :key #'org-tasksync-op-op :test #'equal))))))

(ert-deftest org-tasksync-test-crash-before-saving-state-keeps-writer ()
  "Lines appended before a crash stay under the writer id used next time."
  (org-tasksync-test--with-sandbox
    (let (writer)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO 一\n")
        (cl-letf* ((save (symbol-function 'org-tasksync--save-cache))
                   ((symbol-function 'org-tasksync--save-cache)
                    (lambda () (if writer (error "Crash") (funcall save)))))
          (setq writer (org-tasksync--writer))
          (should-error (org-tasksync-sync-local))))
      (org-tasksync-test--as "mac"
        (should (equal writer (org-tasksync--writer)))
        (org-tasksync-test--sync)
        (should (= 1 (cl-count "create" (org-tasksync--read-all-ops)
                               :key #'org-tasksync-op-op :test #'equal)))))))

(ert-deftest org-tasksync-test-edit-is-stamped-after-ops-seen-before ()
  "A shorter copy of a log does not make a new edit lose to an op seen earlier."
  (org-tasksync-test--with-sandbox
    (let (id file full)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO 元\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "inbox.org" "元")))
      ;; An iPhone whose clock is a day ahead renames the task.
      (let ((ts (org-tasksync--ms-to-ts (+ (org-tasksync--now-ms) (* 24 3600 1000)))))
        (setq file (org-tasksync--log-file org-tasksync-test--iphone-writer ts))
        (write-region (concat (json-serialize
                               `((v . 2) (op . "set") (id . ,id) (field . "title") (value . "未来")
                                 (ts . ,ts) (dev . ,org-tasksync-test--iphone-writer) (seq . 1)))
                              "\n")
                      nil file nil 'silent))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--sync)
        ;; The iPhone's log disappears for a while, as with a stale copy.
        (setq full (with-temp-buffer (insert-file-contents file) (buffer-string)))
        (delete-file file)
        (clrhash org-tasksync--log-cache)
        (org-tasksync-test--edit "inbox.org" (re-search-forward "未来") (replace-match "新しい"))
        (org-tasksync-sync-local)
        (write-region full nil file nil 'silent)
        (org-tasksync-test--sync)
        (should (equal "新しい" (org-tasksync-test--get id "title")))))))

(ert-deftest org-tasksync-test-edit-while-create-is-missing ()
  "An edit made while a shorter copy of a log lacks the create survives."
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--iphone
     '((op . "create") (id . "m1") (parent . :null) (file . "inbox.org")
       (fields . ((title . "電話") (todo . "TODO") (body . "元の本文")))))
    (org-tasksync-test--as "mac"
      (org-tasksync-test--sync)
      (let* ((file (car (directory-files (org-tasksync--log-dir) t "\\`iphone")))
             (text (with-temp-buffer (insert-file-contents file) (buffer-string))))
        (delete-file file)
        (clrhash org-tasksync--log-cache)
        (org-tasksync-test--edit "inbox.org" (re-search-forward "元の本文") (replace-match "新しい本文"))
        (org-tasksync-sync-local)
        (write-region text nil file nil 'silent))
      (org-tasksync-test--sync)
      (should (equal "新しい本文" (org-tasksync-test--get "m1" "body")))
      (should (= 1 (cl-count "create" (org-tasksync--read-all-ops)
                             :key #'org-tasksync-op-op :test #'equal))))))

(ert-deftest org-tasksync-test-bulk-change-is-held ()
  "Replacing an org file with an old version does not revert everyone."
  (org-tasksync-test--with-sandbox
    (let ((org-tasksync-bulk-limit 5) old)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org
         "inbox.org" (mapconcat (lambda (i) (format "* TODO 古い %d\n" i)) (number-sequence 1 8) ""))
        (org-tasksync-test--sync)
        (setq old (org-tasksync-test--read-org "inbox.org"))
        (org-tasksync-test--edit "inbox.org"
          (while (re-search-forward "古い" nil t) (replace-match "新しい")))
        (let ((org-tasksync-bulk-limit nil)) (org-tasksync-test--sync)))
      (org-tasksync-test--as "mac"
        ;; Like a checkout of an old version.
        (org-tasksync-test--write-org "inbox.org" old)
        (should (= 0 (org-tasksync-sync-local)))
        (should (plist-get org-tasksync--last-report :held))
        (should (string-match-p "古い 1" (org-tasksync-test--read-org "inbox.org")))
        (org-tasksync-discard-local-changes)
        (should (string-match-p "^\\* TODO 新しい 1" (org-tasksync-test--read-org "inbox.org")))
        (should (= 0 (org-tasksync-sync-local)))
        ;; Accepting sends them.
        (org-tasksync-test--write-org "inbox.org" old)
        (org-tasksync-sync-local)
        (org-tasksync-accept-bulk-changes)
        (should (cl-every (lambda (n) (or (org-tasksync--internal-id-p (org-tasksync-node-id n))
                                          (string-prefix-p "古い" (org-tasksync-node-get n "title"))))
                          (hash-table-values (org-tasksync-state-nodes (org-tasksync-test--state)))))))))

(ert-deftest org-tasksync-test-same-files-on-both-devices ()
  "Starting a second device from a copy of the same org files creates no duplicates."
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--as "mac"
      (org-tasksync-test--write-org "inbox.org" "* TODO 共有\n")
      (org-tasksync-test--sync))
    (let ((content (org-tasksync-test--as "mac" (org-tasksync-test--read-org "inbox.org"))))
      (org-tasksync-test--as "linux"
        (org-tasksync-test--write-org "inbox.org" content)
        (org-tasksync-test--sync)
        ;; Only its keyword configuration, no create.
        (should (equal '("set") (mapcar #'org-tasksync-op-op
                                        (cl-remove-if-not
                                         (lambda (op) (equal (org-tasksync-op-dev op)
                                                             (org-tasksync--writer)))
                                         (org-tasksync--read-all-ops)))))
        (should (= 1 (with-temp-buffer
                       (insert (org-tasksync-test--read-org "inbox.org"))
                       (count-matches "共有" (point-min) (point-max)))))))))

(ert-deftest org-tasksync-test-stale-copy-does-not-override-newer-state ()
  (org-tasksync-test--with-sandbox
    (let (stale id)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO 共有\n古い本文\n")
        (org-tasksync-test--sync)
        (setq stale (org-tasksync-test--read-org "inbox.org")
              id (org-tasksync-test--id-of "inbox.org" "共有"))
        (org-tasksync-test--edit "inbox.org"
          (re-search-forward "共有") (org-todo "DONE")
          (re-search-forward "古い本文") (replace-match "新しい本文"))
        (org-tasksync-test--sync))
      (org-tasksync-test--as "linux"
        (org-tasksync-test--write-org "inbox.org" stale)
        (org-tasksync-test--sync)
        (should (equal "DONE" (org-tasksync-test--get id "todo")))
        (let ((text (org-tasksync-test--read-org "inbox.org")))
          (should (string-match-p "^\\* DONE 共有" text))
          (should (string-match-p "^新しい本文" text))
          ;; The local body that lost is kept on this device.
          (should (string-match-p ":CONFLICT:\n- .*\n古い本文\n:END:" text)))))))

(ert-deftest org-tasksync-test-first-sync-before-logs-arrive ()
  "A device that creates headings before the other logs arrive does not win."
  (org-tasksync-test--with-sandbox
    (let (stale id)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO 共有\n")
        (org-tasksync-test--sync)
        (setq stale (org-tasksync-test--read-org "inbox.org")
              id (org-tasksync-test--id-of "inbox.org" "共有"))
        (org-tasksync-test--edit "inbox.org" (re-search-forward "共有") (org-todo "DONE"))
        (org-tasksync-test--sync))
      ;; Linux syncs with an empty log directory, then the logs arrive.
      (let ((real org-tasksync-directory))
        (org-tasksync-test--as "linux"
          (let ((org-tasksync-directory (expand-file-name "empty" org-tasksync-test--base)))
            (org-tasksync-test--write-org "inbox.org" stale)
            (org-tasksync-sync-local)
            (let ((own (car (org-tasksync-test--own-log-files))))
              (copy-file own (expand-file-name (file-name-nondirectory own)
                                               (expand-file-name "log" real)))))))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--sync)
        (should (equal "DONE" (org-tasksync-test--get id "todo")))
        (should (string-match-p "^\\* DONE 共有" (org-tasksync-test--read-org "inbox.org")))))))

(ert-deftest org-tasksync-test-changing-directory-reloads-cache ()
  "The cache of one log directory is never saved as another's."
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--as "mac"
      (org-tasksync-test--write-org "inbox.org" "* TODO 一\n")
      (org-tasksync-test--sync)
      (let ((writer (org-tasksync--writer))
            (org-tasksync-directory (expand-file-name "other" org-tasksync-test--base)))
        (make-directory (org-tasksync--log-dir) t)
        (should-not (equal writer (org-tasksync--writer)))
        (should (= 0 (hash-table-count (org-tasksync--cache))))))))

(ert-deftest org-tasksync-test-deleting-cache-keeps-remote-change ()
  (org-tasksync-test--with-sandbox
    (let (id)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO 元のタイトル\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "inbox.org" "元のタイトル")))
      (org-tasksync-test--iphone `((op . "set") (id . ,id) (field . "title")
                                   (value . "iPhone で直したタイトル")))
      (org-tasksync-test--as "mac"
        (delete-file org-tasksync-cache-file)
        (org-tasksync-test--sync)
        (should (equal "iPhone で直したタイトル" (org-tasksync-test--get id "title")))
        (should (string-match-p "^\\* TODO iPhone で直したタイトル"
                                (org-tasksync-test--read-org "inbox.org")))))))

(ert-deftest org-tasksync-test-first-sync-of-large-file-is-quick ()
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--as "mac"
      (org-tasksync-test--write-org
       "big.org" (mapconcat (lambda (i) (format "* TODO task %d\nSCHEDULED: <2026-12-05 Sat>\n" i))
                            (number-sequence 1 500) ""))
      (let ((start (float-time)))
        (org-tasksync-test--sync)
        (should (< (- (float-time) start) 10)))
      (with-current-buffer (find-file-noselect (org-tasksync-test--file "big.org"))
        (goto-char (point-min))
        (should (= 500 (count-matches "^:ID: " (point-min) (point-max))))
        (should (re-search-forward "^\\* TODO task 1\nSCHEDULED: <2026-12-05 Sat>\n:PROPERTIES:\n:ID: " nil t))))))

(ert-deftest org-tasksync-test-held-run-saves-new-ids ()
  "Holding back a bulk change still saves the IDs step 2 added."
  (org-tasksync-test--with-sandbox
    (let ((org-tasksync-bulk-limit 1))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO 一\n* TODO 二\n")
        (org-tasksync-test--sync)
        (org-tasksync-test--edit "inbox.org"
          (while (re-search-forward "TODO" nil t) (replace-match "DONE"))
          (goto-char (point-max)) (insert "* TODO 三\n"))
        (org-tasksync-sync-local)
        (should org-tasksync--last-report)
        (should (plist-get org-tasksync--last-report :held))
        (should-not (buffer-modified-p (find-file-noselect (org-tasksync-test--file "inbox.org"))))))))

(ert-deftest org-tasksync-test-cache-file-used-by-another-emacs ()
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--as "mac"
      (let ((other (start-process "other-emacs" nil "sleep" "10")))
        (unwind-protect
            (progn
              (make-directory (file-name-directory org-tasksync-cache-file) t)
              (with-temp-file (concat org-tasksync-cache-file ".lock")
                (insert (format "%d@%s" (process-id other) (system-name))))
              (should-error (org-tasksync-sync-local) :type 'user-error))
          (delete-process other))))))

(ert-deftest org-tasksync-test-edit-while-create-is-missing-is-sent-once ()
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--iphone
     '((op . "create") (id . "m1") (parent . :null) (file . "inbox.org")
       (fields . ((title . "電話") (todo . "TODO")))))
    (org-tasksync-test--as "mac"
      (org-tasksync-test--sync)
      (let ((file (car (directory-files (org-tasksync--log-dir) t "\\`iphone"))))
        (delete-file file)
        (clrhash org-tasksync--log-cache)
        (org-tasksync-test--edit "inbox.org" (re-search-forward "電話") (insert "する"))
        (should (= 1 (org-tasksync-sync-local)))
        (should (= 0 (org-tasksync-sync-local)))))))

(ert-deftest org-tasksync-test-discarding-held-deletions-restores-them ()
  (org-tasksync-test--with-sandbox
    (let ((org-tasksync-bulk-limit 2))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO 一\n* TODO 二\n* TODO 三\n* TODO 四\n")
        (org-tasksync-test--sync)
        (org-tasksync-test--edit "inbox.org" (delete-region (point-min) (point-max)))
        (org-tasksync-sync-local)
        (should (plist-get org-tasksync--last-report :held))
        (let ((org-tasksync--bulk-decision 'discard))
          (org-tasksync-sync-local))
        (should-not (plist-get org-tasksync--last-report :held))
        (should (string-match-p "四" (org-tasksync-test--read-org "inbox.org")))))))

(ert-deftest org-tasksync-test-failed-discard-does-not-discard-later ()
  "A discard whose sync fails leaves the next syncs holding local changes back."
  (org-tasksync-test--with-sandbox
    (let ((org-tasksync-bulk-limit 2))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO 一\n* TODO 二\n* TODO 三\n")
        (org-tasksync-test--sync)
        (org-tasksync-test--edit "inbox.org" (while (re-search-forward "TODO" nil t) (replace-match "DONE")))
        (org-tasksync-sync-local)
        (should (plist-get org-tasksync--last-report :held))
        (cl-letf (((symbol-function 'org-tasksync--sync-steps) (lambda (&rest _) (error "Crash"))))
          (org-tasksync-discard-local-changes))
        (org-tasksync-sync-local)
        (should (plist-get org-tasksync--last-report :held))
        (should (string-match-p "DONE 一" (org-tasksync-test--read-org "inbox.org")))))))

;;;; Placement: parents, files, cycles

(ert-deftest org-tasksync-test-child-follows-parent-moved-to-another-file ()
  "A child created on the iPhone under a heading whose ancestor moved files."
  (org-tasksync-test--with-sandbox
    (let (p k q (c "cccccccc-0000-0000-0000-000000000000"))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "a.org" "* P\n** K\n")
        (org-tasksync-test--write-org "b.org" "* Q\n")
        (org-tasksync-test--sync)
        (setq p (org-tasksync-test--id-of "a.org" "P")
              k (org-tasksync-test--id-of "a.org" "K")
              q (org-tasksync-test--id-of "b.org" "Q")))
      (org-tasksync-test--iphone
       `((op . "move") (id . ,p) (parent . ,q) (file . "b.org"))
       `((op . "create") (id . ,c) (parent . ,k) (file . "a.org")
         (fields . ((title . "C") (todo . "TODO")))))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--sync)
        (should (equal k (org-tasksync-node-parent (org-tasksync--node (org-tasksync-test--state) c))))
        (should (string-match-p "^\\* Q\n\\(?:.*\n\\)*\\*\\* P\n\\(?:.*\n\\)*\\*\\*\\* K\n\\(?:.*\n\\)*\\*\\*\\*\\* TODO C"
                                (org-tasksync-test--read-org "b.org")))
        (should-not (string-match-p "\\* [PKC]\n" (org-tasksync-test--read-org "a.org")))))))

(ert-deftest org-tasksync-test-child-waits-for-its-parent ()
  "A child whose parent is not created yet sits at the top level, then moves."
  (org-tasksync-test--with-sandbox
    (let ((p "pppppppp-0000-0000-0000-000000000000")
          (c "cccccccc-0000-0000-0000-000000000000"))
      (org-tasksync-test--iphone
       `((op . "create") (id . ,c) (parent . ,p) (file . "inbox.org")
         (fields . ((title . "子") (todo . "TODO")))))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--sync)
        (should (string-match-p "^\\* TODO 子" (org-tasksync-test--read-org "inbox.org")))
        ;; The top-level placement is not recorded as a move.
        (should (equal p (org-tasksync-node-parent (org-tasksync--node (org-tasksync-test--state) c)))))
      (org-tasksync-test--iphone
       `((op . "create") (id . ,p) (parent . :null) (file . "inbox.org")
         (fields . ((title . "親")))))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--sync)
        (should (string-match-p "^\\* 親\n\\(?:.*\n\\)*\\*\\* TODO 子"
                                (org-tasksync-test--read-org "inbox.org")))))))

(ert-deftest org-tasksync-test-edit-of-heading-waiting-for-parent-is-sent-once ()
  "A heading that cannot go under its parent yet still has its fields
written and recorded, so a later change from another device to a field
edited here meanwhile is not taken back."
  (org-tasksync-test--with-sandbox
    (let (p c)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO 親\n* TODO 子\n")
        (org-tasksync-test--sync)
        (setq p (org-tasksync-test--id-of "inbox.org" "親")
              c (org-tasksync-test--id-of "inbox.org" "子"))
        (org-tasksync-test--edit "inbox.org" (re-search-forward "親") (org-cut-subtree))
        (org-tasksync-test--sync))
      ;; The iPhone moves the child under the parent it has not seen deleted.
      (org-tasksync-test--iphone `((op . "move") (id . ,c) (parent . ,p) (file . "inbox.org")))
      (org-tasksync-test--as "mac"
        (org-tasksync-sync-local)
        (org-tasksync-test--edit "inbox.org" (re-search-forward "子") (org-toggle-archive-tag))
        (should (= 1 (org-tasksync-sync-local)))
        (should (= 0 (org-tasksync-sync-local))))
      (org-tasksync-test--iphone `((op . "set") (id . ,p) (field . "archived") (value . :false))
                                 `((op . "set") (id . ,c) (field . "archived") (value . :false)))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--sync)
        (should-not (org-tasksync-test--get c "archived"))
        (should (string-match-p "^\\* TODO 親\n\\(?:.*\n\\)*\\*\\* TODO 子$"
                                (org-tasksync-test--read-org "inbox.org")))))))

(ert-deftest org-tasksync-test-move-cycle-is-broken-the-same-way ()
  (org-tasksync-test--with-sandbox
    (let (a b)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* A\n* B\n")
        (org-tasksync-test--sync)
        (setq a (org-tasksync-test--id-of "inbox.org" "A")
              b (org-tasksync-test--id-of "inbox.org" "B")))
      (org-tasksync-test--as "linux" (org-tasksync-test--sync))
      ;; Concurrently: Mac moves A under B, Linux moves B under A.
      (org-tasksync-test--as "mac"
        (org-tasksync-test--edit "inbox.org"
          (re-search-forward "^\\* A") (org-cut-subtree)
          (goto-char (point-max)) (org-paste-subtree 2)))
      (org-tasksync-test--as "linux"
        (org-tasksync-test--edit "inbox.org"
          (re-search-forward "^\\* B") (org-cut-subtree)
          (goto-char (point-max)) (org-paste-subtree 2))
        (org-tasksync-sync-local))
      (let (texts)
        (dolist (dev '("mac" "linux" "mac"))
          (org-tasksync-test--as dev
            (org-tasksync-test--sync)
            (push (replace-regexp-in-string ":ID:.*" "" (org-tasksync-test--read-org "inbox.org"))
                  texts)))
        ;; Same tree on both devices: the smaller id is the root.
        (should (equal (nth 0 texts) (nth 1 texts)))
        (should (string-match-p (if (string< a b) "^\\* A\n\\(?:.*\n\\)*\\*\\* B" "^\\* B\n\\(?:.*\n\\)*\\*\\* A")
                                (nth 0 texts)))))))

(ert-deftest org-tasksync-test-child-left-behind-by-parent-moved-to-another-file ()
  "One sync applies a parent moved to another file and its child moved
out from under it: the child, carried along with the parent, is found."
  (org-tasksync-test--with-sandbox
    (let (p c)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* P\n** C\n")
        (org-tasksync-test--sync)
        (setq p (org-tasksync-test--id-of "inbox.org" "P")
              c (org-tasksync-test--id-of "inbox.org" "C")))
      (org-tasksync-test--as "linux" (org-tasksync-test--sync))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--edit "inbox.org"
          (re-search-forward "^\\*\\* C") (org-cut-subtree)
          (goto-char (point-max)) (org-paste-subtree 1))
        (let (text)
          (org-tasksync-test--edit "inbox.org"
            (re-search-forward "^\\* P") (org-cut-subtree) (setq text (current-kill 0)))
          (org-tasksync-test--write-org "a.org" text))
        (should (= 2 (org-tasksync-sync-local))))
      (org-tasksync-test--as "linux"
        (org-tasksync-sync-local)
        (should (string-match-p "\\`\\* C\n" (org-tasksync-test--read-org "inbox.org")))
        (should (string-match-p "\\`\\* P\n" (org-tasksync-test--read-org "a.org")))
        (should-not (string-match-p "\\* C" (org-tasksync-test--read-org "a.org")))
        (should (equal p (org-tasksync-test--id-of "a.org" "P")))
        (should (equal c (org-tasksync-test--id-of "inbox.org" "C")))))))

(ert-deftest org-tasksync-test-move-hidden-by-broken-cycle ()
  "A move to where a broken cycle already shows the heading is recorded."
  (org-tasksync-test--with-sandbox
    (let ((p "aaaaaaaa-0000-0000-0000-000000000000")
          (q "cccccccc-0000-0000-0000-000000000000"))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" (format "* P\n:PROPERTIES:\n:ID:       %s\n:END:\n" p))
        (org-tasksync-test--write-org "a.org" (format "* Q\n:PROPERTIES:\n:ID:       %s\n:END:\n" q))
        (org-tasksync-test--sync)
        ;; Q under P, in inbox.org.
        (let (text)
          (org-tasksync-test--edit "a.org" (re-search-forward "^\\* Q") (org-cut-subtree) (setq text (current-kill 0)))
          (org-tasksync-test--edit "inbox.org" (goto-char (point-max)) (org-paste-subtree 2 text)))
        (should (= 1 (org-tasksync-test--sync)))
        ;; P, with Q, to the top of a.org.
        (let (text)
          (org-tasksync-test--edit "inbox.org" (re-search-forward "^\\* P") (org-cut-subtree) (setq text (current-kill 0)))
          (org-tasksync-test--edit "a.org" (goto-char (point-max)) (org-paste-subtree 1 text))))
      ;; Meanwhile the iPhone, not having seen Mac's moves, moves P under Q.
      (org-tasksync-test--iphone `((op . "move") (id . ,p) (parent . ,q) (file . "a.org")))
      (org-tasksync-test--as "mac"
        ;; Expected: the move of P to the top of a.org is recorded.
        (should (= 1 (org-tasksync-sync-local)))))))

(ert-deftest org-tasksync-test-one-file-under-two-names ()
  "A file reached under two names is read once, keeping its IDs."
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--as "mac"
      (org-tasksync-test--write-org "work.org" "* TODO 仕事\n")
      (org-tasksync-test--sync)
      (make-symbolic-link (org-tasksync-test--file "work.org") (org-tasksync-test--file "Work.org"))
      (let ((org-agenda-files (list (org-tasksync-test--file "Work.org"))))
        (org-tasksync-sync-local)
        (should (= 1 (cl-count "create" (org-tasksync--read-all-ops)
                               :key #'org-tasksync-op-op :test #'equal)))))))

;;;; Headings org reads back differently

(ert-deftest org-tasksync-test-every-field-reads-back-as-written ()
  "A value of every field written with `org-tasksync--write-entry' reads back the same."
  (let ((values '(("title" . "題") ("todo" . "NEXT") ("priority" . "B") ("tags" . ("家" "急ぎ"))
                  ("scheduled" . "2026-12-05 09:00 +1w") ("deadline" . "2026-12-24")
                  ("body" . "本文\n二行目") ("properties" . (("EFFORT" . "1:00")))
                  ("archived" . t)))
        (node (org-tasksync-node--make :id "n1"))
        (org-todo-keywords '((sequence "TODO" "NEXT" "|" "DONE")))
        (org-tasksync-archive-method 'tag)
        (org-adapt-indentation nil)
        (org-tags-column 0)
        (system-time-locale "C"))
    (should (equal (sort (mapcar #'car values) #'string<)
                   (sort (copy-sequence org-tasksync-fields) #'string<)))
    (pcase-dolist (`(,field . ,value) values)
      (should-not (equal value (org-tasksync--default field)))
      (puthash field value (org-tasksync-node-values node)))
    (with-temp-buffer
      (org-mode)
      (insert "* x\n:PROPERTIES:\n:ID:       n1\n:END:\n")
      (goto-char (point-min))
      (org-tasksync--write-entry node nil nil)
      (goto-char (point-min))
      (let ((entry (org-tasksync--read-entry "inbox.org")))
        (dolist (field org-tasksync-fields)
          (should (equal (list field (org-tasksync-entry-get entry field))
                         (list field (cdr (assoc field values))))))))))

(ert-deftest org-tasksync-test-titles-org-reads-differently ()
  "Titles that org reads as keyword, priority or tags do not cause edits."
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--iphone
     '((op . "create") (id . "k1") (parent . :null) (file . "inbox.org")
       (fields . ((title . "DONE したことリスト") (todo . :null))))
     '((op . "create") (id . "k2") (parent . :null) (file . "inbox.org")
       (fields . ((title . "会議 :work:") (todo . "TODO"))))
     '((op . "create") (id . "k3") (parent . :null) (file . "inbox.org")
       (fields . ((title . "[#B] 何か") (todo . "TODO"))))
     '((op . "create") (id . "k4") (parent . :null) (file . "inbox.org")
       (fields . ((title . "空行で始まる本文") (body . "\n二行目"))))
     '((op . "create") (id . "k5") (parent . :null) (file . "inbox.org")
       (fields . ((title . "ドロワーで始まる本文") (body . ":LOGBOOK:\n- メモ\n:END:\n本文")))))
    (org-tasksync-test--as "mac"
      (org-tasksync-test--sync)              ; the second sync records nothing
      (let ((file (org-tasksync-test--file "inbox.org")))
        (let ((mtime (file-attribute-modification-time (file-attributes file))))
          (sleep-for 0.01)
          (org-tasksync-sync-local)
          ;; Nothing is rewritten either.
          (should (equal mtime (file-attribute-modification-time (file-attributes file))))))
      (should (equal "DONE したことリスト" (org-tasksync-test--get "k1" "title")))
      (should (equal "会議 :work:" (org-tasksync-test--get "k2" "title"))))))

(ert-deftest org-tasksync-test-heading-with-default-values-is-written ()
  "A heading created elsewhere with an empty title gets its own heading line."
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--iphone
     '((op . "create") (id . "e1") (parent . :null) (file . "inbox.org")
       (fields . ((title . "")))))
    (org-tasksync-test--as "mac"
      (org-tasksync-test--sync)
      (should-not (string-match-p "^\\* x$" (org-tasksync-test--read-org "inbox.org")))
      (should (equal "" (org-tasksync-test--get "e1" "title"))))))

(ert-deftest org-tasksync-test-unknown-keyword-is-not-a-title-edit ()
  (org-tasksync-test--with-sandbox
    (let (id)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO 待ち\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "inbox.org" "待ち")))
      (org-tasksync-test--iphone `((op . "set") (id . ,id) (field . "todo") (value . "WAIT")))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--sync)
        (should (equal "WAIT" (org-tasksync-test--get id "todo")))
        (should (equal "待ち" (org-tasksync-test--get id "title")))))))

(ert-deftest org-tasksync-test-child-created-under-archived-parent ()
  "Children made under an archived heading appear when it is unarchived."
  (org-tasksync-test--with-sandbox
    (let (pid)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO 親\n")
        (org-tasksync-test--sync)
        (setq pid (org-tasksync-test--id-of "inbox.org" "親")))
      (org-tasksync-test--iphone
       `((op . "set") (id . ,pid) (field . "archived") (value . t))
       `((op . "create") (id . "c1") (parent . ,pid) (file . "inbox.org")
         (fields . ((title . "子") (todo . "TODO")))))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--sync)
        ;; Never written, so not recorded: it cannot look deleted later.
        (should-not (gethash "c1" (org-tasksync--cache))))
      (org-tasksync-test--iphone `((op . "set") (id . ,pid) (field . "archived") (value . :false)))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--sync)
        (should-not (org-tasksync-test--get "c1" "archived"))
        (should (string-match-p "^\\* TODO 親\n\\(?:.*\n\\)*\\*\\* TODO 子"
                                (org-tasksync-test--read-org "inbox.org")))))))

(ert-deftest org-tasksync-test-edited-title-keeps-unknown-keyword-out ()
  "Editing a title whose keyword this Emacs does not know sends the title alone."
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--iphone
     '((op . "create") (id . "w1") (parent . :null) (file . "inbox.org")
       (fields . ((title . "家賃を払う") (todo . "WAIT")))))
    (org-tasksync-test--as "mac"
      (org-tasksync-test--sync)
      (org-tasksync-test--edit "inbox.org" (re-search-forward "家賃を払う") (insert " 明日"))
      (org-tasksync-test--sync)
      (should (equal "家賃を払う 明日" (org-tasksync-test--get "w1" "title")))
      (should (equal "WAIT" (org-tasksync-test--get "w1" "todo"))))))

(ert-deftest org-tasksync-test-keyword-known-in-another-file-only ()
  "A keyword that only another file defines with #+TODO stays out of the title."
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--iphone
     '((op . "create") (id . "w1") (parent . :null) (file . "work.org")
       (fields . ((title . "電話") (todo . "WAIT")))))
    (org-tasksync-test--as "mac"
      (org-tasksync-test--write-org "personal.org" "#+TODO: TODO WAIT | DONE\n* WAIT 私用\n")
      (with-current-buffer (find-file-noselect (org-tasksync-test--file "personal.org"))
        (org-set-regexps-and-options))
      ;; The second sync adds the keywords of work.org, created by the first
      (org-tasksync-sync-local)
      (org-tasksync-sync-local)
      (org-tasksync-test--edit "work.org" (re-search-forward "電話") (insert "する"))
      (org-tasksync-test--sync)
      (should (equal "電話する" (org-tasksync-test--get "w1" "title"))))))

(ert-deftest org-tasksync-test-known-keyword-replacing-an-unknown-one ()
  "A known keyword from another device replaces an unknown one shown in the title."
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--iphone
     '((op . "create") (id . "w1") (parent . :null) (file . "inbox.org")
       (fields . ((title . "出荷") (todo . "WAIT")))))
    (org-tasksync-test--as "mac" (org-tasksync-test--sync))
    (org-tasksync-test--iphone '((op . "set") (id . "w1") (field . "todo") (value . "DONE")))
    (org-tasksync-test--as "mac"
      (org-tasksync-test--sync)
      (should (equal "出荷" (org-tasksync-test--get "w1" "title")))
      (should (equal "DONE" (org-tasksync-test--get "w1" "todo")))
      (should (string-match-p "^\\* DONE 出荷$" (org-tasksync-test--read-org "inbox.org"))))))

(ert-deftest org-tasksync-test-unknown-keyword-with-priority ()
  "The priority after a keyword org does not know stays out of the title."
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--iphone
     '((op . "create") (id . "w1") (parent . :null) (file . "inbox.org")
       (fields . ((title . "電話") (todo . "WAIT") (priority . "A")))))
    (org-tasksync-test--as "mac"
      (org-tasksync-test--sync)
      (org-tasksync-test--sync)
      (should (equal "電話" (org-tasksync-test--get "w1" "title")))
      (should (string-match-p "^\\* WAIT \\[#A\\] 電話$" (org-tasksync-test--read-org "inbox.org")))
      (org-tasksync-test--edit "inbox.org" (re-search-forward "電話") (insert "する"))
      (should (= 1 (org-tasksync-test--sync)))
      (should (equal "電話する" (org-tasksync-test--get "w1" "title")))
      (should (equal "A" (org-tasksync-test--get "w1" "priority"))))))

(ert-deftest org-tasksync-test-unknown-keyword-in-an-archive-file ()
  "A heading archived to a file that lacks its keyword sends no edit."
  (org-tasksync-test--with-sandbox
    (let (id)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "#+TODO: TODO WAIT | DONE\n* WAIT [#A] 家賃\n* TODO 残す\n")
        (with-current-buffer (find-file-noselect (org-tasksync-test--file "inbox.org"))
          (org-set-regexps-and-options))
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "inbox.org" "家賃"))
        (org-tasksync-test--edit "inbox.org" (re-search-forward "家賃") (org-archive-subtree))
        (with-current-buffer (find-file-noselect (org-tasksync-test--file "inbox.org_archive"))
          (save-buffer))
        (should (= 1 (org-tasksync-test--sync)))
        (should (equal "家賃" (org-tasksync-test--get id "title")))
        (should (equal "WAIT" (org-tasksync-test--get id "todo")))
        (should (equal "A" (org-tasksync-test--get id "priority")))))))

(ert-deftest org-tasksync-test-title-starting-with-a-cookie-after-unknown-keyword ()
  "A title starting with a priority cookie keeps it when the heading has no priority."
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--iphone
     '((op . "create") (id . "w1") (parent . :null) (file . "inbox.org")
       (fields . ((title . "[#B] 本") (todo . "WAIT")))))
    (org-tasksync-test--as "mac"
      (org-tasksync-test--sync)
      (org-tasksync-test--sync)
      (should (equal "[#B] 本" (org-tasksync-test--get "w1" "title")))
      (should-not (org-tasksync-test--get "w1" "priority")))))

;;;; Duplicate IDs

(ert-deftest org-tasksync-test-crash-while-writing-a-move ()
  "A copy left behind by a sync that stopped between saving two files goes."
  (org-tasksync-test--with-sandbox
    (let (id)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "old.org" "* TODO 移すもの\n本文\n** TODO 子\n")
        (org-tasksync-test--write-org "new.org" "* 行き先\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "old.org" "移すもの")))
      (org-tasksync-test--iphone `((op . "move") (id . ,id) (parent . :null) (file . "new.org")))
      (org-tasksync-test--as "mac"
        ;; Emacs stopped after saving new.org with the moved subtree in it.
        (let ((subtree (with-current-buffer (find-file-noselect (org-tasksync-test--file "old.org"))
                         (buffer-substring-no-properties
                          (progn (goto-char (point-min)) (re-search-forward "^\\* TODO 移すもの")
                                 (line-beginning-position))
                          (point-max)))))
          (with-current-buffer (find-file-noselect (org-tasksync-test--file "new.org"))
            (goto-char (point-max))
            (insert subtree)
            (save-buffer)))
        (org-tasksync-test--sync)
        (should-not (string-match-p "移すもの" (org-tasksync-test--read-org "old.org")))
        (should (= 1 (with-temp-buffer
                       (insert (org-tasksync-test--read-org "new.org"))
                       (count-matches "移すもの" (point-min) (point-max)))))
        (should (equal id (org-tasksync-test--id-of "new.org" "移すもの")))
        (should (= 3 (cl-count "create" (org-tasksync--read-all-ops)
                               :key #'org-tasksync-op-op :test #'equal)))))))

(ert-deftest org-tasksync-test-duplicate-id-gets-a-new-id ()
  (org-tasksync-test--with-sandbox
    (let (id)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* 別の親\n* TODO 元\n** 子\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "inbox.org" "元"))
        ;; Copy the subtree under another parent, above the original.
        (org-tasksync-test--edit "inbox.org"
          (re-search-forward "元") (org-copy-subtree)
          (goto-char (point-min)) (org-end-of-subtree t t) (org-paste-subtree 2)
          (goto-char (point-min)) (re-search-forward "元") (replace-match "コピー"))
        (org-tasksync-test--sync)
        (let ((state (org-tasksync-test--state)))
          (should (equal "元" (org-tasksync-node-get (org-tasksync--node state id) "title")))
          (should (cl-some (lambda (n) (equal "コピー" (org-tasksync-node-get n "title")))
                           (hash-table-values (org-tasksync-state-nodes state))))
          ;; The original keeps its child; the copy's child is a new heading.
          (should (= 2 (cl-count-if (lambda (n) (equal "子" (org-tasksync-node-get n "title")))
                                    (hash-table-values (org-tasksync-state-nodes state)))))
          (should (equal id (org-tasksync-node-parent
                             (cl-find-if (lambda (n) (and (equal "子" (org-tasksync-node-get n "title"))
                                                          (equal id (org-tasksync-node-parent n))))
                                         (hash-table-values (org-tasksync-state-nodes state)))))))))))

(ert-deftest org-tasksync-test-duplicate-repair-keeps-undo-elsewhere ()
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--as "mac"
      (org-tasksync-test--write-org "home.org" "* TODO 家\n")
      (org-tasksync-test--write-org "work.org" "* TODO 仕事\n")
      (org-tasksync-test--sync)
      (let ((home (find-file-noselect (org-tasksync-test--file "home.org"))))
        (with-current-buffer home
          (buffer-enable-undo)
          (goto-char (point-max)) (insert "メモ\n") (undo-boundary) (save-buffer))
        (org-tasksync-test--edit "work.org"
          (let ((text (buffer-string))) (goto-char (point-max)) (insert text)))
        (org-tasksync-sync-local)
        (with-current-buffer home (should buffer-undo-list))))))

;;;; Archiving and deleting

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
        (let ((state (org-tasksync-reduce (org-tasksync--read-all-ops))))
          (should (org-tasksync-node-get (org-tasksync--node state id) "archived")))))))

(ert-deftest org-tasksync-test-archive-heading-in-the-same-file ()
  "Headings archived under \"* Archive\" of the same file stay archived."
  (org-tasksync-test--with-sandbox
    (let ((org-archive-location "::* Archive")
          (org-tasksync-archive-method 'move)
          id)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO 片付ける\n* TODO 残す\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "inbox.org" "片付ける")))
      (org-tasksync-test--iphone `((op . "set") (id . ,id) (field . "archived") (value . t)))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--sync)
        (should (string-match-p "^\\* Archive\n\n?\\*\\* TODO 片付ける"
                                (org-tasksync-test--read-org "inbox.org")))
        (should (org-tasksync-test--get id "archived"))
        (org-tasksync-test--iphone `((op . "set") (id . ,id) (field . "archived") (value . :false)))
        (org-tasksync-test--sync)
        (should (string-match-p "^\\* TODO 片付ける" (org-tasksync-test--read-org "inbox.org")))))))


(ert-deftest org-tasksync-test-archive-heading-named-by-a-property ()
  "Headings archived under a heading of the same file that an ARCHIVE property names stay archived."
  (org-tasksync-test--with-sandbox
    (let ((org-tasksync-archive-method 'move)
          id)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO 片付ける\n:PROPERTIES:\n:ARCHIVE:  ::* Cold Storage\n:END:\n* TODO 残す\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "inbox.org" "片付ける")))
      (org-tasksync-test--iphone `((op . "set") (id . ,id) (field . "archived") (value . t)))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--sync)
        (should (string-match-p "^\\* Cold Storage\n\\(?:.*\n\\)*\\*\\* TODO 片付ける"
                                (org-tasksync-test--read-org "inbox.org")))
        (should (org-tasksync-test--get id "archived"))))))


(ert-deftest org-tasksync-test-nested-archive-headings-stay-nested ()
  "A new top-level heading goes before the outer of two nested archive headings."
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--as "mac"
      (org-tasksync-test--write-org "inbox.org" "* TODO 一つ目\n:PROPERTIES:\n:ARCHIVE:  ::** Inner\n:END:\n* TODO 二つ目\n:PROPERTIES:\n:ARCHIVE:  ::* Outer\n:END:\n* Outer\n** Inner\n")
      (org-tasksync-test--sync))
    (org-tasksync-test--iphone
     '((op . "create") (id . "n1") (parent . :null) (file . "inbox.org")
       (fields . ((title . "新しいもの") (todo . "TODO")))))
    (org-tasksync-test--as "mac"
      (org-tasksync-test--sync)
      (should (string-match-p "^\\* TODO 新しいもの\n\\(?:.*\n\\)*\\* Outer\n\\*\\* Inner"
                              (org-tasksync-test--read-org "inbox.org"))))))

(ert-deftest org-tasksync-test-ids-added-before-an-archive-heading ()
  "Headings shifted by the IDs added before them are not taken for archived ones."
  (org-tasksync-test--with-sandbox
    (let ((org-archive-location "::* Archive"))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org
         "inbox.org" (concat "* TODO 一\n* TODO 二\n* Archive\n** 古いもの\n"
                             (make-string 200 ?x) "\n* TODO 三\n"))
        (org-tasksync-test--sync)
        (dolist (title '("一" "二" "三"))
          (should (org-tasksync-test--id-of "inbox.org" title))
          (should (equal title (org-tasksync-test--get (org-tasksync-test--id-of "inbox.org" title)
                                                       "title"))))))))

(ert-deftest org-tasksync-test-archive-line-in-a-block-is-not-a-property ()
  "An ARCHIVE line inside an example block does not make a heading an archive heading."
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--as "mac"
      (org-tasksync-test--write-org
       "inbox.org" "* TODO 例\n#+begin_example\n:ARCHIVE: ::* Projects\n#+end_example\n* Projects\n** TODO 生きている\n")
      (org-tasksync-test--sync)
      (let ((id (org-tasksync-test--id-of "inbox.org" "生きている")))
        (should id)
        (should (equal "生きている" (org-tasksync-test--get id "title")))))))

(ert-deftest org-tasksync-test-edits-before-archiving-are-sent ()
  "Edits made just before `org-archive-subtree' reach the other devices."
  (org-tasksync-test--with-sandbox
    (let (id)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO 片付ける\n古い本文\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "inbox.org" "片付ける"))
        (org-tasksync-test--edit "inbox.org"
          (re-search-forward "古い本文") (replace-match "最後の本文")
          (goto-char (point-min)) (org-todo "DONE")
          (org-archive-subtree))
        (org-tasksync-test--sync)
        (should (equal "最後の本文" (org-tasksync-test--get id "body")))
        (should (equal "DONE" (org-tasksync-test--get id "todo")))
        (should (org-tasksync-test--get id "archived"))))))

(ert-deftest org-tasksync-test-archive-file-among-synced-files ()
  (org-tasksync-test--with-sandbox
    (let ((org-tasksync-archive-method 'move)
          (org-archive-location "archive.org::")
          id)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO しまうもの\n* TODO 残す\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "inbox.org" "しまうもの")))
      (org-tasksync-test--iphone `((op . "set") (id . ,id) (field . "archived") (value . t)))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--sync)
        (should (string-match-p "しまうもの" (org-tasksync-test--read-org "archive.org")))
        (should (org-tasksync-test--get id "archived"))))))

(ert-deftest org-tasksync-test-unarchive-parent-moved-to-archive ()
  (org-tasksync-test--with-sandbox
    (let ((org-tasksync-archive-method 'move) pid cid)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* 親\n** TODO 子\n* 別\n")
        (org-tasksync-test--sync)
        (setq pid (org-tasksync-test--id-of "inbox.org" "親")
              cid (org-tasksync-test--id-of "inbox.org" "子")))
      (org-tasksync-test--iphone `((op . "set") (id . ,pid) (field . "archived") (value . t)))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--sync)
        ;; Never written, so not recorded: it cannot look deleted later.
        (should-not (gethash "c1" (org-tasksync--cache))))
      (org-tasksync-test--iphone `((op . "set") (id . ,pid) (field . "archived") (value . :false)))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--sync)
        (should (string-match-p "^\\* 親\n\\(?:.*\n\\)*\\*\\* TODO 子" (org-tasksync-test--read-org "inbox.org")))
        ;; The child was never archived.
        (should-not (cl-some (lambda (op) (and (equal (org-tasksync-op-id op) cid)
                                               (equal (org-tasksync-op-field op) "archived")))
                             (org-tasksync--read-all-ops)))))))

(ert-deftest org-tasksync-test-file-renamed-under-open-buffer ()
  "Renaming a file whose buffer is open moves its headings, keeping their IDs."
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--as "mac"
      (org-tasksync-test--write-org "work.org" "* TODO 仕事\n")
      (org-tasksync-test--sync)
      (let ((id (org-tasksync-test--id-of "work.org" "仕事")))
        (find-file-noselect (org-tasksync-test--file "work.org"))
        (rename-file (org-tasksync-test--file "work.org") (org-tasksync-test--file "projects.org"))
        (org-tasksync-test--sync)
        (should (equal "projects.org" (org-tasksync-effective-file (org-tasksync-test--state) id)))
        (should-not (org-tasksync-test--get id "archived"))
        (should (= 1 (cl-count "create" (org-tasksync--read-all-ops)
                               :key #'org-tasksync-op-op :test #'equal)))))))

(ert-deftest org-tasksync-test-listed-file-renamed-outside-emacs ()
  "Headings of a listed file renamed outside Emacs come back once it is read."
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--as "mac"
      (org-tasksync-test--write-org "work.org" "* TODO 仕事\n")
      (org-tasksync-test--write-org "home.org" "* TODO 家事\n")
      (let ((org-agenda-files (list (org-tasksync-test--file "work.org")
                                    (org-tasksync-test--file "home.org"))))
        (org-tasksync-test--sync)
        (let ((id (org-tasksync-test--id-of "work.org" "仕事")))
          (kill-buffer (find-file-noselect (org-tasksync-test--file "work.org")))
          (rename-file (org-tasksync-test--file "work.org") (org-tasksync-test--file "projects.org"))
          (org-tasksync-sync-local)
          (should (org-tasksync-test--get id "archived"))
          (setq org-agenda-files (list (org-tasksync-test--file "projects.org")
                                       (org-tasksync-test--file "home.org")))
          (org-tasksync-test--sync)
          (should-not (org-tasksync-test--get id "archived"))
          (should (equal "projects.org" (org-tasksync-effective-file (org-tasksync-test--state) id))))))))

(ert-deftest org-tasksync-test-file-that-is-its-own-archive-is-synced ()
  (org-tasksync-test--with-sandbox
    (let ((org-archive-location "::* Archive"))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO 仕事\n")
        (org-tasksync-test--sync)
        (should (org-tasksync-test--id-of "inbox.org" "仕事"))
        (should (= 1 (cl-count "create" (org-tasksync--read-all-ops)
                               :key #'org-tasksync-op-op :test #'equal)))))))

(ert-deftest org-tasksync-test-deleted-file-is-archived ()
  (org-tasksync-test--with-sandbox
    (let (id)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "old.org" "* TODO 古いファイルのタスク\n")
        (org-tasksync-test--write-org "keep.org" "* TODO 残す\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "old.org" "古いファイル"))
        (kill-buffer (find-buffer-visiting (org-tasksync-test--file "old.org")))
        (delete-file (org-tasksync-test--file "old.org"))
        (org-tasksync-test--sync)
        (should-not (file-exists-p (org-tasksync-test--file "old.org")))
        (should (org-tasksync-test--get id "archived"))))))

(ert-deftest org-tasksync-test-many-missing-files-are-not-archived ()
  "Most files missing at once looks like a wrong setting: write them again."
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--as "mac"
      (dolist (f '("a.org" "b.org" "c.org"))
        (org-tasksync-test--write-org f (format "* TODO %s のタスク\n" f)))
      (org-tasksync-test--sync)
      (dolist (f '("a.org" "b.org"))
        (kill-buffer (find-buffer-visiting (org-tasksync-test--file f)))
        (delete-file (org-tasksync-test--file f)))
      (org-tasksync-test--sync)
      (should (file-exists-p (org-tasksync-test--file "a.org")))
      (should-not (cl-some (lambda (n) (org-tasksync-node-get n "archived"))
                           (hash-table-values (org-tasksync-state-nodes (org-tasksync-test--state))))))))

(ert-deftest org-tasksync-test-only-file-missing-is-not-archived ()
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--as "mac"
      (org-tasksync-test--write-org "inbox.org" "* TODO 一つだけのファイル\n")
      (org-tasksync-test--sync)
      (kill-buffer (find-buffer-visiting (org-tasksync-test--file "inbox.org")))
      (delete-file (org-tasksync-test--file "inbox.org"))
      (org-tasksync-test--sync)
      (should (string-match-p "一つだけのファイル" (org-tasksync-test--read-org "inbox.org")))
      (should-not (cl-some (lambda (n) (org-tasksync-node-get n "archived"))
                           (hash-table-values (org-tasksync-state-nodes (org-tasksync-test--state))))))))

(ert-deftest org-tasksync-test-property-edited-before-archiving-is-sent ()
  (org-tasksync-test--with-sandbox
    (let (id)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO 片付ける\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "inbox.org" "片付ける"))
        (org-tasksync-test--edit "inbox.org"
          (re-search-forward "片付ける") (org-entry-put nil "EFFORT" "1:00")
          (org-archive-subtree))
        (org-tasksync-test--sync)
        (let ((props (org-tasksync-test--get id "properties")))
          (should (equal "1:00" (cdr (assoc "EFFORT" props))))
          (should-not (cl-find-if (lambda (p) (string-prefix-p "ARCHIVE_" (car p))) props)))))))

(ert-deftest org-tasksync-test-entry-archive-property-is-an-archive-file ()
  "A file named by an ARCHIVE property is an archive file, wherever point is."
  (org-tasksync-test--with-sandbox
    (let (id)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO 片付ける\n:PROPERTIES:\n:ARCHIVE:  old.org::\n:END:\n* TODO 残す\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "inbox.org" "片付ける"))
        (org-tasksync-test--edit "inbox.org" (re-search-forward "片付ける") (org-archive-subtree)
                                 (goto-char (point-max)))
        (org-tasksync-test--sync)
        (should (org-tasksync-test--get id "archived"))
        (should (equal "inbox.org" (org-tasksync-effective-file (org-tasksync-test--state) id)))))))

(ert-deftest org-tasksync-test-edit-before-archiving-to-own-archive-property ()
  "An edit made before archiving to the heading's own ARCHIVE location is sent."
  (org-tasksync-test--with-sandbox
    (let (id)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO 片付ける\n:PROPERTIES:\n:ARCHIVE:  old.org::\n:END:\n古い本文\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "inbox.org" "片付ける"))
        (org-tasksync-test--edit "inbox.org"
          (re-search-forward "古い本文") (replace-match "最後の本文")
          (re-search-backward "片付ける") (org-archive-subtree))
        (org-tasksync-test--sync)
        (should (org-tasksync-test--get id "archived"))
        (should (equal "最後の本文" (org-tasksync-test--get id "body")))))))

(ert-deftest org-tasksync-test-restored-archived-subtree-keeps-file-synced ()
  "A subtree restored by hand from an archive does not make its new file an archive."
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--as "mac"
      (org-tasksync-test--write-org "work.org" "* TODO 仕事\n")
      (org-tasksync-test--sync)
      (org-tasksync-test--edit "work.org" (goto-char (point-max))
        (insert "* TODO 戻したもの\n:PROPERTIES:\n:ARCHIVE_TIME: 2026-12-01 Tue 10:00\n:ARCHIVE_FILE: "
                (org-tasksync-test--file "personal.org") "\n:END:\n"))
      (org-tasksync-test--edit "work.org" (re-search-forward "仕事") (insert "する"))
      (org-tasksync-test--sync)
      (should (equal "仕事する" (org-tasksync-test--get (org-tasksync-test--id-of "work.org" "仕事する") "title"))))))

(ert-deftest org-tasksync-test-parent-archived-on-both-devices ()
  "A parent archived by another device and by `org-archive-subtree' keeps its children unarchived."
  (org-tasksync-test--with-sandbox
    (let (pid cid)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* 親\n** TODO 子\n* 別\n")
        (org-tasksync-test--sync)
        (setq pid (org-tasksync-test--id-of "inbox.org" "親")
              cid (org-tasksync-test--id-of "inbox.org" "子")))
      (org-tasksync-test--iphone `((op . "set") (id . ,pid) (field . "archived") (value . t)))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--edit "inbox.org" (re-search-forward "親") (org-archive-subtree))
        (with-current-buffer (find-file-noselect (org-tasksync-test--file "inbox.org_archive"))
          (save-buffer))
        (org-tasksync-test--sync)
        (should-not (cl-some (lambda (op) (and (equal (org-tasksync-op-id op) cid)
                                               (equal (org-tasksync-op-field op) "archived")))
                             (org-tasksync--read-all-ops))))
      (org-tasksync-test--iphone `((op . "set") (id . ,pid) (field . "archived") (value . :false)))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--sync)
        (should (string-match-p "^\\* 親\n\\(?:.*\n\\)*\\*\\* TODO 子" (org-tasksync-test--read-org "inbox.org")))))))

(ert-deftest org-tasksync-test-child-deleted-while-parent-archived-elsewhere ()
  "A child deleted under a parent that stays in the file is archived, though another device archived the parent."
  (org-tasksync-test--with-sandbox
    (let (pid cid)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* 親\n** TODO 子\n* 別\n")
        (org-tasksync-test--sync)
        (setq pid (org-tasksync-test--id-of "inbox.org" "親")
              cid (org-tasksync-test--id-of "inbox.org" "子")))
      (org-tasksync-test--iphone `((op . "set") (id . ,pid) (field . "archived") (value . t)))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--edit "inbox.org" (re-search-forward "^\\*\\* TODO 子") (org-cut-subtree))
        (org-tasksync-test--sync)
        (should (org-tasksync-test--get cid "archived")))
      (org-tasksync-test--iphone `((op . "set") (id . ,pid) (field . "archived") (value . :false)))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--sync)
        (should-not (string-match-p "子" (org-tasksync-test--read-org "inbox.org")))))))

(ert-deftest org-tasksync-test-delete-while-moved-elsewhere ()
  "A heading deleted here while another device moves it is archived."
  (org-tasksync-test--with-sandbox
    (let (p)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* P\n** C\n")
        (org-tasksync-test--sync)
        (setq p (org-tasksync-test--id-of "inbox.org" "P"))
        (org-tasksync-test--edit "inbox.org" (re-search-forward "^\\* P") (org-cut-subtree)))
      (org-tasksync-test--iphone `((op . "move") (id . ,p) (parent . :null) (file . "a.org")))
      (org-tasksync-test--as "mac"
        (should (= 1 (org-tasksync-sync-local)))
        (should (org-tasksync-test--get p "archived"))))))


(ert-deftest org-tasksync-test-child-moved-out-of-a-deleted-subtree ()
  "A child that another device moves out of a subtree deleted here is archived too."
  (org-tasksync-test--with-sandbox
    (let (c)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* P\n** C\n* 別\n")
        (org-tasksync-test--sync)
        (setq c (org-tasksync-test--id-of "inbox.org" "C"))
        (org-tasksync-test--edit "inbox.org" (re-search-forward "^\\* P") (org-cut-subtree)))
      (org-tasksync-test--iphone `((op . "move") (id . ,c) (parent . :null) (file . "inbox.org")))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--sync)
        (should (org-tasksync-test--get c "archived"))
        (should-not (string-match-p "^\\* C" (org-tasksync-test--read-org "inbox.org")))))))


(ert-deftest org-tasksync-test-headings-rearranged-while-deleted ()
  "Headings deleted here while another device rearranges them stay archived."
  (org-tasksync-test--with-sandbox
    (let (q p c)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* Q\n** P\n* C\n* 別\n")
        (org-tasksync-test--sync)
        (setq q (org-tasksync-test--id-of "inbox.org" "Q")
              p (org-tasksync-test--id-of "inbox.org" "P")
              c (org-tasksync-test--id-of "inbox.org" "C"))
        (org-tasksync-test--edit "inbox.org"
          (re-search-forward "^\\* Q") (org-cut-subtree)
          (re-search-forward "^\\* C") (org-cut-subtree)))
      (org-tasksync-test--iphone `((op . "move") (id . ,p) (parent . :null) (file . "inbox.org"))
                                 `((op . "move") (id . ,c) (parent . ,p) (file . :null))
                                 `((op . "set") (id . ,q) (field . "archived") (value . t)))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--sync)
        (let ((state (org-tasksync-test--state)))
          (should (org-tasksync-effectively-archived-p state p))
          (should (org-tasksync-effectively-archived-p state c)))
        (should-not (string-match-p "^\\*+ [PC]$" (org-tasksync-test--read-org "inbox.org")))))))

(ert-deftest org-tasksync-test-edits-before-archiving-on-both-devices ()
  "Edits made just before `org-archive-subtree' are sent though another device archived the heading too."
  (org-tasksync-test--with-sandbox
    (let (id)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO 片付ける\n古い本文\n* TODO 残す\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "inbox.org" "片付ける"))
        (org-tasksync-test--edit "inbox.org"
          (re-search-forward "古い本文") (replace-match "最後の本文")
          (re-search-backward "片付ける") (replace-match "片付けた")
          (org-archive-subtree))
        (with-current-buffer (find-file-noselect (org-tasksync-test--file "inbox.org_archive"))
          (save-buffer)))
      (org-tasksync-test--iphone `((op . "set") (id . ,id) (field . "archived") (value . t)))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--sync)
        (should (equal "片付けた" (org-tasksync-test--get id "title")))
        (should (equal "最後の本文" (org-tasksync-test--get id "body"))))
      (org-tasksync-test--iphone `((op . "set") (id . ,id) (field . "archived") (value . :false)))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--sync)
        (should (string-match-p "^\\* TODO 片付けた\n\\(?:.*\n\\)*最後の本文\n"
                                (org-tasksync-test--read-org "inbox.org")))))))

(ert-deftest org-tasksync-test-refile-into-a-file-out-of-sync ()
  "A heading refiled into an existing file that is not synced looks archived until that file is listed."
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--as "mac"
      (let ((org-tasksync-files (list (org-tasksync-test--file "inbox.org"))) id text)
        (org-tasksync-test--write-org "inbox.org" "* TODO 一\n* TODO 二\n")
        (org-tasksync-test--write-org "private.org" "* 私用\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "inbox.org" "二"))
        (org-tasksync-test--edit "inbox.org" (re-search-forward "^\\* TODO 二") (org-cut-subtree) (setq text (current-kill 0)))
        (org-tasksync-test--edit "private.org" (goto-char (point-max)) (insert text))
        (org-tasksync-test--sync)
        (should (org-tasksync-test--get id "archived"))
        (setq org-tasksync-files (list (org-tasksync-test--file "inbox.org") (org-tasksync-test--file "private.org")))
        (org-tasksync-test--sync)
        (should-not (org-tasksync-test--get id "archived"))
        (should (equal "private.org" (org-tasksync-effective-file (org-tasksync-test--state) id)))))))

;;;; TODO keywords

(ert-deftest org-tasksync-test-keywords-config ()
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--as "mac"
      (org-tasksync-test--write-org "inbox.org" "* TODO x\n")
      (org-tasksync-test--sync)
      (let* ((state (org-tasksync-reduce (org-tasksync--read-all-ops)))
             (kw (org-tasksync-node-get (org-tasksync--node state (org-tasksync--config-id))
                                        "keywords")))
        (should (equal (plist-get kw :active) '("TODO" "NEXT")))
        (should (equal (plist-get kw :done) '("DONE" "CANCELLED")))))))

(ert-deftest org-tasksync-test-keywords-do-not-ping-pong ()
  "Devices with different TODO keywords each write their own config once."
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--as "mac"
      (org-tasksync-test--write-org "inbox.org" "* TODO x\n")
      (org-tasksync-sync-local))
    (dotimes (_ 3)
      (let ((org-todo-keywords '((sequence "TODO" "|" "DONE"))))
        (org-tasksync-test--as "linux" (org-tasksync-sync-local)))
      (org-tasksync-test--as "mac" (org-tasksync-sync-local)))
    (should (= 2 (cl-count-if (lambda (op) (string-prefix-p "#config/" (org-tasksync-op-id op)))
                              (org-tasksync--read-all-ops))))))

(ert-deftest org-tasksync-test-keywords-rewritten-after-a-fast-clock ()
  "Keywords are written again when a fast clock would make them expire elsewhere."
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--as "mac"
     (let (future)
      (org-tasksync-test--write-org "inbox.org" "* TODO 一\n")
      (org-tasksync-test--sync)
      (let ((ts (org-tasksync--ms-to-ts (+ (org-tasksync--now-ms) (* 90 24 3600 1000)))))
        (setq future ts)
        (write-region (concat (json-serialize
                               `((v . 2) (op . "set") (id . "x") (field . "title") (value . "未来")
                                 (ts . ,ts) (dev . ,org-tasksync-test--iphone-writer) (seq . 1)))
                              "\n")
                      nil (org-tasksync--log-file org-tasksync-test--iphone-writer ts) nil 'silent))
      (org-tasksync-sync-local)
      (let* ((node (org-tasksync--node (org-tasksync-test--state) (org-tasksync--config-id)))
             (op (gethash "keywords" (org-tasksync-node-set-by node))))
        (should (string< future (org-tasksync-op-ts op))))))))

;;;; Logs

(ert-deftest org-tasksync-test-encrypted-logs ()
  (org-tasksync-test--with-sandbox
    (let ((org-tasksync-encryption-key (base64-encode-string (make-string 32 ?k) t)))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO 秘密\n")
        (org-tasksync-test--sync)
        (let ((log (with-temp-buffer
                     (insert-file-contents (car (org-tasksync-test--own-log-files)))
                     (buffer-string))))
          (should (string-prefix-p "E1:" log))
          (should-not (string-match-p "秘密" log))))
      (org-tasksync-test--as "linux"
        (org-tasksync-test--sync)
        (should (string-match-p "^\\* TODO 秘密" (org-tasksync-test--read-org "inbox.org")))))))

(ert-deftest org-tasksync-test-unreadable-key-file-stops-sync ()
  "A configured key file that cannot be read never leads to plaintext lines."
  (org-tasksync-test--with-sandbox
    (let ((org-tasksync-encryption-key-file
           (expand-file-name "missing-key" org-tasksync-test--base)))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO 秘密\n")
        (should-error (org-tasksync-sync-local) :type 'user-error)
        (should-not (org-tasksync-test--own-log-files))))))

(ert-deftest org-tasksync-test-partial-line-after-crash ()
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--as "mac"
      (org-tasksync-test--write-org "inbox.org" "* TODO 一\n")
      (org-tasksync-test--sync)
      ;; Simulate a crash in the middle of writing a line.
      (write-region "{\"v\":2,\"op\":\"set\",\"id\":\"x" nil
                    (car (last (org-tasksync-test--own-log-files))) t 'silent)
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

(ert-deftest org-tasksync-test-incremental-log-reading ()
  "Appended lines are parsed without re-reading; a rewritten file is re-read."
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--as "mac"
      (org-tasksync-test--write-org "inbox.org" "* TODO 一\n")
      (org-tasksync-test--sync)
      (org-tasksync-test--iphone '((op . "create") (id . "x1") (parent . :null) (file . "inbox.org")
                                   (fields . ((title . "二")))))
      (should (= 3 (length (org-tasksync--read-all-ops))))
      (org-tasksync-test--iphone '((op . "set") (id . "x1") (field . "title") (value . "二'")))
      (should (= 4 (length (org-tasksync--read-all-ops))))
      ;; Rewrite the iPhone's file with different content of the same size.
      (let ((f (car (directory-files (org-tasksync--log-dir) t "\\`iphone"))))
        (with-temp-file f
          (insert-file-contents f)
          (goto-char (point-min))
          (while (search-forward "\"二'\"" nil t) (replace-match "\"三'\""))))
      (should (equal "三'" (org-tasksync-test--get "x1" "title")))
      (should (= 4 (length (org-tasksync--read-all-ops)))))))

(ert-deftest org-tasksync-test-remote-file-outside-org-dir-is-ignored ()
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--iphone
     '((op . "create") (id . "o1") (parent . :null) (file . "../outside.org")
       (fields . ((title . "外へ"))))
     '((op . "create") (id . "o2") (parent . :null) (file . "../dot-profile")
       (fields . ((title . "外へ"))))
     '((op . "create") (id . "o3") (parent . :null) (file . "inbox.org")
       (fields . ((title . "中へ")))))
    (org-tasksync-test--as "mac"
      (org-tasksync-test--sync)
      (should-not (file-exists-p (expand-file-name "../outside.org" org-directory)))
      (should-not (file-exists-p (expand-file-name "../dot-profile" org-directory)))
      (should (string-match-p "中へ" (org-tasksync-test--read-org "inbox.org")))
      (should (= 2 (plist-get org-tasksync--last-report :unsupported))))))

(ert-deftest org-tasksync-test-mistyped-line-does-not-stop-sync ()
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--iphone
     '((op . "set") (id . "x") (field . "tags") (value . 5))
     '((op . "create") (id . "x") (parent . :null) (file . "inbox.org") (fields . ["a"]))
     '((op . "set") (id . "x") (field . "keywords") (value . "TODO"))
     '((op . "set") (id . "x") (field . "archived") (value . "yes"))
     '((op . "create") (id . "y") (parent . :null) (file . "inbox.org") (fields . ((title . "読める")))))
    (org-tasksync-test--as "mac"
      (org-tasksync-test--sync)
      (should (string-match-p "読める" (org-tasksync-test--read-org "inbox.org")))
      (should (= 4 (plist-get org-tasksync--last-report :unsupported))))))

(ert-deftest org-tasksync-test-encrypted-logs-without-key-stop-sync ()
  "An Emacs without the key never sends its copy of encrypted headings in plaintext."
  (org-tasksync-test--with-sandbox
    (let ((org-tasksync-encryption-key (base64-encode-string (make-string 32 ?k) t)))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO 秘密\n")
        (org-tasksync-test--sync)))
    (org-tasksync-test--as "linux"
      (org-tasksync-test--write-org "inbox.org" "* TODO 秘密の写し\n")
      (should-error (org-tasksync-sync-local) :type 'user-error)
      (should-not (org-tasksync-test--own-log-files)))))

;;;; Git transport

(defun org-tasksync-test--git-wait ()
  "Run the git transport and wait for it.  Return non-nil on success."
  (let ((result 'pending))
    (org-tasksync--git (lambda (ok) (setq result ok)))
    (with-timeout (30 (error "git timed out"))
      (while (eq result 'pending) (accept-process-output nil 0.05)))
    result))


(ert-deftest org-tasksync-test-wrong-key-stops-sync ()
  "An Emacs whose key opens no encrypted line of the other writers writes nothing.
Lines of an old key next to lines it opens do not stop it."
  (org-tasksync-test--with-sandbox
    (let ((old (base64-encode-string (make-string 32 ?k) t))
          (new (base64-encode-string (make-string 32 ?n) t)))
      (let ((org-tasksync-encryption-key old))
        (org-tasksync-test--as "mac"
          (org-tasksync-test--write-org "inbox.org" "* TODO 秘密\n")
          (org-tasksync-test--sync)))
      (let ((org-tasksync-encryption-key new))
        (org-tasksync-test--as "linux"
          (org-tasksync-test--write-org "inbox.org" "* TODO 秘密の写し\n")
          (should-error (org-tasksync-sync-local) :type 'user-error)
          (should-not (org-tasksync-test--own-log-files)))
        (org-tasksync-test--as "mac"
          (org-tasksync-test--edit "inbox.org" (goto-char (point-max)) (insert "* TODO 新しい鍵で\n"))
          (org-tasksync-test--sync))
        (org-tasksync-test--as "linux"
          (org-tasksync-test--sync)
          (should (string-match-p "新しい鍵で" (org-tasksync-test--read-org "inbox.org"))))))))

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

(ert-deftest org-tasksync-test-git-failure-stays-in-status ()
  "The local sync that follows a failed git run does not clear its error."
  (org-tasksync-test--with-sandbox
    (let ((org-tasksync-transport 'git)
          (org-tasksync-git-program "false")
          (org-tasksync-save-buffers nil))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO 一\n")
        (org-tasksync-sync)
        (with-timeout (30 (error "git timed out"))
          (while (process-live-p org-tasksync--git-process) (accept-process-output nil 0.05)))
        (accept-process-output nil 0.1)
        (should org-tasksync--last-error)))))

(ert-deftest org-tasksync-test-edit-saved-during-a-push-is-pushed ()
  "A sync that finds git running gets its own git run afterwards."
  (org-tasksync-test--with-sandbox
    (let* ((pulls (expand-file-name "pulls" org-tasksync-test--base))
           (fake (expand-file-name "fake-git" org-tasksync-test--base))
           (org-tasksync-transport 'git)
           (org-tasksync-git-program fake)
           (org-tasksync-save-buffers nil))
      ;; Every git command succeeds; a pull takes a while and is counted.
      (with-temp-file fake
        (insert "#!/bin/sh\ncase \"$1\" in pull) echo x >> " pulls "; sleep 0.5;; esac\nexit 0\n"))
      (set-file-modes fake #o755)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO 一\n")
        (org-tasksync-sync)
        (org-tasksync-test--edit "inbox.org" (goto-char (point-max)) (insert "* TODO 二\n"))
        (org-tasksync-sync)
        (with-timeout (30 (error "git timed out"))
          (while (or (process-live-p org-tasksync--git-process)
                     (< (length (ignore-errors (with-temp-buffer (insert-file-contents pulls)
                                                                 (split-string (buffer-string) "\n" t))))
                        2))
            (accept-process-output nil 0.05)))
        (should-not org-tasksync--push-pending)))))

(ert-deftest org-tasksync-test-capture-draft-is-not-saved ()
  "Saving before a sync leaves the file of an unfinished capture alone."
  (org-tasksync-test--with-sandbox
    (require 'org-capture)
    (org-tasksync-test--as "mac"
      (org-tasksync-test--write-org "inbox.org" "* TODO 一\n")
      (org-tasksync-test--sync)
      (let* ((base (find-file-noselect (org-tasksync-test--file "inbox.org")))
             (capture (make-indirect-buffer base "CAPTURE-inbox.org" t)))
        (unwind-protect
            (progn
              (with-current-buffer capture
                (org-capture-mode 1)
                (goto-char (point-max))
                (insert "* TODO 書きかけ\n"))
              (org-tasksync--save-synced-buffers)
              (should (buffer-modified-p base)))
          (kill-buffer capture))))))

;;;; Emacs stopping in the middle of a sync

(ert-deftest org-tasksync-test-crash-while-writing-a-renamed-move ()
  "The leftover of an interrupted move goes even when the move came with a new title."
  (org-tasksync-test--with-sandbox
    (let (id)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "old.org" "* TODO 移すもの\n")
        (org-tasksync-test--write-org "new.org" "* 行き先\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "old.org" "移すもの")))
      (org-tasksync-test--iphone `((op . "move") (id . ,id) (parent . :null) (file . "new.org"))
                                 `((op . "set") (id . ,id) (field . "title") (value . "新しい名前")))
      (org-tasksync-test--as "mac"
        ;; Emacs stopped after saving new.org with the moved, renamed heading.
        (with-current-buffer (find-file-noselect (org-tasksync-test--file "new.org"))
          (goto-char (point-max))
          (insert (format "* TODO 新しい名前\n:PROPERTIES:\n:ID:       %s\n:END:\n" id))
          (save-buffer))
        (org-tasksync-test--sync)
        (should-not (string-match-p "移すもの" (org-tasksync-test--read-org "old.org")))
        (should (= 2 (cl-count "create" (org-tasksync--read-all-ops)
                               :key #'org-tasksync-op-op :test #'equal)))))))

(ert-deftest org-tasksync-test-crash-before-saving-a-moves-destination ()
  "A heading missing from both files after a stopped move is written again, not archived."
  (org-tasksync-test--with-sandbox
    (let (id)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "a.org" "* TODO 移すもの\n* TODO 残す\n")
        (org-tasksync-test--write-org "b.org" "* 行き先\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "a.org" "移すもの")))
      (org-tasksync-test--iphone `((op . "move") (id . ,id) (parent . :null) (file . "b.org")))
      (org-tasksync-test--as "mac"
        ;; Emacs stops after saving a.org without the heading, before b.org.
        (cl-letf* ((save-buffer-orig (symbol-function 'save-buffer))
                   ((symbol-function 'save-buffer)
                    (lambda (&rest args)
                      (if (string-suffix-p "b.org" (buffer-file-name))
                          (error "Crash")
                        (apply save-buffer-orig args)))))
          (should-error (org-tasksync-sync-local))))
      (org-tasksync-test--as "mac"
        (dolist (b (buffer-list))
          (when (buffer-file-name b) (with-current-buffer b (set-buffer-modified-p nil)) (kill-buffer b)))
        (org-tasksync-test--sync)
        (should-not (org-tasksync-test--get id "archived"))
        (should (string-match-p "移すもの" (org-tasksync-test--read-org "b.org")))))))

(ert-deftest org-tasksync-test-crash-before-saving-the-cache ()
  "A remote value written to disk before Emacs stopped is not taken for a local edit."
  (org-tasksync-test--with-sandbox
    (let (id)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO A\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "inbox.org" "A")))
      (org-tasksync-test--iphone `((op . "set") (id . ,id) (field . "title") (value . "B")))
      (org-tasksync-test--as "mac"
        ;; Emacs stops after saving inbox.org, before the final cache save.
        (cl-letf* ((save (symbol-function 'org-tasksync--save-cache))
                   (calls 0)
                   ((symbol-function 'org-tasksync--save-cache)
                    (lambda () (if (= (cl-incf calls) 2) (error "Crash") (funcall save)))))
          (should-error (org-tasksync-sync-local))))
      (org-tasksync-test--iphone `((op . "set") (id . ,id) (field . "title") (value . "C")))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--sync)
        (should (equal "C" (org-tasksync-test--get id "title")))))))

(ert-deftest org-tasksync-test-crash-between-saving-the-files-of-a-move ()
  "Stopping after the first cache save and the destination's save leaves no duplicate."
  (org-tasksync-test--with-sandbox
    (let (id)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "a.org" "* TODO 移すもの\n")
        (org-tasksync-test--write-org "b.org" "* 行き先\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "a.org" "移すもの")))
      (org-tasksync-test--iphone `((op . "move") (id . ,id) (parent . :null) (file . "b.org")))
      (org-tasksync-test--as "mac"
        (cl-letf* ((save-buffer-orig (symbol-function 'save-buffer))
                   ((symbol-function 'save-buffer)
                    (lambda (&rest args)
                      (if (string-suffix-p "a.org" (buffer-file-name))
                          (error "Crash")
                        (apply save-buffer-orig args)))))
          (should-error (org-tasksync-sync-local))))
      (org-tasksync-test--as "mac"
        (dolist (b (buffer-list))
          (when (buffer-file-name b) (with-current-buffer b (set-buffer-modified-p nil)) (kill-buffer b)))
        (org-tasksync-test--sync)
        (should (= 2 (cl-count "create" (org-tasksync--read-all-ops)
                               :key #'org-tasksync-op-op :test #'equal)))
        (should-not (string-match-p "移すもの" (org-tasksync-test--read-org "a.org")))))))


(ert-deftest org-tasksync-test-copy-made-after-a-crash-is-kept ()
  "A copy made after a stopped move, at the place the move recorded, is not a leftover."
  (org-tasksync-test--with-sandbox
    (let (id)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "a.org" "* TODO 移すもの\n")
        (org-tasksync-test--write-org "b.org" "* 行き先\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "a.org" "移すもの")))
      (org-tasksync-test--iphone `((op . "move") (id . ,id) (parent . :null) (file . "b.org")))
      (org-tasksync-test--as "mac"
        ;; Emacs stops after the first cache save, before saving the org files.
        (cl-letf (((symbol-function 'save-buffer) (lambda (&rest _) (error "Crash"))))
          (should-error (org-tasksync-sync-local))))
      (org-tasksync-test--as "mac"
        (dolist (buf (buffer-list))
          (when (buffer-file-name buf) (with-current-buffer buf (set-buffer-modified-p nil)) (kill-buffer buf)))
        (org-tasksync-test--edit "b.org" (goto-char (point-max))
          (insert (format "* TODO 移すもの\n:PROPERTIES:\n:ID:       %s\n:END:\n" id))))
      (org-tasksync-test--iphone `((op . "move") (id . ,id) (parent . :null) (file . "a.org")))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--sync)
        (should (= 2 (cl-loop for f in '("a.org" "b.org")
                              sum (cl-count-if (lambda (line) (string-match-p "^\\* TODO 移すもの" line))
                                               (split-string (org-tasksync-test--read-org f) "\n")))))))))

(ert-deftest org-tasksync-test-crash-between-saving-the-files-of-opposite-moves ()
  "Stopping after saving one of two files that swap headings archives neither heading."
  (org-tasksync-test--with-sandbox
    (let (a b)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "a.org" "* TODO 甲\n")
        (org-tasksync-test--write-org "b.org" "* TODO 乙\n")
        (org-tasksync-test--sync)
        (setq a (org-tasksync-test--id-of "a.org" "甲")
              b (org-tasksync-test--id-of "b.org" "乙")))
      (org-tasksync-test--iphone `((op . "move") (id . ,a) (parent . :null) (file . "b.org"))
                                 `((op . "move") (id . ,b) (parent . :null) (file . "a.org")))
      (org-tasksync-test--as "mac"
        (let ((saved 0))
          (cl-letf* ((save-buffer-orig (symbol-function 'save-buffer))
                     ((symbol-function 'save-buffer)
                      (lambda (&rest args)
                        (if (> (cl-incf saved) 1)
                            (error "Crash")
                          (apply save-buffer-orig args)))))
            (should-error (org-tasksync-sync-local)))))
      (org-tasksync-test--as "mac"
        (dolist (buf (buffer-list))
          (when (buffer-file-name buf) (with-current-buffer buf (set-buffer-modified-p nil)) (kill-buffer buf)))
        (org-tasksync-test--sync)
        (should-not (org-tasksync-test--get a "archived"))
        (should-not (org-tasksync-test--get b "archived"))
        (should (string-match-p "\\`[^甲]*乙[^甲]*\\'" (org-tasksync-test--read-org "a.org")))
        (should (string-match-p "\\`[^乙]*甲[^乙]*\\'" (org-tasksync-test--read-org "b.org")))))))


(ert-deftest org-tasksync-test-place-before-a-crash-while-create-is-missing ()
  "A heading still at its place from before a stopped move is not moved there
again while the log of its create is missing."
  (org-tasksync-test--with-sandbox
    (let (id)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "a.org" "* TODO 移すもの\n")
        (org-tasksync-test--write-org "b.org" "* 行き先\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "a.org" "移すもの")))
      (org-tasksync-test--iphone `((op . "move") (id . ,id) (parent . :null) (file . "b.org")))
      (org-tasksync-test--as "mac"
        ;; Emacs stops after the first cache save, before saving the org files.
        (cl-letf (((symbol-function 'save-buffer) (lambda (&rest _) (error "Crash"))))
          (should-error (org-tasksync-sync-local))))
      (org-tasksync-test--as "mac"
        (dolist (buf (buffer-list))
          (when (buffer-file-name buf) (with-current-buffer buf (set-buffer-modified-p nil)) (kill-buffer buf)))
        (mapc #'delete-file (org-tasksync-test--own-log-files))
        (clrhash org-tasksync--log-cache)
        (org-tasksync-sync-local)
        (should-not (cl-some (lambda (op) (and (equal (org-tasksync-op-op op) "move")
                                               (equal (org-tasksync-op-dev op) (org-tasksync--writer))))
                             (org-tasksync--read-all-ops)))))))

(ert-deftest org-tasksync-test-crash-before-the-newline-of-a-log-line ()
  "A whole line that a crash left without its newline is not completed later."
  (org-tasksync-test--with-sandbox
    (org-tasksync-test--as "mac"
      (org-tasksync-test--write-org "inbox.org" "* TODO 一\n")
      (org-tasksync-test--sync)
      (let* ((id (org-tasksync-test--id-of "inbox.org" "一"))
             (writer (org-tasksync--writer))
             (ts (org-tasksync--ms-to-ts (org-tasksync--now-ms)))
             (seq (1+ (cl-loop for op in (org-tasksync--read-all-ops)
                               when (equal (org-tasksync-op-dev op) writer)
                               maximize (org-tasksync-op-seq op)))))
        (write-region (org-tasksync--op-to-json
                       (org-tasksync--make-op "set" id :field "title" :value "幻"
                                              :dev writer :seq seq :ts ts))
                      nil (org-tasksync--log-file writer ts) t 'silent)
        (org-tasksync-test--edit "inbox.org" (re-search-forward "一") (replace-match "二"))
        (should (= 1 (org-tasksync-test--sync)))
        (should (equal "二" (org-tasksync-test--get id "title")))
        (should (= 0 (org-tasksync-state-duplicate-key-ops (org-tasksync-test--state))))))))

(ert-deftest org-tasksync-test-deletion-after-a-crash-before-clearing-prior ()
  "A heading deleted after Emacs stopped before clearing the prior slots is archived."
  (org-tasksync-test--with-sandbox
    (let (id)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO 一\n* TODO 二\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "inbox.org" "一")))
      (org-tasksync-test--iphone `((op . "set") (id . ,id) (field . "title") (value . "壱")))
      (org-tasksync-test--as "mac"
        (let ((saves 0))
          (cl-letf* ((save (symbol-function 'org-tasksync--save-cache))
                     ((symbol-function 'org-tasksync--save-cache)
                      (lambda () (if (> (cl-incf saves) 1) (error "Crash") (funcall save)))))
            (should-error (org-tasksync-sync-local)))))
      (org-tasksync-test--as "mac"
        (dolist (buf (buffer-list))
          (when (buffer-file-name buf) (with-current-buffer buf (set-buffer-modified-p nil)) (kill-buffer buf)))
        (org-tasksync-test--edit "inbox.org" (re-search-forward "壱") (org-cut-subtree))
        (org-tasksync-sync-local)
        (should (org-tasksync-test--get id "archived"))
        (should-not (string-match-p "壱" (org-tasksync-test--read-org "inbox.org")))))))

(ert-deftest org-tasksync-test-crash-before-saving-a-new-conflict-drawer ()
  "A CONFLICT drawer lost with an unsaved file is written again, not taken for dealt with."
  (org-tasksync-test--with-sandbox
    (let (id key)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO 原稿\n元の本文\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "inbox.org" "原稿")
              key (org-tasksync--body-key (org-tasksync--node (org-tasksync-test--state) id))))
      (org-tasksync-test--iphone `((op . "set") (id . ,id) (field . "body") (value . "一の本文") (base . ,key))
                                 `((op . "set") (id . ,id) (field . "body") (value . "二の本文") (base . ,key)))
      (org-tasksync-test--as "mac"
        ;; Emacs stops after the first cache save, before saving inbox.org.
        (cl-letf (((symbol-function 'save-buffer) (lambda (&rest _) (error "Crash"))))
          (should-error (org-tasksync-sync-local))))
      (org-tasksync-test--as "mac"
        (dolist (buf (buffer-list))
          (when (buffer-file-name buf) (with-current-buffer buf (set-buffer-modified-p nil)) (kill-buffer buf)))
        (org-tasksync-test--sync)
        (should (org-tasksync--open-conflicts (org-tasksync--node (org-tasksync-test--state) id)))
        (should (string-match-p ":CONFLICT:\n- .*\n一の本文\n:END:" (org-tasksync-test--read-org "inbox.org")))))))

(ert-deftest org-tasksync-test-crash-after-saving-a-new-conflict-drawer ()
  "A CONFLICT drawer saved before Emacs stopped is not written twice."
  (org-tasksync-test--with-sandbox
    (let (id key)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO 原稿\n元の本文\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "inbox.org" "原稿")
              key (org-tasksync--body-key (org-tasksync--node (org-tasksync-test--state) id))))
      (org-tasksync-test--iphone `((op . "set") (id . ,id) (field . "body") (value . "一の本文") (base . ,key))
                                 `((op . "set") (id . ,id) (field . "body") (value . "二の本文") (base . ,key)))
      (org-tasksync-test--as "mac"
        ;; Emacs stops after saving inbox.org, before the final cache save.
        (cl-letf* ((save (symbol-function 'org-tasksync--save-cache))
                   (calls 0)
                   ((symbol-function 'org-tasksync--save-cache)
                    (lambda () (if (= (cl-incf calls) 2) (error "Crash") (funcall save)))))
          (should-error (org-tasksync-sync-local))))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--sync)
        (let ((text (org-tasksync-test--read-org "inbox.org")))
          (should (= 1 (cl-count-if (lambda (line) (equal line ":CONFLICT:"))
                                    (split-string text "\n")))))
        ;; Deleting the drawer then deals with the conflict.
        (org-tasksync-test--edit "inbox.org"
          (re-search-forward "^:CONFLICT:")
          (delete-region (line-beginning-position)
                         (progn (re-search-forward "^:END:\n") (point))))
        (should (= 1 (org-tasksync-test--sync)))
        (should-not (org-tasksync--open-conflicts (org-tasksync--node (org-tasksync-test--state) id)))))))

(ert-deftest org-tasksync-test-archived-after-a-crash-after-saving-a-new-conflict-drawer ()
  "A drawer saved before Emacs stopped, then archived with its heading, is not written twice."
  (org-tasksync-test--with-sandbox
    (let (id key)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO 原稿\n元の本文\n* TODO 残す\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "inbox.org" "原稿")
              key (org-tasksync--body-key (org-tasksync--node (org-tasksync-test--state) id))))
      (org-tasksync-test--iphone `((op . "set") (id . ,id) (field . "body") (value . "一の本文") (base . ,key))
                                 `((op . "set") (id . ,id) (field . "body") (value . "二の本文") (base . ,key)))
      (org-tasksync-test--as "mac"
        ;; Emacs stops after saving inbox.org, before the final cache save.
        (cl-letf* ((save (symbol-function 'org-tasksync--save-cache))
                   (calls 0)
                   ((symbol-function 'org-tasksync--save-cache)
                    (lambda () (if (= (cl-incf calls) 2) (error "Crash") (funcall save)))))
          (should-error (org-tasksync-sync-local))))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--edit "inbox.org" (re-search-forward "原稿") (org-archive-subtree))
        (with-current-buffer (find-file-noselect (org-tasksync-test--file "inbox.org_archive"))
          (save-buffer))
        (org-tasksync-test--sync))
      (org-tasksync-test--iphone `((op . "set") (id . ,id) (field . "archived") (value . :false)))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--sync)
        (should (= 1 (cl-count ":CONFLICT:" (split-string (org-tasksync-test--read-org "inbox.org") "\n")
                               :test #'equal)))
        (should (org-tasksync--open-conflicts (org-tasksync--node (org-tasksync-test--state) id)))))))

(ert-deftest org-tasksync-test-archived-after-a-crash-before-saving-a-new-conflict-drawer ()
  "A drawer lost because Emacs stopped, with its heading archived since, is written on unarchiving."
  (org-tasksync-test--with-sandbox
    (let (id key)
      (org-tasksync-test--as "mac"
        (org-tasksync-test--write-org "inbox.org" "* TODO 原稿\n元の本文\n* TODO 残す\n")
        (org-tasksync-test--sync)
        (setq id (org-tasksync-test--id-of "inbox.org" "原稿")
              key (org-tasksync--body-key (org-tasksync--node (org-tasksync-test--state) id))))
      (org-tasksync-test--iphone `((op . "set") (id . ,id) (field . "body") (value . "一の本文") (base . ,key))
                                 `((op . "set") (id . ,id) (field . "body") (value . "二の本文") (base . ,key)))
      (org-tasksync-test--as "mac"
        ;; Emacs stops after the first cache save, before saving inbox.org.
        (cl-letf (((symbol-function 'save-buffer) (lambda (&rest _) (error "Crash"))))
          (should-error (org-tasksync-sync-local))))
      (org-tasksync-test--as "mac"
        (dolist (buf (buffer-list))
          (when (buffer-file-name buf) (with-current-buffer buf (set-buffer-modified-p nil)) (kill-buffer buf)))
        (org-tasksync-test--edit "inbox.org" (re-search-forward "原稿") (org-archive-subtree))
        (with-current-buffer (find-file-noselect (org-tasksync-test--file "inbox.org_archive"))
          (save-buffer))
        (org-tasksync-sync-local)
        (org-tasksync-test--sync))
      (org-tasksync-test--iphone `((op . "set") (id . ,id) (field . "archived") (value . :false)))
      (org-tasksync-test--as "mac"
        (org-tasksync-test--sync)
        (should (org-tasksync--open-conflicts (org-tasksync--node (org-tasksync-test--state) id)))
        (should (string-match-p ":CONFLICT:\n- .*\n一の本文\n:END:" (org-tasksync-test--read-org "inbox.org")))))))

(provide 'org-tasksync-test)
;;; org-tasksync-test.el ends here
