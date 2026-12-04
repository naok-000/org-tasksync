;;; org-tasksync.el --- Sync org TODOs between devices through per-device operation logs  -*- lexical-binding: t; -*-

;; Version: 0.2.0
;; Package-Requires: ((emacs "29.1") (org "9.6"))
;; Keywords: outlines, calendar
;; URL: https://github.com/naok-000/org-tasksync

;;; Commentary:

;; org-tasksync keeps org headings in sync between Emacs instances and the
;; OrgTaskSync iPhone app.  Every device appends the operations it performs
;; (create / set field / move) to its own JSONL files under
;; `org-tasksync-directory'/log/.  Every device reads all logs, merges them
;; field by field (last writer wins) and applies the result to its org files.
;; See docs/protocol.md in the repository for the format.
;;
;; Quick start:
;;
;;   (require 'org-tasksync)
;;   (setq org-tasksync-directory "~/org-tasksync-data"  ; a git clone
;;         org-tasksync-device "mac")
;;   (org-tasksync-mode 1)
;;
;; Editing org files works as usual.  On save (and periodically) the
;; differences against the last synced state are appended to the log and
;; changes from other devices are written into the org files.  Buffers
;; with unsaved changes are never touched; they are synced after the next
;; save.
;;
;; A sync runs in four steps (see `org-tasksync-sync-local'):
;;   1. read the logs and merge them into a state (`org-tasksync-reduce'),
;;   2. read the org files (`org-tasksync--collect'),
;;   3. turn local edits into operations (`org-tasksync--local-ops'),
;;   4. write the merged state into the org files (`org-tasksync--apply').
;; The cache `org-tasksync-state-file' remembers what step 4 wrote, so
;; that step 3 can tell local edits from changes made by other devices.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'org)
(require 'org-id)
(require 'org-archive)

;;;; Customization

(defgroup org-tasksync nil
  "Synchronize org headings through per-device operation logs."
  :group 'org)

(defcustom org-tasksync-directory nil
  "Directory holding the synchronized logs (it contains log/).
Usually a clone of a private Git repository."
  :type '(choice (const nil) directory))

(defcustom org-tasksync-device
  (let ((name (replace-regexp-in-string
               "[^A-Za-z0-9_-]" "-"
               (downcase (car (split-string (system-name) "\\."))))))
    (if (string-empty-p name) "emacs" name))
  "Name of this device.  It names the log files this device writes to.
Use 1 to 64 of the characters A-Z a-z 0-9 _ -.  Every device needs a
different name."
  :type 'string)

(defcustom org-tasksync-org-directory nil
  "Directory that file names in the log are relative to.
nil means `org-directory'."
  :type '(choice (const nil) directory))

(defcustom org-tasksync-files nil
  "Org files to synchronize.
nil means the files of `org-agenda-files'.  Files that other devices
create tasks in (e.g. `org-tasksync-inbox-file') are added automatically."
  :type '(repeat file))

(defcustom org-tasksync-inbox-file "inbox.org"
  "File, relative to the org directory, for tasks created without a parent."
  :type 'string)

(defcustom org-tasksync-archive-method 'tag
  "How an archived task is represented in org files.
`tag' adds the ARCHIVE tag (the subtree stays in place and org-agenda
hides it).  `move' moves the subtree with `org-archive-subtree'."
  :type '(choice (const tag) (const move)))

(defcustom org-tasksync-transport 'git
  "How logs travel between devices.
`git' commits this device's logs and runs git pull --rebase / git push
in `org-tasksync-directory'.  nil means something else (Syncthing,
etc.) moves the files."
  :type '(choice (const git) (const :tag "None" nil)))

(defcustom org-tasksync-git-program "git"
  "Git executable."
  :type 'string)

(defcustom org-tasksync-encryption-key nil
  "Base64 encoded 32 byte key.  When set, new log lines are encrypted.
Encrypted lines from other devices need the same key.  Prefer
`org-tasksync-encryption-key-file' when your init file is public."
  :type '(choice (const nil) string))

(defcustom org-tasksync-encryption-key-file nil
  "File containing the Base64 encoded key (see `org-tasksync-encryption-key')."
  :type '(choice (const nil) file))

(defcustom org-tasksync-interval 300
  "Seconds between automatic synchronizations.  nil disables the timer."
  :type '(choice (const nil) integer))

(defcustom org-tasksync-idle-delay 2
  "Seconds of idle time after saving an org file before syncing."
  :type 'number)

(defcustom org-tasksync-state-file
  (locate-user-emacs-file "org-tasksync-state.eld")
  "File where this device keeps its writer id and, for each heading, the
base: what it last wrote into the org files and what org read back."
  :type 'file)

(defcustom org-tasksync-verbose nil
  "Non-nil means report every sync in the echo area."
  :type 'boolean)

(defcustom org-tasksync-save-buffers t
  "Non-nil means save synced org buffers with unsaved changes before syncing.
A buffer with unsaved changes is skipped by the sync, which leaves
changes made from org-agenda unsent and changes from other devices
unapplied until it is saved.  The buffer of the selected window is not
saved by the timers, since its user may be typing."
  :type 'boolean)

(defcustom org-tasksync-compact-threshold 5000
  "Operations not yet in a snapshot that make a sync compact the logs.
Compacting writes a snapshot of the merged state and deletes this
device's log files it includes; see `org-tasksync-compact'.  nil means
compact only when asked."
  :type '(choice (const nil) integer))

(defcustom org-tasksync-bulk-limit 30
  "Most headings one sync records changes for without asking.
More usually means the org files were replaced (a checkout, a restored
backup), which would revert newer changes on every device.  Such a sync
records nothing and asks; see `org-tasksync-accept-bulk-changes' and
`org-tasksync-discard-local-changes'.  nil means no limit."
  :type '(choice (const nil) integer))

;;;; Constants and global state

(defconst org-tasksync-format-version 3
  "Version written into operations and snapshots.")

(defconst org-tasksync-readable-versions '(2 3)
  "Operation versions this package reads (protocol §2).")

(defconst org-tasksync-fields
  '("title" "todo" "priority" "tags" "scheduled" "deadline"
    "body" "properties" "archived")
  "Fields of a heading carried by `set' operations.")

(defconst org-tasksync-config-prefix "#config/"
  "Prefix of the pseudo headings that carry each device's settings.")

(defconst org-tasksync--log-file-re
  "\\`\\([A-Za-z0-9_-]\\{1,64\\}@[a-z0-9]\\{6,16\\}\\)\\.\\([0-9]\\{4\\}-[0-9]\\{2\\}\\)\\.jsonl\\'"
  "Log file names: WRITER.YYYY-MM.jsonl, where WRITER is DEVICE@INSTALL.")

(defvar org-tasksync--applying nil
  "Non-nil while org-tasksync itself modifies or saves org buffers.")

(defvar org-tasksync--log-cache (make-hash-table :test 'equal)
  "Log file name -> `org-tasksync--log' with what was parsed so far.")

(defvar org-tasksync--bases nil
  "Hash table id -> `org-tasksync-base': what was last written to org.")

(defvar org-tasksync--writer-id nil
  "This device's writer id \"DEVICE@INSTALL\", kept in the state file.
A new install id is made whenever the state file is lost, so that a
sequence number is never used twice (protocol §1).")

(defvar org-tasksync--last-seq 0
  "Largest sequence number this writer used, kept in the state file.
Own lines that cannot be read any more (another key) still count.")

(defvar org-tasksync--bulk-decision nil
  "`accept' or `discard' for the next sync after a bulk change was held.")

(defvar org-tasksync--warned nil
  "Warnings already shown in this session, so each is shown once.")

(defvar org-tasksync--key-cache nil
  "(SOURCE . KEY) for the encryption key last read.")

(defvar org-tasksync--last-error nil)
(defvar org-tasksync--last-sync nil)
(defvar org-tasksync--last-report nil
  "Plist describing the last sync, shown by `org-tasksync-status'.")
(defvar org-tasksync--git-process nil)
(defvar org-tasksync--timer nil)
(defvar org-tasksync--idle-timer nil)

(defvar-local org-tasksync--parsed nil
  "(TICK RELFILE . ENTRIES) for the last parse of this buffer.")

;;;; Paths and device name

(defun org-tasksync--org-dir ()
  (file-name-as-directory
   (expand-file-name (or org-tasksync-org-directory org-directory))))

(defun org-tasksync--log-dir ()
  (unless org-tasksync-directory
    (user-error "Set `org-tasksync-directory' first"))
  (expand-file-name "log" org-tasksync-directory))

(defun org-tasksync--device-name ()
  "Return `org-tasksync-device' after checking that it is a valid name."
  (unless (and (stringp org-tasksync-device)
               (string-match-p "\\`[A-Za-z0-9_-]\\{1,64\\}\\'" org-tasksync-device))
    (user-error "org-tasksync: 端末名 %S に使えない文字があります（A-Z a-z 0-9 _ - のみ）"
                org-tasksync-device))
  org-tasksync-device)

(defun org-tasksync--writer ()
  "Return this device's writer id, loading or creating it as needed."
  (unless org-tasksync--bases (org-tasksync--load-bases))
  org-tasksync--writer-id)

(defun org-tasksync--new-writer ()
  "A writer id with a new install id, such as \"mac@k3f9qa1z\"."
  (concat (org-tasksync--device-name) "@"
          (mapconcat (lambda (b) (char-to-string (aref "abcdefghijklmnopqrstuvwxyz0123456789"
                                                       (% b 36))))
                     (org-tasksync--random-bytes 8) "")))

(defun org-tasksync--log-file (writer ts)
  "Log file of WRITER for an operation with timestamp TS."
  (expand-file-name (format "%s.%s.jsonl" writer (substring ts 0 7)) (org-tasksync--log-dir)))

(defun org-tasksync--relative (file)
  (file-relative-name (expand-file-name file) (org-tasksync--org-dir)))

(defun org-tasksync--absolute (relfile)
  (expand-file-name relfile (org-tasksync--org-dir)))

;;;; Time

(defun org-tasksync--now-ms ()
  (car (time-convert nil 1000)))

(defun org-tasksync--ms-to-ts (ms)
  "Operation timestamp of MS milliseconds since 1970: \"2026-12-04T03:12:45.123Z\"."
  (format-time-string "%Y-%m-%dT%H:%M:%S.%3NZ" (cons ms 1000) t))

(defun org-tasksync--ts-to-ms (ts)
  "Milliseconds since 1970 of operation timestamp TS, or 0 if it is malformed."
  (if (and (stringp ts)
           (string-match "\\`\\([0-9]\\{4\\}\\)-\\([0-9]\\{2\\}\\)-\\([0-9]\\{2\\}\\)T\\([0-9]\\{2\\}\\):\\([0-9]\\{2\\}\\):\\([0-9]\\{2\\}\\)\\.\\([0-9]\\{3\\}\\)Z\\'" ts))
      (let ((n (lambda (i) (string-to-number (match-string i ts)))))
        (+ (* 1000 (car (time-convert
                         (encode-time (list (funcall n 6) (funcall n 5) (funcall n 4)
                                            (funcall n 3) (funcall n 2) (funcall n 1)
                                            nil nil t))
                         1)))
           (funcall n 7)))
    0))

(defconst org-tasksync--ts-re
  "\\`[0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}T[0-9]\\{2\\}:[0-9]\\{2\\}:[0-9]\\{2\\}\\.[0-9]\\{3\\}Z\\'"
  "Operation timestamps (protocol §3).")

;;;; Operations

(cl-defstruct (org-tasksync-op (:constructor org-tasksync-op--make)
                               (:copier nil))
  op id field value base parent file fields ts dev seq)

(defun org-tasksync--op-key (op)
  "Identity of OP: \"DEV:SEQ\".  Also the form of `base' (protocol §5.3)."
  (format "%s:%d" (org-tasksync-op-dev op) (org-tasksync-op-seq op)))

(defun org-tasksync--op< (a b)
  "Non-nil if operation A comes before B (protocol §5)."
  (let ((ta (org-tasksync-op-ts a)) (tb (org-tasksync-op-ts b)))
    (cond ((string< ta tb) t)
          ((string< tb ta) nil)
          (t (let ((da (org-tasksync-op-dev a)) (db (org-tasksync-op-dev b)))
               (cond ((string< da db) t)
                     ((string< db da) nil)
                     (t (< (org-tasksync-op-seq a) (org-tasksync-op-seq b)))))))))

;;;;; Field values
;;
;; Internal representation:
;;   title, body        string
;;   todo, priority     string or nil
;;   tags               list of strings
;;   scheduled/deadline normalized timestamp string or nil
;;   properties         alist ((NAME . VALUE) ...) sorted by NAME
;;   archived           t or nil
;;   keywords           (:active LIST :done LIST)
;;   conflict:KEY       "resolved"
;;   anything else      the value from `org-tasksync--parse-json', kept as is

(defun org-tasksync--normalize (field value)
  "VALUE of FIELD in the internal representation above."
  (pcase field
    ((or "title" "body") (if (stringp value) value ""))
    ((or "todo" "priority") (and (stringp value) (not (string-empty-p value)) value))
    ("tags" (cl-remove-if-not #'stringp (append value nil)))
    ("keywords" (org-tasksync--json-keywords value))
    ((or "scheduled" "deadline") (and (stringp value) (org-tasksync-ts-normalize value)))
    ("properties"
     (sort (cl-loop for (k . v) in value
                    collect (cons (if (symbolp k) (symbol-name k) k) v))
           (lambda (a b) (string< (car a) (car b)))))
    ("archived" (and value (not (eq value :false)) t))
    (_ value)))

(defun org-tasksync--value-to-json (field value)
  "VALUE of FIELD in the form `json-serialize' writes as protocol §3.2 says."
  (pcase field
    ("tags" (vconcat value))
    ("properties" (if value
                      (cl-loop for (k . v) in value collect (cons (intern k) v))
                    (make-hash-table)))
    ("archived" (if value t :false))
    ((or "title" "body") (or value ""))
    ("keywords" `((active . ,(vconcat (plist-get value :active)))
                  (done . ,(vconcat (plist-get value :done)))))
    (_ (or value :null))))

(defun org-tasksync--json-keywords (obj)
  "Keywords plist (:active LIST :done LIST) from parsed JSON OBJ."
  (list :active (cl-remove-if-not #'stringp (append (cdr (assq 'active obj)) nil))
        :done (cl-remove-if-not #'stringp (append (cdr (assq 'done obj)) nil))))

(defun org-tasksync--parse-json (text)
  "Parse JSON TEXT keeping null, false, [] and {} apart.
Objects become alists, arrays vectors, null `:null' and false `:false'."
  (json-parse-string text :object-type 'alist :array-type 'array
                     :null-object :null :false-object :false))

(defun org-tasksync--strings-p (v)
  (and (vectorp v) (cl-every #'stringp v)))

(defun org-tasksync--valid-value-p (field v)
  "Non-nil if V (from `org-tasksync--parse-json') has the type FIELD needs."
  (pcase field
    ((or "title" "body") (stringp v))
    ((or "todo" "priority" "scheduled" "deadline") (or (eq v :null) (stringp v)))
    ("tags" (org-tasksync--strings-p v))
    ("properties" (and (listp v) (cl-every (lambda (p) (and (consp p) (stringp (cdr p)))) v)))
    ("archived" (memq v '(t :false)))
    ("keywords" (and (consp v) (org-tasksync--strings-p (cdr (assq 'active v)))
                     (org-tasksync--strings-p (cdr (assq 'done v)))))
    (_ t)))

(defun org-tasksync-valid-file-p (file)
  "Non-nil if FILE may name an org file in a log (protocol §3.1).
It must be relative, stay inside the org directory and end in .org."
  (and (stringp file)
       (string-suffix-p ".org" file)
       (not (file-name-absolute-p file))
       (not (string-prefix-p "~" file))
       (not (string-match-p "\\(?:\\`\\|/\\)\\.\\.?\\(?:/\\|\\'\\)" file))
       (not (string-match-p "[\\\0]" file))))

(defun org-tasksync--integral (v)
  "V as an integer if it is a number without a fractional part."
  (cond ((integerp v) v)
        ((and (floatp v) (= v (ffloor v))) (truncate v))))

(defun org-tasksync--valid-op-p (obj)
  "Non-nil if OBJ, from `org-tasksync--parse-json', is an operation with
values of the right types (protocol §2)."
  (let* ((get (lambda (k) (cdr (assq k obj))))
         (has (lambda (k) (assq k obj)))
         (string-or-null (lambda (k) (or (not (funcall has k)) (eq (funcall get k) :null)
                                         (stringp (funcall get k)))))
         (seq (org-tasksync--integral (funcall get 'seq)))
         (ts (funcall get 'ts))
         (file (funcall get 'file))
         (field (funcall get 'field))
         (fields (funcall get 'fields)))
    (and (memql (org-tasksync--integral (funcall get 'v)) org-tasksync-readable-versions)
         (stringp (funcall get 'id))
         (stringp (funcall get 'dev))
         seq (> seq 0)
         (stringp ts) (string-match-p org-tasksync--ts-re ts)
         (funcall string-or-null 'parent)
         (funcall string-or-null 'base)
         (or (not (funcall has 'file)) (eq file :null) (org-tasksync-valid-file-p file))
         (pcase (funcall get 'op)
           ("set" (and (stringp field)
                       (org-tasksync--valid-value-p
                        field (if (funcall has 'value) (funcall get 'value) :null))))
           ("create" (and (listp fields)
                          (cl-every (lambda (p) (org-tasksync--valid-value-p
                                                 (symbol-name (car p)) (cdr p)))
                                    fields)))
           ("move" t)))))

(defun org-tasksync--json-to-op (obj)
  "Convert OBJ, a JSON object from `org-tasksync--parse-json', into an op.
Return the symbol `unsupported' when it is not a valid operation."
  (if (not (org-tasksync--valid-op-p obj))
      'unsupported
    (let ((get (lambda (k) (let ((v (cdr (assq k obj)))) (and (not (eq v :null)) v))))
          (field (cdr (assq 'field obj))))
      (org-tasksync-op--make
       :op (funcall get 'op)
       :id (funcall get 'id)
       :field field
       :value (and field (org-tasksync--normalize field (cdr (assq 'value obj))))
       :base (funcall get 'base)
       :parent (funcall get 'parent)
       :file (funcall get 'file)
       :fields (cl-loop for (k . v) in (funcall get 'fields)
                        for name = (symbol-name k)
                        collect (cons name (org-tasksync--normalize name v)))
       :ts (funcall get 'ts)
       :dev (funcall get 'dev)
       :seq (org-tasksync--integral (funcall get 'seq))))))

(defun org-tasksync--op-to-json (op)
  (let ((head `((v . ,org-tasksync-format-version)
                (op . ,(org-tasksync-op-op op))
                (id . ,(org-tasksync-op-id op))))
        (tail `((ts . ,(org-tasksync-op-ts op))
                (dev . ,(org-tasksync-op-dev op))
                (seq . ,(org-tasksync-op-seq op))))
        (mid
         (pcase (org-tasksync-op-op op)
           ("create"
            `((parent . ,(or (org-tasksync-op-parent op) :null))
              (file . ,(org-tasksync-op-file op))
              (fields . ,(or (cl-loop for (k . v) in (org-tasksync-op-fields op)
                                      collect (cons (intern k)
                                                    (org-tasksync--value-to-json k v)))
                             (make-hash-table)))))
           ("set"
            (let ((f (org-tasksync-op-field op)))
              `((field . ,f)
                (value . ,(org-tasksync--value-to-json f (org-tasksync-op-value op)))
                ,@(when (equal f "body")
                    `((base . ,(or (org-tasksync-op-base op) :null)))))))
           ("move"
            `((parent . ,(or (org-tasksync-op-parent op) :null))
              (file . ,(org-tasksync-op-file op)))))))
    (json-serialize (append head mid tail))))

;;;;; Encryption (ChaCha20-Poly1305, RFC 8439)

(defun org-tasksync--key ()
  "Return the encryption key as a 32 byte unibyte string, or nil."
  (let* ((file org-tasksync-encryption-key-file)
         (source (list org-tasksync-encryption-key file
                       (and file (file-attribute-modification-time
                                  (file-attributes file))))))
    (unless (equal (car org-tasksync--key-cache) source)
      (let* ((b64 (or org-tasksync-encryption-key
                      (and file (file-readable-p file)
                           (with-temp-buffer
                             (insert-file-contents file)
                             (buffer-string)))))
             (b64 (and b64 (string-trim b64)))
             (key (and b64 (not (string-empty-p b64)) (base64-decode-string b64))))
        (when (and key (/= (length key) 32))
          (user-error "org-tasksync: 暗号化の鍵は 32 バイトである必要があります"))
        (setq org-tasksync--key-cache (cons source key))))
    (cdr org-tasksync--key-cache)))

(defun org-tasksync--le-bytes (n len)
  (apply #'unibyte-string
         (cl-loop repeat len collect (logand n 255) do (setq n (ash n -8)))))

(defun org-tasksync--le-int (s)
  (let ((n 0))
    (cl-loop for i from (1- (length s)) downto 0
             do (setq n (+ (ash n 8) (aref s i))))
    n))

(defun org-tasksync--chacha20-block-elisp (key counter nonce)
  "Pure Lisp ChaCha20 block function (used when GnuTLS is unavailable)."
  (let* ((w (lambda (s i) (org-tasksync--le-int (substring s i (+ i 4)))))
         (init (vconcat (list #x61707865 #x3320646e #x79622d32 #x6b206574)
                        (cl-loop for i from 0 below 32 by 4 collect (funcall w key i))
                        (list counter)
                        (cl-loop for i from 0 below 12 by 4 collect (funcall w nonce i))))
         (x (copy-sequence init)))
    (cl-flet* ((rotl (v c) (logand #xffffffff (logior (ash v c) (ash v (- c 32)))))
               (qr (a b c d)
                 (aset x a (logand #xffffffff (+ (aref x a) (aref x b))))
                 (aset x d (rotl (logxor (aref x d) (aref x a)) 16))
                 (aset x c (logand #xffffffff (+ (aref x c) (aref x d))))
                 (aset x b (rotl (logxor (aref x b) (aref x c)) 12))
                 (aset x a (logand #xffffffff (+ (aref x a) (aref x b))))
                 (aset x d (rotl (logxor (aref x d) (aref x a)) 8))
                 (aset x c (logand #xffffffff (+ (aref x c) (aref x d))))
                 (aset x b (rotl (logxor (aref x b) (aref x c)) 7))))
      (dotimes (_ 10)
        (qr 0 4 8 12) (qr 1 5 9 13) (qr 2 6 10 14) (qr 3 7 11 15)
        (qr 0 5 10 15) (qr 1 6 11 12) (qr 2 7 8 13) (qr 3 4 9 14))
      (apply #'concat
             (cl-loop for i from 0 below 16
                      collect (org-tasksync--le-bytes
                               (logand #xffffffff (+ (aref x i) (aref init i))) 4))))))

(defun org-tasksync--gnutls-chacha-p ()
  (and (fboundp 'gnutls-ciphers)
       (ignore-errors (assq 'CHACHA20-32 (gnutls-ciphers)))))

(defun org-tasksync--chacha20-stream (key nonce counter len)
  "Return LEN bytes of ChaCha20 key stream starting at block COUNTER."
  (let ((blocks (/ (+ len 63) 64)))
    (substring
     (if (org-tasksync--gnutls-chacha-p)
         (car (gnutls-symmetric-encrypt
               'CHACHA20-32 (copy-sequence key)
               (concat (org-tasksync--le-bytes counter 4) nonce)
               (make-string (* 64 (max blocks 1)) 0)))
       (apply #'concat
              (cl-loop for i from 0 below (max blocks 1)
                       collect (org-tasksync--chacha20-block-elisp key (+ counter i) nonce))))
     0 len)))

(defun org-tasksync--xor (a b)
  (apply #'unibyte-string (cl-loop for x across a for y across b collect (logxor x y))))

(defun org-tasksync--poly1305 (key msg)
  (let* ((r (logand (org-tasksync--le-int (substring key 0 16))
                    #x0ffffffc0ffffffc0ffffffc0fffffff))
         (s (org-tasksync--le-int (substring key 16 32)))
         (p (- (ash 1 130) 5))
         (acc 0)
         (len (length msg)))
    (cl-loop for i from 0 below len by 16
             for chunk = (substring msg i (min len (+ i 16)))
             do (setq acc (mod (* (+ acc (org-tasksync--le-int chunk)
                                     (ash 1 (* 8 (length chunk))))
                                  r)
                               p)))
    (org-tasksync--le-bytes (logand (+ acc s) (1- (ash 1 128))) 16)))

(defun org-tasksync--pad16 (s)
  (let ((r (% (length s) 16)))
    (if (zerop r) s (concat s (make-string (- 16 r) 0)))))

(defun org-tasksync--aead-tag (key nonce ciphertext)
  (let ((polykey (org-tasksync--chacha20-stream key nonce 0 32)))
    (org-tasksync--poly1305
     polykey (concat (org-tasksync--pad16 ciphertext)
                     (org-tasksync--le-bytes 0 8)
                     (org-tasksync--le-bytes (length ciphertext) 8)))))

(defun org-tasksync-seal (key nonce plaintext)
  "Encrypt unibyte PLAINTEXT.  Return nonce || ciphertext || tag."
  (let* ((ct (org-tasksync--xor plaintext
                                (org-tasksync--chacha20-stream key nonce 1 (length plaintext)))))
    (concat nonce ct (org-tasksync--aead-tag key nonce ct))))

(defun org-tasksync-open (key sealed)
  "Decrypt SEALED (nonce || ciphertext || tag).  Return plaintext or nil."
  (when (>= (length sealed) 28)
    (let* ((nonce (substring sealed 0 12))
           (ct (substring sealed 12 (- (length sealed) 16)))
           (tag (substring sealed (- (length sealed) 16))))
      (when (string= tag (org-tasksync--aead-tag key nonce ct))
        (org-tasksync--xor ct (org-tasksync--chacha20-stream key nonce 1 (length ct)))))))

(defun org-tasksync--random-bytes (n)
  "N bytes from the operating system's random source."
  (let ((bytes (with-temp-buffer
                 (set-buffer-multibyte nil)
                 (let ((coding-system-for-read 'binary))
                   (call-process "head" "/dev/urandom" t nil "-c" (number-to-string n)))
                 (buffer-string))))
    ;; A repeated nonce would break the encryption: never fall back to a
    ;; weaker source.
    (unless (= (length bytes) n)
      (error "org-tasksync: /dev/urandom から乱数を読めません"))
    bytes))

(defun org-tasksync--encode-line (json key)
  (if key
      (concat "E1:" (base64-encode-string
                     (org-tasksync-seal key (org-tasksync--random-bytes 12)
                                        (encode-coding-string json 'utf-8 t))
                     t))
    json))

(defun org-tasksync--decode-line (line key)
  "Return the JSON text of LINE, or the symbol `undecryptable'."
  (if (string-prefix-p "E1:" line)
      (let ((pt (and key (ignore-errors
                           (org-tasksync-open key (base64-decode-string (substring line 3)))))))
        (if pt (decode-coding-string pt 'utf-8 t) 'undecryptable))
    line))

(defun org-tasksync-generate-key ()
  "Generate a new encryption key, copy it to the kill ring and show it."
  (interactive)
  (let ((key (base64-encode-string (org-tasksync--random-bytes 32) t)))
    (kill-new key)
    (message "org-tasksync: 鍵を作ってコピーしました: %s" key)
    key))

;;;;; Reading and writing logs

(cl-defstruct (org-tasksync--log (:constructor org-tasksync--log-make) (:copier nil))
  "What was parsed of one log file."
  (offset 0) (digest nil :documentation "SHA-1 of the first OFFSET bytes")
  key ops
  (last-seq 0 :documentation "largest seq of the ops in the file")
  (undecryptable 0) (unsupported 0) (invalid 0))

(defun org-tasksync--parse-line (line writer key log)
  "Parse LINE of WRITER's log into an op, or count it as skipped in LOG."
  (let* ((json (org-tasksync--decode-line line key))
         (obj (and (stringp json) (ignore-errors (org-tasksync--parse-json json))))
         (op (and (consp obj) (consp (car obj)) (symbolp (caar obj))
                  (org-tasksync--json-to-op obj))))
    (cond ((eq json 'undecryptable) (cl-incf (org-tasksync--log-undecryptable log)) nil)
          ((eq op 'unsupported) (cl-incf (org-tasksync--log-unsupported log)) nil)
          ((or (null op) (not (equal (org-tasksync-op-dev op) writer)))
           (cl-incf (org-tasksync--log-invalid log)) nil)
          (t op))))

(defun org-tasksync--last-line-op (writer key)
  "The op on the last complete line of the current buffer, or nil."
  (save-excursion
    (goto-char (point-max))
    (when (search-backward "\n" nil t)
      (let* ((end (point))
             (start (if (search-backward "\n" nil t) (1+ (point)) (point-min)))
             (line (string-trim-right (decode-coding-string (buffer-substring start end) 'utf-8 t)
                                      "\r")))
        (org-tasksync--parse-line line writer key (org-tasksync--log-make))))))

(defun org-tasksync--read-log-file (file writer key &optional covered)
  "Return the `org-tasksync--log' of FILE, parsing only what was appended.
Logs are append-only, but if the part already parsed changed after all,
the file is parsed again from the start.  When the last line has a seq
not above COVERED, snapshots include the whole file, which is not parsed."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file)
    (let* ((size (buffer-size))
           (log (gethash file org-tasksync--log-cache)))
      (unless (and log (equal (org-tasksync--log-key log) key)
                   (<= (org-tasksync--log-offset log) size)
                   (equal (org-tasksync--log-digest log)
                          (secure-hash 'sha1 (current-buffer) 1
                                       (1+ (org-tasksync--log-offset log)))))
        (setq log (org-tasksync--log-make :key key
                                          :digest (secure-hash 'sha1 "")))
        ;; Seqs grow along a file, so the last line tells.
        (let ((op (and covered (> covered 0) (org-tasksync--last-line-op writer key))))
          (when (and op (<= (org-tasksync-op-seq op) covered))
            (goto-char (point-max))
            (search-backward "\n")
            (setf (org-tasksync--log-offset log) (point)
                  (org-tasksync--log-last-seq log) (org-tasksync-op-seq op)
                  (org-tasksync--log-digest log) (secure-hash 'sha1 (current-buffer) 1 (1+ (point)))))))
      ;; Only complete lines; a last line without "\n" is still being written.
      (goto-char (point-max))
      (when (and (search-backward "\n" nil t)
                 (>= (point) (1+ (org-tasksync--log-offset log))))
        (let* ((end (1+ (point)))
               (text (decode-coding-string
                      (buffer-substring (1+ (org-tasksync--log-offset log)) end) 'utf-8 t))
               (new nil))
          (dolist (line (split-string text "\n" t))
            (let ((line (string-trim-right line "\r")))
              (unless (string-empty-p line)
                (when-let* ((op (org-tasksync--parse-line line writer key log)))
                  (setf (org-tasksync--log-last-seq log)
                        (max (org-tasksync--log-last-seq log) (org-tasksync-op-seq op)))
                  (push op new)))))
          (setf (org-tasksync--log-ops log) (nconc (org-tasksync--log-ops log) (nreverse new))
                (org-tasksync--log-offset log) (1- end)
                (org-tasksync--log-digest log) (secure-hash 'sha1 (current-buffer) 1 end))))
      (puthash file log org-tasksync--log-cache)
      log)))

(defun org-tasksync--log-files ()
  "List of (FILE . WRITER) for the log files present."
  (let ((dir (org-tasksync--log-dir)))
    (when (file-directory-p dir)
      (cl-loop with case-fold-search = nil
               for name in (directory-files dir nil "\\.jsonl\\'")
               when (string-match org-tasksync--log-file-re name)
               collect (cons (expand-file-name name dir) (match-string 1 name))))))

(defun org-tasksync--read-logs (&optional coverage)
  "Read all logs.  Return the list of their `org-tasksync--log'.
Files whose ops snapshots with COVERAGE include are not parsed."
  (let ((key (org-tasksync--key)))
    (cl-loop for (file . writer) in (org-tasksync--log-files)
             collect (org-tasksync--read-log-file file writer key
                                                  (and coverage (gethash writer coverage))))))

(defun org-tasksync--read-all-ops ()
  (cl-loop for log in (org-tasksync--read-logs) append (org-tasksync--log-ops log)))

(defun org-tasksync--file-size (file)
  (and (file-exists-p file) (file-attribute-size (file-attributes file))))

(defun org-tasksync--end-last-line (file)
  "Add a newline to FILE if its last line has none.
A crash can leave a line half written; a new line must not be glued to it."
  (let ((size (org-tasksync--file-size file)))
    (when (and size (> size 0)
               (with-temp-buffer
                 (set-buffer-multibyte nil)
                 (insert-file-contents-literally file nil (1- size))
                 (/= (char-before (point-max)) ?\n)))
      (write-region "\n" nil file t 'silent))))

(defun org-tasksync--note-appended (file ops key size-before)
  "Record OPS, just appended to FILE, as parsed in `org-tasksync--log-cache'.
This spares the next sync decrypting them again.  It is done only when
the SIZE-BEFORE bytes before them were all parsed already."
  (let ((log (or (gethash file org-tasksync--log-cache)
                 (and (null size-before)
                      (puthash file (org-tasksync--log-make :key key) org-tasksync--log-cache)))))
    (when (and log (equal (org-tasksync--log-key log) key)
               (eql (org-tasksync--log-offset log) (or size-before 0)))
      (setf (org-tasksync--log-ops log) (append (org-tasksync--log-ops log) ops)
            (org-tasksync--log-last-seq log) (apply #'max (org-tasksync--log-last-seq log)
                                                    (mapcar #'org-tasksync-op-seq ops))
            (org-tasksync--log-offset log) (org-tasksync--file-size file)
            (org-tasksync--log-digest log) (with-temp-buffer
                                             (set-buffer-multibyte nil)
                                             (insert-file-contents-literally file)
                                             (secure-hash 'sha1 (current-buffer)))))))

(defun org-tasksync--append-ops (ops)
  "Append OPS (already stamped) to this device's log files."
  (let ((key (org-tasksync--key))
        (by-file nil))
    (dolist (op ops)
      (push op (alist-get (org-tasksync--log-file (org-tasksync-op-dev op) (org-tasksync-op-ts op))
                          by-file nil nil #'equal)))
    (make-directory (org-tasksync--log-dir) t)
    (pcase-dolist (`(,file . ,file-ops) (nreverse by-file))
      (setq file-ops (nreverse file-ops))
      (org-tasksync--end-last-line file)
      (let ((size-before (org-tasksync--file-size file))
            (coding-system-for-write 'utf-8-unix)
            ;; The cache is saved after this: the log must reach the disk
            ;; first, or a crash could lose an edit the cache calls synced.
            (write-region-inhibit-fsync nil))
        (write-region (mapconcat (lambda (op)
                                   (concat (org-tasksync--encode-line
                                            (org-tasksync--op-to-json op) key)
                                           "\n"))
                                 file-ops "")
                      nil file t 'silent)
        (org-tasksync--note-appended file file-ops key size-before)))))

;;;; Merged state
;;
;; The state is a function of the set of operations, not of their order
;; (protocol §5), so that a snapshot of it can be merged with operations
;; and with other snapshots in any order.

(cl-defstruct (org-tasksync-node (:constructor org-tasksync-node--make)
                                 (:copier nil))
  "Merged state of one heading."
  id parent file
  (values (make-hash-table :test 'equal))
  (stamps (make-hash-table :test 'equal) :documentation "field -> op that set it")
  (place-op nil :documentation "op that set PARENT and FILE")
  (created-op nil :documentation "the earliest create")
  (body-create nil :documentation "the earliest create with a body")
  (candidates nil :documentation "plists (:value :op) of bodies no edit was based on")
  (acks (make-hash-table :test 'equal) :documentation "keys used as `base' of body edits"))

(cl-defstruct (org-tasksync-state (:constructor org-tasksync-state--make)
                                  (:copier nil))
  "Result of merging snapshots and logs."
  (nodes (make-hash-table :test 'equal))
  (max-ts "")
  (coverage (make-hash-table :test 'equal)
            :documentation "writer -> highest seq included through snapshots")
  (conflicting 0 :documentation "ops dropped: same (dev, seq), different content")
  (tree nil :documentation "id -> effective parent, computed on demand")
  (memo (make-hash-table :test 'equal) :documentation "(KIND . ID) -> derived value"))

(defun org-tasksync-node-created (node)
  (and (org-tasksync-node-created-op node) t))

(defun org-tasksync-node-get (node field)
  (gethash field (org-tasksync-node-values node)
           (org-tasksync--normalize field nil)))

(defun org-tasksync--create-p (op)
  (equal (org-tasksync-op-op op) "create"))

(defun org-tasksync--same-op-p (a b)
  (and (eql (org-tasksync-op-seq a) (org-tasksync-op-seq b))
       (equal (org-tasksync-op-dev a) (org-tasksync-op-dev b))))

(defun org-tasksync--wins-p (new old)
  "Non-nil if NEW replaces OLD as the op that sets a field (protocol §5).
An edit beats a create; of two edits the later wins, of two creates the
earlier, so that a create from an old copy cannot undo newer values."
  (cond ((null old) t)
        ((org-tasksync--same-op-p new old) nil)
        ((org-tasksync--create-p new)
         (and (org-tasksync--create-p old) (org-tasksync--op< new old)))
        ((org-tasksync--create-p old) t)
        (t (org-tasksync--op< old new))))

(defun org-tasksync--covered-p (coverage op)
  "Non-nil if a snapshot with COVERAGE already includes OP."
  (<= (org-tasksync-op-seq op) (gethash (org-tasksync-op-dev op) coverage 0)))

(defun org-tasksync--acked-p (node op)
  (gethash (org-tasksync--op-key op) (org-tasksync-node-acks node)))

(defun org-tasksync--drop-candidate (node key)
  (setf (org-tasksync-node-candidates node)
        (cl-remove key (org-tasksync-node-candidates node)
                   :key (lambda (c) (org-tasksync--op-key (plist-get c :op))) :test #'equal)))

(defun org-tasksync--body-effective-p (node op)
  "Non-nil if OP counts as a body edit of NODE.
Edits count, and of the creates only the earliest with a body."
  (or (not (org-tasksync--create-p op))
      (org-tasksync--same-op-p op (org-tasksync-node-body-create node))))

(defun org-tasksync--maybe-candidate (node value op)
  "Keep VALUE of OP as a body that may have been lost (protocol §5.3)."
  (when (and (stringp value) (not (string-empty-p value))
             (org-tasksync--body-effective-p node op)
             (not (org-tasksync--acked-p node op)))
    (push (list :value value :op op) (org-tasksync-node-candidates node))))

(defun org-tasksync--set-body (node value op)
  "Apply the body VALUE of OP to NODE (protocol §5.3)."
  (let ((stamps (org-tasksync-node-stamps node))
        (values (org-tasksync-node-values node)))
    (if (org-tasksync--create-p op)
        (let ((old (org-tasksync-node-body-create node)))
          (when (or (null old) (org-tasksync--op< op old))
            (setf (org-tasksync-node-body-create node) op)
            (when old (org-tasksync--drop-candidate node (org-tasksync--op-key old)))))
      (when-let* ((base (org-tasksync-op-base op)))
        (puthash base t (org-tasksync-node-acks node))
        (org-tasksync--drop-candidate node base)))
    (when (org-tasksync--body-effective-p node op)
      (let ((cur (gethash "body" stamps)))
        (if (not (org-tasksync--wins-p op cur))
            (org-tasksync--maybe-candidate node value op)
          (when cur (org-tasksync--maybe-candidate node (gethash "body" values) cur))
          (puthash "body" value values)
          (puthash "body" op stamps))))))

(defun org-tasksync--set-field (node field value op)
  "Set FIELD of NODE to VALUE if OP wins over the op that set it so far."
  (if (equal field "body")
      (org-tasksync--set-body node value op)
    (when (org-tasksync--wins-p op (gethash field (org-tasksync-node-stamps node)))
      (puthash field value (org-tasksync-node-values node))
      (puthash field op (org-tasksync-node-stamps node)))))

(defun org-tasksync--set-place (node parent file op)
  (when (org-tasksync--wins-p op (org-tasksync-node-place-op node))
    (setf (org-tasksync-node-parent node) parent
          (org-tasksync-node-file node) file
          (org-tasksync-node-place-op node) op)))

(defun org-tasksync--ensure-node (state id)
  (let ((nodes (org-tasksync-state-nodes state)))
    (or (gethash id nodes)
        (puthash id (org-tasksync-node--make :id id) nodes))))

(defun org-tasksync--apply-op (state op)
  (let ((node (org-tasksync--ensure-node state (org-tasksync-op-id op))))
    (when (string< (org-tasksync-state-max-ts state) (org-tasksync-op-ts op))
      (setf (org-tasksync-state-max-ts state) (org-tasksync-op-ts op)))
    (pcase (org-tasksync-op-op op)
      ("create"
       (let ((first (org-tasksync-node-created-op node)))
         (when (or (null first) (org-tasksync--op< op first))
           (setf (org-tasksync-node-created-op node) op)))
       (org-tasksync--set-place node (org-tasksync-op-parent op) (org-tasksync-op-file op) op)
       (dolist (f (org-tasksync-op-fields op))
         (org-tasksync--set-field node (car f) (cdr f) op)))
      ("set"
       (org-tasksync--set-field node (org-tasksync-op-field op) (org-tasksync-op-value op) op))
      ("move"
       (org-tasksync--set-place node (org-tasksync-op-parent op) (org-tasksync-op-file op) op)))))

(defun org-tasksync-reduce (ops &optional state)
  "Merge OPS (from all devices, any order, duplicates allowed) into a state.
With STATE, merge them into it: it is modified, and the ops its snapshots
cover are skipped."
  (let ((state (or state (org-tasksync-state--make)))
        (seen (make-hash-table :test 'equal))
        (unique nil))
    ;; Identical copies count once; different ops under one key are a
    ;; writer's bug, and both are dropped so that every device agrees.
    (dolist (op ops)
      (unless (org-tasksync--covered-p (org-tasksync-state-coverage state) op)
        (let* ((k (org-tasksync--op-key op))
               (prev (gethash k seen 'none)))
          (cond ((eq prev 'none) (puthash k op seen))
                ((and prev (not (equal prev op)))
                 (puthash k nil seen))))))
    (maphash (lambda (_k op)
               (if op (push op unique) (cl-incf (org-tasksync-state-conflicting state))))
             seen)
    ;; The result does not depend on the order; sorting only makes runs repeatable.
    (dolist (op (sort unique #'org-tasksync--op<))
      (org-tasksync--apply-op state op))
    (setf (org-tasksync-state-tree state) nil)
    (clrhash (org-tasksync-state-memo state))
    state))

(defun org-tasksync-node-conflicts (node)
  "Bodies of NODE that lost to an edit not based on them, oldest first.
Each is a plist (:value :key :dev :ts) (protocol §5.3)."
  (let ((body (org-tasksync-node-get node "body")))
    (cl-loop for c in (sort (copy-sequence (org-tasksync-node-candidates node))
                            (lambda (a b) (org-tasksync--op< (plist-get a :op) (plist-get b :op))))
             for op = (plist-get c :op)
             unless (equal (plist-get c :value) body)
             collect (list :value (plist-get c :value) :key (org-tasksync--op-key op)
                           :dev (org-tasksync-op-dev op) :ts (org-tasksync-op-ts op)))))

(defun org-tasksync--body-key (node)
  "Key of the op that set the body of NODE: the `base' of an edit of it."
  (let ((op (gethash "body" (org-tasksync-node-stamps node))))
    (and op (org-tasksync--op-key op))))

(defun org-tasksync--node (state id)
  (gethash id (org-tasksync-state-nodes state)))

(defun org-tasksync--created-p (state id)
  (let ((n (and id (org-tasksync--node state id))))
    (and n (org-tasksync-node-created n))))

(defun org-tasksync--tree (state)
  "Hash table id -> effective parent (protocol §3.1).
The parent link is ignored when the parent is not created, and for the
node with the smallest id of a cycle left by concurrent moves."
  (or (org-tasksync-state-tree state)
      (let ((tree (make-hash-table :test 'equal)))
        (maphash
         (lambda (id node)
           (let ((p (org-tasksync-node-parent node)))
             (when (and p (org-tasksync--created-p state p))
               (let ((seen (list id)) (cur p))
                 (while (and cur (not (member cur seen)))
                   (push cur seen)
                   (setq cur (and (org-tasksync--created-p state cur)
                                  (org-tasksync-node-parent (org-tasksync--node state cur)))))
                 ;; Coming back to ID means every id walked through is on a cycle.
                 (unless (and (equal cur id)
                              (equal id (car (sort seen #'string<))))
                   (puthash id p tree))))))
         (org-tasksync-state-nodes state))
        (setf (org-tasksync-state-tree state) tree))))

(defun org-tasksync-effective-parent (state id)
  (gethash id (org-tasksync--tree state)))

(defun org-tasksync--ancestors (state id)
  "Effective ancestors of ID, nearest first."
  (let (result (p (org-tasksync-effective-parent state id)))
    (while p
      (push p result)
      (setq p (org-tasksync-effective-parent state p)))
    (nreverse result)))

(defmacro org-tasksync--memo (state kind id &rest body)
  "Value of BODY for (KIND . ID), computed once per STATE."
  (declare (indent 3))
  (let ((k (make-symbol "k")) (v (make-symbol "v")))
    `(let* ((,k (cons ,kind ,id))
            (,v (gethash ,k (org-tasksync-state-memo ,state) 'none)))
       (if (eq ,v 'none)
           (puthash ,k (progn ,@body) (org-tasksync-state-memo ,state))
         ,v))))

(defun org-tasksync-effective-file (state id)
  "Org file (relative) of ID: the file of its topmost ancestor."
  (org-tasksync--memo state 'file id
    (let* ((root (or (car (last (org-tasksync--ancestors state id))) id))
           (node (org-tasksync--node state root)))
      (or (and node (org-tasksync-node-file node)) org-tasksync-inbox-file))))

(defun org-tasksync-effectively-archived-p (state id)
  (org-tasksync--memo state 'archived id
    (let ((node (org-tasksync--node state id))
          (parent (org-tasksync-effective-parent state id)))
      (or (and node (org-tasksync-node-get node "archived") t)
          (and parent (org-tasksync-effectively-archived-p state parent))))))

(defun org-tasksync--internal-id-p (id)
  "Non-nil for ids of pseudo headings, which are never written to org."
  (string-prefix-p "#" id))

(defun org-tasksync--config-id ()
  (concat org-tasksync-config-prefix (org-tasksync--writer)))

;;;; Snapshots (protocol §9)

(defconst org-tasksync--snapshot-file-re
  "\\`\\([A-Za-z0-9_-]\\{1,64\\}@[a-z0-9]\\{6,16\\}\\)\\.snapshot\\.jsonl\\'"
  "Snapshot file names: WRITER.snapshot.jsonl.")

(defvar org-tasksync--snapshot-cache (make-hash-table :test 'equal)
  "Snapshot file -> (DIGEST KEY . STATE) for the last read of it.")

(defun org-tasksync--snapshot-file (writer)
  (expand-file-name (concat writer ".snapshot.jsonl") (org-tasksync--log-dir)))

(defun org-tasksync--snapshot-files ()
  "List of (FILE . WRITER) for the snapshot files present."
  (let ((dir (org-tasksync--log-dir)))
    (when (file-directory-p dir)
      (cl-loop with case-fold-search = nil
               for name in (directory-files dir nil "\\.snapshot\\.jsonl\\'")
               when (string-match org-tasksync--snapshot-file-re name)
               collect (cons (expand-file-name name dir) (match-string 1 name))))))

(defun org-tasksync--stamp-to-json (op)
  (vector (org-tasksync-op-ts op) (org-tasksync-op-dev op) (org-tasksync-op-seq op)
          (org-tasksync-op-op op)))

(defun org-tasksync--json-to-stamp (v id)
  "The op that stamp V, [TS DEV SEQ OP], stands for in heading ID, or nil."
  (when (and (vectorp v) (= (length v) 4))
    (let ((ts (aref v 0)) (dev (aref v 1)) (seq (org-tasksync--integral (aref v 2))) (op (aref v 3)))
      (and (stringp ts) (string-match-p org-tasksync--ts-re ts)
           (stringp dev) seq (> seq 0) (member op '("create" "set" "move"))
           (org-tasksync-op--make :op op :id id :ts ts :dev dev :seq seq)))))

(defun org-tasksync--key-covered-p (coverage key)
  "Non-nil if COVERAGE includes the op whose key is KEY (\"DEV:SEQ\")."
  (and (string-match "\\`\\(.*\\):\\([0-9]+\\)\\'" key)
       (<= (string-to-number (match-string 2 key)) (gethash (match-string 1 key) coverage 0))))

(defun org-tasksync--node-to-json (node coverage)
  "One snapshot line for NODE, of a snapshot that covers COVERAGE."
  (let* ((created (org-tasksync-node-created-op node))
         (created-key (and created (org-tasksync--op-key created)))
         (values (org-tasksync-node-values node))
         (stamps (org-tasksync-node-stamps node))
         (body-key (org-tasksync--body-key node))
         ;; An ack only matters for an op that may still arrive, and for
         ;; the current body, which may still lose.
         (acks (sort (cl-loop for k being the hash-keys of (org-tasksync-node-acks node)
                              when (or (equal k body-key)
                                       (not (org-tasksync--key-covered-p coverage k)))
                              collect k)
                     #'string<))
         ;; The stamp of the first create, which most fields keep, is left out.
         (stamp (lambda (op) (if (equal (org-tasksync--op-key op) created-key)
                                 []
                               (org-tasksync--stamp-to-json op))))
         (fields (cl-loop for f in (sort (hash-table-keys stamps) #'string<)
                          collect (cons (intern f)
                                        (vconcat (vector (org-tasksync--value-to-json
                                                          f (gethash f values)))
                                                 (funcall stamp (gethash f stamps)))))))
    (json-serialize
     `((id . ,(org-tasksync-node-id node))
       ,@(when created `((created . ,(org-tasksync--stamp-to-json created))))
       ,@(when-let* ((place (org-tasksync-node-place-op node)))
           `((parent . ,(or (org-tasksync-node-parent node) :null))
             (file . ,(or (org-tasksync-node-file node) :null))
             (placed . ,(funcall stamp place))))
       (fields . ,(or fields (make-hash-table)))
       ,@(when-let* ((op (org-tasksync-node-body-create node)))
           `((body_create . ,(funcall stamp op))))
       ,@(when-let* ((cs (org-tasksync-node-candidates node)))
           `((conflicts . ,(vconcat (mapcar (lambda (c)
                                              (vconcat (vector (plist-get c :value))
                                                       (funcall stamp (plist-get c :op))))
                                            cs)))))
       ,@(when acks `((acks . ,(vconcat acks))))))))

(defun org-tasksync--json-to-node (obj)
  "The node of snapshot line OBJ, from `org-tasksync--parse-json'.
Return nil if OBJ is malformed."
  (catch 'bad
    (let* ((get (lambda (k) (cdr (assq k obj))))
           (id (funcall get 'id))
           (_ (unless (stringp id) (throw 'bad nil)))
           (created (and (funcall get 'created)
                         (or (org-tasksync--json-to-stamp (funcall get 'created) id) (throw 'bad nil))))
           (stamp (lambda (v) (or (if (equal v []) created (org-tasksync--json-to-stamp v id))
                                  (throw 'bad nil))))
           (node (org-tasksync-node--make :id id)))
      (setf (org-tasksync-node-created-op node) created)
      (when (assq 'placed obj)
        (let ((parent (funcall get 'parent)) (file (funcall get 'file)))
          (unless (and (or (eq parent :null) (stringp parent))
                       (or (eq file :null) (org-tasksync-valid-file-p file)))
            (throw 'bad nil))
          (setf (org-tasksync-node-parent node) (and (stringp parent) parent)
                (org-tasksync-node-file node) (and (stringp file) file)
                (org-tasksync-node-place-op node) (funcall stamp (funcall get 'placed)))))
      (unless (listp (funcall get 'fields)) (throw 'bad nil))
      (pcase-dolist (`(,sym . ,v) (funcall get 'fields))
        (let ((f (symbol-name sym)))
          (unless (and (vectorp v) (memql (length v) '(1 5))
                       (org-tasksync--valid-value-p f (aref v 0)))
            (throw 'bad nil))
          (puthash f (org-tasksync--normalize f (aref v 0)) (org-tasksync-node-values node))
          (puthash f (funcall stamp (cl-subseq v 1)) (org-tasksync-node-stamps node))))
      (when (funcall get 'body_create)
        (setf (org-tasksync-node-body-create node) (funcall stamp (funcall get 'body_create))))
      (setf (org-tasksync-node-candidates node)
            (cl-loop for c across (or (funcall get 'conflicts) [])
                     unless (and (vectorp c) (memql (length c) '(1 5)) (stringp (aref c 0)))
                     do (throw 'bad nil)
                     collect (list :value (aref c 0) :op (funcall stamp (cl-subseq c 1)))))
      (cl-loop for k across (or (funcall get 'acks) [])
               do (if (stringp k) (puthash k t (org-tasksync-node-acks node)) (throw 'bad nil)))
      node)))

(defun org-tasksync--snapshot-text (state writer key)
  "Text of WRITER's snapshot of STATE, with lines encrypted with KEY if non-nil."
  (let* ((coverage (org-tasksync-state-coverage state))
         (nodes (org-tasksync-state-nodes state))
         (header (json-serialize
                  `((v . ,org-tasksync-format-version)
                    (snapshot . ,writer)
                    (covers . ,(or (cl-loop for w in (sort (hash-table-keys coverage) #'string<)
                                            for seq = (gethash w coverage)
                                            when (> seq 0) collect (cons (intern w) seq))
                                   (make-hash-table)))
                    (max_ts . ,(org-tasksync-state-max-ts state))
                    (nodes . ,(hash-table-count nodes))))))
    (mapconcat (lambda (json) (concat (org-tasksync--encode-line json key) "\n"))
               (cons header
                     (mapcar (lambda (id) (org-tasksync--node-to-json (gethash id nodes) coverage))
                             (sort (hash-table-keys nodes) #'string<)))
               "")))

(defun org-tasksync--write-snapshot (state)
  "Write STATE as this device's snapshot, replacing the previous one at once."
  (let* ((writer (org-tasksync--writer))
         (file (org-tasksync--snapshot-file writer))
         (tmp (expand-file-name (concat "." writer ".snapshot.tmp") (org-tasksync--log-dir)))
         (coding-system-for-write 'utf-8-unix)
         ;; Logs are deleted once this is in place: it must reach the disk.
         (write-region-inhibit-fsync nil))
    (write-region (org-tasksync--snapshot-text state writer (org-tasksync--key)) nil tmp nil 'silent)
    (rename-file tmp file t)
    file))

(defun org-tasksync--read-snapshot (file writer key)
  "Parse snapshot FILE of WRITER into a state with its coverage.
Signal a `user-error' when it cannot be used: skipping it would lose the
operations whose logs were deleted after it was written."
  (let* ((fail (lambda (why)
                 (user-error "org-tasksync: スナップショット %s を使えないため同期を止めました（%s）"
                             (file-name-nondirectory file) why)))
         (lines (with-temp-buffer
                  (let ((coding-system-for-read 'utf-8-unix))
                    (insert-file-contents file))
                  (unless (or (bobp) (eq (char-before (point-max)) ?\n))
                    (funcall fail "書き込みの途中です"))
                  (split-string (buffer-string) "\n" t)))
         (parse (lambda (line)
                  (let ((json (org-tasksync--decode-line (string-trim-right line "\r") key)))
                    (when (eq json 'undecryptable) (funcall fail "復号できません。鍵を確認してください"))
                    (let ((obj (ignore-errors (org-tasksync--parse-json json))))
                      (unless (and (consp obj) (consp (car obj))) (funcall fail "形式が不正です"))
                      obj))))
         (header (funcall parse (or (car lines) (funcall fail "空です"))))
         (get (lambda (k) (cdr (assq k header))))
         (state (org-tasksync-state--make)))
    (unless (eql (org-tasksync--integral (funcall get 'v)) org-tasksync-format-version)
      (funcall fail "このパッケージより新しい形式です。org-tasksync を更新してください"))
    (unless (and (equal (funcall get 'snapshot) writer)
                 (stringp (funcall get 'max_ts))
                 (listp (funcall get 'covers))
                 (cl-every (lambda (c) (and (org-tasksync--integral (cdr c))
                                            (> (org-tasksync--integral (cdr c)) 0)))
                           (funcall get 'covers)))
      (funcall fail "形式が不正です"))
    (unless (eql (org-tasksync--integral (funcall get 'nodes)) (length (cdr lines)))
      (funcall fail "見出しの数が合いません"))
    (pcase-dolist (`(,w . ,seq) (funcall get 'covers))
      (puthash (symbol-name w) (org-tasksync--integral seq) (org-tasksync-state-coverage state)))
    (setf (org-tasksync-state-max-ts state) (funcall get 'max_ts))
    (dolist (line (cdr lines))
      (let ((node (org-tasksync--json-to-node (funcall parse line))))
        (unless node (funcall fail "形式が不正です"))
        (puthash (org-tasksync-node-id node) node (org-tasksync-state-nodes state))))
    state))

(defun org-tasksync--read-snapshot-cached (file writer key)
  (let ((digest (with-temp-buffer
                  (set-buffer-multibyte nil)
                  (insert-file-contents-literally file)
                  (secure-hash 'sha1 (current-buffer))))
        (cached (gethash file org-tasksync--snapshot-cache)))
    (if (and cached (equal (car cached) digest) (equal (cadr cached) key))
        (cddr cached)
      (let ((state (org-tasksync--read-snapshot file writer key)))
        (puthash file (cons digest (cons key state)) org-tasksync--snapshot-cache)
        state))))

(defun org-tasksync--copy-node (node)
  (let ((copy (copy-sequence node)))
    (setf (org-tasksync-node-values copy) (copy-hash-table (org-tasksync-node-values node))
          (org-tasksync-node-stamps copy) (copy-hash-table (org-tasksync-node-stamps node))
          (org-tasksync-node-acks copy) (copy-hash-table (org-tasksync-node-acks node)))
    copy))

(defun org-tasksync--body-pool (node)
  "Bodies of NODE that may yet be lost: its candidates, and its body when no
edit was based on it."
  (let ((op (gethash "body" (org-tasksync-node-stamps node)))
        (value (org-tasksync-node-get node "body")))
    (if (and op (not (string-empty-p value)) (not (org-tasksync--acked-p node op)))
        (cons (list :value value :op op) (org-tasksync-node-candidates node))
      (org-tasksync-node-candidates node))))

(defun org-tasksync--merge-node (node other coverage other-coverage)
  "Merge OTHER into NODE.  COVERAGE and OTHER-COVERAGE are what their
snapshots include: a body one side includes but no longer keeps as a
candidate was found not to be lost there."
  (let ((pool (org-tasksync--body-pool node))
        (other-pool (org-tasksync--body-pool other))
        (values (org-tasksync-node-values node))
        (stamps (org-tasksync-node-stamps node)))
    (maphash (lambda (f op)
               (when (org-tasksync--wins-p op (gethash f stamps))
                 (puthash f (gethash f (org-tasksync-node-values other)) values)
                 (puthash f op stamps)))
             (org-tasksync-node-stamps other))
    (when-let* ((op (org-tasksync-node-place-op other)))
      (org-tasksync--set-place node (org-tasksync-node-parent other) (org-tasksync-node-file other) op))
    (dolist (slot '(created-op body-create))
      (let ((a (cl-struct-slot-value 'org-tasksync-node slot node))
            (b (cl-struct-slot-value 'org-tasksync-node slot other)))
        (when (and b (or (null a) (org-tasksync--op< b a)))
          (setf (cl-struct-slot-value 'org-tasksync-node slot node) b))))
    (maphash (lambda (k _) (puthash k t (org-tasksync-node-acks node))) (org-tasksync-node-acks other))
    (let ((body-key (org-tasksync--body-key node))
          (key-in (lambda (key pool)
                    (cl-find key pool :key (lambda (c) (org-tasksync--op-key (plist-get c :op)))
                             :test #'equal)))
          (result nil))
      (pcase-dolist (`(,mine ,theirs ,their-coverage)
                     (list (list pool other-pool other-coverage)
                           (list other-pool pool coverage)))
        (dolist (c mine)
          (let* ((op (plist-get c :op))
                 (key (org-tasksync--op-key op)))
            (when (and (not (funcall key-in key result))
                       (not (equal key body-key))
                       (org-tasksync--body-effective-p node op)
                       (not (org-tasksync--acked-p node op))
                       (or (not (org-tasksync--covered-p their-coverage op))
                           (funcall key-in key theirs)))
              (push c result)))))
      (setf (org-tasksync-node-candidates node) result))))

(defun org-tasksync--dominated-p (a b)
  "Non-nil if every op snapshot state A includes is in snapshot state B."
  (let ((cb (org-tasksync-state-coverage b)))
    (cl-loop for w being the hash-keys of (org-tasksync-state-coverage a)
             using (hash-values seq)
             always (<= seq (gethash w cb 0)))))

(defun org-tasksync--join (states)
  "A new state merging snapshot STATES, which are left unchanged."
  (let ((result (org-tasksync-state--make))
        (kept nil))
    ;; A snapshot that includes no op beyond another one adds nothing.
    (dolist (s states)
      (unless (cl-some (lambda (k) (org-tasksync--dominated-p s k)) kept)
        (setq kept (cons s (cl-remove-if (lambda (k) (org-tasksync--dominated-p k s)) kept)))))
    (dolist (s kept)
      (let ((coverage (org-tasksync-state-coverage result))
            (nodes (org-tasksync-state-nodes result)))
        (maphash (lambda (id node)
                   (let ((mine (gethash id nodes)))
                     (if mine
                         (org-tasksync--merge-node mine node coverage (org-tasksync-state-coverage s))
                       (puthash id (org-tasksync--copy-node node) nodes))))
                 (org-tasksync-state-nodes s))
        (let ((merged (copy-hash-table coverage)))
          (maphash (lambda (w seq) (when (> seq (gethash w merged 0)) (puthash w seq merged)))
                   (org-tasksync-state-coverage s))
          (setf (org-tasksync-state-coverage result) merged))
        (when (string< (org-tasksync-state-max-ts result) (org-tasksync-state-max-ts s))
          (setf (org-tasksync-state-max-ts result) (org-tasksync-state-max-ts s)))))
    result))

(defun org-tasksync--snapshot-state ()
  "A new state merging all snapshots present.
Signal a `user-error' when one of them cannot be read."
  (let ((key (org-tasksync--key))
        (files (org-tasksync--snapshot-files)))
    (dolist (f (hash-table-keys org-tasksync--snapshot-cache))
      (unless (assoc f files) (remhash f org-tasksync--snapshot-cache)))
    (org-tasksync--join
     (cl-loop for (file . writer) in files
              collect (org-tasksync--read-snapshot-cached file writer key)))))

(defun org-tasksync--merged-state ()
  "The merged state of all snapshots and logs on disk."
  (let ((state (org-tasksync--snapshot-state)))
    (org-tasksync-reduce (cl-loop for log in (org-tasksync--read-logs (org-tasksync-state-coverage state))
                                  append (org-tasksync--log-ops log))
                         state)))

(defun org-tasksync--delete-covered-logs (coverage)
  "Delete this device's log files whose operations COVERAGE includes.
Return the files deleted.  The logs must have been read just before."
  (let ((writer (org-tasksync--writer))
        (deleted nil))
    (pcase-dolist (`(,file . ,w) (org-tasksync--log-files))
      (let ((log (gethash file org-tasksync--log-cache)))
        (when (and (equal w writer) log
                   (< 0 (org-tasksync--log-last-seq log) (1+ (gethash writer coverage 0)))
                   (= 0 (org-tasksync--log-undecryptable log) (org-tasksync--log-unsupported log))
                   (eql (org-tasksync--log-offset log) (org-tasksync--file-size file)))
          (delete-file file)
          (remhash file org-tasksync--log-cache)
          (push file deleted))))
    deleted))

(defun org-tasksync-compact ()
  "Write a snapshot of all logs and delete this device's log files it includes.
Other devices delete their own included files when they next sync.
Return the number of files deleted."
  (interactive)
  (unless org-tasksync-directory
    (user-error "Set `org-tasksync-directory' first"))
  (org-tasksync--device-name)
  (unless org-tasksync--bases (org-tasksync--load-bases))
  (let* ((state (org-tasksync--snapshot-state))
         (old (org-tasksync-state-coverage state))
         (logs (org-tasksync--read-logs old))
         (unreadable (cl-loop for log in logs
                              sum (+ (org-tasksync--log-undecryptable log)
                                     (org-tasksync--log-unsupported log)))))
    ;; Such lines may be readable by a device with another key or a newer
    ;; version; a snapshot would make everyone skip them for good.
    (when (> unreadable 0)
      (user-error "org-tasksync: 読めない行が %d 行あるため、スナップショットを作りません" unreadable))
    (let ((ops (cl-loop for log in logs append (org-tasksync--log-ops log)))
          (coverage (copy-hash-table old))
          (seqs (make-hash-table :test 'equal)))
      ;; Each writer is included up to the first missing seq, so that an op
      ;; still on its way is not taken as included.
      (dolist (op ops)
        (unless (org-tasksync--covered-p old op)
          (puthash (org-tasksync-op-seq op) t
                   (or (gethash (org-tasksync-op-dev op) seqs)
                       (puthash (org-tasksync-op-dev op) (make-hash-table) seqs)))))
      (maphash (lambda (w table)
                 (let ((c (gethash w coverage 0)))
                   (while (gethash (1+ c) table) (cl-incf c))
                   (when (> c 0) (puthash w c coverage))))
               seqs)
      (unless (or (equal (hash-table-count coverage) 0)
                  (and (equal (hash-table-count coverage) (hash-table-count old))
                       (cl-loop for w being the hash-keys of coverage using (hash-values c)
                                always (eql c (gethash w old)))
                       (file-exists-p (org-tasksync--snapshot-file (org-tasksync--writer)))))
        (org-tasksync-reduce (cl-remove-if-not (lambda (op) (org-tasksync--covered-p coverage op)) ops)
                             state)
        (setf (org-tasksync-state-coverage state) coverage)
        (org-tasksync--write-snapshot state))
      (let ((n (length (org-tasksync--delete-covered-logs coverage))))
        (when (called-interactively-p 'interactive)
          (message "org-tasksync: スナップショットを書き、ログのファイル %d 個を消しました" n))
        n))))

;;;; Timestamps

(defconst org-tasksync--time-re
  "\\`\\([0-9]\\{1,2\\}\\):\\([0-9]\\{2\\}\\)\\(?:-\\([0-9]\\{1,2\\}\\):\\([0-9]\\{2\\}\\)\\)?\\'")
(defconst org-tasksync--repeater-re
  "\\`\\(?:\\.\\+\\|\\+\\+\\|\\+\\)[0-9]+[hdwmy]\\(?:/[0-9]+[hdwmy]\\)?\\'")
(defconst org-tasksync--warning-re "\\`--?[0-9]+[hdwmy]\\'")

(defun org-tasksync-ts-normalize (s)
  "Normalize org timestamp S (\"<2026-12-05 Sat 9:00 +1w>\") to protocol form."
  (when (and (stringp s)
             (string-match "\\([0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\)" s))
    (let* ((date (match-string 1 s))
           (rest (substring s (match-end 0)))
           (tokens (split-string (replace-regexp-in-string "[]<>[]" " " rest) "[ \t]+" t))
           time rep warn)
      (dolist (tok tokens)
        (cond
         ((and (not time) (string-match org-tasksync--time-re tok))
          (setq time (concat (format "%02d:%s" (string-to-number (match-string 1 tok))
                                     (match-string 2 tok))
                             (if (match-string 3 tok)
                                 (format "-%02d:%s" (string-to-number (match-string 3 tok))
                                         (match-string 4 tok))
                               ""))))
         ((and (not rep) (string-match-p org-tasksync--repeater-re tok)) (setq rep tok))
         ((and (not warn) (string-match-p org-tasksync--warning-re tok)) (setq warn tok))))
      (string-join (delq nil (list date time rep warn)) " "))))

(defun org-tasksync-ts-to-org (ts)
  "Convert normalized TS into an active org timestamp string."
  (when (and ts (string-match "\\`\\([0-9]\\{4\\}\\)-\\([0-9]\\{2\\}\\)-\\([0-9]\\{2\\}\\)\\(.*\\)\\'" ts))
    (let* ((y (string-to-number (match-string 1 ts)))
           (m (string-to-number (match-string 2 ts)))
           (d (string-to-number (match-string 3 ts)))
           (rest (string-trim (match-string 4 ts)))
           (time (encode-time (list 0 0 12 d m y nil -1 nil))))
      (concat "<" (format-time-string "%Y-%m-%d %a" time)
              (if (string-empty-p rest) "" (concat " " rest))
              ">"))))

;;;; Text rules shared with the iPhone app (protocol §3.2)

(defun org-tasksync-sanitize-body (body)
  "Make BODY safe to put below a heading (protocol §3.2).
A line that would start a heading, or an :END: that closes no drawer
opened in BODY, gets a leading space."
  (let ((in-drawer nil))
    (string-trim-right
     (mapconcat
      (lambda (line)
        (cond ((string-match-p "\\`\\*+[ \t]" line) (concat " " line))
              ((string-prefix-p ":END:" line)
               (if in-drawer (progn (setq in-drawer nil) line) (concat " " line)))
              ((string-match-p "\\`:[A-Za-z0-9_-]+:[ \t]*\\'" line) (setq in-drawer t) line)
              (t line)))
      (split-string (or body "") "\n") "\n"))))

(defun org-tasksync-sanitize-title (title)
  "TITLE on one line, trimmed (protocol §3.2)."
  (string-trim (replace-regexp-in-string "[\n\r]+" " " (or title ""))))

(defun org-tasksync--org-form (field value)
  "VALUE of FIELD as it ends up after being written into an org file."
  (pcase field
    ("body" (org-tasksync-sanitize-body value))
    ("title" (org-tasksync-sanitize-title value))
    (_ value)))

(defun org-tasksync--same-in-org-p (field a b)
  "Non-nil if values A and B of FIELD look the same once written into org."
  (equal (org-tasksync--org-form field a) (org-tasksync--org-form field b)))

;;;; Reading org entries

(cl-defstruct (org-tasksync-entry (:constructor org-tasksync-entry--make)
                                  (:copier nil))
  "A heading as read from an org file."
  id parent file
  (values (make-hash-table :test 'equal))
  (conflict-keys nil :documentation "keys of the CONFLICT drawers it shows"))

(defun org-tasksync-entry-get (entry field)
  (gethash field (org-tasksync-entry-values entry)
           (org-tasksync--normalize field nil)))

(defun org-tasksync--read-properties ()
  (let ((range (org-get-property-block)) props)
    (when range
      (save-excursion
        (goto-char (car range))
        (while (re-search-forward "^[ \t]*:\\([^ \t\n:]+\\):[ \t]*\\(.*?\\)[ \t]*$"
                                  (cdr range) t)
          (let ((k (match-string-no-properties 1))
                (v (match-string-no-properties 2)))
            (unless (member (upcase k) '("ID" "END" "PROPERTIES"))
              (setq props (cons (cons k v) (assoc-delete-all k props))))))))
    (org-tasksync--normalize "properties" props)))

(defun org-tasksync--body-region ()
  "Return (BEG . END) of the body of the entry at point."
  (save-excursion
    (org-back-to-heading t)
    (let ((end (save-excursion (outline-next-heading) (point))))
      (org-end-of-meta-data t)
      (cons (min (point) end) end))))

(defun org-tasksync--split-tags (s)
  (and s (split-string s ":" t)))

(defun org-tasksync--parent-id ()
  "ID of the parent of the heading at point, or nil."
  (save-excursion (and (org-up-heading-safe) (org-entry-get nil "ID"))))

(defun org-tasksync--read-entry (relfile)
  "Read the heading at point."
  (let* ((comp (org-heading-components))
         (tags (org-tasksync--split-tags (nth 5 comp)))
         (entry (org-tasksync-entry--make
                 :id (org-entry-get nil "ID")
                 :parent (org-tasksync--parent-id)
                 :file relfile))
         (values (org-tasksync-entry-values entry))
         (body (let ((r (org-tasksync--body-region)))
                 (string-trim-right (buffer-substring-no-properties (car r) (cdr r))))))
    (puthash "title" (org-tasksync--normalize "title" (nth 4 comp)) values)
    (puthash "todo" (org-tasksync--normalize "todo" (nth 2 comp)) values)
    (puthash "priority" (and (nth 3 comp) (char-to-string (nth 3 comp))) values)
    (puthash "tags" (remove org-archive-tag tags) values)
    (puthash "scheduled" (org-tasksync-ts-normalize (org-entry-get nil "SCHEDULED")) values)
    (puthash "deadline" (org-tasksync-ts-normalize (org-entry-get nil "DEADLINE")) values)
    (puthash "body" body values)
    (puthash "properties" (org-tasksync--read-properties) values)
    (puthash "archived" (and (member org-archive-tag tags) t) values)
    (setf (org-tasksync-entry-conflict-keys entry) (org-tasksync--drawer-conflict-keys))
    entry))

(defconst org-tasksync--conflict-re
  "^:CONFLICT:\n- .*\\[\\([^]\n]+:[0-9]+\\)\\][ \t]*$"
  "A CONFLICT drawer written for a merged conflict; group 1 is its key.")

(defun org-tasksync--drawer-conflict-keys ()
  "Keys of the CONFLICT drawers of the heading at point (not of its children)."
  (save-excursion
    (org-back-to-heading t)
    (let ((end (save-excursion (outline-next-heading) (point))) keys)
      (while (re-search-forward org-tasksync--conflict-re end t)
        (push (match-string-no-properties 1) keys))
      (nreverse keys))))

(defun org-tasksync--conflict-field (key)
  "Field that records that the conflict KEY was dealt with (protocol §5.3)."
  (concat "conflict:" key))

(defun org-tasksync--resolved-p (node key)
  (equal (org-tasksync-node-get node (org-tasksync--conflict-field key)) "resolved"))

(defun org-tasksync--open-conflicts (node)
  (cl-remove-if (lambda (c) (org-tasksync--resolved-p node (plist-get c :key)))
                (org-tasksync-node-conflicts node)))

(defmacro org-tasksync--do-headings (&rest body)
  "Run BODY at the beginning of every heading of the current buffer."
  (declare (indent 0))
  `(org-with-wide-buffer
    (goto-char (point-min))
    (while (re-search-forward org-outline-regexp-bol nil t)
      (save-excursion
        (beginning-of-line)
        (when (org-at-heading-p) ,@body)))))

(defun org-tasksync--parse-buffer (relfile)
  "Return the entries of the current buffer, in document order.
The result is reused while the buffer is not modified."
  (if (and org-tasksync--parsed
           (= (car org-tasksync--parsed) (buffer-chars-modified-tick))
           (equal (cadr org-tasksync--parsed) relfile))
      (cddr org-tasksync--parsed)
    (let (entries)
      (org-tasksync--do-headings
        (let ((e (org-tasksync--read-entry relfile)))
          (when (org-tasksync-entry-id e) (push e entries))))
      (setq entries (nreverse entries))
      (setq org-tasksync--parsed (cons (buffer-chars-modified-tick) (cons relfile entries)))
      entries)))

(defun org-tasksync--new-id ()
  "A new ID.  With uuid IDs, `org-id-new' runs the uuidgen program for
every ID, which makes the first sync of a large file take long; the
Lisp implementation `org-id-uuid' gives the same kind of ID."
  (if (eq org-id-method 'uuid) (org-id-uuid) (org-id-new)))

(defun org-tasksync--ensure-ids ()
  "Give every heading of the current buffer an ID property."
  (org-tasksync--do-headings
    (unless (org-entry-get nil "ID")
      (let ((id (org-tasksync--new-id)))
        (if (org-get-property-block)
            (org-entry-put nil "ID" id)
          ;; Much faster than `org-entry-put' when there is no drawer yet,
          ;; which matters for the first sync of a large file.
          (save-excursion
            (forward-line 1)
            (when (looking-at-p org-planning-line-re) (forward-line 1))
            (unless (bolp) (insert "\n"))
            (insert ":PROPERTIES:\n:ID:       " id "\n:END:\n")))
        (when (and org-id-track-globally buffer-file-name)
          (org-id-add-location id buffer-file-name))))))

(cl-defstruct (org-tasksync--place (:constructor org-tasksync--place-make) (:copier nil))
  "Where a heading with a given ID is."
  buffer file marker level)

(defun org-tasksync--place-parent (place)
  (with-current-buffer (org-tasksync--place-buffer place)
    (org-with-wide-buffer
     (goto-char (org-tasksync--place-marker place))
     (org-tasksync--parent-id))))

(defun org-tasksync--id-places (buffers)
  "Hash table id -> places of its headings in BUFFERS, in document order.
BUFFERS is a list of (BUFFER . RELFILE)."
  (let ((places (make-hash-table :test 'equal)))
    (pcase-dolist (`(,buf . ,relfile) buffers)
      (with-current-buffer buf
        (org-tasksync--do-headings
          (when-let* ((id (org-entry-get nil "ID")))
            (push (org-tasksync--place-make :buffer buf :file relfile
                                            :marker (point-marker) :level (org-current-level))
                  (gethash id places))))))
    (maphash (lambda (id ps) (puthash id (nreverse ps) places)) places)
    places))

(defun org-tasksync--place-to-keep (id places renamed)
  "The place among PLACES that keeps ID; the others get new IDs.
It is the one whose file and parent match the cache, else the first one
whose parent kept its ID (RENAMED holds the new IDs given so far), else
the first one."
  (let* ((base (gethash id org-tasksync--bases))
         (matching (and base (cl-remove-if-not
                              (lambda (p)
                                (and (equal (org-tasksync--place-file p) (org-tasksync-base-file base))
                                     (equal (org-tasksync--place-parent p)
                                            (org-tasksync-base-parent base))))
                              places))))
    (or (and (= (length matching) 1) (car matching))
        (cl-find-if-not (lambda (p) (gethash (org-tasksync--place-parent p) renamed)) places)
        (car places))))

(defun org-tasksync--fix-duplicate-ids (buffers)
  "Give a new ID to all but one heading of each ID used twice in BUFFERS.
Copying a subtree in org copies its IDs.  IDs are decided from the top
level down, so that the children of a heading that got a new ID get new
IDs too.  Return the number of headings that got a new ID."
  (let ((renamed (make-hash-table :test 'equal))
        (fixed 0)
        dups)
    (maphash (lambda (id ps) (when (cdr ps) (push (cons id ps) dups)))
             (org-tasksync--id-places buffers))
    (setq dups (sort dups (lambda (a b)
                            (< (apply #'min (mapcar #'org-tasksync--place-level (cdr a)))
                               (apply #'min (mapcar #'org-tasksync--place-level (cdr b)))))))
    (pcase-dolist (`(,id . ,places) dups)
      (let ((keep (org-tasksync--place-to-keep id places renamed)))
        (dolist (p places)
          (unless (eq p keep)
            (let ((new (org-tasksync--new-id)))
              (with-current-buffer (org-tasksync--place-buffer p)
                (org-with-wide-buffer
                 (goto-char (org-tasksync--place-marker p))
                 (org-entry-put nil "ID" new)))
              (puthash new t renamed)
              (cl-incf fixed))))))
    fixed))

;;;; Writing org entries

(defun org-tasksync--goto-id (id)
  "Move point to the heading with ID in the current buffer.
Return non-nil on success."
  (let ((pos (org-with-wide-buffer
              (goto-char (point-min))
              (let (found)
                (while (and (not found)
                            (re-search-forward
                             (concat "^[ \t]*:ID:[ \t]+" (regexp-quote id) "[ \t]*$") nil t))
                  (save-excursion
                    (when (ignore-errors (org-back-to-heading t) t)
                      (when (equal (org-entry-get nil "ID") id)
                        (setq found (point))))))
                found))))
    (when pos (widen) (goto-char pos) t)))

(defun org-tasksync--ensure-newline-after-heading ()
  (save-excursion
    (org-back-to-heading t)
    (end-of-line)
    (when (eobp) (insert "\n"))))

(defun org-tasksync--write-heading-line (values archived-tag)
  (save-excursion
    (org-back-to-heading t)
    (let* ((level (org-current-level))
           (todo (gethash "todo" values))
           (_ (when (and todo (not (member todo org-todo-keywords-1)))
                (org-tasksync--warn-once
                 (cons 'keyword todo)
                 (format "TODO キーワード %s は、この Emacs の org-todo-keywords にありません。見出しはタイトルの一部として表示されます。すべての Emacs で同じ org-todo-keywords を使ってください。" todo))))
           (prio (gethash "priority" values))
           (tags (append (gethash "tags" values)
                         (and archived-tag (list org-archive-tag))))
           (line (concat (make-string level ?*) " "
                         (if todo (concat todo " ") "")
                         (if prio (format "[#%s] " prio) "")
                         (org-tasksync-sanitize-title (gethash "title" values))
                         (if tags (concat " :" (string-join tags ":") ":") ""))))
      (delete-region (line-beginning-position) (line-end-position))
      (insert line)
      (when tags (ignore-errors (org-align-tags))))))

(defun org-tasksync--write-planning (scheduled deadline closed-action closed-time)
  "Rewrite the planning line.  CLOSED-ACTION is keep, add or remove."
  (org-tasksync--ensure-newline-after-heading)
  (save-excursion
    (org-back-to-heading t)
    (forward-line 1)
    (let ((closed nil)
          (indent (if (eq org-adapt-indentation t) (1+ (org-current-level)) 0)))
      (when (looking-at-p org-planning-line-re)
        (save-excursion
          (when (re-search-forward org-closed-time-regexp (line-end-position) t)
            (setq closed (match-string-no-properties 0))))
        (setq indent (current-indentation))
        (delete-region (point) (line-beginning-position 2)))
      (pcase closed-action
        ('remove (setq closed nil))
        ('add (unless closed
                (setq closed (concat org-closed-string " "
                                     (format-time-string "[%Y-%m-%d %a %H:%M]"
                                                         closed-time))))))
      (let ((parts (delq nil (list (and deadline (concat org-deadline-string " "
                                                         (org-tasksync-ts-to-org deadline)))
                                   (and scheduled (concat org-scheduled-string " "
                                                          (org-tasksync-ts-to-org scheduled)))
                                   closed))))
        (when parts
          (insert (make-string indent ?\s) (string-join parts " ") "\n"))))))

(defun org-tasksync--write-properties (new old)
  (dolist (p old)
    (unless (assoc (car p) new) (org-entry-delete nil (car p))))
  (dolist (p new)
    (unless (equal (assoc (car p) old) p)
      (org-entry-put nil (car p) (cdr p)))))

(defun org-tasksync--write-body (body)
  (org-tasksync--ensure-newline-after-heading)
  (save-excursion
    (let* ((r (org-tasksync--body-region))
           (body (org-tasksync-sanitize-body body)))
      (goto-char (car r))
      (unless (bolp) (insert "\n"))
      (let ((beg (point)) (end (+ (cdr r) (- (point) (car r)))))
        (delete-region beg end)
        (unless (string-empty-p body)
          (insert body "\n"))))))

(defun org-tasksync--write-conflict (text label)
  "Insert TEXT as a CONFLICT drawer described by LABEL."
  (org-tasksync--ensure-newline-after-heading)
  (save-excursion
    (org-back-to-heading t)
    (org-end-of-meta-data nil)
    (unless (bolp) (insert "\n"))
    (insert ":CONFLICT:\n- " label "\n"
            (org-tasksync-sanitize-body text)
            "\n:END:\n")))

(defun org-tasksync--write-entry (node entry rendered)
  "Make the heading at point match NODE.  ENTRY is what it contains now.
RENDERED lists the keys of conflicts already written as drawers."
  (let* ((new (org-tasksync-node-values node))
         (get-new (lambda (f) (org-tasksync-node-get node f)))
         (get-old (lambda (f) (if entry (org-tasksync-entry-get entry f)
                                (org-tasksync--normalize f nil))))
         (changed (lambda (f) (not (org-tasksync--same-in-org-p
                                    f (funcall get-new f) (funcall get-old f)))))
         (archived-tag (and (eq org-tasksync-archive-method 'tag) (funcall get-new "archived"))))
    (when (cl-some changed '("title" "todo" "priority" "tags" "archived"))
      (org-tasksync--write-heading-line new archived-tag))
    (when (cl-some changed '("scheduled" "deadline" "todo"))
      (let* ((todo-changed (funcall changed "todo"))
             (now-done (member (funcall get-new "todo") org-done-keywords))
             (action (cond ((not todo-changed) 'keep)
                           ((and now-done org-log-done) 'add)
                           (now-done 'keep)
                           (t 'remove)))
             (todo-op (gethash "todo" (org-tasksync-node-stamps node)))
             (closed-time (and todo-op
                               (cons (org-tasksync--ts-to-ms (org-tasksync-op-ts todo-op)) 1000))))
        (org-tasksync--write-planning (funcall get-new "scheduled") (funcall get-new "deadline")
                                      action closed-time)))
    (when (funcall changed "properties")
      (org-tasksync--write-properties (funcall get-new "properties") (funcall get-old "properties")))
    (when (funcall changed "body")
      (org-tasksync--write-body (funcall get-new "body")))
    (dolist (c (org-tasksync--open-conflicts node))
      (unless (member (plist-get c :key) rendered)
        (org-tasksync--write-conflict
         (plist-get c :value)
         (format "競合で退避した本文（%s, %s）[%s]"
                 (plist-get c :dev) (plist-get c :ts) (plist-get c :key)))))
    (when entry
      (dolist (key (org-tasksync-entry-conflict-keys entry))
        (when (org-tasksync--resolved-p node key)
          (org-tasksync--delete-conflict-drawer key))))))

(defun org-tasksync--delete-conflict-drawer (key)
  "Delete the CONFLICT drawer of KEY from the heading at point."
  (save-excursion
    (org-back-to-heading t)
    (let ((end (save-excursion (outline-next-heading) (point))))
      (while (re-search-forward org-tasksync--conflict-re end t)
        (when (equal (match-string 1) key)
          (let ((beg (match-beginning 0)))
            (when (re-search-forward "^:END:[ \t]*\n?" end t)
              (delete-region beg (point))
              (setq end (save-excursion (outline-next-heading) (point))))
            (goto-char beg)))))))

(defun org-tasksync--cut-subtree ()
  "Delete the subtree at point and return (TEXT . LEVEL)."
  (org-back-to-heading t)
  (let* ((level (org-current-level))
         (beg (point))
         (end (save-excursion (org-end-of-subtree t t)
                              (when (and (eobp) (not (bolp))) (insert "\n"))
                              (point)))
         (text (buffer-substring-no-properties beg end)))
    (delete-region beg end)
    (cons text level)))

(defun org-tasksync--relevel (text from to)
  "TEXT, a subtree whose top heading has level FROM, moved to level TO."
  (if (= from to) text
    (replace-regexp-in-string
     "^\\(\\*+\\)\\([ \t]\\)"
     (lambda (m)
       (let ((n (max 1 (+ (- (match-end 1) (match-beginning 1)) (- to from)))))
         (concat (make-string n ?*) (match-string 2 m))))
     text t t)))

(defun org-tasksync--goto-insertion-point (parent-id)
  "Move point to where a child of PARENT-ID goes in the current buffer.
Return the level for the new heading, or nil when PARENT-ID is not here."
  (widen)
  (cond
   ((null parent-id)
    (goto-char (point-max))
    (unless (bolp) (insert "\n"))
    1)
   ((org-tasksync--goto-id parent-id)
    (let ((level (org-current-level)))
      (org-end-of-subtree t t)
      (unless (bolp) (insert "\n"))
      (org-get-valid-level level 1)))))

(defun org-tasksync--insert-subtree (cut parent-id)
  "Insert CUT, a (TEXT . LEVEL) pair, under PARENT-ID in the current buffer.
Leave point on it and return non-nil, or return nil if the parent is absent."
  (when-let* ((level (org-tasksync--goto-insertion-point parent-id)))
    (let ((start (point)))
      (insert (org-tasksync--relevel (car cut) (cdr cut) level))
      (goto-char start)
      t)))

(defun org-tasksync--insert-new (node parent-id)
  "Insert an empty heading for NODE under PARENT-ID; leave point on it.
Return nil (inserting nothing) when the parent is not in this buffer."
  (org-tasksync--insert-subtree
   (cons (concat "* x\n:PROPERTIES:\n:ID:       " (org-tasksync-node-id node) "\n:END:\n") 1)
   parent-id))

;;;; Archive files

(defun org-tasksync--archive-file ()
  "Archive file for the entry at point (or the buffer), or nil."
  (ignore-errors
    (car (org-archive--compute-location
          (or (org-entry-get nil "ARCHIVE" 'inherit) org-archive-location)))))

(defun org-tasksync--find-in-archives (id files)
  "Find ID in the archive files of FILES.  Return its buffer or nil."
  (cl-loop for f in files
           for archive = (and (file-exists-p f)
                              (ignore-errors
                                (with-current-buffer (org-tasksync--file-buffer f)
                                  (org-tasksync--archive-file))))
           when (and archive (file-exists-p archive))
           do (let ((buf (org-tasksync--file-buffer archive)))
                (when (with-current-buffer buf (save-excursion (org-tasksync--goto-id id)))
                  (cl-return buf)))))

;;;; State cache

(cl-defstruct (org-tasksync-base (:constructor org-tasksync-base--make)
                                 (:copier nil))
  "What this device last wrote into the org files for one heading."
  id parent file
  (values nil :documentation "alist field -> value as org reads it back")
  (written nil :documentation "alist field -> value that was written")
  body-key
  rendered)

(defun org-tasksync-base-get (base field)
  (let ((cell (assoc field (org-tasksync-base-values base))))
    (if cell (cdr cell) (org-tasksync--normalize field nil))))

(defconst org-tasksync--state-file-version 3)

(defun org-tasksync--load-bases ()
  "Load the state file.  Start afresh, as a new writer, when it does not
belong to the current log directory, org directory and device name."
  (let ((data (and (file-readable-p org-tasksync-state-file)
                   (ignore-errors
                     (with-temp-buffer
                       (insert-file-contents org-tasksync-state-file)
                       (read (current-buffer)))))))
    (if (and (equal (plist-get data :version) org-tasksync--state-file-version)
             (equal (plist-get data :directory) (expand-file-name org-tasksync-directory))
             (equal (plist-get data :org-directory) (org-tasksync--org-dir))
             (hash-table-p (plist-get data :entries))
             (stringp (plist-get data :writer))
             (string-prefix-p (concat (org-tasksync--device-name) "@") (plist-get data :writer)))
        (setq org-tasksync--bases (plist-get data :entries)
              org-tasksync--writer-id (plist-get data :writer)
              org-tasksync--last-seq (or (plist-get data :seq) 0))
      (setq org-tasksync--bases (make-hash-table :test 'equal)
            org-tasksync--writer-id (org-tasksync--new-writer)
            org-tasksync--last-seq 0))))

(defun org-tasksync--save-bases ()
  (let ((print-length nil) (print-level nil) (print-circle nil)
        (coding-system-for-write 'utf-8-unix))
    (make-directory (file-name-directory (expand-file-name org-tasksync-state-file)) t)
    (with-temp-file org-tasksync-state-file
      (insert ";; org-tasksync state -*- mode: lisp-data -*-\n")
      (prin1 (list :version org-tasksync--state-file-version
                   :directory (expand-file-name org-tasksync-directory)
                   :org-directory (org-tasksync--org-dir)
                   :writer org-tasksync--writer-id
                   :seq org-tasksync--last-seq
                   :entries org-tasksync--bases)
             (current-buffer)))))

(defun org-tasksync--record-base (state id &optional shown)
  "Record in the cache that the org files now show ID as in STATE.
SHOWN is the entry read back from the org file after writing, or
`:hidden' when ID is not in the org files (it is recorded as archived,
so that it does not look deleted later).  Org may
read a heading differently from what was written (a title that starts
with a TODO keyword, an unknown keyword, a body starting with a drawer);
comparing later edits with SHOWN keeps that from looking like an edit."
  (let* ((node (org-tasksync--node state id))
         (written (cl-loop for f in org-tasksync-fields
                           collect (cons f (org-tasksync-node-get node f)))))
    (puthash id
             (org-tasksync-base--make
              :id id
              :parent (org-tasksync-effective-parent state id)
              :file (org-tasksync-effective-file state id)
              :values (cond ((org-tasksync-entry-p shown)
                             (cl-loop for f in org-tasksync-fields
                                      collect (cons f (org-tasksync-entry-get shown f))))
                            ((eq shown :hidden)
                             (cons (cons "archived" t) (assoc-delete-all "archived" (copy-alist written))))
                            (t written))
              :written written
              :body-key (org-tasksync--body-key node)
              :rendered (mapcar (lambda (c) (plist-get c :key))
                                (org-tasksync-node-conflicts node)))
             org-tasksync--bases)))

;;;; Synchronization

(defun org-tasksync--configured-files ()
  (mapcar #'expand-file-name
          (or org-tasksync-files (org-agenda-files t))))

(defun org-tasksync--file-buffer (file)
  (let ((buf (find-buffer-visiting file)))
    ;; A file changed on disk behind an unmodified buffer: read it again.
    (when (and buf (not (buffer-modified-p buf)) (file-exists-p file)
               (not (verify-visited-file-modtime buf)))
      (with-current-buffer buf (revert-buffer t t t))))
  (or (find-buffer-visiting file)
      (let ((org-inhibit-startup t))
        (find-file-noselect file))))

(cl-defstruct (org-tasksync--run (:constructor org-tasksync--run-make) (:copier nil))
  "Working data of one `org-tasksync-sync-local'."
  state                 ; merged state
  (entries (make-hash-table :test 'equal)) ; id -> entry read from org
  entry-list            ; the same entries, in document order
  deferred              ; relative files skipped because of unsaved changes
  missing               ; relative files known to the cache but deleted
  buffers               ; (BUFFER . RELFILE) of the files that were read
  keywords              ; this device's TODO keywords
  (adopted (make-hash-table :test 'equal)) ; id -> local body replaced by the merged state
  touched               ; buffers to save
  held                  ; non-nil when local changes were held back (bulk)
  (duplicates 0)        ; headings that got a new ID
  (waiting 0))          ; headings that could not be placed yet

(defun org-tasksync--touch (run buf)
  "Have BUF saved at the end of RUN."
  (push buf (org-tasksync--run-touched run)))

;;;;; Step 2: reading the org files

(defun org-tasksync--org-buffer-files ()
  "Files of the org buffers in the org directory, saved or not.
A buffer for a file not saved yet may hold a heading cut from another
file: leaving it out would make that heading look deleted."
  (cl-loop for buf in (buffer-list)
           for file = (buffer-file-name buf)
           when (and file (with-current-buffer buf (derived-mode-p 'org-mode))
                     (file-in-directory-p file (org-tasksync--org-dir)))
           collect (expand-file-name file)))

(defun org-tasksync--candidate-files (state)
  (delete-dups
   (append (org-tasksync--configured-files)
           (org-tasksync--org-buffer-files)
           (cl-loop for id being the hash-keys of (org-tasksync-state-nodes state)
                    when (and (org-tasksync--created-p state id)
                              (not (org-tasksync--internal-id-p id))
                              (not (org-tasksync-effectively-archived-p state id)))
                    collect (org-tasksync--absolute (org-tasksync-effective-file state id)))
           (cl-loop for base being the hash-values of org-tasksync--bases
                    collect (org-tasksync--absolute (org-tasksync-base-file base)))
           (list (org-tasksync--absolute org-tasksync-inbox-file)))))

(defun org-tasksync--files-to-read (state)
  "Absolute names of the org files this sync looks at.
Files outside the org directory, and archive files of the others, are
left out (protocol §3.1)."
  (let* ((files (cl-remove-if-not
                 (lambda (f) (org-tasksync-valid-file-p (org-tasksync--relative f)))
                 (org-tasksync--candidate-files state)))
         (archives (delq nil (mapcar (lambda (f)
                                       (and (file-exists-p f)
                                            (let ((a (with-current-buffer (org-tasksync--file-buffer f)
                                                       (org-tasksync--archive-file))))
                                              (and a (expand-file-name a)))))
                                     files))))
    (cl-remove-if (lambda (f) (member f archives)) files)))

(defun org-tasksync--known-files ()
  "Relative names of the files the cache has headings in."
  (delete-dups (cl-loop for base being the hash-values of org-tasksync--bases
                        collect (org-tasksync-base-file base))))

(defun org-tasksync--buffer-keywords ()
  "TODO keywords of the current buffer, as (:active LIST :done LIST)."
  (list :active (cl-set-difference org-todo-keywords-1 org-done-keywords :test #'equal)
        :done org-done-keywords))

(defun org-tasksync--merge-keywords (a b)
  ;; `append' with a final nil copies B too: `delete-dups' must not modify
  ;; a buffer's `org-done-keywords'.
  (list :active (delete-dups (append (plist-get a :active) (plist-get b :active) nil))
        :done (delete-dups (append (plist-get a :done) (plist-get b :done) nil))))

(defun org-tasksync--read-file (run file)
  "Read FILE into RUN, unless its buffer has unsaved changes."
  (with-current-buffer (org-tasksync--file-buffer file)
    (let ((rel (org-tasksync--relative file)))
      (if (buffer-modified-p)
          (push rel (org-tasksync--run-deferred run))
        ;; A buffer not modified since its last parse has all its IDs.
        (unless (and org-tasksync--parsed
                     (= (car org-tasksync--parsed) (buffer-chars-modified-tick)))
          (let ((tick (buffer-modified-tick)))
            (org-tasksync--ensure-ids)
            ;; Save now: the creates written next carry these IDs, and a
            ;; crash before saving would give the headings other IDs later.
            (unless (= tick (buffer-modified-tick))
              (let ((before-save-hook nil)) (save-buffer)))))
        (push (cons (current-buffer) rel) (org-tasksync--run-buffers run))
        (setf (org-tasksync--run-keywords run)
              (org-tasksync--merge-keywords (org-tasksync--run-keywords run)
                                            (org-tasksync--buffer-keywords)))))))

(defun org-tasksync--guard-missing (run known)
  "Forget the missing files of RUN when they look like a setting problem.
All KNOWN files gone, or several and half of them at once, more likely
means a wrong org directory or an unmounted disk than deletion.  The
files are then written again from the logs."
  (let ((n (length (org-tasksync--run-missing run)))
        (k (length known)))
    (unless (and (< n k) (or (= n 1) (< (* 2 n) k)))
      (setf (org-tasksync--run-missing run) nil))))

(defun org-tasksync--entries-of (run)
  "Entries of the buffers RUN read, in document order."
  (cl-loop for (buf . rel) in (org-tasksync--run-buffers run)
           append (with-current-buffer buf (org-tasksync--parse-buffer rel))))

(defun org-tasksync--resolve-duplicates (run)
  "Give copied IDs new values, when the buffers RUN read contain some."
  (let ((seen (make-hash-table :test 'equal)))
    (when (cl-some (lambda (e)
                     (let ((id (org-tasksync-entry-id e)))
                       (prog1 (gethash id seen) (puthash id t seen))))
                   (org-tasksync--entries-of run))
      (setf (org-tasksync--run-duplicates run)
            (org-tasksync--fix-duplicate-ids (org-tasksync--run-buffers run)))
      (dolist (b (org-tasksync--run-buffers run))
        (org-tasksync--touch run (car b))))))

(defun org-tasksync--collect (run)
  "Read the org files into RUN.  Buffers with unsaved changes are skipped."
  (let ((known (org-tasksync--known-files)))
    (dolist (file (org-tasksync--files-to-read (org-tasksync--run-state run)))
      (if (or (file-exists-p file) (find-buffer-visiting file))
          (org-tasksync--read-file run file)
        (let ((rel (org-tasksync--relative file)))
          (when (member rel known)
            (push rel (org-tasksync--run-missing run))))))
    (org-tasksync--guard-missing run known)
    (setf (org-tasksync--run-buffers run) (nreverse (org-tasksync--run-buffers run)))
    (org-tasksync--resolve-duplicates run)
    (dolist (e (org-tasksync--entries-of run))
      (let ((id (org-tasksync-entry-id e)))
        (unless (gethash id (org-tasksync--run-entries run))
          (puthash id e (org-tasksync--run-entries run))
          (push e (org-tasksync--run-entry-list run)))))
    (setf (org-tasksync--run-entry-list run) (nreverse (org-tasksync--run-entry-list run)))
    ;; A new device may have no org file yet; the global setting applies.
    (unless (org-tasksync--run-keywords run)
      (with-temp-buffer
        (let ((org-inhibit-startup t)) (org-mode))
        (setf (org-tasksync--run-keywords run)
              (org-tasksync--merge-keywords nil (org-tasksync--buffer-keywords)))))))

;;;;; Step 3: local edits

(defun org-tasksync--make-op (kind id &rest props)
  (apply #'org-tasksync-op--make :op kind :id id props))

(defun org-tasksync--field-ops (id entry base node)
  "`set' operations for the fields of ENTRY edited since BASE was written.
A field counts as edited when it differs from what org read back after
writing, and from the merged state (otherwise the edit is known already)."
  (cl-loop for f in org-tasksync-fields
           for v = (org-tasksync-entry-get entry f)
           unless (or (org-tasksync--same-in-org-p f v (org-tasksync-base-get base f))
                      (org-tasksync--same-in-org-p f v (org-tasksync-node-get node f)))
           collect (org-tasksync--make-op
                    "set" id :field f :value v
                    :base (and (equal f "body") (org-tasksync-base-body-key base)))))

(defun org-tasksync--resolve-ops (id entry base node)
  "Operations for the CONFLICT drawers written for BASE and deleted since."
  (cl-loop for key in (org-tasksync-base-rendered base)
           unless (or (member key (org-tasksync-entry-conflict-keys entry))
                      (org-tasksync--resolved-p node key)
                      (not (cl-find key (org-tasksync-node-conflicts node)
                                    :key (lambda (c) (plist-get c :key)) :test #'equal)))
           collect (org-tasksync--make-op "set" id :field (org-tasksync--conflict-field key)
                                          :value "resolved")))

(defun org-tasksync--move-ops (state id entry base)
  "A `move' operation if ENTRY was moved since BASE was written."
  (let* ((parent (org-tasksync-entry-parent entry))
         (file (org-tasksync-entry-file entry))
         ;; The file only matters for headings without a parent (§3.1).
         (at (lambda (p f) (and (equal parent p) (or parent (equal file f))))))
    (unless (or (funcall at (org-tasksync-base-parent base) (org-tasksync-base-file base))
                (funcall at (org-tasksync-effective-parent state id)
                         (org-tasksync-effective-file state id)))
      (list (org-tasksync--make-op "move" id :parent parent :file file)))))

(defun org-tasksync--diff-entry (run entry base node)
  "Operations for the local edits of ENTRY.
BASE is what this device last wrote for the same id (or nil) and NODE
the merged state of the id (or nil)."
  (let ((id (org-tasksync-entry-id entry)))
    (cond
     ((not (and node (org-tasksync-node-created node)))
      (list (org-tasksync--make-op
             "create" id
             :parent (org-tasksync-entry-parent entry)
             :file (org-tasksync-entry-file entry)
             :fields (cl-loop for f in org-tasksync-fields
                              collect (cons f (org-tasksync-entry-get entry f))))))
     ;; Nothing to compare with (a new device, a deleted cache): the merged
     ;; state wins, and a different local body is kept in a local drawer.
     ((or (null base) (eq org-tasksync--bulk-decision 'discard))
      (let ((local (org-tasksync-entry-get entry "body")))
        (unless (or (string-empty-p local)
                    (org-tasksync--same-in-org-p "body" local (org-tasksync-node-get node "body")))
          (puthash id local (org-tasksync--run-adopted run))))
      nil)
     (t
      (append (org-tasksync--field-ops id entry base node)
              (org-tasksync--resolve-ops id entry base node)
              (org-tasksync--move-ops (org-tasksync--run-state run) id entry base))))))

(defun org-tasksync--moved-away-with-ancestor-p (id entries)
  "Non-nil if ID left the org files inside an archived ancestor's subtree.
That ancestor was archived when last written and is not in ENTRIES
either, as after `org-archive-subtree'.  An ancestor archived with the
ARCHIVE tag stays in place, so a child missing below it was deleted."
  (let ((seen nil)
        (p (let ((b (gethash id org-tasksync--bases))) (and b (org-tasksync-base-parent b)))))
    (catch 'done
      (while (and p (not (member p seen)))
        (push p seen)
        (let ((b (gethash p org-tasksync--bases)))
          (unless b (throw 'done nil))
          (when (and (org-tasksync-base-get b "archived") (not (gethash p entries)))
            (throw 'done t))
          (setq p (org-tasksync-base-parent b))))
      nil)))

(defun org-tasksync--vanished-ops (run)
  "Archive operations for headings that disappeared from the org files.
A heading disappears when it is deleted, moved out by
`org-archive-subtree', or its file is deleted.  Nothing counts as gone
while a buffer has unsaved changes: a heading cut from one file may be
waiting there to be saved."
  (unless (org-tasksync--run-deferred run)
    (let ((state (org-tasksync--run-state run))
          (gone (append (mapcar #'cdr (org-tasksync--run-buffers run))
                        (org-tasksync--run-missing run)))
          vanished)
      (maphash (lambda (id base)
                 (when (and (not (gethash id (org-tasksync--run-entries run)))
                            (member (org-tasksync-base-file base) gone)
                            (not (org-tasksync-base-get base "archived"))
                            (org-tasksync--created-p state id)
                            (not (org-tasksync-node-get (org-tasksync--node state id) "archived"))
                            ;; Moved away inside an archived subtree, not deleted.
                            (not (org-tasksync--moved-away-with-ancestor-p
                                  id (org-tasksync--run-entries run))))
                   (push id vanished)))
               org-tasksync--bases)
      ;; Archiving the topmost heading is enough: it covers its subtree.
      (cl-loop for id in vanished
               unless (member (org-tasksync-base-parent (gethash id org-tasksync--bases)) vanished)
               collect (org-tasksync--make-op "set" id :field "archived" :value t)))))

(defun org-tasksync--keyword-ops (run)
  "An operation for this device's TODO keywords, when other devices need it.
It is written when the keywords change, and every 30 days so that the
configuration does not expire on the other devices (protocol §3.3)."
  (let* ((kw (org-tasksync--run-keywords run))
         (node (org-tasksync--node (org-tasksync--run-state run) (org-tasksync--config-id)))
         (op (and node (gethash "keywords" (org-tasksync-node-stamps node)))))
    (unless (and op (equal kw (org-tasksync-node-get node "keywords"))
                 (< (- (org-tasksync--now-ms) (org-tasksync--ts-to-ms (org-tasksync-op-ts op)))
                    (* 30 24 3600 1000)))
      (list (org-tasksync--make-op "set" (org-tasksync--config-id)
                                   :field "keywords" :value kw)))))

(defun org-tasksync--local-ops (run)
  "Operations for everything edited locally since the last sync."
  (let ((state (org-tasksync--run-state run)))
    (append (org-tasksync--keyword-ops run)
            (cl-loop for e in (org-tasksync--run-entry-list run)
                     for id = (org-tasksync-entry-id e)
                     append (org-tasksync--diff-entry run e (gethash id org-tasksync--bases)
                                                      (org-tasksync--node state id)))
            (org-tasksync--vanished-ops run))))

(defun org-tasksync--stamp-ops (ops all-ops state)
  "Give OPS this device's writer id, sequence numbers and timestamps.
ALL-OPS are the ops in the logs and STATE their merged state."
  (let* ((writer (org-tasksync--writer))
         (seq (max org-tasksync--last-seq
                   (gethash writer (org-tasksync-state-coverage state) 0)
                   (or (cl-loop for op in all-ops
                                when (equal (org-tasksync-op-dev op) writer)
                                maximize (org-tasksync-op-seq op))
                       0)))
         (ms (max (org-tasksync--now-ms)
                  (1+ (org-tasksync--ts-to-ms (org-tasksync-state-max-ts state))))))
    (dolist (op ops)
      (setf (org-tasksync-op-seq op) (cl-incf seq)
            (org-tasksync-op-dev op) writer
            (org-tasksync-op-ts op) (org-tasksync--ms-to-ts ms))
      (cl-incf ms))
    (setq org-tasksync--last-seq seq)
    ops))

;;;;; Step 4: writing the merged state

(defun org-tasksync--ids-to-write (state)
  "Created headings, parents before children, siblings in creation order."
  (let ((ids (cl-loop for id being the hash-keys of (org-tasksync-state-nodes state)
                      when (and (org-tasksync--created-p state id)
                                (not (org-tasksync--internal-id-p id)))
                      collect (list id (length (org-tasksync--ancestors state id))
                                    (org-tasksync-node-created-op (org-tasksync--node state id))))))
    (mapcar #'car
            (sort ids (lambda (a b)
                        (cond ((/= (nth 1 a) (nth 1 b)) (< (nth 1 a) (nth 1 b)))
                              ((not (eq (nth 2 a) (nth 2 b))) (org-tasksync--op< (nth 2 a) (nth 2 b)))
                              (t (string< (car a) (car b)))))))))

(defun org-tasksync--rendered (id)
  "Keys of the conflicts of ID already written as CONFLICT drawers."
  (let ((base (gethash id org-tasksync--bases)))
    (and base (org-tasksync-base-rendered base))))

(defun org-tasksync--base-current-p (id node entry)
  "Non-nil if the cache records NODE as written for ID, and ENTRY as read back."
  (let ((base (gethash id org-tasksync--bases)))
    (and base (org-tasksync-base-written base)
         (equal (org-tasksync-base-parent base) (org-tasksync-entry-parent entry))
         (equal (org-tasksync-base-file base) (org-tasksync-entry-file entry))
         (equal (org-tasksync-base-body-key base) (org-tasksync--body-key node))
         ;; Each side holds values of the same origin: plain `equal' is enough.
         (cl-every (lambda (cell) (equal (cdr cell) (org-tasksync-node-get node (car cell))))
                   (org-tasksync-base-written base))
         (cl-every (lambda (cell) (equal (cdr cell) (org-tasksync-entry-get entry (car cell))))
                   (org-tasksync-base-values base)))))

(defun org-tasksync--shown-as-merged-p (run id entry cached)
  "Non-nil if ENTRY already shows ID as the merged state wants it.
The values match when ENTRY has the merged values, or when CACHED says
the merged values were written last time and ENTRY is what org read back."
  (let ((state (org-tasksync--run-state run))
        (node (org-tasksync--node (org-tasksync--run-state run) id))
        (rendered (org-tasksync--rendered id)))
    (and (equal (org-tasksync-entry-parent entry) (org-tasksync-effective-parent state id))
         (equal (org-tasksync-entry-file entry) (org-tasksync-effective-file state id))
         (not (and (org-tasksync-node-get node "archived")
                   (eq org-tasksync-archive-method 'move)))
         (not (gethash id (org-tasksync--run-adopted run)))
         (cl-every (lambda (c) (member (plist-get c :key) rendered))
                   (org-tasksync--open-conflicts node))
         (not (cl-some (lambda (key) (org-tasksync--resolved-p node key))
                       (org-tasksync-entry-conflict-keys entry)))
         (or cached
             (cl-every (lambda (f) (org-tasksync--same-in-org-p
                                    f (org-tasksync-node-get node f) (org-tasksync-entry-get entry f)))
                       org-tasksync-fields)))))

(defun org-tasksync--read-back (buf id file)
  "The entry of ID as org reads it in BUF now, or `:written' if not found."
  (with-current-buffer buf
    (if (org-tasksync--goto-id id) (org-tasksync--read-entry file) :written)))

(defun org-tasksync--move-into-place (run id entry target parent)
  "Make the heading of ID a child of PARENT (nil: top level) in buffer TARGET.
ENTRY tells where it was when the files were read; a moved ancestor may
have carried it to TARGET since.  Return t when it is in place, or nil,
leaving it where it was, when it is not found or PARENT is not in TARGET
\(yet)."
  (when-let* ((here (cl-find-if (lambda (b) (with-current-buffer b (org-tasksync--goto-id id)))
                                (delete-dups
                                 (list target (org-tasksync--file-buffer
                                               (org-tasksync--absolute
                                                (org-tasksync-entry-file entry))))))))
    (with-current-buffer here
      (org-tasksync--goto-id id)
      (or (and (eq here target) (equal (org-tasksync--parent-id) parent))
          (let ((cut (org-tasksync--cut-subtree)))
            (org-tasksync--touch run here)
            (org-tasksync--touch run target)
            (or (with-current-buffer target (org-tasksync--insert-subtree cut parent))
                (progn (org-tasksync--insert-subtree cut (org-tasksync-entry-parent entry))
                       nil)))))))

(defun org-tasksync--archive-by-moving (run id buf)
  "Move the subtree of ID in BUF with `org-archive-subtree'."
  (with-current-buffer buf
    (org-tasksync--goto-id id)
    (let ((archive (org-tasksync--archive-file)))
      (org-archive-subtree)
      (when archive (org-tasksync--touch run (org-tasksync--file-buffer archive))))
    (org-tasksync--touch run buf))
  :hidden)

(defun org-tasksync--update-present (run id entry)
  "Move the heading of ID, read as ENTRY, where it belongs and update it.
Return what `org-tasksync--apply-node' returns."
  (let* ((state (org-tasksync--run-state run))
         (node (org-tasksync--node state id))
         (file (org-tasksync-effective-file state id))
         (deferred (org-tasksync--run-deferred run))
         (target (and (not (member (org-tasksync-entry-file entry) deferred))
                      (not (member file deferred))
                      (org-tasksync--file-buffer (org-tasksync--absolute file)))))
    (when (and target (org-tasksync--move-into-place
                       run id entry target (org-tasksync-effective-parent state id)))
      (with-current-buffer target
        (org-tasksync--goto-id id)
        (let ((tick (buffer-modified-tick)))
          (org-tasksync--write-entry node entry (org-tasksync--rendered id))
          (org-tasksync--write-adopted run id)
          (unless (= tick (buffer-modified-tick)) (org-tasksync--touch run target))))
      (if (and (org-tasksync-node-get node "archived") (eq org-tasksync-archive-method 'move))
          (org-tasksync--archive-by-moving run id target)
        (org-tasksync--read-back target id file)))))

(defun org-tasksync--bring-back (run id target)
  "Move the subtree of ID from an archive file into buffer TARGET.
Return `:placed', `:waiting' when its parent is not in TARGET (the
subtree stays in the archive file), or `:absent' when it is in no
archive file."
  (let* ((state (org-tasksync--run-state run))
         (from (org-tasksync--find-in-archives
                id (mapcar (lambda (b) (org-tasksync--absolute (cdr b)))
                           (org-tasksync--run-buffers run)))))
    (if (not from)
        :absent
      (let ((cut (with-current-buffer from
                   (org-tasksync--goto-id id)
                   (org-tasksync--cut-subtree))))
        (org-tasksync--touch run from)
        (if (with-current-buffer target
              (org-tasksync--insert-subtree cut (org-tasksync-effective-parent state id)))
            (with-current-buffer target
              (org-tasksync--write-entry (org-tasksync--node state id)
                                         (org-tasksync--read-entry
                                          (org-tasksync-effective-file state id))
                                         (org-tasksync--rendered id))
              :placed)
          (with-current-buffer from
            (goto-char (point-max))
            (org-tasksync--insert-subtree cut nil))
          :waiting)))))

(defun org-tasksync--place-absent (run id)
  "Put the heading of ID, missing from the org files, where it belongs.
Return what `org-tasksync--apply-node' returns."
  (let* ((state (org-tasksync--run-state run))
         (node (org-tasksync--node state id))
         (base (gethash id org-tasksync--bases))
         (file (org-tasksync-effective-file state id))
         (deferred (org-tasksync--run-deferred run)))
    (unless (or (member file deferred)
                ;; Gone from the org files, maybe cut to be pasted into a
                ;; buffer not saved yet: wait for that buffer.
                (and deferred base (not (org-tasksync-base-get base "archived"))))
      (let* ((target (org-tasksync--file-buffer (org-tasksync--absolute file)))
             (placed
              (cond
               ;; Carried here already, inside an ancestor brought back.
               ((with-current-buffer target (org-tasksync--goto-id id))
                (with-current-buffer target
                  (org-tasksync--write-entry node (org-tasksync--read-entry file)
                                             (org-tasksync--rendered id)))
                t)
               (t
                (pcase (if (and base (org-tasksync-base-get base "archived"))
                           (org-tasksync--bring-back run id target)
                         :absent)
                  (:placed t)
                  (:waiting nil)
                  (:absent (with-current-buffer target
                             (when (org-tasksync--insert-new node (org-tasksync-effective-parent state id))
                               (org-tasksync--write-entry node nil nil)
                               t))))))))
        (when placed
          (org-tasksync--touch run target)
          (org-tasksync--read-back target id file))))))

(defun org-tasksync--in-deferred-file-p (run id)
  "Non-nil if the heading of ID was last written to a file skipped by RUN."
  (let ((base (gethash id org-tasksync--bases)))
    (and base (member (org-tasksync-base-file base) (org-tasksync--run-deferred run)))))

(defun org-tasksync--apply-node (run id)
  "Write the merged state of ID into the org files.  Return one of:
  `:unchanged'   neither the org files nor the cache need a change,
  an entry       what org reads after writing (for the cache),
  `:written'     the merged values were written but cannot be read back,
  `:hidden'      ID is archived and no longer in the org files,
  nil            it cannot be written yet (a buffer with unsaved changes,
                 or a parent not placed yet)."
  (let* ((state (org-tasksync--run-state run))
         (entry (gethash id (org-tasksync--run-entries run)))
         (cached (and entry (org-tasksync--base-current-p
                             id (org-tasksync--node state id) entry))))
    (cond
     ((and entry (org-tasksync--shown-as-merged-p run id entry cached))
      (if cached :unchanged entry))
     (entry (org-tasksync--update-present run id entry))
     ;; Its file has unsaved changes: the heading there was not read, and
     ;; its base must stay as it is until it can be compared again.
     ((org-tasksync--in-deferred-file-p run id) nil)
     ;; Not shown and not in the org files.  A heading written before (it
     ;; was deleted or moved to an archive file) is recorded as archived; one
     ;; never written gets no base, or it would look deleted once unarchived.
     ((org-tasksync-effectively-archived-p state id)
      (if (gethash id org-tasksync--bases) :hidden :unchanged))
     (t (org-tasksync--place-absent run id)))))

(defun org-tasksync--write-adopted (run id)
  "Keep the local body that the merged state replaced, as a local drawer."
  (when-let* ((body (gethash id (org-tasksync--run-adopted run))))
    (org-tasksync--write-conflict
     body (format "同期の記録がない時の手元の本文（%s）" (format-time-string "%F %R")))))

(defun org-tasksync--apply (run)
  "Write the merged state into the org files and record it in the cache."
  (let ((state (org-tasksync--run-state run)))
    (dolist (id (org-tasksync--ids-to-write state))
      (pcase (org-tasksync--apply-node run id)
        (:unchanged)
        (:written (org-tasksync--record-base state id))
        (:hidden (org-tasksync--record-base state id :hidden))
        ('nil (cl-incf (org-tasksync--run-waiting run)))
        (shown (org-tasksync--record-base state id shown))))))

(defun org-tasksync--save-touched (run)
  (dolist (buf (delete-dups (org-tasksync--run-touched run)))
    (when (and (buffer-live-p buf) (buffer-modified-p buf) (buffer-file-name buf))
      (with-current-buffer buf
        (let ((before-save-hook nil))
          (save-buffer))))))

;;;;; The whole sync

(defun org-tasksync-sync-local ()
  "Exchange changes between the org files and the logs on disk.
Return the number of local changes recorded."
  (interactive)
  (unless org-tasksync-directory
    (user-error "Set `org-tasksync-directory' first"))
  (org-tasksync--device-name)
  (unless org-tasksync--bases (org-tasksync--load-bases))
  (let* ((org-tasksync--applying t)
         ;; Step 1.
         (snapshots (org-tasksync--snapshot-state))
         (coverage (org-tasksync-state-coverage snapshots))
         (logs (org-tasksync--read-logs coverage))
         (all-ops (cl-loop for log in logs append (org-tasksync--log-ops log)))
         (uncovered (cl-count-if-not (lambda (op) (org-tasksync--covered-p coverage op)) all-ops))
         (run (org-tasksync--run-make :state (org-tasksync-reduce all-ops snapshots)))
         local-ops)
    (org-tasksync--delete-covered-logs coverage)
    ;; Org checks the structure around folded text after each change and
    ;; can fail on the edits made here (a folded heading at the start of a
    ;; buffer signals beginning-of-buffer); those checks are for typing.
    (org-fold-core-ignore-fragility-checks
      (org-tasksync--collect run))
    (setq local-ops (org-tasksync--local-ops run))
    (when (org-tasksync--hold-bulk-p local-ops)
      (setq local-ops nil)
      (setf (org-tasksync--run-held run) t))
    (when local-ops
      (org-tasksync--stamp-ops local-ops all-ops (org-tasksync--run-state run))
      (org-tasksync--append-ops local-ops)
      (org-tasksync-reduce local-ops (org-tasksync--run-state run)))
    ;; Held changes stay in the org files until the user decides.
    (unless (org-tasksync--run-held run)
      (org-fold-core-ignore-fragility-checks
        (org-tasksync--apply run))
      (org-tasksync--save-touched run)
      (org-tasksync--save-bases)
      (when (org-tasksync--run-touched run) (org-tasksync--redo-agendas)))
    (setq org-tasksync--bulk-decision nil)
    (setq org-tasksync--last-sync (current-time)
          org-tasksync--last-error nil
          org-tasksync--last-report (org-tasksync--report run logs (length local-ops)))
    (when (> (plist-get org-tasksync--last-report :unsupported) 0)
      (org-tasksync--warn-once
       'unsupported
       "このパッケージより新しい形式で書かれたログの行があり、それらを読み飛ばしています。org-tasksync を更新してください。"))
    (when (or org-tasksync-verbose (called-interactively-p 'interactive))
      (message "org-tasksync: %s" (org-tasksync--report-summary)))
    (when (and org-tasksync-compact-threshold
               (>= (+ uncovered (length local-ops)) org-tasksync-compact-threshold))
      (condition-case err
          (org-tasksync-compact)
        (user-error (org-tasksync--warn-once 'compact (error-message-string err)))))
    (length local-ops)))

(defun org-tasksync--hold-bulk-p (ops)
  "Non-nil if OPS change too many headings to record without asking."
  (and org-tasksync-bulk-limit
       (not (eq org-tasksync--bulk-decision 'accept))
       (let ((ids (delete-dups (cl-loop for op in ops
                                        unless (or (equal (org-tasksync-op-op op) "create")
                                                   (org-tasksync--internal-id-p (org-tasksync-op-id op)))
                                        collect (org-tasksync-op-id op)))))
         (when (> (length ids) org-tasksync-bulk-limit)
           (display-warning
            'org-tasksync
            (format "%d 件の見出しの変更を記録せずに止めました。org ファイルを古い版に戻した場合などは、送ると他の端末の新しい変更を巻き戻します。送るなら M-x org-tasksync-accept-bulk-changes、ログの内容で org ファイルを書き直すなら M-x org-tasksync-discard-local-changes を実行してください。"
                    (length ids)))
           t))))

(defun org-tasksync-accept-bulk-changes ()
  "Record the local changes the last sync held back, and sync."
  (interactive)
  (setq org-tasksync--bulk-decision 'accept)
  (org-tasksync-sync))

(defun org-tasksync-discard-local-changes ()
  "Write the merged state over the local changes held back, and sync.
Bodies that differ are kept in CONFLICT drawers."
  (interactive)
  (setq org-tasksync--bulk-decision 'discard)
  (org-tasksync-sync))

(defun org-tasksync--warn-once (key message)
  (unless (member key org-tasksync--warned)
    (push key org-tasksync--warned)
    (display-warning 'org-tasksync message)))

(declare-function org-agenda-redo "org-agenda" (&optional all))

(defun org-tasksync--redo-agendas ()
  "Rebuild the open agenda views, which do not see changed files by themselves."
  (dolist (buf (buffer-list))
    (with-current-buffer buf
      (when (derived-mode-p 'org-agenda-mode)
        (ignore-errors (org-agenda-redo t))))))

(defun org-tasksync--report (run logs recorded)
  "Plist describing a sync, for `org-tasksync-status'."
  (let ((state (org-tasksync--run-state run)))
    (list :recorded recorded
          :deferred (org-tasksync--run-deferred run)
          :duplicates (org-tasksync--run-duplicates run)
          :waiting (org-tasksync--run-waiting run)
          :undecryptable (apply #'+ (mapcar #'org-tasksync--log-undecryptable logs))
          :unsupported (apply #'+ (mapcar #'org-tasksync--log-unsupported logs))
          :invalid (+ (apply #'+ (mapcar #'org-tasksync--log-invalid logs))
                      (org-tasksync-state-conflicting state))
          :held (org-tasksync--run-held run)
          :future (> (org-tasksync--ts-to-ms (org-tasksync-state-max-ts state))
                     (+ (org-tasksync--now-ms) (* 24 3600 1000))))))

(defun org-tasksync--report-summary ()
  (let ((r org-tasksync--last-report))
    (string-join
     (delq nil
           (list (if (plist-get r :held)
                     "多数の変更があったため記録せずに止めました"
                   (format "手元の変更 %d 件を記録" (plist-get r :recorded)))
                 (and (plist-get r :deferred)
                      (format "未保存のため保留: %s" (string-join (plist-get r :deferred) " ")))
                 (and (> (plist-get r :duplicates) 0)
                      (format "重複した ID を %d 件振り直し" (plist-get r :duplicates)))
                 (and (> (plist-get r :waiting) 0)
                      (format "まだ書き込めない見出し %d 件" (plist-get r :waiting)))
                 (and (> (plist-get r :undecryptable) 0)
                      (format "復号できない行 %d 件（鍵を確認）" (plist-get r :undecryptable)))
                 (and (> (plist-get r :unsupported) 0)
                      (format "対応していない形式の行 %d 件（新しい版の端末がある？）"
                              (plist-get r :unsupported)))
                 (and (> (plist-get r :invalid) 0)
                      (format "不正な行 %d 件" (plist-get r :invalid)))
                 (and (plist-get r :future)
                      "時計が 1 日以上先に進んだ端末の操作があります")))
     "、")))

;;;; Git transport

(defconst org-tasksync--git-script "
set -u
git add -A -- \"log/$ORG_TASKSYNC_WRITER.*\" 2>/dev/null || :
git diff --cached --quiet || git commit -q -m \"org-tasksync: $ORG_TASKSYNC_WRITER\" || exit 1
for i in 1 2 3; do
  if git rev-parse --abbrev-ref --symbolic-full-name '@{u}' >/dev/null 2>&1; then
    git pull -q --rebase --autostash || { git rebase --abort >/dev/null 2>&1; exit 1; }
    [ -z \"$(git log '@{u}..' --oneline)\" ] && exit 0
    git push -q && exit 0
  else
    git push -q -u origin HEAD && exit 0
    exit 1
  fi
done
exit 1
")

(defconst org-tasksync--git-buffer "*org-tasksync-git*")

(defun org-tasksync--git (callback)
  "Commit, pull and push the log repository, then call CALLBACK with success."
  (if (process-live-p org-tasksync--git-process)
      (funcall callback nil)
    (let* ((default-directory (file-name-as-directory (expand-file-name org-tasksync-directory)))
           (process-environment (append (list (concat "ORG_TASKSYNC_WRITER=" (org-tasksync--writer))
                                              (concat "GIT=" org-tasksync-git-program)
                                              "GIT_TERMINAL_PROMPT=0")
                                        process-environment))
           (buf (get-buffer-create org-tasksync--git-buffer)))
      (with-current-buffer buf (erase-buffer))
      (setq org-tasksync--git-process
            (make-process
             :name "org-tasksync-git"
             :buffer buf
             :command (list "sh" "-c" (concat "git() { command \"$GIT\" \"$@\"; }\n"
                                              org-tasksync--git-script))
             :noquery t
             :sentinel
             (lambda (proc _event)
               (unless (process-live-p proc)
                 (let ((ok (zerop (process-exit-status proc))))
                   (unless ok
                     (setq org-tasksync--last-error
                           (with-current-buffer (process-buffer proc)
                             (string-trim (buffer-string))))
                     (message "org-tasksync: git に失敗しました（%s を参照）"
                              org-tasksync--git-buffer))
                   (funcall callback ok)))))))))

;;;; Commands and mode

(defun org-tasksync--safe (fn)
  (condition-case err
      (funcall fn)
    (error
     (setq org-tasksync--last-error (error-message-string err))
     (message "org-tasksync: %s" org-tasksync--last-error)
     nil)))

;;;###autoload
(defun org-tasksync--save-synced-buffers ()
  "Save synced org buffers with unsaved changes (`org-tasksync-save-buffers')."
  (let ((typing (and (null this-command) (window-buffer (selected-window))))
        (org-tasksync--applying t))     ; the sync follows; no extra one from the save
    (dolist (buf (buffer-list))
      (with-current-buffer buf
        (when (and (buffer-modified-p) (not (eq buf typing)) (org-tasksync--synced-buffer-p))
          (save-buffer))))))

(defun org-tasksync-sync ()
  "Synchronize now: record local changes, exchange logs, apply remote changes."
  (interactive)
  (when org-tasksync-save-buffers
    (org-tasksync--safe #'org-tasksync--save-synced-buffers))
  (org-tasksync--safe #'org-tasksync-sync-local)
  (when (eq org-tasksync-transport 'git)
    (org-tasksync--git
     (lambda (_ok)
       (when (> (or (org-tasksync--safe #'org-tasksync-sync-local) 0) 0)
         ;; New local changes appeared meanwhile: push them too.
         (org-tasksync--git #'ignore))))))

(defun org-tasksync--synced-buffer-p ()
  (and buffer-file-name
       (derived-mode-p 'org-mode)
       org-tasksync-directory
       (or (member (expand-file-name buffer-file-name) (org-tasksync--configured-files))
           (file-in-directory-p buffer-file-name (org-tasksync--org-dir)))))

(defun org-tasksync--before-save ()
  (when (and (not org-tasksync--applying) (org-tasksync--synced-buffer-p))
    (org-tasksync--ensure-ids)))

(defun org-tasksync--after-save ()
  (when (and (not org-tasksync--applying) (org-tasksync--synced-buffer-p))
    (when (timerp org-tasksync--idle-timer) (cancel-timer org-tasksync--idle-timer))
    (setq org-tasksync--idle-timer
          (run-with-idle-timer org-tasksync-idle-delay nil #'org-tasksync-sync))))

;;;###autoload
(define-minor-mode org-tasksync-mode
  "Keep org files in sync with other devices through operation logs."
  :global t
  :lighter " Sync"
  (if org-tasksync-mode
      (progn
        (org-tasksync--device-name)
        (add-hook 'before-save-hook #'org-tasksync--before-save)
        (add-hook 'after-save-hook #'org-tasksync--after-save)
        (when org-tasksync-interval
          (setq org-tasksync--timer
                (run-with-timer 5 org-tasksync-interval #'org-tasksync-sync))))
    (remove-hook 'before-save-hook #'org-tasksync--before-save)
    (remove-hook 'after-save-hook #'org-tasksync--after-save)
    (when (timerp org-tasksync--timer) (cancel-timer org-tasksync--timer))
    (when (timerp org-tasksync--idle-timer) (cancel-timer org-tasksync--idle-timer))
    (setq org-tasksync--timer nil org-tasksync--idle-timer nil)))

(defun org-tasksync-status ()
  "Show the synchronization status."
  (interactive)
  (let* ((snapshots (org-tasksync--snapshot-state))
         (ops (cl-loop for log in (org-tasksync--read-logs (org-tasksync-state-coverage snapshots))
                       append (org-tasksync--log-ops log)))
         (writers (make-hash-table :test 'equal)))
    (maphash (lambda (w seq) (puthash w (cons seq "（スナップショット）") writers))
             (org-tasksync-state-coverage snapshots))
    (dolist (op ops)
      (let ((cur (gethash (org-tasksync-op-dev op) writers)))
        (when (or (not cur) (> (org-tasksync-op-seq op) (car cur)))
          (puthash (org-tasksync-op-dev op)
                   (cons (org-tasksync-op-seq op) (org-tasksync-op-ts op)) writers))))
    (with-help-window "*org-tasksync*"
      (princ (format "この端末: %s\nログ: %s\n最後の同期: %s\n最後の同期の結果: %s\n最後のエラー: %s\n\n"
                     (org-tasksync--writer) org-tasksync-directory
                     (if org-tasksync--last-sync
                         (format-time-string "%F %T" org-tasksync--last-sync) "-")
                     (if org-tasksync--last-report (org-tasksync--report-summary) "-")
                     (or org-tasksync--last-error "-")))
      (princ "書き手                  seq   最後の操作 (UTC)\n")
      (maphash (lambda (writer v) (princ (format "%-22s %5d   %s\n" writer (car v) (cdr v)))) writers))))

(provide 'org-tasksync)
;;; org-tasksync.el ends here
