;;; org-tasksync.el --- Sync org TODOs between devices through per-device operation logs  -*- lexical-binding: t; -*-

;; Version: 0.1.0
;; Package-Requires: ((emacs "28.1") (org "9.5"))
;; Keywords: outlines, calendar
;; URL: https://github.com/naok-000/org-tasksync

;;; Commentary:

;; org-tasksync keeps org headings in sync between Emacs instances and the
;; OrgTaskSync iPhone app.  Every device appends the operations it performs
;; (create / set field / move) to its own JSONL file under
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
  (downcase (car (split-string (system-name) "\\.")))
  "Name of this device.  It names the log file this device writes to.
Use only letters, digits, - and _.  Every device needs a different name."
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
`git' commits this device's log and runs git pull --rebase / git push
in `org-tasksync-directory'.  nil means something else (Syncthing,
etc.) moves the files."
  :type '(choice (const git) (const :tag "None" nil)))

(defcustom org-tasksync-git-program "git"
  "Git executable."
  :type 'string)

(defcustom org-tasksync-encryption-key nil
  "Base64 encoded 32 byte key.  When set, new log lines are encrypted.
Encrypted lines from other devices need the same key.  Instead of
putting the key here you can use `org-tasksync-encryption-key-file'."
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
  "File where this device remembers the last synced state of each heading."
  :type 'file)

(defcustom org-tasksync-verbose nil
  "Non-nil means report every sync in the echo area."
  :type 'boolean)

;;;; Constants and small helpers

(defconst org-tasksync-format-version 1)

(defconst org-tasksync-fields
  '("title" "todo" "priority" "tags" "scheduled" "deadline"
    "body" "properties" "archived")
  "Fields of a heading carried by `set' operations.")

(defconst org-tasksync-config-id "#config"
  "Pseudo heading that carries shared settings.")

(defvar org-tasksync--applying nil
  "Non-nil while org-tasksync itself modifies or saves org buffers.")

(defvar org-tasksync--log-cache (make-hash-table :test 'equal)
  "File name -> (ATTRIBUTE-KEY . OPS) for log files already parsed.")

(defvar org-tasksync--cache nil
  "Hash table id -> `org-tasksync-entry' as last synced into the org files.")

(defvar org-tasksync--last-error nil)
(defvar org-tasksync--last-sync nil)
(defvar org-tasksync--git-process nil)
(defvar org-tasksync--timer nil)
(defvar org-tasksync--idle-timer nil)
(defvar org-tasksync--skipped-lines 0)

(defun org-tasksync--org-dir ()
  (file-name-as-directory
   (expand-file-name (or org-tasksync-org-directory org-directory))))

(defun org-tasksync--log-dir ()
  (unless org-tasksync-directory
    (user-error "Set `org-tasksync-directory' first"))
  (expand-file-name "log" org-tasksync-directory))

(defun org-tasksync--own-log-file ()
  (expand-file-name (concat org-tasksync-device ".jsonl") (org-tasksync--log-dir)))

(defun org-tasksync--relative (file)
  (file-relative-name (expand-file-name file) (org-tasksync--org-dir)))

(defun org-tasksync--absolute (relfile)
  (expand-file-name relfile (org-tasksync--org-dir)))

;;;; Time

(defun org-tasksync--now-ms ()
  (car (time-convert nil 1000)))

(defun org-tasksync--ms-to-ts (ms)
  (format-time-string "%Y-%m-%dT%H:%M:%S.%3NZ" (cons ms 1000) t))

(defun org-tasksync--normalize-ts (ts)
  "Return TS in the fixed width form YYYY-MM-DDTHH:MM:SS.mmmZ."
  (cond
   ((not (stringp ts)) "0000-00-00T00:00:00.000Z")
   ((string-match "\\`\\([0-9-]\\{10\\}T[0-9:]\\{8\\}\\)\\(?:\\.\\([0-9]+\\)\\)?Z\\'" ts)
    (let ((frac (or (match-string 2 ts) "")))
      (format "%s.%sZ" (match-string 1 ts)
              (substring (concat frac "000") 0 3))))
   (t ts)))

(defun org-tasksync--ts-to-ms (ts)
  (if (string-match "\\`\\([0-9]\\{4\\}\\)-\\([0-9]\\{2\\}\\)-\\([0-9]\\{2\\}\\)T\\([0-9]\\{2\\}\\):\\([0-9]\\{2\\}\\):\\([0-9]\\{2\\}\\)\\.\\([0-9]\\{3\\}\\)Z\\'" ts)
      (let ((n (lambda (i) (string-to-number (match-string i ts)))))
        (+ (* 1000 (car (time-convert
                         (encode-time (list (funcall n 6) (funcall n 5) (funcall n 4)
                                            (funcall n 3) (funcall n 2) (funcall n 1)
                                            nil nil t))
                         1)))
           (funcall n 7)))
    0))

;;;; Operations

(cl-defstruct (org-tasksync-op (:constructor org-tasksync-op--make)
                               (:copier nil))
  v op id field value base parent file fields ts dev seq)

(defun org-tasksync--op-key (op)
  (format "%s|%s" (org-tasksync-op-dev op) (org-tasksync-op-seq op)))

(defun org-tasksync--op-stamp (op)
  (format "%s|%s|%s" (org-tasksync-op-ts op) (org-tasksync-op-dev op)
          (org-tasksync-op-seq op)))

(defun org-tasksync--stamp< (a b)
  "Compare stamp strings \"TS|DEV|SEQ\" in operation order."
  (let ((pa (split-string a "|")) (pb (split-string b "|")))
    (cond ((not (equal (nth 0 pa) (nth 0 pb))) (string< (nth 0 pa) (nth 0 pb)))
          ((not (equal (nth 1 pa) (nth 1 pb))) (string< (nth 1 pa) (nth 1 pb)))
          (t (< (string-to-number (or (nth 2 pa) "0"))
                (string-to-number (or (nth 2 pb) "0")))))))

(defun org-tasksync--op< (a b)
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

(defun org-tasksync--normalize (field value)
  (pcase field
    ((or "title" "body") (if (stringp value) value ""))
    ((or "todo" "priority") (and (stringp value) (not (string-empty-p value)) value))
    ("tags" (cl-remove-if-not #'stringp (append value nil)))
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
    (_ (or value :null))))

(defun org-tasksync--json-to-op (obj)
  "Convert parsed JSON alist OBJ into an `org-tasksync-op', or nil."
  (let ((get (lambda (k) (cdr (assq k obj)))))
    (when (and (numberp (funcall get 'v))
               (member (funcall get 'op) '("create" "set" "move"))
               (stringp (funcall get 'id))
               (stringp (funcall get 'dev))
               (integerp (funcall get 'seq)))
      (let ((field (funcall get 'field)))
        (org-tasksync-op--make
         :v (funcall get 'v)
         :op (funcall get 'op)
         :id (funcall get 'id)
         :field field
         :value (and (stringp field) (org-tasksync--normalize field (funcall get 'value)))
         :base (funcall get 'base)
         :parent (funcall get 'parent)
         :file (funcall get 'file)
         :fields (cl-loop for (k . v) in (funcall get 'fields)
                          for name = (symbol-name k)
                          collect (cons name (org-tasksync--normalize name v)))
         :ts (org-tasksync--normalize-ts (funcall get 'ts))
         :dev (funcall get 'dev)
         :seq (funcall get 'seq))))))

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
  (let ((b64 (or org-tasksync-encryption-key
                 (and org-tasksync-encryption-key-file
                      (file-readable-p org-tasksync-encryption-key-file)
                      (with-temp-buffer
                        (insert-file-contents org-tasksync-encryption-key-file)
                        (buffer-string))))))
    (when (and b64 (not (string-empty-p (string-trim b64))))
      (let ((key (base64-decode-string (string-trim b64))))
        (unless (= (length key) 32)
          (user-error "org-tasksync: the encryption key must be 32 bytes"))
        key))))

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
  (let ((bytes
         (ignore-errors
           (with-temp-buffer
             (set-buffer-multibyte nil)
             (when (zerop (call-process "head" "/dev/urandom" t nil "-c" (number-to-string n)))
               (buffer-string))))))
    (if (and bytes (= (length bytes) n))
        bytes
      (let ((acc ""))
        (while (< (length acc) n)
          (setq acc (concat acc (secure-hash 'sha256
                                             (format "%S%S%S%S" (current-time) (random)
                                                     (emacs-pid) acc)
                                             nil nil t))))
        (substring acc 0 n)))))

(defun org-tasksync--encode-line (json)
  (let ((key (org-tasksync--key)))
    (if key
        (concat "E1:" (base64-encode-string
                       (org-tasksync-seal key (org-tasksync--random-bytes 12)
                                          (encode-coding-string json 'utf-8 t))
                       t))
      json)))

(defun org-tasksync--decode-line (line)
  "Return the JSON text of LINE, decrypting it when needed, or nil."
  (cond
   ((string-prefix-p "{" line) line)
   ((string-prefix-p "E1:" line)
    (let ((key (org-tasksync--key)))
      (when key
        (let ((pt (ignore-errors
                    (org-tasksync-open key (base64-decode-string (substring line 3))))))
          (and pt (decode-coding-string pt 'utf-8 t))))))
   (t nil)))

(defun org-tasksync-generate-key ()
  "Generate a new encryption key, copy it to the kill ring and show it."
  (interactive)
  (let ((key (base64-encode-string (org-tasksync--random-bytes 32) t)))
    (kill-new key)
    (message "org-tasksync key (copied): %s" key)
    key))

;;;;; Reading and writing logs

(defun org-tasksync--parse-log-text (text)
  "Parse the content TEXT of a log file into a list of ops."
  (let* ((lines (split-string text "\n"))
         ;; The last element is the text after the final newline: either
         ;; empty or a line that is still being written.
         (complete (butlast lines))
         ops)
    (dolist (line complete)
      (let ((line (string-trim-right line "\r")))
        (unless (string-empty-p line)
          (let* ((json (org-tasksync--decode-line line))
                 (obj (and json (ignore-errors
                                  (json-parse-string json :object-type 'alist
                                                     :array-type 'list
                                                     :null-object nil
                                                     :false-object nil))))
                 (op (and obj (org-tasksync--json-to-op obj))))
            (if op (push op ops) (cl-incf org-tasksync--skipped-lines))))))
    (nreverse ops)))

(defun org-tasksync--read-log-file (file)
  (let* ((attrs (file-attributes file))
         (key (list (file-attribute-size attrs)
                    (file-attribute-modification-time attrs)
                    (and (org-tasksync--key) t)))
         (cached (gethash file org-tasksync--log-cache)))
    (if (and cached (equal (car cached) key))
        (cdr cached)
      (let ((ops (with-temp-buffer
                   (let ((coding-system-for-read 'utf-8-unix))
                     (insert-file-contents file))
                   (org-tasksync--parse-log-text (buffer-string)))))
        (puthash file (cons key ops) org-tasksync--log-cache)
        ops))))

(defun org-tasksync--read-all-ops ()
  (setq org-tasksync--skipped-lines 0)
  (let ((dir (org-tasksync--log-dir)))
    (when (file-directory-p dir)
      (cl-loop for f in (directory-files dir t "\\.jsonl\\'")
               append (org-tasksync--read-log-file f)))))

(defun org-tasksync--append-ops (ops)
  "Append OPS to this device's log file."
  (when ops
    (let ((file (org-tasksync--own-log-file)))
      (make-directory (file-name-directory file) t)
      ;; Never glue a new line onto a line left half written by a crash.
      (when (and (file-exists-p file)
                 (> (file-attribute-size (file-attributes file)) 0)
                 (with-temp-buffer
                   (set-buffer-multibyte nil)
                   (insert-file-contents-literally file)
                   (/= (char-before (point-max)) ?\n)))
        (write-region "\n" nil file t 'silent))
      (let ((coding-system-for-write 'utf-8-unix))
        (write-region (mapconcat (lambda (op)
                                   (concat (org-tasksync--encode-line
                                            (org-tasksync--op-to-json op))
                                           "\n"))
                                 ops "")
                      nil file t 'silent)))))

;;;; Merged state

(cl-defstruct (org-tasksync-node (:constructor org-tasksync-node--make)
                                 (:copier nil))
  id created parent file
  (values (make-hash-table :test 'equal))
  (stamps (make-hash-table :test 'equal))
  conflicts
  created-stamp)

(defun org-tasksync-node-get (node field)
  (gethash field (org-tasksync-node-values node)
           (org-tasksync--normalize field nil)))

(defun org-tasksync--set-field (node field value stamp base)
  (let ((values (org-tasksync-node-values node))
        (stamps (org-tasksync-node-stamps node)))
    (when (equal field "body")
      (let ((cur (gethash field values))
            (cur-stamp (gethash field stamps)))
        (when (and cur-stamp
                   (stringp cur) (not (string-empty-p cur))
                   (not (equal cur value))
                   (not (equal base cur-stamp)))
          (setf (org-tasksync-node-conflicts node)
                (append (org-tasksync-node-conflicts node)
                        (list (list :value cur :stamp cur-stamp)))))))
    (puthash field value values)
    (puthash field stamp stamps)))

(defun org-tasksync-reduce (ops)
  "Merge OPS (from all devices, any order) into a hash table id -> node.
Also return the largest ts seen as the second value of a cons:
\(STATE . MAX-TS)."
  (let ((seen (make-hash-table :test 'equal))
        (state (make-hash-table :test 'equal))
        (unique nil)
        (max-ts ""))
    (dolist (op ops)
      (let ((k (org-tasksync--op-key op)))
        (unless (gethash k seen)
          (puthash k t seen)
          (push op unique))))
    (dolist (op (sort unique #'org-tasksync--op<))
      (let* ((id (org-tasksync-op-id op))
             (node (or (gethash id state)
                       (puthash id (org-tasksync-node--make :id id) state)))
             (stamp (org-tasksync--op-stamp op)))
        (when (string< max-ts (org-tasksync-op-ts op))
          (setq max-ts (org-tasksync-op-ts op)))
        (pcase (org-tasksync-op-op op)
          ("create"
           (unless (org-tasksync-node-created-stamp node)
             (setf (org-tasksync-node-created-stamp node) stamp))
           (setf (org-tasksync-node-created node) t
                 (org-tasksync-node-parent node) (org-tasksync-op-parent op)
                 (org-tasksync-node-file node) (org-tasksync-op-file op))
           (dolist (f (org-tasksync-op-fields op))
             (org-tasksync--set-field node (car f) (cdr f) stamp nil)))
          ("set"
           (when (stringp (org-tasksync-op-field op))
             (org-tasksync--set-field node (org-tasksync-op-field op)
                                      (org-tasksync-op-value op) stamp
                                      (org-tasksync-op-base op))))
          ("move"
           (setf (org-tasksync-node-parent node) (org-tasksync-op-parent op))
           (when (org-tasksync-op-file op)
             (setf (org-tasksync-node-file node) (org-tasksync-op-file op)))))))
    (cons state max-ts)))

(defun org-tasksync--ancestors (state id)
  "Ids of the ancestors of ID in STATE, nearest first.  Stops at cycles."
  (let ((seen (list id)) result
        (p (let ((n (gethash id state))) (and n (org-tasksync-node-parent n)))))
    (while (and p (not (member p seen)))
      (push p seen)
      (push p result)
      (let ((n (gethash p state)))
        (setq p (and n (org-tasksync-node-parent n)))))
    (nreverse result)))

(defun org-tasksync-effectively-archived-p (state id)
  (cl-some (lambda (i) (let ((n (gethash i state)))
                         (and n (org-tasksync-node-get n "archived"))))
           (cons id (org-tasksync--ancestors state id))))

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

;;;; Comparing values as they appear in org

(defun org-tasksync--org-form (field value)
  "VALUE of FIELD as it ends up after being written into an org file."
  (pcase field
    ("body" (string-trim-right (org-tasksync--sanitize-body value)))
    ("title" (org-tasksync--sanitize-title value))
    (_ value)))

(defun org-tasksync--same-in-org-p (field a b)
  (equal (org-tasksync--org-form field a) (org-tasksync--org-form field b)))

;;;; Reading org entries

(cl-defstruct (org-tasksync-entry (:constructor org-tasksync-entry--make)
                                  (:copier nil))
  id parent file
  (values (make-hash-table :test 'equal))
  body-stamp rendered-conflicts)

(defun org-tasksync-entry-get (entry field)
  (gethash field (org-tasksync-entry-values entry)
           (org-tasksync--normalize field nil)))

(defun org-tasksync--sanitize-body (body)
  "Make BODY safe to put below a heading (no line may start a heading)."
  (replace-regexp-in-string "^\\(\\*+[ \t]\\|:END:\\)" " \\1" (or body "") t))

(defun org-tasksync--sanitize-title (title)
  (string-trim (replace-regexp-in-string "[\n\r]+" " " (or title ""))))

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

(defun org-tasksync--read-entry (relfile)
  "Read the heading at point."
  (let* ((comp (org-heading-components))
         (tags (org-tasksync--split-tags (nth 5 comp)))
         (entry (org-tasksync-entry--make
                 :id (org-entry-get nil "ID")
                 :parent (save-excursion
                           (and (org-up-heading-safe) (org-entry-get nil "ID")))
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
    entry))

(defun org-tasksync--split-tags (s)
  (and s (split-string s ":" t)))

(defun org-tasksync--parse-buffer (relfile)
  "Return the entries of the current buffer, in document order."
  (let (entries)
    (org-with-wide-buffer
     (goto-char (point-min))
     (while (re-search-forward org-outline-regexp-bol nil t)
       (save-excursion
         (beginning-of-line)
         (when (org-at-heading-p)
           (let ((e (org-tasksync--read-entry relfile)))
             (when (org-tasksync-entry-id e) (push e entries)))))))
    (nreverse entries)))

(defun org-tasksync--ensure-ids ()
  "Give every heading of the current buffer an ID property."
  (org-with-wide-buffer
   (goto-char (point-min))
   (while (re-search-forward org-outline-regexp-bol nil t)
     (save-excursion
       (beginning-of-line)
       (when (and (org-at-heading-p) (not (org-entry-get nil "ID")))
         (org-id-get-create))))))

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
                         (org-tasksync--sanitize-title (gethash "title" values))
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
           (body (string-trim-right (org-tasksync--sanitize-body body))))
      (goto-char (car r))
      (unless (bolp) (insert "\n"))
      (let ((beg (point)) (end (+ (cdr r) (- (point) (car r)))))
        (delete-region beg end)
        (unless (string-empty-p body)
          (insert body "\n"))))))

(defun org-tasksync--write-conflict (conflict)
  "Insert CONFLICT (a plist with :value and :stamp) as a CONFLICT drawer."
  (org-tasksync--ensure-newline-after-heading)
  (save-excursion
    (org-back-to-heading t)
    (org-end-of-meta-data nil)
    (unless (bolp) (insert "\n"))
    (let ((who (split-string (plist-get conflict :stamp) "|")))
      (insert ":CONFLICT:\n"
              (format "- 競合で退避した本文（%s, %s）\n" (nth 1 who) (nth 0 who))
              (string-trim-right (org-tasksync--sanitize-body (plist-get conflict :value)))
              "\n:END:\n"))))

(defun org-tasksync--done-keyword-p (kw)
  (and kw (member kw org-done-keywords)))

(defun org-tasksync--write-entry (node entry base)
  "Make the heading at point match NODE.  ENTRY is what it contains now.
BASE is the cache entry that records which conflicts were already written."
  (let* ((new (org-tasksync-node-values node))
         (get-new (lambda (f) (org-tasksync-node-get node f)))
         (get-old (lambda (f) (if entry (org-tasksync-entry-get entry f)
                                (org-tasksync--normalize f nil))))
         (changed (lambda (f) (not (org-tasksync--same-in-org-p
                                    f (funcall get-new f) (funcall get-old f)))))
         (archived-tag (and (eq org-tasksync-archive-method 'tag) (funcall get-new "archived"))))
    (when (or (cl-some changed '("title" "todo" "priority" "tags" "archived")))
      (org-tasksync--write-heading-line new archived-tag))
    (when (cl-some changed '("scheduled" "deadline" "todo"))
      (let* ((todo-changed (funcall changed "todo"))
             (now-done (org-tasksync--done-keyword-p (funcall get-new "todo")))
             (action (cond ((not todo-changed) 'keep)
                           ((and now-done org-log-done) 'add)
                           (now-done 'keep)
                           (t 'remove)))
             (stamp (gethash "todo" (org-tasksync-node-stamps node)))
             (closed-time (if stamp
                              (cons (org-tasksync--ts-to-ms (car (split-string stamp "|"))) 1000)
                            nil)))
        (org-tasksync--write-planning (funcall get-new "scheduled") (funcall get-new "deadline")
                                      action closed-time)))
    (when (funcall changed "properties")
      (org-tasksync--write-properties (funcall get-new "properties") (funcall get-old "properties")))
    (when (funcall changed "body")
      (org-tasksync--write-body (funcall get-new "body")))
    (let ((rendered (and base (org-tasksync-entry-rendered-conflicts base))))
      (dolist (c (org-tasksync-node-conflicts node))
        (unless (member (plist-get c :stamp) rendered)
          (org-tasksync--write-conflict c))))))

(defun org-tasksync--subtree-text-and-delete ()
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
         (ignore m)
         (concat (make-string n ?*) (match-string 2 m))))
     text t t)))

(defun org-tasksync--goto-insertion-point (parent-id)
  "Move point to where a child of PARENT-ID should go in the current buffer.
Return the level for the new heading."
  (widen)
  (if (and parent-id (org-tasksync--goto-id parent-id))
      (let ((level (org-current-level)))
        (org-end-of-subtree t t)
        (unless (bolp) (insert "\n"))
        (org-get-valid-level level 1))
    (goto-char (point-max))
    (unless (bolp) (insert "\n"))
    1))

(defun org-tasksync--insert-text-at-parent (text level parent-id)
  (let ((target (org-tasksync--goto-insertion-point parent-id)))
    (let ((start (point)))
      (insert (org-tasksync--relevel text level target))
      (goto-char start))))

(defun org-tasksync--insert-new (node)
  "Insert a heading for NODE in the current buffer and leave point on it."
  (let* ((id (org-tasksync-node-id node))
         (level (org-tasksync--goto-insertion-point (org-tasksync-node-parent node)))
         (start (point)))
    (insert (make-string level ?*) " x\n:PROPERTIES:\n:ID:       " id "\n:END:\n")
    (goto-char start)
    (org-tasksync--write-entry node nil nil)
    (goto-char start)))

;;;; Archive files

(defun org-tasksync--archive-file ()
  "Archive file for the entry at point (or the buffer), or nil."
  (ignore-errors
    (car (org-archive--compute-location
          (or (org-entry-get nil "ARCHIVE" 'inherit) org-archive-location)))))

;;;; Local state cache

(defun org-tasksync--load-cache ()
  (setq org-tasksync--cache
        (or (and (file-readable-p org-tasksync-state-file)
                 (ignore-errors
                   (with-temp-buffer
                     (insert-file-contents org-tasksync-state-file)
                     (let ((data (read (current-buffer))))
                       (and (equal (plist-get data :version) 1)
                            (equal (plist-get data :directory)
                                   (expand-file-name org-tasksync-directory))
                            (plist-get data :entries))))))
            (make-hash-table :test 'equal))))

(defun org-tasksync--save-cache ()
  (let ((print-length nil) (print-level nil) (print-circle nil)
        (coding-system-for-write 'utf-8-unix))
    (make-directory (file-name-directory (expand-file-name org-tasksync-state-file)) t)
    (with-temp-file org-tasksync-state-file
      (insert ";; org-tasksync state -*- mode: lisp-data -*-\n")
      (prin1 (list :version 1
                   :directory (expand-file-name org-tasksync-directory)
                   :entries org-tasksync--cache)
             (current-buffer)))))

(defun org-tasksync--entry-from-node (node rendered)
  (let ((e (org-tasksync-entry--make :id (org-tasksync-node-id node)
                                     :parent (org-tasksync-node-parent node)
                                     :file (org-tasksync-node-file node)
                                     :body-stamp (gethash "body" (org-tasksync-node-stamps node))
                                     :rendered-conflicts rendered)))
    (dolist (f org-tasksync-fields)
      (puthash f (org-tasksync-node-get node f) (org-tasksync-entry-values e)))
    e))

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

(defun org-tasksync--keywords-value ()
  "Return the TODO keyword configuration as an alist for the #config node."
  (let ((active (cl-set-difference org-todo-keywords-1 org-done-keywords :test #'equal)))
    `((active . ,(vconcat active)) (done . ,(vconcat org-done-keywords)))))

(defun org-tasksync--make-op (kind id &rest props)
  (apply #'org-tasksync-op--make :v 1 :op kind :id id props))

(defun org-tasksync--stamp-ops (ops seq max-ts)
  "Give OPS seq numbers and timestamps.  Return the stamped list."
  (let ((last (max (org-tasksync--now-ms)
                   (1+ (if (string-empty-p max-ts) 0 (org-tasksync--ts-to-ms max-ts))))))
    (dolist (op ops)
      (setf (org-tasksync-op-seq op) (cl-incf seq)
            (org-tasksync-op-dev op) org-tasksync-device
            (org-tasksync-op-ts op) (org-tasksync--ms-to-ts last))
      (cl-incf last))
    ops))

(defun org-tasksync--diff-entry (entry base node)
  "Operations turning BASE (cache entry or nil) into ENTRY.
NODE is the merged state of the same id (or nil when unknown)."
  (let ((id (org-tasksync-entry-id entry))
        ops)
    (if (not (and node (org-tasksync-node-created node)))
        (list (org-tasksync--make-op
               "create" id
               :parent (org-tasksync-entry-parent entry)
               :file (org-tasksync-entry-file entry)
               :fields (cl-loop for f in org-tasksync-fields
                                collect (cons f (org-tasksync-entry-get entry f)))))
      (dolist (f org-tasksync-fields)
        (let ((v (org-tasksync-entry-get entry f)))
          (when (and (not (org-tasksync--same-in-org-p
                           f v (if base (org-tasksync-entry-get base f)
                                 (org-tasksync-node-get node f))))
                     (not (org-tasksync--same-in-org-p f v (org-tasksync-node-get node f))))
            (push (org-tasksync--make-op
                   "set" id :field f :value v
                   :base (and (equal f "body")
                              (if base (org-tasksync-entry-body-stamp base)
                                (gethash "body" (org-tasksync-node-stamps node)))))
                  ops))))
      (let ((p (org-tasksync-entry-parent entry))
            (file (org-tasksync-entry-file entry)))
        (when (and (not (and (equal p (if base (org-tasksync-entry-parent base)
                                        (org-tasksync-node-parent node)))
                             (equal file (if base (org-tasksync-entry-file base)
                                           (org-tasksync-node-file node)))))
                   (not (and (equal p (org-tasksync-node-parent node))
                             (equal file (org-tasksync-node-file node)))))
          (push (org-tasksync--make-op "move" id :parent p :file file) ops)))
      (nreverse ops))))

(defun org-tasksync--entry-up-to-date-p (node entry base file)
  "Non-nil if writing NODE over ENTRY would change nothing.
BASE is the cache entry of the same id and FILE the file NODE belongs in."
  (and (equal (org-tasksync-entry-parent entry) (org-tasksync-node-parent node))
       (equal (org-tasksync-entry-file entry) file)
       (not (and (org-tasksync-node-get node "archived")
                 (eq org-tasksync-archive-method 'move)))
       (cl-every (lambda (f) (org-tasksync--same-in-org-p
                              f (org-tasksync-node-get node f)
                              (org-tasksync-entry-get entry f)))
                 org-tasksync-fields)
       (let ((rendered (and base (org-tasksync-entry-rendered-conflicts base))))
         (cl-every (lambda (c) (member (plist-get c :stamp) rendered))
                   (org-tasksync-node-conflicts node)))))

(defun org-tasksync--find-in-archives (id files)
  "Find ID in the archive files of FILES.  Return its buffer or nil."
  (cl-loop for f in files
           for archive = (ignore-errors
                           (with-current-buffer (org-tasksync--file-buffer f)
                             (org-tasksync--archive-file)))
           when (and archive (file-exists-p archive))
           do (let ((buf (org-tasksync--file-buffer archive)))
                (when (with-current-buffer buf (save-excursion (org-tasksync--goto-id id)))
                  (cl-return buf)))))

(defun org-tasksync-sync-local ()
  "Exchange changes between the org files and the logs on disk."
  (interactive)
  (unless org-tasksync-directory
    (user-error "Set `org-tasksync-directory' first"))
  (unless org-tasksync--cache (org-tasksync--load-cache))
  (let* ((org-tasksync--applying t)
         (all-ops (org-tasksync--read-all-ops))
         (reduced (org-tasksync-reduce all-ops))
         (state (car reduced))
         (max-ts (cdr reduced))
         (own-seq (or (cl-loop for op in all-ops
                               when (equal (org-tasksync-op-dev op) org-tasksync-device)
                               maximize (org-tasksync-op-seq op))
                      0))
         (configured (org-tasksync--configured-files))
         (files (delete-dups
                 (append configured
                         (cl-loop for node being the hash-values of state
                                  for f = (org-tasksync-node-file node)
                                  when (and f (org-tasksync-node-created node)
                                            (not (org-tasksync-effectively-archived-p
                                                  state (org-tasksync-node-id node))))
                                  collect (org-tasksync--absolute f))
                         (list (org-tasksync--absolute org-tasksync-inbox-file)))))
         (deferred nil)
         (processed nil)
         (entries (make-hash-table :test 'equal))
         (touched nil)
         (local-ops nil))
    ;; 1. Read the org files (buffers with unsaved changes are left alone).
    (dolist (file files)
      (when (or (file-exists-p file) (find-buffer-visiting file))
        (let ((buf (org-tasksync--file-buffer file)))
          (with-current-buffer buf
            (if (buffer-modified-p)
                (push (org-tasksync--relative file) deferred)
              (push (org-tasksync--relative file) processed)
              (let ((before (buffer-modified-tick)))
                (org-tasksync--ensure-ids)
                (unless (= before (buffer-modified-tick)) (push buf touched)))
              (dolist (e (org-tasksync--parse-buffer (org-tasksync--relative file)))
                (unless (gethash (org-tasksync-entry-id e) entries)
                  (puthash (org-tasksync-entry-id e) e entries))))))))
    ;; 2. Local changes -> operations.
    (when-let ((buf (cl-find-if (lambda (f) (find-buffer-visiting f)) configured)))
      (with-current-buffer (find-buffer-visiting buf)
        (let ((kw (org-tasksync--keywords-value))
              (cur (let ((n (gethash org-tasksync-config-id state)))
                     (and n (org-tasksync-node-get n "keywords")))))
          (unless (equal (org-tasksync--normalize-json kw) (org-tasksync--normalize-json cur))
            (push (org-tasksync--make-op "set" org-tasksync-config-id
                                         :field "keywords" :value kw)
                  local-ops)))))
    (maphash
     (lambda (id entry)
       (setq local-ops
             (append (reverse (org-tasksync--diff-entry entry (gethash id org-tasksync--cache)
                                                        (gethash id state)))
                     local-ops)))
     entries)
    ;; Headings that disappeared (deleted, or archived by moving) are archived.
    (unless deferred
      (let (vanished)
        (maphash (lambda (id base)
                   (when (and (not (gethash id entries))
                              (member (org-tasksync-entry-file base) processed)
                              (not (org-tasksync-entry-get base "archived"))
                              (let ((n (gethash id state)))
                                (and n (not (org-tasksync-effectively-archived-p state id)))))
                     (push id vanished)))
                 org-tasksync--cache)
        (dolist (id vanished)
          (let ((p (org-tasksync-entry-parent (gethash id org-tasksync--cache))))
            (unless (member p vanished)
              (push (org-tasksync--make-op "set" id :field "archived" :value t) local-ops))))))
    (setq local-ops (nreverse local-ops))
    (when local-ops
      (org-tasksync--stamp-ops local-ops own-seq max-ts)
      (org-tasksync--append-ops local-ops)
      (setq reduced (org-tasksync-reduce (append all-ops local-ops))
            state (car reduced)))
    ;; 3. Write the merged state into the org files.
    (let ((ids (cl-loop for id being the hash-keys of state
                        for node = (gethash id state)
                        when (and (org-tasksync-node-created node)
                                  (not (string-prefix-p "#" id)))
                        collect id)))
      ;; Parents before children; siblings in the order they were created.
      (setq ids (sort ids (lambda (a b)
                            (let ((da (length (org-tasksync--ancestors state a)))
                                  (db (length (org-tasksync--ancestors state b)))
                                  (sa (or (org-tasksync-node-created-stamp (gethash a state)) ""))
                                  (sb (or (org-tasksync-node-created-stamp (gethash b state)) "")))
                              (cond ((/= da db) (< da db))
                                    ((not (equal sa sb)) (org-tasksync--stamp< sa sb))
                                    (t (string< a b)))))))
      (dolist (id ids)
        (let* ((node (gethash id state))
               (entry (gethash id entries))
               (base (gethash id org-tasksync--cache))
               (file (or (org-tasksync-node-file node) org-tasksync-inbox-file))
               (archived (org-tasksync-effectively-archived-p state id))
               (self-archived (org-tasksync-node-get node "archived"))
               (done nil))
          (cond
           ;; Present and already up to date: no need to look into the buffer.
           ((and entry (org-tasksync--entry-up-to-date-p node entry base file))
            (setq done t))
           ;; Present in the org files.
           (entry
            (unless (or (member (org-tasksync-entry-file entry) deferred)
                        (member file deferred))
              (let ((buf (org-tasksync--file-buffer
                          (org-tasksync--absolute (org-tasksync-entry-file entry)))))
                (with-current-buffer buf
                  (when (org-tasksync--goto-id id)
                    ;; Refile.
                    (unless (and (equal (org-tasksync-entry-parent entry)
                                        (org-tasksync-node-parent node))
                                 (equal (org-tasksync-entry-file entry) file))
                      (let* ((cut (org-tasksync--subtree-text-and-delete))
                             (target (org-tasksync--file-buffer (org-tasksync--absolute file))))
                        (push buf touched)
                        (with-current-buffer target
                          (org-tasksync--insert-text-at-parent
                           (car cut) (cdr cut) (org-tasksync-node-parent node))
                          (push target touched)
                          (setq buf target))))
                    (with-current-buffer buf
                      (when (org-tasksync--goto-id id)
                        (let ((tick (buffer-modified-tick)))
                          (org-tasksync--write-entry node entry base)
                          (unless (= tick (buffer-modified-tick)) (push buf touched)))
                        (when (and self-archived (eq org-tasksync-archive-method 'move))
                          (org-tasksync--goto-id id)
                          (let ((archive (org-tasksync--archive-file)))
                            (org-archive-subtree)
                            (when archive
                              (push (org-tasksync--file-buffer archive) touched)))
                          (push buf touched)))))))
              (setq done t)))
           ;; Not present and should not be shown.
           (archived (setq done t))
           ;; Not present: unarchive or create.
           ((not (or (member file deferred)
                     (and base (member (org-tasksync-entry-file base) deferred))))
            (let* ((target (org-tasksync--file-buffer (org-tasksync--absolute file)))
                   (from-archive (and base (org-tasksync-entry-get base "archived")
                                      (org-tasksync--find-in-archives id files))))
              (if from-archive
                  (let ((cut (with-current-buffer from-archive
                               (org-tasksync--goto-id id)
                               (push from-archive touched)
                               (org-tasksync--subtree-text-and-delete))))
                    (with-current-buffer target
                      (org-tasksync--insert-text-at-parent (car cut) (cdr cut)
                                                           (org-tasksync-node-parent node))
                      (when (org-tasksync--goto-id id)
                        (org-tasksync--write-entry node (org-tasksync--read-entry file) base))))
                (with-current-buffer target
                  (org-tasksync--insert-new node)))
              (push target touched)
              (setq done t))))
          (when done
            (puthash id (org-tasksync--entry-from-node
                         node (mapcar (lambda (c) (plist-get c :stamp))
                                      (org-tasksync-node-conflicts node)))
                     org-tasksync--cache)))))
    ;; 4. Save what changed.
    (dolist (buf (delete-dups touched))
      (when (and (buffer-live-p buf) (buffer-modified-p buf) (buffer-file-name buf))
        (with-current-buffer buf
          (let ((before-save-hook nil))
            (save-buffer)))))
    (org-tasksync--save-cache)
    (setq org-tasksync--last-sync (current-time)
          org-tasksync--last-error nil)
    (when (or org-tasksync-verbose (called-interactively-p 'interactive))
      (message "org-tasksync: %d local change(s) recorded%s%s"
               (length local-ops)
               (if deferred (format ", skipped unsaved: %s" (string-join deferred " ")) "")
               (if (> org-tasksync--skipped-lines 0)
                   (format ", %d unreadable log line(s)" org-tasksync--skipped-lines) "")))
    (length local-ops)))

(defun org-tasksync--normalize-json (v)
  "Normalize keyword config V (alist or nil) for comparison."
  (and v (list (append (cdr (assq 'active v)) nil)
               (append (cdr (assq 'done v)) nil))))

;;;; Git transport

(defconst org-tasksync--git-script "
set -u
f=\"log/$ORG_TASKSYNC_DEVICE.jsonl\"
[ -f \"$f\" ] && git add -- \"$f\"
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

(defun org-tasksync--git (callback)
  "Commit, pull and push the log repository, then call CALLBACK with success."
  (if (process-live-p org-tasksync--git-process)
      (funcall callback nil)
    (let* ((default-directory (file-name-as-directory (expand-file-name org-tasksync-directory)))
           (process-environment (cons (concat "ORG_TASKSYNC_DEVICE=" org-tasksync-device)
                                      (cons "GIT_TERMINAL_PROMPT=0" process-environment)))
           (buf (get-buffer-create " *org-tasksync-git*")))
      (with-current-buffer buf (erase-buffer))
      (setq org-tasksync--git-process
            (make-process
             :name "org-tasksync-git"
             :buffer buf
             :command (list "sh" "-c" org-tasksync--git-script)
             :noquery t
             :sentinel
             (lambda (proc _event)
               (unless (process-live-p proc)
                 (let ((ok (zerop (process-exit-status proc))))
                   (unless ok
                     (setq org-tasksync--last-error
                           (with-current-buffer (process-buffer proc)
                             (string-trim (buffer-string))))
                     (message "org-tasksync: git failed: %s" org-tasksync--last-error))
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
      (princ (format "Device: %s\nDirectory: %s\nLast sync: %s\nLast error: %s\n\n"
                     org-tasksync-device org-tasksync-directory
                     (if org-tasksync--last-sync
                         (format-time-string "%F %T" org-tasksync--last-sync) "-")
                     (or org-tasksync--last-error "-")))
      (princ "Device        seq   last operation (UTC)\n")
      (maphash (lambda (dev v) (princ (format "%-12s %5d   %s\n" dev (car v) (cdr v)))) devs)
      (when (> org-tasksync--skipped-lines 0)
        (princ (format "\n%d log line(s) could not be read (wrong key?)\n"
                       org-tasksync--skipped-lines))))))

(provide 'org-tasksync)
;;; org-tasksync.el ends here
