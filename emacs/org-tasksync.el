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
  "File where this device remembers what it last wrote into the org files."
  :type 'file)

(defcustom org-tasksync-verbose nil
  "Non-nil means report every sync in the echo area."
  :type 'boolean)

;;;; Constants and global state

(defconst org-tasksync-format-version 2)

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

(defvar org-tasksync--cache nil
  "Hash table id -> `org-tasksync-base': what was last written to org.")

(defvar org-tasksync--writer nil
  "This device's writer id \"DEVICE@INSTALL\", kept in the state file.
A new install id is made whenever the state file is lost, so that a
sequence number is never used twice (protocol §1).")

(defvar org-tasksync--last-seq 0
  "Largest sequence number this writer used, kept in the state file.
Own lines that cannot be read any more (another key) still count.")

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

(defun org-tasksync--device ()
  "Return `org-tasksync-device' after checking that it is a valid name."
  (unless (and (stringp org-tasksync-device)
               (string-match-p "\\`[A-Za-z0-9_-]\\{1,64\\}\\'" org-tasksync-device))
    (user-error "org-tasksync: 端末名 %S に使えない文字があります（A-Z a-z 0-9 _ - のみ）"
                org-tasksync-device))
  org-tasksync-device)

(defun org-tasksync--writer ()
  "Return this device's writer id, loading or creating it as needed."
  (unless org-tasksync--cache (org-tasksync--load-cache))
  org-tasksync--writer)

(defun org-tasksync--new-writer ()
  (concat (org-tasksync--device) "@"
          (mapconcat (lambda (b) (char-to-string (aref "abcdefghijklmnopqrstuvwxyz0123456789"
                                                        (% b 36))))
                     (org-tasksync--random-bytes 8) "")))

(defun org-tasksync--log-file (dev ts)
  "Log file of device DEV for an operation with timestamp TS."
  (expand-file-name (format "%s.%s.jsonl" dev (substring ts 0 7)) (org-tasksync--log-dir)))

(defun org-tasksync--relative (file)
  (file-relative-name (expand-file-name file) (org-tasksync--org-dir)))

(defun org-tasksync--absolute (relfile)
  (expand-file-name relfile (org-tasksync--org-dir)))

;;;; Time

(defun org-tasksync--now-ms ()
  (car (time-convert nil 1000)))

(defun org-tasksync--ms-to-ts (ms)
  (format-time-string "%Y-%m-%dT%H:%M:%S.%3NZ" (cons ms 1000) t))

(defun org-tasksync--ts-to-ms (ts)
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
;;   anything else      the parsed JSON value, kept as is

(defun org-tasksync--normalize (field value)
  (pcase field
    ((or "title" "body") (if (stringp value) value ""))
    ((or "todo" "priority") (and (stringp value) (not (string-empty-p value)) value))
    ("tags" (cl-remove-if-not #'stringp (append value nil)))
    ("keywords" (org-tasksync--json-keywords value))
    ((or "scheduled" "deadline") (and (stringp value) (org-tasksync-ts-normalize value)))
    ("properties"
     (sort (cl-loop for (k . v) in value
                    collect (cons (if (symbolp k) (symbol-name k) k)
                                  (if (stringp v) v (format "%s" v))))
           (lambda (a b) (string< (car a) (car b)))))
    ("archived" (and value (not (eq value :false)) t))
    (_ value)))

(defun org-tasksync--value-to-json (field value)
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

(defun org-tasksync--json-to-op (obj)
  "Convert OBJ, a JSON object from `org-tasksync--parse-json', into an op.
Return the symbol `unsupported' when OBJ is not a v2 operation with
values of the right types (protocol §2)."
  (let* ((get (lambda (k) (cdr (assq k obj))))
         (has (lambda (k) (assq k obj)))
         (string-or-null (lambda (k) (or (not (funcall has k)) (memq (funcall get k) '(:null))
                                         (stringp (funcall get k)))))
         (kind (funcall get 'op))
         (field (funcall get 'field))
         (seq (org-tasksync--integral (funcall get 'seq)))
         (ts (funcall get 'ts))
         (file (funcall get 'file))
         (fields (funcall get 'fields)))
    (if (not (and (eql (org-tasksync--integral (funcall get 'v)) org-tasksync-format-version)
                  (member kind '("create" "set" "move"))
                  (stringp (funcall get 'id))
                  (stringp (funcall get 'dev))
                  seq (> seq 0)
                  (stringp ts) (string-match-p org-tasksync--ts-re ts)
                  (funcall string-or-null 'parent)
                  (funcall string-or-null 'base)
                  (or (not (funcall has 'file)) (eq file :null) (org-tasksync-valid-file-p file))
                  (pcase kind
                    ("set" (and (stringp field)
                                (org-tasksync--valid-value-p
                                 field (if (funcall has 'value) (funcall get 'value) :null))))
                    ("create" (and (listp fields)
                                   (cl-every (lambda (p) (org-tasksync--valid-value-p
                                                          (symbol-name (car p)) (cdr p)))
                                             fields)))
                    (_ t))))
        'unsupported
      (let ((parent (funcall get 'parent))
            (base (funcall get 'base)))
        (org-tasksync-op--make
         :op kind
         :id (funcall get 'id)
         :field field
         :value (and (stringp field) (org-tasksync--normalize field (funcall get 'value)))
         :base (and (stringp base) base)
         :parent (and (stringp parent) parent)
         :file (and (stringp file) file)
         :fields (cl-loop for (k . v) in fields
                          for name = (symbol-name k)
                          collect (cons name (org-tasksync--normalize name v)))
         :ts ts
         :dev (funcall get 'dev)
         :seq seq)))))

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
  (undecryptable 0) (unsupported 0) (invalid 0))

(defun org-tasksync--parse-line (line dev key log)
  "Parse LINE of DEV's log into an op, or count it as skipped in LOG."
  (let* ((json (org-tasksync--decode-line line key))
         (obj (and (stringp json) (ignore-errors (org-tasksync--parse-json json))))
         (op (and (consp obj) (consp (car obj)) (symbolp (caar obj))
                  (org-tasksync--json-to-op obj))))
    (cond ((eq json 'undecryptable) (cl-incf (org-tasksync--log-undecryptable log)) nil)
          ((eq op 'unsupported) (cl-incf (org-tasksync--log-unsupported log)) nil)
          ((or (null op) (not (equal (org-tasksync-op-dev op) dev)))
           (cl-incf (org-tasksync--log-invalid log)) nil)
          (t op))))

(defun org-tasksync--read-log-file (file dev key)
  "Return the `org-tasksync--log' of FILE, parsing only what was appended.
Logs are append-only, but if the part already parsed changed after all,
the file is parsed again from the start."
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
                                          :digest (secure-hash 'sha1 ""))))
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
                (when-let* ((op (org-tasksync--parse-line line dev key log)))
                  (push op new)))))
          (setf (org-tasksync--log-ops log) (nconc (org-tasksync--log-ops log) (nreverse new))
                (org-tasksync--log-offset log) (1- end)
                (org-tasksync--log-digest log) (secure-hash 'sha1 (current-buffer) 1 end))))
      (puthash file log org-tasksync--log-cache)
      log)))

(defun org-tasksync--log-files ()
  "List of (FILE . DEVICE) for the log files present."
  (let ((dir (org-tasksync--log-dir)))
    (when (file-directory-p dir)
      (cl-loop with case-fold-search = nil
               for name in (directory-files dir nil "\\.jsonl\\'")
               when (string-match org-tasksync--log-file-re name)
               collect (cons (expand-file-name name dir) (match-string 1 name))))))

(defun org-tasksync--read-logs ()
  "Read all logs.  Return the list of their `org-tasksync--log'."
  (let ((key (org-tasksync--key)))
    (cl-loop for (file . dev) in (org-tasksync--log-files)
             collect (org-tasksync--read-log-file file dev key))))

(defun org-tasksync--read-all-ops ()
  (cl-loop for log in (org-tasksync--read-logs) append (org-tasksync--log-ops log)))

(defun org-tasksync--append-ops (ops)
  "Append OPS (already stamped) to this device's log files."
  (let ((key (org-tasksync--key))
        (by-file nil))
    (dolist (op ops)
      (let ((file (org-tasksync--log-file (org-tasksync-op-dev op) (org-tasksync-op-ts op))))
        (push (concat (org-tasksync--encode-line (org-tasksync--op-to-json op) key) "\n")
              (alist-get file by-file nil nil #'equal))))
    (make-directory (org-tasksync--log-dir) t)
    (pcase-dolist (`(,file . ,lines) (nreverse by-file))
      ;; Never glue a new line onto a line left half written by a crash.
      (when (and (file-exists-p file)
                 (> (file-attribute-size (file-attributes file)) 0)
                 (with-temp-buffer
                   (set-buffer-multibyte nil)
                   (insert-file-contents-literally
                    file nil (1- (file-attribute-size (file-attributes file))))
                   (/= (char-before (point-max)) ?\n)))
        (write-region "\n" nil file t 'silent))
      ;; The cache is saved after this; make sure the log reaches the disk
      ;; first, or a crash could lose an edit the cache calls synced.
      (let* ((text (apply #'concat (nreverse lines)))
             (log (gethash file org-tasksync--log-cache))
             (size (and (file-exists-p file) (file-attribute-size (file-attributes file))))
             ;; When everything before was parsed, record the new lines as
             ;; parsed too, so that the next sync need not decrypt them again.
             (log (or log (and (null size)
                               (puthash file (org-tasksync--log-make :key key)
                                        org-tasksync--log-cache))))
             (extend (and log (equal (org-tasksync--log-key log) key)
                          (eql (org-tasksync--log-offset log) (or size 0))))
             (coding-system-for-write 'utf-8-unix)
             (write-region-inhibit-fsync nil))
        (write-region text nil file t 'silent)
        (when extend
          (setf (org-tasksync--log-ops log)
                (append (org-tasksync--log-ops log)
                        (cl-remove-if-not (lambda (op) (equal (org-tasksync--log-file
                                                               (org-tasksync-op-dev op)
                                                               (org-tasksync-op-ts op))
                                                              file))
                                          ops))
                (org-tasksync--log-offset log) (file-attribute-size (file-attributes file))
                (org-tasksync--log-digest log) (with-temp-buffer
                                                 (set-buffer-multibyte nil)
                                                 (insert-file-contents-literally file)
                                                 (secure-hash 'sha1 (current-buffer)))))))))

;;;; Merged state

(cl-defstruct (org-tasksync-node (:constructor org-tasksync-node--make)
                                 (:copier nil))
  "Merged state of one heading."
  id created parent file
  (values (make-hash-table :test 'equal))
  (stamps (make-hash-table :test 'equal) :documentation "field -> op that set it")
  conflicts
  created-op)

(cl-defstruct (org-tasksync-state (:constructor org-tasksync-state--make)
                                  (:copier nil))
  "Result of merging all logs."
  (nodes (make-hash-table :test 'equal))
  (max-ts "")
  (conflicting 0 :documentation "ops dropped: same (dev, seq), different content")
  (tree nil :documentation "id -> effective parent, computed on demand")
  (memo (make-hash-table :test 'equal) :documentation "(KIND . ID) -> derived value"))

(defun org-tasksync-node-get (node field)
  (gethash field (org-tasksync-node-values node)
           (org-tasksync--normalize field nil)))

(defun org-tasksync--set-field (node field value op &optional fill-only)
  "Set FIELD of NODE to VALUE, as done by OP.
With FILL-ONLY, only set it when no operation has set it yet."
  (let ((values (org-tasksync-node-values node))
        (stamps (org-tasksync-node-stamps node)))
    (unless (and fill-only (gethash field stamps))
    (when (equal field "body")
      (let ((cur (gethash field values))
            (cur-op (gethash field stamps)))
        (when (and cur-op
                   (stringp cur) (not (string-empty-p cur))
                   (not (equal cur value))
                   (not (equal (org-tasksync-op-base op) (org-tasksync--op-key cur-op))))
          (setf (org-tasksync-node-conflicts node)
                (append (org-tasksync-node-conflicts node)
                        (list (list :value cur :key (org-tasksync--op-key cur-op)
                                    :dev (org-tasksync-op-dev cur-op)
                                    :ts (org-tasksync-op-ts cur-op))))))))
    (puthash field value values)
    (puthash field op stamps))))

(defun org-tasksync-reduce (ops)
  "Merge OPS (from all devices, any order, duplicates allowed) into a state."
  (let ((seen (make-hash-table :test 'equal))
        (state (org-tasksync-state--make))
        (unique nil))
    ;; Identical copies count once; different ops under one key are a
    ;; writer's bug, and both are dropped so that every device agrees.
    (dolist (op ops)
      (let* ((k (org-tasksync--op-key op))
             (prev (gethash k seen 'none)))
        (cond ((eq prev 'none) (puthash k op seen))
              ((and prev (not (equal prev op)))
               (puthash k nil seen)))))
    (maphash (lambda (_k op)
               (if op (push op unique) (cl-incf (org-tasksync-state-conflicting state))))
             seen)
    (dolist (op (sort unique #'org-tasksync--op<))
      (let* ((id (org-tasksync-op-id op))
             (nodes (org-tasksync-state-nodes state))
             (node (or (gethash id nodes)
                       (puthash id (org-tasksync-node--make :id id) nodes))))
        (setf (org-tasksync-state-max-ts state) (org-tasksync-op-ts op))
        (pcase (org-tasksync-op-op op)
          ("create"
           ;; A later create of the same id only fills fields still unset.
           (let ((again (org-tasksync-node-created node)))
             (unless again
               (setf (org-tasksync-node-created-op node) op
                     (org-tasksync-node-created node) t
                     (org-tasksync-node-parent node) (org-tasksync-op-parent op)
                     (org-tasksync-node-file node) (org-tasksync-op-file op)))
             (dolist (f (org-tasksync-op-fields op))
               (org-tasksync--set-field node (car f) (cdr f) op again))))
          ("set"
           (org-tasksync--set-field node (org-tasksync-op-field op)
                                    (org-tasksync-op-value op) op))
          ("move"
           (setf (org-tasksync-node-parent node) (org-tasksync-op-parent op)
                 (org-tasksync-node-file node) (org-tasksync-op-file op))))))
    state))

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
               ;; Follow the chain; a cycle through ID comes back to ID.
               (let ((seen (list id)) (cur p) (cycle nil))
                 (while (and cur (not (member cur seen)))
                   (push cur seen)
                   (let ((n (org-tasksync--node state cur)))
                     (setq cur (and n (org-tasksync-node-created n)
                                    (org-tasksync-node-parent n)))))
                 (when (equal cur id)
                   (setq cycle (cl-remove-if-not
                                (lambda (x) (member x seen))
                                (org-tasksync--chain state id))))
                 (unless (and cycle (equal id (car (sort (copy-sequence cycle) #'string<))))
                   (puthash id p tree))))))
         (org-tasksync-state-nodes state))
        (setf (org-tasksync-state-tree state) tree))))

(defun org-tasksync--chain (state id)
  "ID and its raw parents up to the first repetition."
  (let ((seen nil) (cur id))
    (while (and cur (not (member cur seen)))
      (push cur seen)
      (let ((n (org-tasksync--node state cur)))
        (setq cur (and n (org-tasksync-node-parent n)))))
    (nreverse seen)))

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

(defun org-tasksync--config-id ()
  (concat org-tasksync-config-prefix (org-tasksync--writer)))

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
  (string-trim (replace-regexp-in-string "[\n\r]+" " " (or title ""))))

(defun org-tasksync--org-form (field value)
  "VALUE of FIELD as it ends up after being written into an org file."
  (pcase field
    ("body" (org-tasksync-sanitize-body value))
    ("title" (org-tasksync-sanitize-title value))
    (_ value)))

(defun org-tasksync--same-in-org-p (field a b)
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

(defun org-tasksync--fix-duplicate-ids (buffers)
  "Give a new ID to all but one heading of each ID used twice in BUFFERS.
BUFFERS is a list of (BUFFER . RELFILE).  Copying a subtree in org copies
its IDs.  IDs are decided from the top level down, so that the children
of a heading that got a new ID get new IDs too.  The heading that keeps
an ID is the one whose file and parent match the cache, else the first
one whose parent kept its ID, else the first one.
Return the number of headings that got a new ID."
  (let ((places (make-hash-table :test 'equal))
        (renamed (make-hash-table :test 'equal))
        (fixed 0))
    ;; id -> list of (BUFFER RELFILE MARKER LEVEL), in document order.
    (pcase-dolist (`(,buf . ,relfile) buffers)
      (with-current-buffer buf
        (org-tasksync--do-headings
          (when-let* ((id (org-entry-get nil "ID")))
            (push (list buf relfile (point-marker) (org-current-level))
                  (gethash id places))))))
    (let (dups)
      (maphash (lambda (id ps) (when (cdr ps) (push (cons id (nreverse ps)) dups))) places)
      (setq dups (sort dups (lambda (a b)
                              (< (apply #'min (mapcar #'cadddr (cdr a)))
                                 (apply #'min (mapcar #'cadddr (cdr b)))))))
      (pcase-dolist (`(,id . ,ps) dups)
        (let* ((base (gethash id org-tasksync--cache))
               (parent-of (lambda (p) (with-current-buffer (nth 0 p)
                                        (org-with-wide-buffer
                                         (goto-char (nth 2 p))
                                         (org-tasksync--parent-id)))))
               (matching (and base (cl-remove-if-not
                                    (lambda (p)
                                      (and (equal (nth 1 p) (org-tasksync-base-file base))
                                           (equal (funcall parent-of p)
                                                  (org-tasksync-base-parent base))))
                                    ps)))
               (keep (or (and (= (length matching) 1) (car matching))
                         (cl-find-if-not (lambda (p) (gethash (funcall parent-of p) renamed)) ps)
                         (car ps))))
          (dolist (p ps)
            (unless (eq p keep)
              (let ((new (org-tasksync--new-id)))
                (with-current-buffer (nth 0 p)
                  (org-with-wide-buffer
                   (goto-char (nth 2 p))
                   (org-entry-put nil "ID" new)))
                (puthash new t renamed)
                (cl-incf fixed)))))))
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
    ;; Drawers of conflicts another device dealt with.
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

(defconst org-tasksync--cache-version 3)

(defun org-tasksync--load-cache ()
  "Load the state file.  Start afresh, as a new writer, when it does not
belong to the current log directory, org directory and device name."
  (let ((data (and (file-readable-p org-tasksync-state-file)
                   (ignore-errors
                     (with-temp-buffer
                       (insert-file-contents org-tasksync-state-file)
                       (read (current-buffer)))))))
    (if (and (equal (plist-get data :version) org-tasksync--cache-version)
             (equal (plist-get data :directory) (expand-file-name org-tasksync-directory))
             (equal (plist-get data :org-directory) (org-tasksync--org-dir))
             (hash-table-p (plist-get data :entries))
             (stringp (plist-get data :writer))
             (string-prefix-p (concat (org-tasksync--device) "@") (plist-get data :writer)))
        (setq org-tasksync--cache (plist-get data :entries)
              org-tasksync--writer (plist-get data :writer)
              org-tasksync--last-seq (or (plist-get data :seq) 0))
      (setq org-tasksync--cache (make-hash-table :test 'equal)
            org-tasksync--writer (org-tasksync--new-writer)
            org-tasksync--last-seq 0))))

(defun org-tasksync--save-cache ()
  (let ((print-length nil) (print-level nil) (print-circle nil)
        (coding-system-for-write 'utf-8-unix))
    (make-directory (file-name-directory (expand-file-name org-tasksync-state-file)) t)
    (with-temp-file org-tasksync-state-file
      (insert ";; org-tasksync state -*- mode: lisp-data -*-\n")
      (prin1 (list :version org-tasksync--cache-version
                   :directory (expand-file-name org-tasksync-directory)
                   :org-directory (org-tasksync--org-dir)
                   :writer org-tasksync--writer
                   :seq org-tasksync--last-seq
                   :entries org-tasksync--cache)
             (current-buffer)))))

(defun org-tasksync--remember (state id &optional shown)
  "Record in the cache that the org files now show ID as in STATE.
SHOWN is the entry read back from the org file after writing.  Org may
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
              :values (if shown
                          (cl-loop for f in org-tasksync-fields
                                   collect (cons f (org-tasksync-entry-get shown f)))
                        written)
              :written written
              :body-key (let ((op (gethash "body" (org-tasksync-node-stamps node))))
                          (and op (org-tasksync--op-key op)))
              :rendered (mapcar (lambda (c) (plist-get c :key))
                                (org-tasksync-node-conflicts node)))
             org-tasksync--cache)))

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
  processed             ; relative files that were read
  deferred              ; relative files skipped because of unsaved changes
  missing               ; relative files known to the cache but deleted
  buffers               ; (BUFFER . RELFILE) of the files that were read
  keywords              ; this device's TODO keywords
  adopted               ; id -> local body replaced by the merged state
  touched               ; buffers to save
  (duplicates 0)        ; headings that got a new ID
  (waiting 0))          ; headings that could not be placed yet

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

(defun org-tasksync--candidate-files (state)
  (delete-dups
   (append (org-tasksync--configured-files)
           (cl-loop for id being the hash-keys of (org-tasksync-state-nodes state)
                    when (and (org-tasksync--created-p state id)
                              (not (string-prefix-p "#" id))
                              (not (org-tasksync-effectively-archived-p state id)))
                    collect (org-tasksync--absolute (org-tasksync-effective-file state id)))
           (cl-loop for base being the hash-values of org-tasksync--cache
                    collect (org-tasksync--absolute (org-tasksync-base-file base)))
           (list (org-tasksync--absolute org-tasksync-inbox-file)))))

(defun org-tasksync--collect (run)
  "Read the org files into RUN.  Buffers with unsaved changes are skipped."
  (let ((known-files (delete-dups (cl-loop for base being the hash-values of org-tasksync--cache
                                           collect (org-tasksync-base-file base))))
        (keywords nil))
    (dolist (file (org-tasksync--files-to-read (org-tasksync--run-state run)))
      (let ((rel (org-tasksync--relative file)))
        (if (not (or (file-exists-p file) (find-buffer-visiting file)))
            (when (member rel known-files)
              (push rel (org-tasksync--run-missing run)))
          (with-current-buffer (org-tasksync--file-buffer file)
            (if (buffer-modified-p)
                (push rel (org-tasksync--run-deferred run))
              (unless (and org-tasksync--parsed
                           (= (car org-tasksync--parsed) (buffer-chars-modified-tick)))
                (let ((tick (buffer-modified-tick)))
                  (org-tasksync--ensure-ids)
                  (unless (= tick (buffer-modified-tick))
                    (push (current-buffer) (org-tasksync--run-touched run)))))
              (push rel (org-tasksync--run-processed run))
              (push (cons (current-buffer) rel) (org-tasksync--run-buffers run))
              (setq keywords
                    (list :active (append (plist-get keywords :active)
                                          (cl-set-difference org-todo-keywords-1
                                                             org-done-keywords :test #'equal))
                          :done (append (plist-get keywords :done) org-done-keywords))))))))
    ;; Guard: all files gone, or several and half of them at once, more
    ;; likely means a wrong setting or an unmounted disk than deletion.
    ;; Then treat none as deleted (they are written again from the logs).
    (let ((n (length (org-tasksync--run-missing run)))
          (known (length known-files)))
      (unless (and (< n known) (or (= n 1) (< (* 2 n) known)))
        (setf (org-tasksync--run-missing run) nil)))
    (setf (org-tasksync--run-buffers run) (nreverse (org-tasksync--run-buffers run)))
    ;; Look for copied IDs only when the parsed entries show some.
    (let ((ids (make-hash-table :test 'equal)) (dup nil))
      (pcase-dolist (`(,buf . ,rel) (org-tasksync--run-buffers run))
        (with-current-buffer buf
          (dolist (e (org-tasksync--parse-buffer rel))
            (if (gethash (org-tasksync-entry-id e) ids)
                (setq dup t)
              (puthash (org-tasksync-entry-id e) t ids)))))
      (when dup
        (setf (org-tasksync--run-duplicates run)
              (org-tasksync--fix-duplicate-ids (org-tasksync--run-buffers run)))))
    (when (> (org-tasksync--run-duplicates run) 0)
      (dolist (b (org-tasksync--run-buffers run))
        (push (car b) (org-tasksync--run-touched run))))
    (pcase-dolist (`(,buf . ,rel) (org-tasksync--run-buffers run))
      (with-current-buffer buf
        (dolist (e (org-tasksync--parse-buffer rel))
          (puthash (org-tasksync-entry-id e) e (org-tasksync--run-entries run)))))
    ;; No org file yet (a new device): the global setting applies.
    (unless keywords
      (with-temp-buffer
        (let ((org-inhibit-startup t)) (org-mode))
        (setq keywords (list :active (cl-set-difference org-todo-keywords-1 org-done-keywords
                                                        :test #'equal)
                             :done org-done-keywords))))
    (when keywords
      (setf (org-tasksync--run-keywords run)
            (list :active (delete-dups (plist-get keywords :active))
                  :done (delete-dups (plist-get keywords :done)))))))

(defun org-tasksync--make-op (kind id &rest props)
  (apply #'org-tasksync-op--make :op kind :id id props))

(defun org-tasksync--diff-entry (run entry base node)
  "Operations for the local edits of ENTRY.
BASE is what this device last wrote for the same id (or nil) and NODE
the merged state of the id (or nil)."
  (let ((state (org-tasksync--run-state run))
        (id (org-tasksync-entry-id entry)))
    (cond
     ;; A heading no device has created yet.
     ((not (and node (org-tasksync-node-created node)))
      (list (org-tasksync--make-op
             "create" id
             :parent (org-tasksync-entry-parent entry)
             :file (org-tasksync-entry-file entry)
             :fields (cl-loop for f in org-tasksync-fields
                              collect (cons f (org-tasksync-entry-get entry f))))))
     ;; Nothing to compare with (new device, deleted cache): the merged
     ;; state wins.  A different local body is kept as a local drawer.
     ((null base)
      (let ((local (org-tasksync-entry-get entry "body")))
        (unless (or (string-empty-p local)
                    (org-tasksync--same-in-org-p "body" local (org-tasksync-node-get node "body")))
          (puthash id local (org-tasksync--run-adopted run))))
      nil)
     ;; A field differs from what was written last time, and from the
     ;; merged state (otherwise the edit is already known): a local edit.
     (t
      (let (ops)
        (dolist (f org-tasksync-fields)
          (let ((v (org-tasksync-entry-get entry f)))
            (unless (or (org-tasksync--same-in-org-p f v (org-tasksync-base-get base f))
                        (org-tasksync--same-in-org-p f v (org-tasksync-node-get node f)))
              (push (org-tasksync--make-op
                     "set" id :field f :value v
                     :base (and (equal f "body") (org-tasksync-base-body-key base)))
                    ops))))
        ;; A CONFLICT drawer written last time and deleted since: dealt with.
        (dolist (key (org-tasksync-base-rendered base))
          (unless (or (member key (org-tasksync-entry-conflict-keys entry))
                      (org-tasksync--resolved-p node key)
                      (not (cl-find key (org-tasksync-node-conflicts node)
                                    :key (lambda (c) (plist-get c :key)) :test #'equal)))
            (push (org-tasksync--make-op "set" id :field (org-tasksync--conflict-field key)
                                         :value "resolved")
                  ops)))
        ;; The file only matters for headings without a parent (§3.1).
        (let* ((p (org-tasksync-entry-parent entry))
               (file (org-tasksync-entry-file entry))
               (same (lambda (parent f)
                       (and (equal p parent) (or p (equal file f))))))
          (unless (or (funcall same (org-tasksync-base-parent base) (org-tasksync-base-file base))
                      (funcall same (org-tasksync-effective-parent state id)
                               (org-tasksync-effective-file state id)))
            (push (org-tasksync--make-op "move" id :parent p :file file) ops)))
        (nreverse ops))))))



(defun org-tasksync--archived-above-in-cache-p (id)
  "Non-nil if an ancestor of ID was archived when the org files were last written."
  (let ((seen nil)
        (p (let ((b (gethash id org-tasksync--cache))) (and b (org-tasksync-base-parent b)))))
    (catch 'done
      (while (and p (not (member p seen)))
        (push p seen)
        (let ((b (gethash p org-tasksync--cache)))
          (unless b (throw 'done nil))
          (when (org-tasksync-base-get b "archived") (throw 'done t))
          (setq p (org-tasksync-base-parent b))))
      nil)))

(defun org-tasksync--vanished-ops (run)
  "Archive operations for headings that disappeared from the org files.
A heading disappears when it is deleted, moved out by
`org-archive-subtree', or its file is deleted."
  (unless (org-tasksync--run-deferred run)
    (let ((state (org-tasksync--run-state run))
          (gone (append (org-tasksync--run-processed run) (org-tasksync--run-missing run)))
          vanished)
      (maphash (lambda (id base)
                 (when (and (not (gethash id (org-tasksync--run-entries run)))
                            (member (org-tasksync-base-file base) gone)
                            (not (org-tasksync-base-get base "archived"))
                            (org-tasksync--created-p state id)
                            (not (org-tasksync-effectively-archived-p state id))
                            ;; Inside an archived (moved away) subtree, not deleted.
                            (not (org-tasksync--archived-above-in-cache-p id)))
                   (push id vanished)))
               org-tasksync--cache)
      ;; Archiving the topmost heading is enough: it covers its subtree.
      (cl-loop for id in vanished
               unless (member (org-tasksync-base-parent (gethash id org-tasksync--cache)) vanished)
               collect (org-tasksync--make-op "set" id :field "archived" :value t)))))

(defun org-tasksync--local-ops (run)
  "Operations for everything edited locally since the last sync."
  (let ((state (org-tasksync--run-state run))
        (ops nil))
    (when-let* ((kw (org-tasksync--run-keywords run)))
      (let* ((node (org-tasksync--node state (org-tasksync--config-id)))
             (op (and node (gethash "keywords" (org-tasksync-node-stamps node)))))
        ;; Rewrite when changed, and every 30 days so that other devices
        ;; know this configuration is still in use (protocol §3.3).
        (unless (and op (equal kw (org-tasksync-node-get node "keywords"))
                     (< (- (org-tasksync--now-ms) (org-tasksync--ts-to-ms (org-tasksync-op-ts op)))
                        (* 30 24 3600 1000)))
          (push (org-tasksync--make-op "set" (org-tasksync--config-id)
                                       :field "keywords" :value kw)
                ops))))
    (pcase-dolist (`(,buf . ,rel) (org-tasksync--run-buffers run))
      (with-current-buffer buf
        (dolist (e (org-tasksync--parse-buffer rel))
          (let ((id (org-tasksync-entry-id e)))
            ;; Only the first heading with an ID counts (duplicates were fixed).
            (when (eq e (gethash id (org-tasksync--run-entries run)))
              (setq ops (append (reverse (org-tasksync--diff-entry
                                          run e (gethash id org-tasksync--cache)
                                          (org-tasksync--node state id)))
                                ops)))))))
    (append (nreverse ops) (org-tasksync--vanished-ops run))))

(defun org-tasksync--stamp-ops (ops all-ops max-ts)
  "Give OPS this device's name, sequence numbers and timestamps."
  (let* ((dev (org-tasksync--writer))
         (seq (max org-tasksync--last-seq
                   (or (cl-loop for op in all-ops
                                when (equal (org-tasksync-op-dev op) dev)
                                maximize (org-tasksync-op-seq op))
                       0)))
         (ms (max (org-tasksync--now-ms) (1+ (org-tasksync--ts-to-ms max-ts)))))
    (dolist (op ops)
      (setf (org-tasksync-op-seq op) (cl-incf seq)
            (org-tasksync-op-dev op) dev
            (org-tasksync-op-ts op) (org-tasksync--ms-to-ts ms))
      (cl-incf ms))
    (setq org-tasksync--last-seq seq)
    ops))

(defun org-tasksync--ids-to-write (state)
  "Created headings, parents before children, siblings in creation order."
  (let ((ids (cl-loop for id being the hash-keys of (org-tasksync-state-nodes state)
                      when (and (org-tasksync--created-p state id)
                                (not (string-prefix-p "#" id)))
                      collect (list id (length (org-tasksync--ancestors state id))
                                    (org-tasksync-node-created-op (org-tasksync--node state id))))))
    (mapcar #'car
            (sort ids (lambda (a b)
                        (cond ((/= (nth 1 a) (nth 1 b)) (< (nth 1 a) (nth 1 b)))
                              ((not (eq (nth 2 a) (nth 2 b))) (org-tasksync--op< (nth 2 a) (nth 2 b)))
                              (t (string< (car a) (car b)))))))))

(defun org-tasksync--up-to-date-p (run id entry)
  "Non-nil if the org files already show ID as in the merged state.
That is the case when ENTRY has the merged values, or when the merged
values are what was written last time and ENTRY is what org read back."
  (let* ((state (org-tasksync--run-state run))
         (node (org-tasksync--node state id))
         (base (gethash id org-tasksync--cache))
         (rendered (and base (org-tasksync-base-rendered base)))
         (same (lambda (get-a get-b)
                 (cl-every (lambda (f) (org-tasksync--same-in-org-p
                                        f (funcall get-a f) (funcall get-b f)))
                           org-tasksync-fields))))
    (and (equal (org-tasksync-entry-parent entry) (org-tasksync-effective-parent state id))
         (equal (org-tasksync-entry-file entry) (org-tasksync-effective-file state id))
         (not (and (org-tasksync-node-get node "archived")
                   (eq org-tasksync-archive-method 'move)))
         (not (gethash id (org-tasksync--run-adopted run)))
         (cl-every (lambda (c) (member (plist-get c :key) rendered))
                   (org-tasksync--open-conflicts node))
         (not (cl-some (lambda (key) (org-tasksync--resolved-p node key))
                       (org-tasksync-entry-conflict-keys entry)))
         ;; `cached' means the cache needs no update either.
         (cond ((and base (org-tasksync-base-written base)
                     (equal (org-tasksync-base-parent base) (org-tasksync-entry-parent entry))
                     (equal (org-tasksync-base-file base) (org-tasksync-entry-file entry))
                     (equal (org-tasksync-base-body-key base)
                            (let ((op (gethash "body" (org-tasksync-node-stamps node))))
                              (and op (org-tasksync--op-key op))))
                     ;; Same representation on both sides: plain `equal' is enough.
                     (cl-every (lambda (cell) (equal (cdr cell) (org-tasksync-node-get node (car cell))))
                               (org-tasksync-base-written base))
                     (cl-every (lambda (cell) (equal (cdr cell) (org-tasksync-entry-get entry (car cell))))
                               (org-tasksync-base-values base)))
                'cached)
               ((funcall same (lambda (f) (org-tasksync-node-get node f))
                         (lambda (f) (org-tasksync-entry-get entry f)))
                t)))))

(defun org-tasksync--touch (run buf)
  (push buf (org-tasksync--run-touched run)))

(defun org-tasksync--apply-node (run id)
  "Write the merged state of ID into the org files.
Return nil when that is not possible yet.  Otherwise return the entry as
org now reads it, or t when it is not shown in the org files."
  (let* ((state (org-tasksync--run-state run))
         (node (org-tasksync--node state id))
         (entry (gethash id (org-tasksync--run-entries run)))
         (base (gethash id org-tasksync--cache))
         (file (org-tasksync-effective-file state id))
         (parent (org-tasksync-effective-parent state id))
         (deferred (org-tasksync--run-deferred run))
         (rendered (and base (org-tasksync-base-rendered base)))
         (finish (lambda (buf)
                   ;; Read back what org shows now.
                   (with-current-buffer buf
                     (and (org-tasksync--goto-id id) (org-tasksync--read-entry file))))))
    (cond
     ((and entry (eq (org-tasksync--up-to-date-p run id entry) 'cached)) 'cached)
     ((and entry (org-tasksync--up-to-date-p run id entry)) entry)
     ;; In the org files: move it if needed, then update it.
     (entry
      (unless (or (member (org-tasksync-entry-file entry) deferred) (member file deferred))
        (let* ((target (org-tasksync--file-buffer (org-tasksync--absolute file)))
               ;; A moved ancestor may have carried it to the target already.
               (here (cl-find-if (lambda (b) (with-current-buffer b (org-tasksync--goto-id id)))
                                 (delete-dups
                                  (list target (org-tasksync--file-buffer
                                                (org-tasksync--absolute
                                                 (org-tasksync-entry-file entry))))))))
          (when here
            (with-current-buffer here
              (org-tasksync--goto-id id)
              (unless (and (eq here target) (equal (org-tasksync--parent-id) parent))
                (let ((cut (org-tasksync--cut-subtree)))
                  (org-tasksync--touch run here)
                  (org-tasksync--touch run target)
                  (with-current-buffer target
                    (unless (org-tasksync--insert-subtree cut parent)
                      ;; The parent is not there (yet): put it back.
                      (with-current-buffer here
                        (org-tasksync--insert-subtree cut (org-tasksync-entry-parent entry)))
                      (setq target nil))))))
            (when target
              (with-current-buffer target
                (org-tasksync--goto-id id)
                (let ((tick (buffer-modified-tick)))
                  (org-tasksync--write-entry node entry rendered)
                  (org-tasksync--write-adopted run id)
                  (unless (= tick (buffer-modified-tick)) (org-tasksync--touch run target)))
                (if (and (org-tasksync-node-get node "archived")
                         (eq org-tasksync-archive-method 'move))
                    (progn
                      (org-tasksync--goto-id id)
                      (let ((archive (org-tasksync--archive-file)))
                        (org-archive-subtree)
                        (when archive (org-tasksync--touch run (org-tasksync--file-buffer archive))))
                      (org-tasksync--touch run target)
                      t)
                  (or (funcall finish target) t))))))))
     ;; Not in the org files and not to be shown.
     ((org-tasksync-effectively-archived-p state id) t)
     ;; It was in the org files and is gone, maybe cut to be pasted into a
     ;; buffer not saved yet: wait instead of writing it again.
     ((and deferred base (not (org-tasksync-base-get base "archived"))) nil)
     ;; Not in the org files: bring it back from an archive file, or create it.
     ((not (or (member file deferred)
               (and base (member (org-tasksync-base-file base) deferred))))
      (let* ((target (org-tasksync--file-buffer (org-tasksync--absolute file)))
             (from-archive (and base (org-tasksync-base-get base "archived")
                                (org-tasksync--find-in-archives
                                 id (mapcar (lambda (b) (org-tasksync--absolute (cdr b)))
                                            (org-tasksync--run-buffers run)))))
             (placed
              (cond
               ;; Carried here already, inside an ancestor brought back.
               ((with-current-buffer target (org-tasksync--goto-id id))
                (with-current-buffer target
                  (org-tasksync--goto-id id)
                  (org-tasksync--write-entry node (org-tasksync--read-entry file) rendered))
                t)
               (from-archive
                  (let ((cut (with-current-buffer from-archive
                               (org-tasksync--goto-id id)
                               (org-tasksync--cut-subtree))))
                    (org-tasksync--touch run from-archive)
                    (with-current-buffer target
                      (if (org-tasksync--insert-subtree cut parent)
                          (progn (org-tasksync--write-entry
                                  node (org-tasksync--read-entry file) rendered)
                                 t)
                        ;; Parent absent: leave it in the archive file.
                        (with-current-buffer from-archive
                          (goto-char (point-max))
                          (org-tasksync--insert-subtree cut nil))
                        nil))))
               (t
                (with-current-buffer target
                  (when (org-tasksync--insert-new node parent)
                    (org-tasksync--write-entry node nil nil)
                    t))))))
        (when placed
          (org-tasksync--touch run target)
          (or (funcall finish target) t)))))))

(defun org-tasksync--write-adopted (run id)
  "Keep the local body that the merged state replaced, as a local drawer."
  (when-let* ((body (gethash id (org-tasksync--run-adopted run))))
    (org-tasksync--write-conflict
     body (format "同期の記録がない時の手元の本文（%s）" (format-time-string "%F %R")))))

(defun org-tasksync--apply (run)
  "Write the merged state into the org files and record it in the cache."
  (let ((state (org-tasksync--run-state run)))
    (dolist (id (org-tasksync--ids-to-write state))
      (let ((shown (org-tasksync--apply-node run id)))
        (cond ((eq shown 'cached))
              ((org-tasksync-entry-p shown) (org-tasksync--remember state id shown))
              (shown (org-tasksync--remember state id))
              ((not (org-tasksync-effectively-archived-p state id))
               (cl-incf (org-tasksync--run-waiting run))))))))

(defun org-tasksync--save-touched (run)
  (dolist (buf (delete-dups (org-tasksync--run-touched run)))
    (when (and (buffer-live-p buf) (buffer-modified-p buf) (buffer-file-name buf))
      (with-current-buffer buf
        (let ((before-save-hook nil))
          (save-buffer))))))

(defun org-tasksync-sync-local ()
  "Exchange changes between the org files and the logs on disk.
Return the number of local changes recorded."
  (interactive)
  (unless org-tasksync-directory
    (user-error "Set `org-tasksync-directory' first"))
  (org-tasksync--device)
  (unless org-tasksync--cache (org-tasksync--load-cache))
  (let* ((org-tasksync--applying t)
         (logs (org-tasksync--read-logs))
         (all-ops (cl-loop for log in logs append (org-tasksync--log-ops log)))
         (run (org-tasksync--run-make :state (org-tasksync-reduce all-ops)
                                      :adopted (make-hash-table :test 'equal)))
         local-ops)
    ;; 1-3. Read the org files and record local edits.
    (org-tasksync--collect run)
    (setq local-ops (org-tasksync--local-ops run))
    (when local-ops
      (org-tasksync--stamp-ops local-ops all-ops
                               (org-tasksync-state-max-ts (org-tasksync--run-state run)))
      (org-tasksync--append-ops local-ops)
      (setf (org-tasksync--run-state run) (org-tasksync-reduce (append all-ops local-ops))))
    ;; 4. Write the merged state into the org files.
    (org-tasksync--apply run)
    (org-tasksync--save-touched run)
    (org-tasksync--save-cache)
    (setq org-tasksync--last-sync (current-time)
          org-tasksync--last-error nil
          org-tasksync--last-report
          (list :recorded (length local-ops)
                :deferred (org-tasksync--run-deferred run)
                :duplicates (org-tasksync--run-duplicates run)
                :waiting (org-tasksync--run-waiting run)
                :undecryptable (apply #'+ (mapcar #'org-tasksync--log-undecryptable logs))
                :unsupported (apply #'+ (mapcar #'org-tasksync--log-unsupported logs))
                :invalid (+ (apply #'+ (mapcar #'org-tasksync--log-invalid logs))
                            (org-tasksync-state-conflicting (org-tasksync--run-state run)))
                :future (> (org-tasksync--ts-to-ms
                            (org-tasksync-state-max-ts (org-tasksync--run-state run)))
                           (+ (org-tasksync--now-ms) (* 24 3600 1000)))))
    (when (or org-tasksync-verbose (called-interactively-p 'interactive))
      (message "org-tasksync: %s" (org-tasksync--report-summary)))
    (length local-ops)))

(defun org-tasksync--report-summary ()
  (let ((r org-tasksync--last-report))
    (string-join
     (delq nil
           (list (format "手元の変更 %d 件を記録" (plist-get r :recorded))
                 (and (plist-get r :deferred)
                      (format "未保存のため保留: %s" (string-join (plist-get r :deferred) " ")))
                 (and (> (plist-get r :duplicates) 0)
                      (format "重複した ID を %d 件振り直し" (plist-get r :duplicates)))
                 (and (> (plist-get r :waiting) 0)
                      (format "親が見つからず保留 %d 件" (plist-get r :waiting)))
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
set -- log/\"$ORG_TASKSYNC_DEVICE\".*.jsonl
[ -e \"$1\" ] && git add -- \"$@\"
git diff --cached --quiet || git commit -q -m \"org-tasksync: $ORG_TASKSYNC_DEVICE\" || exit 1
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
           (process-environment (append (list (concat "ORG_TASKSYNC_DEVICE=" (org-tasksync--writer))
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
(defun org-tasksync-sync ()
  "Synchronize now: record local changes, exchange logs, apply remote changes."
  (interactive)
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
        (org-tasksync--device)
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
  (let* ((ops (org-tasksync--read-all-ops))
         (devs (make-hash-table :test 'equal)))
    (dolist (op ops)
      (let ((cur (gethash (org-tasksync-op-dev op) devs)))
        (when (or (not cur) (> (org-tasksync-op-seq op) (car cur)))
          (puthash (org-tasksync-op-dev op)
                   (cons (org-tasksync-op-seq op) (org-tasksync-op-ts op)) devs))))
    (with-help-window "*org-tasksync*"
      (princ (format "この端末: %s\nログ: %s\n最後の同期: %s\n最後の同期の結果: %s\n最後のエラー: %s\n\n"
                     (org-tasksync--writer) org-tasksync-directory
                     (if org-tasksync--last-sync
                         (format-time-string "%F %T" org-tasksync--last-sync) "-")
                     (if org-tasksync--last-report (org-tasksync--report-summary) "-")
                     (or org-tasksync--last-error "-")))
      (princ "端末          seq   最後の操作 (UTC)\n")
      (maphash (lambda (dev v) (princ (format "%-12s %5d   %s\n" dev (car v) (cdr v)))) devs))))

(provide 'org-tasksync)
;;; org-tasksync.el ends here
