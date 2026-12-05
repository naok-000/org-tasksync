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
;; changes from other devices are written into the org files.  A sync
;; neither reads nor writes a buffer with unsaved changes.  By default
;; (`org-tasksync-save-buffers') such buffers are saved before the sync,
;; except the one being typed in when a timer runs it.
;;
;; A sync runs in four steps (see `org-tasksync-sync-local'):
;;   1. read the logs and merge them into a state (`org-tasksync-reduce'),
;;   2. add missing IDs, delete the copy an interrupted move left, give
;;      headings with a copied ID a new ID, and then read the org files
;;      (`org-tasksync--collect'),
;;   3. turn local edits into operations (`org-tasksync--local-ops'),
;;   4. write the merged state into the org files (`org-tasksync--apply').
;; The cache `org-tasksync-cache-file' remembers what step 4 wrote, so
;; that step 3 can tell local edits from changes made by other devices.
;;
;; Terms used in names and comments:
;;   writer        "DEVICE@INSTALL", the author of a log (protocol §1).
;;   op            one operation, a line of a log (`org-tasksync-op').
;;   op key        "DEV:SEQ", which identifies an op; the protocol's `base'
;;                 of a body edit is the op key of the body it replaced.
;;   set-by        the op that last set a field, kept per field of a node.
;;   merged state  the result of all ops (`org-tasksync-state'); a node
;;                 (`org-tasksync-node') per heading id.
;;   entry         a heading as read from an org buffer (`org-tasksync-entry').
;;   cache         per heading, what this device last wrote and read back
;;                 (`org-tasksync-cached', in `org-tasksync--cache').  Its
;;                 file also holds this device's writer id and counters:
;;                 deleting it makes a new writer and loses the local edits
;;                 made since the last sync, except bodies.
;;   read-back     what org reads from a heading right after it is written,
;;                 which may differ from what was written.
;;   prior         the cache slots that keep what the cache held for a
;;                 heading before a sync recorded it again, from the cache
;;                 save before that sync saves the org files to the one
;;                 after (`org-tasksync--maybe-unsaved-p').  Emacs stopping
;;                 in between leaves org files that show either.
;;   shown         what the org files may show for a heading: what the cache
;;                 recorded, and the prior values, place and CONFLICT
;;                 drawers while those are kept (`org-tasksync--shown-values',
;;                 `org-tasksync--shown-places', `org-tasksync--shown-conflicts').
;;   deferred file a file whose buffer has unsaved changes; a sync neither
;;                 reads nor writes it.  A heading is deferred when step 4
;;                 writes nothing for it because of such a file: the file it
;;                 is in or its effective file, or any file when the heading
;;                 is absent.  Its cache entry stays, or records it as read.
;;   waiting       a heading whose parent is not in its target file yet; it
;;                 stays where it is, or out of the org files, until the
;;                 parent arrives.
;;   vanished      a heading the cache has as not archived and that this
;;                 sync did not find in the org files: deleted, or moved
;;                 out by `org-archive-subtree'.  Step 3 records the edits
;;                 found in an archive file and, unless the merged state
;;                 archived it already, sends `set archived = true' for it.
;;   hidden        a heading archived in the merged state and absent from
;;                 the org files.  Step 4 writes nothing for it and caches
;;                 it as archived, so that it does not count as vanished.
;;   held          local changes not recorded because there were too many
;;                 (`org-tasksync-bulk-limit').
;;   internal id   an id starting with "#", for pseudo headings such as
;;                 "#config/WRITER"; they are never written into org files.
;;   conflict      a body that lost to a concurrent edit; Emacs shows it as
;;                 a CONFLICT drawer.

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

(defconst org-tasksync--device-re "[A-Za-z0-9_-]\\{1,64\\}"
  "Device names (protocol §1).")

(defcustom org-tasksync-device
  (let ((name (replace-regexp-in-string
               "[^A-Za-z0-9_-]" "-"
               (downcase (car (split-string (system-name) "\\."))))))
    (if (string-empty-p name) "emacs" name))
  "Name of this device.  It names the log files this device writes to.
Use 1 to 64 of the characters A-Z a-z 0-9 _ -.  Give each device its
own name so that the status and CONFLICT labels tell them apart; equal
names still sync (protocol §1)."
  :type 'string)

(defcustom org-tasksync-org-directory nil
  "Directory that file names in the log are relative to.
nil means `org-directory'."
  :type '(choice (const nil) directory))

(defcustom org-tasksync-files nil
  "Org files that every sync reads.  nil means `org-agenda-files'.
A sync also reads the files that the logs or the cache name, such as
`org-tasksync-inbox-file', and every org buffer visiting a file in the
org directory that does not exist on disk yet.  Opening another existing
org file does not bring it into sync."
  :type '(repeat file))

(defconst org-tasksync-inbox-file "inbox.org"
  "File, relative to the org directory, of headings without a parent and
without a `file' (protocol §3.1).  The iPhone app adds its tasks there.")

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

(defcustom org-tasksync-cache-file
  (locate-user-emacs-file "org-tasksync-cache.eld")
  "Deleting this file makes this device a new writer and loses the local
edits made since the last sync, except bodies, which go to CONFLICT
drawers.  The file holds this device's writer id, its last sequence
number and timestamp, and for each heading what it last wrote into the
org files and what org read back."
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

(defcustom org-tasksync-bulk-limit 30
  "Most existing headings one sync records changes for without asking.
Changes are set and move operations; new headings (creates) do not
count.  More usually means the org files were replaced (a checkout, a restored
backup), which would revert newer changes on every device.  Such a sync
records nothing and asks; see `org-tasksync-accept-bulk-changes' and
`org-tasksync-discard-local-changes'.  nil means no limit."
  :type '(choice (const nil) integer))

;;;; Constants and global state

(defconst org-tasksync-format-version 2)

(defconst org-tasksync-fields
  '("title" "todo" "priority" "tags" "scheduled" "deadline"
    "body" "properties" "archived")
  "Fields read from and written to an org heading (protocol §3.2).")

(defconst org-tasksync-config-prefix "#config/"
  "Prefix of the pseudo headings that carry each device's settings.")

(defconst org-tasksync--log-file-re
  (concat "\\`\\(" org-tasksync--device-re "@[a-z0-9]\\{6,16\\}\\)\\.\\([0-9]\\{4\\}-[0-9]\\{2\\}\\)\\.jsonl\\'")
  "Log file names: WRITER.YYYY-MM.jsonl, where WRITER is DEVICE@INSTALL.")

(defvar org-tasksync--inhibit-save-hooks nil
  "Non-nil while org-tasksync saves org buffers itself.
The save hooks then neither add IDs nor schedule another sync.")

(defvar org-tasksync--log-cache (make-hash-table :test 'equal)
  "Log file name -> `org-tasksync--log' with what was parsed so far.")

(cl-defstruct (org-tasksync--cache-data (:constructor org-tasksync--cache-data-make) (:copier nil))
  "The content of `org-tasksync-cache-file': this device's writer and
counters, and the cache."
  (writer nil :documentation "writer id \"DEVICE@INSTALL\".  A new install id is
made whenever the cache file is lost, so that a sequence number is never
used twice (protocol §1)")
  (seq 0 :documentation "largest sequence number this writer used.  Own lines
that cannot be read any more (another key) still count")
  (ts "" :documentation "largest operation timestamp seen.  New operations get
later timestamps even when a log file has fewer lines than before, as
after a git branch is reset to an older commit (protocol §5.1)")
  (headings nil :documentation "hash table id -> `org-tasksync-cached'")
  (owner nil :documentation "(DIRECTORY ORG-DIRECTORY CACHE-FILE DEVICE) it was loaded for"))

(defvar org-tasksync--cache-data nil
  "The `org-tasksync--cache-data' loaded by `org-tasksync--ensure-cache'.")

(defun org-tasksync--cache ()
  "Hash table id -> `org-tasksync-cached': what was last written to org."
  (org-tasksync--cache-data-headings org-tasksync--cache-data))

(defvar org-tasksync--bulk-decision nil
  "`accept' or `discard' for a sync after a bulk change was held.
Only `org-tasksync-accept-bulk-changes' and
`org-tasksync-discard-local-changes' bind it, around their sync.")

(defvar org-tasksync--warned nil
  "Warnings already shown in this session, so each is shown once.")

(defvar org-tasksync--encryption-key-cache nil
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

(defun org-tasksync--checked-device-name ()
  "Return `org-tasksync-device' after checking that it is a valid name."
  (unless (and (stringp org-tasksync-device)
               (string-match-p (concat "\\`" org-tasksync--device-re "\\'") org-tasksync-device))
    (user-error "org-tasksync: invalid device name %S (use only A-Z a-z 0-9 _ -)"
                org-tasksync-device))
  org-tasksync-device)

(defun org-tasksync--writer ()
  "Return this device's writer id.
It loads the cache file first.  A missing cache file, or one made for
other settings, makes a new writer id."
  (org-tasksync--ensure-cache)
  (org-tasksync--cache-data-writer org-tasksync--cache-data))

(defun org-tasksync--new-writer ()
  "A writer id with a new install id, such as \"mac@k3f9qa1z\"."
  (concat (org-tasksync--checked-device-name) "@"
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

(defconst org-tasksync--ts-re
  "\\`\\([0-9]\\{4\\}\\)-\\([0-9]\\{2\\}\\)-\\([0-9]\\{2\\}\\)T\\([0-9]\\{2\\}\\):\\([0-9]\\{2\\}\\):\\([0-9]\\{2\\}\\)\\.\\([0-9]\\{3\\}\\)Z\\'"
  "Operation timestamps (protocol §3), with a group for each number.")

(defun org-tasksync--now-ms ()
  (car (time-convert nil 1000)))

(defun org-tasksync--ms-to-ts (ms)
  "Operation timestamp of MS milliseconds since 1970: \"2026-12-04T03:12:45.123Z\"."
  (format-time-string "%Y-%m-%dT%H:%M:%S.%3NZ" (cons ms 1000) t))

(defun org-tasksync--ts-to-ms (ts)
  "Milliseconds since 1970 of operation timestamp TS, or 0 if it is malformed."
  (if (and (stringp ts)
           (string-match org-tasksync--ts-re ts))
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
  op id field value base parent file fields ts dev seq
  (content nil :documentation "`org-tasksync--content' of the line, when read from a log;
used only to compare two lines under one (dev, seq)"))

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

(defun org-tasksync--default (field)
  "Value of FIELD when no operation set it."
  (org-tasksync--normalize field nil))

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
  "Non-nil if OBJ, from `org-tasksync--parse-json', is a v2 operation with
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
    (and (eql (org-tasksync--integral (funcall get 'v)) org-tasksync-format-version)
         (stringp (funcall get 'id))
         (stringp (funcall get 'dev))
         seq (> seq 0)
         (stringp ts) (string-match-p org-tasksync--ts-re ts)
         (funcall string-or-null 'parent)
         (funcall string-or-null 'base)
         (funcall string-or-null 'field)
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
Return the symbol `unsupported' when it is not a valid v2 operation."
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

(defun org-tasksync--encryption-key ()
  "Return the encryption key as a 32 byte unibyte string, or nil."
  (let* ((file org-tasksync-encryption-key-file)
         (source (list org-tasksync-encryption-key file
                       (and file (file-attribute-modification-time
                                  (file-attributes file))))))
    (unless (equal (car org-tasksync--encryption-key-cache) source)
      (let* ((b64 (or org-tasksync-encryption-key
                      (and file
                           (if (file-readable-p file)
                               (with-temp-buffer
                                 (insert-file-contents file)
                                 (buffer-string))
                             ;; Writing plaintext lines instead would publish them for good
                             (user-error "org-tasksync: cannot read the encryption key file %s"
                                         file)))))
             (b64 (and b64 (string-trim b64)))
             (key (and b64 (not (string-empty-p b64)) (base64-decode-string b64))))
        (when (and file (not key))
          (user-error "org-tasksync: the encryption key file %s is empty" file))
        (when (and key (/= (length key) 32))
          (user-error "org-tasksync: the encryption key must be 32 bytes"))
        (setq org-tasksync--encryption-key-cache (cons source key))))
    (cdr org-tasksync--encryption-key-cache)))

(defun org-tasksync--le-bytes (n len)
  "Integer N as LEN bytes, little endian."
  (apply #'unibyte-string
         (cl-loop repeat len collect (logand n 255) do (setq n (ash n -8)))))

(defun org-tasksync--le-int (s)
  "The integer whose little-endian bytes are S."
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
         ;; The key stream is the encryption of zeros.  GnuTLS takes the IV as
         ;; counter (4 bytes, little endian) followed by the nonce, and wipes
         ;; a string key after use, hence the copy.
         (car (gnutls-symmetric-encrypt
               'CHACHA20-32 (copy-sequence key)
               (concat (org-tasksync--le-bytes counter 4) nonce)
               (make-string (* 64 (max blocks 1)) 0)))
       (apply #'concat
              (cl-loop for i from 0 below (max blocks 1)
                       collect (org-tasksync--chacha20-block-elisp key (+ counter i) nonce))))
     0 len)))

(defun org-tasksync--xor (a b)
  "Bytes of A xor B, as long as the shorter of the two."
  (apply #'unibyte-string (cl-loop for x across a for y across b collect (logxor x y))))

(defun org-tasksync--poly1305 (key msg)
  "Poly1305 tag of MSG under the 32 byte one-time KEY (RFC 8439 §2.5)."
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
  "S padded with zero bytes to a multiple of 16."
  (let ((r (% (length s) 16)))
    (if (zerop r) s (concat s (make-string (- 16 r) 0)))))

(defun org-tasksync--aead-tag (key nonce ciphertext)
  "Tag of CIPHERTEXT, with no additional data (RFC 8439 §2.8)."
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
  (when (>= (length sealed) (+ 12 16))  ; nonce and tag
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
      (error "org-tasksync: cannot read /dev/urandom"))
    bytes))

(defconst org-tasksync--encrypted-prefix "E1:"
  "Start of an encrypted log line (protocol §7).")

(defun org-tasksync--encode-line (json key)
  (if key
      (concat org-tasksync--encrypted-prefix (base64-encode-string
                     (org-tasksync-seal key (org-tasksync--random-bytes 12)
                                        (encode-coding-string json 'utf-8 t))
                     t))
    json))

(defun org-tasksync--decode-line (line key)
  "Return the JSON text of LINE, or the symbol `undecryptable'."
  (if (string-prefix-p org-tasksync--encrypted-prefix line)
      (let ((pt (and key (ignore-errors
                           (org-tasksync-open key (base64-decode-string (substring line (length org-tasksync--encrypted-prefix))))))))
        (if pt (decode-coding-string pt 'utf-8 t) 'undecryptable))
    line))

(defun org-tasksync-generate-key ()
  "Generate a new encryption key, copy it to the kill ring and show it."
  (interactive)
  (let ((key (base64-encode-string (org-tasksync--random-bytes 32) t)))
    (kill-new key)
    (message "org-tasksync: generated a key and copied it to the kill ring: %s" key)
    key))

;;;;; Reading and writing logs

(cl-defstruct (org-tasksync--log (:constructor org-tasksync--log-make) (:copier nil))
  "What was parsed of one log file."
  writer
  (offset 0) (digest nil :documentation "SHA-1 of the first OFFSET bytes")
  encryption-key ops
  (decrypted 0 :documentation "encrypted lines that the key opened")
  (undecryptable 0) (unsupported 0) (invalid 0))

(defun org-tasksync--parse-line (line writer key log)
  "Parse LINE of WRITER's log into an op, or count it as skipped in LOG."
  (let* ((json (org-tasksync--decode-line line key))
         (obj (if (stringp json)
                  (condition-case nil (org-tasksync--parse-json json) (error 'invalid))
                'invalid))
         ;; Arrays parse as vectors, so a list is an object; {} is nil.
         (op (and (listp obj) (org-tasksync--json-to-op obj))))
    (when (and (stringp json) (string-prefix-p org-tasksync--encrypted-prefix line))
      (cl-incf (org-tasksync--log-decrypted log)))
    (cond ((eq json 'undecryptable) (cl-incf (org-tasksync--log-undecryptable log)) nil)
          ((eq op 'unsupported) (cl-incf (org-tasksync--log-unsupported log)) nil)
          ((or (null op) (not (equal (org-tasksync-op-dev op) writer)))
           (cl-incf (org-tasksync--log-invalid log)) nil)
          (t (setf (org-tasksync-op-content op) (org-tasksync--content obj))
             op))))

(defun org-tasksync--content (obj)
  "What decides whether two ops under one (dev, seq) are the same (protocol §3).
OBJ is the parsed line.  Only the keys the protocol defines count, a null
`field', `base', `parent', `file' or `fields' is the same as none (a null
`value' is not), and numbers count by value; objects are compared with
sorted keys."
  (let ((keys '(op id field value base parent file fields ts dev seq)))
    (org-tasksync--canonical-json
     (cl-remove-if (lambda (kv) (or (not (memq (car kv) keys))
                                    (and (memq (car kv) '(field base parent file fields))
                                         (eq (cdr kv) :null))))
                   obj))))

(defun org-tasksync--canonical-json (value)
  "VALUE, a parsed JSON value, with object keys sorted and 2.0 read as 2."
  (cond ((and (consp value) (consp (car value)) (symbolp (caar value)))
         (sort (mapcar (lambda (kv) (cons (car kv) (org-tasksync--canonical-json (cdr kv)))) value)
               (lambda (a b) (string< (car a) (car b)))))
        ((vectorp value) (vconcat (mapcar #'org-tasksync--canonical-json value)))
        ((and (floatp value) (= value (ffloor value))) (truncate value))
        (t value)))

(defun org-tasksync--read-log-file (file writer key)
  "Return the `org-tasksync--log' of FILE, parsing only what was appended.
Logs are append-only, but when the first OFFSET bytes no longer have the
SHA-1 in DIGEST, as after the file was rewritten by a git reset, it is
parsed again from the start."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file)
    (let* ((size (buffer-size))
           (log (gethash file org-tasksync--log-cache)))
      (unless (and log (equal (org-tasksync--log-encryption-key log) key)
                   (<= (org-tasksync--log-offset log) size)
                   (equal (org-tasksync--log-digest log)
                          (secure-hash 'sha1 (current-buffer) 1
                                       (1+ (org-tasksync--log-offset log)))))
        (setq log (org-tasksync--log-make :writer writer :encryption-key key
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
                (when-let* ((op (org-tasksync--parse-line line writer key log)))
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

(defun org-tasksync--read-logs ()
  "Read all logs.  Return the list of their `org-tasksync--log'."
  (let ((key (org-tasksync--encryption-key)))
    (cl-loop for (file . writer) in (org-tasksync--log-files)
             collect (org-tasksync--read-log-file file writer key))))

(defun org-tasksync--read-all-ops ()
  (cl-loop for log in (org-tasksync--read-logs) append (org-tasksync--log-ops log)))

(defun org-tasksync--file-size (file)
  (and (file-exists-p file) (file-attribute-size (file-attributes file))))

(defun org-tasksync--cut-unterminated-line (file)
  "Delete the last line of FILE, this device's log, if it has no newline.
A crash can leave a line without its newline.  No reader took it, so its
sequence number is used again; completing it would make two lines under
one (dev, seq)."
  (let ((size (org-tasksync--file-size file)))
    (when (and size (> size 0)
               (with-temp-buffer
                 (set-buffer-multibyte nil)
                 (insert-file-contents-literally file nil (1- size))
                 (/= (char-before (point-max)) ?\n)))
      (let ((tmp (concat file ".tmp"))
            (coding-system-for-write 'binary)
            (write-region-inhibit-fsync nil))
        (with-temp-buffer
          (set-buffer-multibyte nil)
          (insert-file-contents-literally file)
          (goto-char (point-max))
          (delete-region (if (search-backward "\n" nil t) (1+ (point)) (point-min)) (point-max))
          (write-region nil nil tmp nil 'silent))
        ;; A rename, so that a crash leaves the old file or the new one
        (rename-file tmp file t)))))

(defun org-tasksync--note-appended (file ops key size-before)
  "Record OPS, just appended to FILE, as parsed in `org-tasksync--log-cache'.
This spares the next sync decrypting them again.  It is done only when
the SIZE-BEFORE bytes before them were all parsed already."
  (let ((log (or (gethash file org-tasksync--log-cache)
                 (and (null size-before)
                      (puthash file (org-tasksync--log-make :writer (org-tasksync--writer)
                                                            :encryption-key key)
                               org-tasksync--log-cache)))))
    (when (and log (equal (org-tasksync--log-encryption-key log) key)
               (eql (org-tasksync--log-offset log) (or size-before 0)))
      (setf (org-tasksync--log-ops log) (append (org-tasksync--log-ops log) ops)
            (org-tasksync--log-decrypted log) (+ (org-tasksync--log-decrypted log)
                                                 (if key (length ops) 0))
            (org-tasksync--log-offset log) (org-tasksync--file-size file)
            (org-tasksync--log-digest log) (with-temp-buffer
                                             (set-buffer-multibyte nil)
                                             (insert-file-contents-literally file)
                                             (secure-hash 'sha1 (current-buffer)))))))

(defun org-tasksync--append-ops (ops)
  "Append OPS to this device's log files.
They are numbered by `org-tasksync--number-ops' already."
  (let ((key (org-tasksync--encryption-key))
        (by-file nil))
    (dolist (op ops)
      (push op (alist-get (org-tasksync--log-file (org-tasksync-op-dev op) (org-tasksync-op-ts op))
                          by-file nil nil #'equal)))
    (make-directory (org-tasksync--log-dir) t)
    (pcase-dolist (`(,file . ,file-ops) (nreverse by-file))
      (setq file-ops (nreverse file-ops))
      (org-tasksync--cut-unterminated-line file)
      (let ((size-before (org-tasksync--file-size file))
            (coding-system-for-write 'utf-8-unix)
            (write-region-inhibit-fsync nil))
        (write-region (mapconcat (lambda (op)
                                   (concat (org-tasksync--encode-line
                                            (org-tasksync--op-to-json op) key)
                                           "\n"))
                                 file-ops "")
                      nil file t 'silent)
        (org-tasksync--note-appended file file-ops key size-before)))))

;;;; Merged state

(cl-defstruct (org-tasksync-node (:constructor org-tasksync-node--make)
                                 (:copier nil))
  "Merged state of one heading."
  id created parent file
  (values (make-hash-table :test 'equal))
  (set-by (make-hash-table :test 'equal) :documentation "field -> op that set it")
  conflicts
  created-op)

(cl-defstruct (org-tasksync-state (:constructor org-tasksync-state--make)
                                  (:copier nil))
  "Result of merging all logs."
  (nodes (make-hash-table :test 'equal))
  (max-ts "")
  (duplicate-key-ops 0 :documentation "ops dropped: same (dev, seq), different content")
  (tree nil :documentation "id -> effective parent, computed on demand")
  (memo (make-hash-table :test 'equal) :documentation "(KIND . ID) -> derived value"))

(defun org-tasksync-node-get (node field)
  (gethash field (org-tasksync-node-values node)
           (org-tasksync--default field)))

(defun org-tasksync--set-field (node field value op &optional fill-only)
  "Set FIELD of NODE to VALUE, as done by OP.
With FILL-ONLY, only set it when no operation has set it yet."
  (let ((values (org-tasksync-node-values node))
        (set-by (org-tasksync-node-set-by node)))
    (unless (and fill-only (gethash field set-by))
      (when (equal field "body")
        (let ((cur (gethash field values))
              (cur-op (gethash field set-by)))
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
      (puthash field op set-by))))

(defun org-tasksync--same-op-p (a b)
  "Non-nil if ops A and B have the same content (protocol §3).
Ops read from logs compare by `org-tasksync--content', which matches how
the iPhone app compares decoded ops.  Otherwise the order of the keys of
`fields' does not count: JSON objects have none."
  (if (and (org-tasksync-op-content a) (org-tasksync-op-content b))
      (equal (org-tasksync-op-content a) (org-tasksync-op-content b))
   (let ((sorted (lambda (op)
                  (let ((copy (copy-sequence op)))
                    (setf (org-tasksync-op-fields copy)
                          (sort (copy-sequence (org-tasksync-op-fields op))
                                (lambda (x y) (string< (car x) (car y)))))
                    copy))))
    (equal (funcall sorted a) (funcall sorted b)))))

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
              ((and prev (not (org-tasksync--same-op-p prev op)))
               (puthash k nil seen)))))
    (maphash (lambda (_k op)
               (if op (push op unique) (cl-incf (org-tasksync-state-duplicate-key-ops state))))
             seen)
    (dolist (op (sort unique #'org-tasksync--op<))
      (let* ((id (org-tasksync-op-id op))
             (nodes (org-tasksync-state-nodes state))
             (node (or (gethash id nodes)
                       (puthash id (org-tasksync-node--make :id id) nodes))))
        (setf (org-tasksync-state-max-ts state) (org-tasksync-op-ts op))
        (pcase (org-tasksync-op-op op)
          ("create"
           ;; A later create only fills fields still unset (protocol §5): a
           ;; device that started from an old copy of the org files must not
           ;; override newer values with it.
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

(defun org-tasksync--body-key (node)
  "Key of the op that set the body of NODE: the `base' of an edit of it."
  (let ((op (gethash "body" (org-tasksync-node-set-by node))))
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

;;;; Timestamps

(defconst org-tasksync--date-re
  "\\`[0-9]\\{4\\}-\\(0[1-9]\\|1[0-2]\\)-\\(0[1-9]\\|[12][0-9]\\|3[01]\\)\\'")
(defconst org-tasksync--clock-re "\\`\\([01]?[0-9]\\|2[0-3]\\):\\([0-5][0-9]\\)\\'")
(defconst org-tasksync--repeater-re
  "\\`\\(\\.\\+\\|\\+\\+\\|\\+\\)\\([0-9]+\\)\\([hdwmy]\\)\\(/[0-9]+[hdwmy]\\)?\\'")
(defconst org-tasksync--warning-re "\\`--?[0-9]+[hdwmy]\\'")
(defconst org-tasksync--max-repeat 999999
  "Largest REPEATER and habit number kept, as in the iPhone app.
Larger ones could overflow its date arithmetic.")

(defun org-tasksync--clock (token)
  "TOKEN such as \"9:05\" as \"09:05\", or nil if it is not a time of day."
  (and (string-match org-tasksync--clock-re token)
       (format "%02d:%s" (string-to-number (match-string 1 token)) (match-string 2 token))))

(defun org-tasksync-ts-normalize (s)
  "Normalize org timestamp S (\"<2026-12-05 Sat 9:00 +1w>\") to protocol form.
Return nil when S does not start with a valid date.  Day names and unknown
tokens are dropped.  The iPhone app parses timestamps the same way
\(testdata/format.json)."
  (let ((tokens (and (stringp s)
                     (split-string (replace-regexp-in-string "[]<>[]" " " s) "[ \t]+" t)))
        time rep warn)
    (when (and tokens (string-match-p org-tasksync--date-re (car tokens))
               (<= (string-to-number (substring (car tokens) 8))
                   (date-days-in-month (string-to-number (substring (car tokens) 0 4))
                                       (string-to-number (substring (car tokens) 5 7)))))
      (dolist (tok (cdr tokens))
        (cond
         ((and (not time) (string-match-p "\\`[0-9].*:" tok)
               (org-tasksync--clock (car (split-string tok "-"))))
          (let* ((parts (split-string tok "-"))
                 ;; "10:00-11:30-12:00" keeps only the start, as in the iPhone app
                 (end (and (= (length parts) 2) (org-tasksync--clock (cadr parts)))))
            (setq time (concat (org-tasksync--clock (car parts)) (if end (concat "-" end) "")))))
         ((and (not rep) (string-match org-tasksync--repeater-re tok)
               (<= (string-to-number (match-string 2 tok)) org-tasksync--max-repeat)
               (or (not (match-beginning 4))
                   (<= (string-to-number (substring (match-string 4 tok) 1))
                       org-tasksync--max-repeat)))
          (setq rep (concat (match-string 1 tok)
                            (number-to-string (string-to-number (match-string 2 tok)))
                            (match-string 3 tok) (or (match-string 4 tok) ""))))
         ((and (not warn) (string-match-p org-tasksync--warning-re tok)) (setq warn tok))))
      (string-join (delq nil (list (car tokens) time rep warn)) " "))))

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
Line ends become LF.  A line that would start a heading, or an :END:
that closes no drawer opened in BODY, gets a leading space."
  (let ((in-drawer nil))
    (string-trim-right
     (mapconcat
      (lambda (line)
        (cond ((string-match-p "\\`\\*+[ \t]" line) (concat " " line))
              ((string-prefix-p ":END:" line)
               (if in-drawer (progn (setq in-drawer nil) line) (concat " " line)))
              ((string-match-p "\\`:[A-Za-z0-9_-]+:[ \t]*\\'" line) (setq in-drawer t) line)
              (t line)))
      (split-string (replace-regexp-in-string "\r\n" "\n" (or body "")) "\n") "\n"))))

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
  (conflict-drawers nil :documentation "op keys of the CONFLICT drawers it shows"))

(defun org-tasksync-entry-get (entry field)
  (gethash field (org-tasksync-entry-values entry)
           (org-tasksync--default field)))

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

;; The structure of the outline is read from the text here, not with
;; `org-up-heading-safe' and `org-end-of-subtree': in Org 9.6 these answer
;; from the element cache, which was seen to describe the outline as it
;; was before headings had been cut and pasted.

(defun org-tasksync--level ()
  "Level of the heading at point, after moving to its beginning."
  (org-back-to-heading t)
  (looking-at "\\*+")
  (- (match-end 0) (match-beginning 0)))

(defun org-tasksync--parent-id ()
  "ID of the parent of the heading at point, or nil."
  (save-excursion
    (let ((level (org-tasksync--level)))
      (and (> level 1)
           (re-search-backward (format "^\\*\\{1,%d\\} " (1- level)) nil t)
           (org-entry-get nil "ID")))))

(defun org-tasksync--end-of-subtree ()
  "Move to the beginning of the heading after the subtree at point, or to
the end of the buffer."
  (let ((level (org-tasksync--level)))
    (end-of-line)
    (if (re-search-forward (format "^\\*\\{1,%d\\} " level) nil t)
        (goto-char (match-beginning 0))
      (goto-char (point-max)))))

(defun org-tasksync--priority-string (priority)
  "PRIORITY from `org-heading-components' as written in the log.
Org gives a letter as its character code and a numeric priority, such as
the 10 of [#10], as that number; numeric priorities stay below ?A."
  (cond ((null priority) nil)
        ((< priority ?A) (number-to-string priority))
        (t (char-to-string priority))))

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
    (puthash "priority" (org-tasksync--priority-string (nth 3 comp)) values)
    (puthash "tags" (remove org-archive-tag tags) values)
    (puthash "scheduled" (org-tasksync-ts-normalize (org-entry-get nil "SCHEDULED")) values)
    (puthash "deadline" (org-tasksync-ts-normalize (org-entry-get nil "DEADLINE")) values)
    (puthash "body" body values)
    (puthash "properties" (org-tasksync--read-properties) values)
    (puthash "archived" (and (member org-archive-tag tags) t) values)
    (setf (org-tasksync-entry-conflict-drawers entry) (org-tasksync--drawer-conflict-keys))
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

(defconst org-tasksync--resolved "resolved"
  "Value of a `conflict:KEY' field once the conflict is dealt with (protocol §5.3).")

(defun org-tasksync--conflict-field (key)
  "Field that records that the conflict KEY was dealt with (protocol §5.3)."
  (concat "conflict:" key))

(defun org-tasksync--resolved-p (node key)
  (equal (org-tasksync-node-get node (org-tasksync--conflict-field key)) org-tasksync--resolved))

(defun org-tasksync--open-conflicts (node)
  (cl-remove-if (lambda (c) (org-tasksync--resolved-p node (plist-get c :key)))
                (org-tasksync-node-conflicts node)))

(defun org-tasksync--archive-locations ()
  "`org-archive-location' (or #+ARCHIVE) and every ARCHIVE property of the
current buffer."
  (org-with-wide-buffer
   (goto-char (point-min))
   (let ((locations (list org-archive-location)))
     ;; The search only finds candidates: such a line in a block is no property
     (while (re-search-forward "^[ \t]*:ARCHIVE:" nil t)
       (when-let* ((location (save-excursion
                               (if (org-before-first-heading-p)
                                   (goto-char (point-min))
                                 (org-back-to-heading t))
                               (org-entry-get nil "ARCHIVE"))))
         (push location locations)))
     (delete-dups locations))))

(defun org-tasksync--own-archive-regions ()
  "(BEG . END) of each heading of the current buffer that `org-archive-subtree'
moves subtrees under: those that `org-tasksync--archive-locations' name in
the current buffer's file."
  (when buffer-file-name
    (org-with-wide-buffer
     (let (regions)
       (dolist (location (org-tasksync--archive-locations))
         (pcase-let ((`(,file . ,heading)
                      (ignore-errors (org-archive--compute-location location))))
           (when (and file heading (not (string-empty-p heading))
                      (equal (expand-file-name file) (expand-file-name buffer-file-name)))
             (goto-char (point-min))
             ;; The search `org-archive-subtree' makes for the heading
             (when (re-search-forward
                    (concat "^" (regexp-quote heading) "\\([ \t]+:\\(" org-tag-re ":\\)+\\)?[ \t]*$")
                    nil t)
               (beginning-of-line)
               (push (cons (point) (save-excursion (org-tasksync--end-of-subtree) (point)))
                     regions)))))
       (delete-dups regions)))))

(defun org-tasksync--in-regions-p (pos regions)
  (cl-some (lambda (r) (and (<= (car r) pos) (< pos (cdr r)))) regions))

(defun org-tasksync--in-own-archive-p ()
  "Non-nil if point is under a heading of `org-tasksync--own-archive-regions'."
  (org-tasksync--in-regions-p (point) (org-tasksync--own-archive-regions)))

(defmacro org-tasksync--do-headings (&rest body)
  "Run BODY at the beginning of every heading of the current buffer.
Headings archived inside this file, under a heading of
`org-tasksync--own-archive-regions', count as in an archive file and are
skipped."
  (declare (indent 0))
  (let ((archives (make-symbol "archives")))
    ;; Markers, as BODY may insert text before an archive heading
    `(org-with-wide-buffer
      (let ((,archives (mapcar (lambda (r) (cons (copy-marker (car r) t) (copy-marker (cdr r))))
                               (org-tasksync--own-archive-regions))))
        (unwind-protect
            (progn
              (goto-char (point-min))
              (while (re-search-forward org-outline-regexp-bol nil t)
                (save-excursion
                  (beginning-of-line)
                  (when (and (org-at-heading-p)
                             (not (org-tasksync--in-regions-p (point) ,archives)))
                    ,@body))))
          (dolist (r ,archives)
            (set-marker (car r) nil)
            (set-marker (cdr r) nil)))))))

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

(defun org-tasksync--same-place-p (parent file parent2 file2)
  "Non-nil if PARENT and FILE name the same place as PARENT2 and FILE2.
The file only matters for a heading without a parent (protocol §3.1)."
  (and (equal parent parent2) (or parent (equal file file2))))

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
  "Rewrite the heading line at point from the field VALUES (a hash table).
ARCHIVED-TAG non-nil adds `org-archive-tag'."
  (let ((todo (gethash "todo" values)))
    (when (and todo (not (member todo org-todo-keywords-1)))
      (org-tasksync--warn-once
       (cons 'keyword todo)
       (format "TODO keyword %s is not in `org-todo-keywords' here, so headings using it show it as part of the title. Use the same `org-todo-keywords' on every Emacs." todo))))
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
    ;; Drawers do not nest, and org reads an indented drawer line too: a
    ;; comma, as org uses to escape lines in blocks, keeps TEXT inside
    (insert ":CONFLICT:\n- " label "\n"
            (replace-regexp-in-string org-drawer-regexp ",\\&" (org-tasksync-sanitize-body text))
            "\n:END:\n")))

(defun org-tasksync--write-entry (node entry conflicts-seen)
  "Make the heading at point match NODE.  ENTRY is what it contains now.
ENTRY nil means a heading just inserted by `org-tasksync--insert-new'.
CONFLICTS-SEEN lists the op keys of the conflicts that need no new drawer."
  (let* ((new (org-tasksync-node-values node))
         (get-new (lambda (f) (org-tasksync-node-get node f)))
         (get-old (lambda (f) (if entry (org-tasksync-entry-get entry f)
                                (org-tasksync--default f))))
         (changed (lambda (f) (not (org-tasksync--same-in-org-p
                                    f (funcall get-new f) (funcall get-old f)))))
         (archived-tag (and (eq org-tasksync-archive-method 'tag) (funcall get-new "archived"))))
    ;; The inserted heading line is a placeholder even when every value is the default
    (when (or (null entry) (cl-some changed '("title" "todo" "priority" "tags" "archived")))
      (org-tasksync--write-heading-line new archived-tag))
    (when (cl-some changed '("scheduled" "deadline" "todo"))
      (let* ((todo-changed (funcall changed "todo"))
             (now-done (member (funcall get-new "todo") org-done-keywords))
             (action (cond ((not todo-changed) 'keep)
                           ((and now-done org-log-done) 'add)
                           (now-done 'keep)
                           (t 'remove)))
             (todo-op (gethash "todo" (org-tasksync-node-set-by node)))
             ;; The time of the op, not now, so that every Emacs writes the same CLOSED
             (closed-time (and todo-op
                               (cons (org-tasksync--ts-to-ms (org-tasksync-op-ts todo-op)) 1000))))
        (org-tasksync--write-planning (funcall get-new "scheduled") (funcall get-new "deadline")
                                      action closed-time)))
    (when (funcall changed "properties")
      (org-tasksync--write-properties (funcall get-new "properties") (funcall get-old "properties")))
    (when (funcall changed "body")
      (org-tasksync--write-body (funcall get-new "body")))
    (dolist (c (org-tasksync--open-conflicts node))
      (unless (member (plist-get c :key) conflicts-seen)
        (org-tasksync--write-conflict
         (plist-get c :value)
         (format "Conflicting body from %s at %s [%s]"
                 (plist-get c :dev) (plist-get c :ts) (plist-get c :key)))))
    (when entry
      (dolist (key (org-tasksync-entry-conflict-drawers entry))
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
         (end (save-excursion (org-tasksync--end-of-subtree)
                              (when (and (eobp) (not (bolp))) (insert "\n"))
                              (point)))
         (text (buffer-substring-no-properties beg end)))
    (delete-region beg end)
    (cons text level)))

(defun org-tasksync--move-subtree (fn)
  "Cut the subtree at point and call FN with the cut, a (TEXT . LEVEL) pair.
When FN returns nil or signals, the subtree goes back where it was.
Return what FN returns."
  (let* ((cut (org-tasksync--cut-subtree))
         (at (point-marker))
         (placed nil))
    (unwind-protect (setq placed (funcall fn cut))
      (unless placed
        (with-current-buffer (marker-buffer at)
          (save-excursion (goto-char at) (insert (car cut))))))
    placed))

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
    ;; Before the archive headings, or the heading could be archived or
    ;; take an archive heading of a lower level as its child
    (goto-char (or (cl-loop for r in (org-tasksync--own-archive-regions) minimize (car r))
                   (point-max)))
    (unless (bolp) (insert "\n"))
    1)
   ((org-tasksync--goto-id parent-id)
    (let ((level (org-current-level)))
      (org-tasksync--end-of-subtree)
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

(defun org-tasksync--archive-files ()
  "Absolute names of the files of `org-tasksync--archive-locations'."
  (delete-dups
   (delq nil (mapcar (lambda (loc)
                       (let ((file (ignore-errors (car (org-archive--compute-location loc)))))
                         (and file (expand-file-name file))))
                     (org-tasksync--archive-locations)))))

(defun org-tasksync--find-in-archives (id run)
  "Find ID in the archive files of RUN.  Return its buffer or nil."
  (catch 'found
    (dolist (archive (org-tasksync--run-archives run))
      (when (file-exists-p archive)
        (let ((buf (org-tasksync--file-buffer archive)))
          (when (with-current-buffer buf (save-excursion (org-tasksync--goto-id id)))
            (throw 'found buf)))))
    nil))

;;;; Cache

(cl-defstruct (org-tasksync-cached (:constructor org-tasksync-cached--make)
                                   (:copier nil))
  "What this device last wrote into the org files for one heading.
A field that differs from READ-BACK in the org file is a local edit."
  id
  (parent nil :documentation "effective parent written")
  (file nil :documentation "effective file written")
  (read-back nil :documentation "alist field -> value as org read it back after writing")
  (merged nil :documentation "alist field -> value of the merged state when this heading
was last recorded as written or shown; nil when it was recorded as read
only, with nothing written (deferred)")
  (body-key nil :documentation "op key of the operation that set the body written")
  (conflicts-seen nil :documentation "op keys of the conflicts that need no new CONFLICT drawer: written, or resolved")
  (prior-read-back nil :documentation "READ-BACK before this sync recorded the heading
again, until the org files are saved.  Non-nil exactly while the prior
slots are kept")
  (prior-parent nil :documentation "PARENT before this sync, kept with PRIOR-READ-BACK")
  (prior-file nil :documentation "FILE before this sync, kept with PRIOR-READ-BACK")
  (prior-conflicts-seen nil :documentation "CONFLICTS-SEEN before this sync, kept with
PRIOR-READ-BACK"))

(defun org-tasksync--maybe-unsaved-p (cached)
  "Non-nil if a sync recorded the heading of CACHED again and the org files
may not have been saved since.  The prior slots are set exactly then: from
the cache save before that sync saves the org files to the cache save
after it.  When Emacs stopped in between, the org files may still show
the prior values, place and CONFLICT drawers."
  (and (org-tasksync-cached-prior-read-back cached) t))

(defun org-tasksync--recorded-as-read-p (cached)
  "Non-nil if CACHED records its heading as read only, with nothing written,
as for a heading whose target file has unsaved changes.  MERGED is nil
exactly then, and the cache does not count as current for the heading."
  (null (org-tasksync-cached-merged cached)))

(defun org-tasksync-cached-get (cached field)
  "Value of FIELD in the READ-BACK of CACHED."
  (let ((cell (assoc field (org-tasksync-cached-read-back cached))))
    (if cell (cdr cell) (org-tasksync--default field))))

(defun org-tasksync--shown-values (cached field)
  "Values of FIELD that the org files may show for the heading of CACHED:
that of READ-BACK, and that of PRIOR-READ-BACK while
`org-tasksync--maybe-unsaved-p'."
  (cons (org-tasksync-cached-get cached field)
        (and (org-tasksync--maybe-unsaved-p cached)
             (let ((cell (assoc field (org-tasksync-cached-prior-read-back cached))))
               (list (if cell (cdr cell) (org-tasksync--default field)))))))

(defun org-tasksync--shown-places (cached)
  "Places, as (PARENT . FILE), where the org files may show the heading of
CACHED: the recorded one, and the prior one while
`org-tasksync--maybe-unsaved-p'."
  (cons (cons (org-tasksync-cached-parent cached) (org-tasksync-cached-file cached))
        (and (org-tasksync--maybe-unsaved-p cached)
             (list (cons (org-tasksync-cached-prior-parent cached)
                         (org-tasksync-cached-prior-file cached))))))

(defun org-tasksync--shown-place-p (cached parent file)
  "Non-nil if PARENT and FILE name one of `org-tasksync--shown-places' of CACHED."
  (cl-some (lambda (place) (org-tasksync--same-place-p parent file (car place) (cdr place)))
           (org-tasksync--shown-places cached)))

(defun org-tasksync--shown-conflicts (cached)
  "Op keys of the conflicts whose CONFLICT drawers the org files show for
the heading of CACHED, whichever of its versions they show: those of
CONFLICTS-SEEN, and only those also in PRIOR-CONFLICTS-SEEN while
`org-tasksync--maybe-unsaved-p'."
  (if (org-tasksync--maybe-unsaved-p cached)
      (cl-intersection (org-tasksync-cached-conflicts-seen cached)
                       (org-tasksync-cached-prior-conflicts-seen cached)
                       :test #'equal)
    (org-tasksync-cached-conflicts-seen cached)))

(defun org-tasksync--unchanged-field-p (cached field value)
  "Non-nil if VALUE of FIELD is one of `org-tasksync--shown-values' of CACHED."
  (cl-some (lambda (shown) (org-tasksync--same-in-org-p field value shown))
           (org-tasksync--shown-values cached field)))

(defconst org-tasksync--cache-file-version 6)

(defun org-tasksync--ensure-cache ()
  "Load the cache unless it is loaded for the current settings."
  (let ((owner (list (expand-file-name org-tasksync-directory) (org-tasksync--org-dir)
                     (expand-file-name org-tasksync-cache-file) (org-tasksync--checked-device-name))))
    (unless (and org-tasksync--cache-data (equal owner (org-tasksync--cache-data-owner org-tasksync--cache-data)))
      (org-tasksync--lock-cache-file)
      (org-tasksync--load-cache)
      (setf (org-tasksync--cache-data-owner org-tasksync--cache-data) owner))))

(defun org-tasksync--lock-cache-file ()
  "Claim `org-tasksync-cache-file' for this Emacs, or signal a `user-error'.
Two Emacs processes with one cache file would write as the same writer
and use a sequence number twice."
  (let* ((lock (concat (expand-file-name org-tasksync-cache-file) ".lock"))
         (me (format "%d@%s" (emacs-pid) (system-name)))
         (holder (and (file-readable-p lock)
                      (with-temp-buffer (insert-file-contents lock) (string-trim (buffer-string))))))
    (when (and holder (not (equal holder me))
               (string-match "\\`\\([0-9]+\\)@\\(.*\\)\\'" holder)
               (equal (match-string 2 holder) (system-name))
               (process-attributes (string-to-number (match-string 1 holder))))
      (user-error "org-tasksync: Emacs process %s already syncs with %s"
                  (match-string 1 holder) org-tasksync-cache-file))
    (make-directory (file-name-directory lock) t)
    (with-temp-file lock (insert me))
    (add-hook 'kill-emacs-hook
              (lambda () (when (and (file-readable-p lock)
                                    (equal me (with-temp-buffer (insert-file-contents lock)
                                                                (string-trim (buffer-string)))))
                           (delete-file lock))))))

(defun org-tasksync--load-cache ()
  "Load the cache file.  Start afresh, as a new writer, when it does not
belong to the current log directory, org directory and device name."
  (let ((data (and (file-readable-p org-tasksync-cache-file)
                   (ignore-errors
                     (with-temp-buffer
                       (insert-file-contents org-tasksync-cache-file)
                       (read (current-buffer)))))))
    (if (and (equal (plist-get data :version) org-tasksync--cache-file-version)
             (equal (plist-get data :directory) (expand-file-name org-tasksync-directory))
             (equal (plist-get data :org-directory) (org-tasksync--org-dir))
             (hash-table-p (plist-get data :headings))
             (stringp (plist-get data :writer))
             (string-prefix-p (concat (org-tasksync--checked-device-name) "@") (plist-get data :writer)))
        (setq org-tasksync--cache-data
              (org-tasksync--cache-data-make :headings (plist-get data :headings)
                                             :writer (plist-get data :writer)
                                             :seq (or (plist-get data :seq) 0)
                                             :ts (or (plist-get data :ts) "")))
      (setq org-tasksync--cache-data
            (org-tasksync--cache-data-make :headings (make-hash-table :test 'equal)
                                           :writer (org-tasksync--new-writer)))
      ;; Saved now, so that Emacs stopping before the end of this sync does
      ;; not make the next start use yet another writer id for this install
      (org-tasksync--save-cache))))

(defun org-tasksync--save-cache ()
  (let ((print-length nil) (print-level nil) (print-circle nil)
        (coding-system-for-write 'utf-8-unix))
    (make-directory (file-name-directory (expand-file-name org-tasksync-cache-file)) t)
    (with-temp-file org-tasksync-cache-file
      (insert ";; org-tasksync cache -*- mode: lisp-data -*-\n")
      (prin1 (list :version org-tasksync--cache-file-version
                   :directory (expand-file-name org-tasksync-directory)
                   :org-directory (org-tasksync--org-dir)
                   :writer (org-tasksync--cache-data-writer org-tasksync--cache-data)
                   :seq (org-tasksync--cache-data-seq org-tasksync--cache-data)
                   :ts (org-tasksync--cache-data-ts org-tasksync--cache-data)
                   :headings (org-tasksync--cache))
             (current-buffer)))))

(defun org-tasksync--record-in-cache (state id read-back &optional place-from-entry)
  "Store a new `org-tasksync-cached' for ID: merged gets the node's values in
STATE, read-back the values of READ-BACK (nil: the merged values).
READ-BACK is the entry org reads now.  Org may read a heading differently
from what was written (a title that starts with a TODO keyword, an
unknown keyword, a body starting with a drawer); comparing later edits
with read-back keeps that from looking like an edit.  The place stored is
that of the merged state, or with PLACE-FROM-ENTRY non-nil the place of
READ-BACK: for a heading that was not moved, because its target file is
deferred or its parent is not there (waiting).  The cache entry before
goes to the prior slots.  Return the new cache entry."
  (let* ((node (org-tasksync--node state id))
         (before (gethash id (org-tasksync--cache)))
         (merged (cl-loop for f in org-tasksync-fields
                          collect (cons f (org-tasksync-node-get node f)))))
    (puthash id
             (org-tasksync-cached--make
              :id id
              :prior-read-back (and before (org-tasksync-cached-read-back before))
              :prior-parent (and before (org-tasksync-cached-parent before))
              :prior-file (and before (org-tasksync-cached-file before))
              :prior-conflicts-seen (and before (org-tasksync-cached-conflicts-seen before))
              :parent (if place-from-entry (org-tasksync-entry-parent read-back)
                        (org-tasksync-effective-parent state id))
              :file (if place-from-entry (org-tasksync-entry-file read-back)
                      (org-tasksync-effective-file state id))
              :read-back (if read-back
                             (cl-loop for f in org-tasksync-fields
                                      collect (cons f (org-tasksync-entry-get read-back f)))
                           merged)
              :merged merged
              :body-key (org-tasksync--body-key node)
              :conflicts-seen (mapcar (lambda (c) (plist-get c :key))
                                        (org-tasksync-node-conflicts node)))
             (org-tasksync--cache))))

(defun org-tasksync--record-hidden (state id)
  "Record in the cache that ID is archived and not in the org files.
It is recorded as archived so that it does not look deleted later.  Its
CONFLICT drawers are those it had when it left the org files: conflicts
that arrive while it is out have no drawer yet."
  (let* ((seen (org-tasksync--conflicts-seen id nil))
         (cached (org-tasksync--record-in-cache state id nil)))
    (setf (org-tasksync-cached-read-back cached)
          (cons (cons "archived" t)
                (assoc-delete-all "archived" (copy-alist (org-tasksync-cached-read-back cached))))
          (org-tasksync-cached-conflicts-seen cached) seen)
    cached))

;;;; Synchronization

(defun org-tasksync--configured-files ()
  (mapcar #'expand-file-name
          (or org-tasksync-files (org-agenda-files t))))

(defun org-tasksync--file-buffer (file)
  "Buffer visiting FILE, opened if needed.
An unmodified buffer whose file changed on disk is reverted first."
  (let ((buf (find-buffer-visiting file)))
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
  archives              ; absolute names of the archive files of those files
  keywords              ; this device's TODO keywords
  (overwritten-bodies (make-hash-table :test 'equal)) ; id -> local body the merged state replaced
  touched               ; buffers to save
  bulk-decision         ; `org-tasksync--bulk-decision' when the run started
  held                  ; non-nil when local changes were held back (bulk)
  (duplicates 0)        ; headings that got a new ID
  (waiting 0))          ; headings that could not be placed yet

(defun org-tasksync--touch (run buf)
  "Have BUF saved at the end of RUN."
  (push buf (org-tasksync--run-touched run)))

;;;;; Step 2: preparing and reading the org files

(defun org-tasksync--new-file-in-org-dir-p (file)
  "Non-nil if FILE is in the org directory and does not exist on disk yet.
Its buffer may hold a heading cut from another file: leaving it out
would make that heading look deleted.  An existing file is synced only
when a setting, the logs or the cache name it."
  (and (not (file-exists-p file))
       (file-in-directory-p file (org-tasksync--org-dir))))

(defun org-tasksync--org-buffer-files ()
  "Files of the org buffers that `org-tasksync--new-file-in-org-dir-p' accepts."
  (cl-loop for buf in (buffer-list)
           for file = (buffer-file-name buf)
           when (and file (with-current-buffer buf (derived-mode-p 'org-mode))
                     (org-tasksync--new-file-in-org-dir-p file))
           collect (expand-file-name file)))

(defun org-tasksync--candidate-files (state)
  "Absolute names of the files a sync may read.
The names the merged state uses come first: on a case-insensitive file
system a file reached as \"Work.org\" and \"work.org\" is read once, under
the first name.  So it is read under the name the logs use, and the
difference in case is not recorded as a move."
  (delete-dups
   (append (cl-loop for id being the hash-keys of (org-tasksync-state-nodes state)
                    when (and (org-tasksync--created-p state id)
                              (not (org-tasksync--internal-id-p id))
                              (not (org-tasksync-effectively-archived-p state id)))
                    collect (org-tasksync--absolute (org-tasksync-effective-file state id)))
           (org-tasksync--configured-files)
           (org-tasksync--org-buffer-files)
           (cl-loop for cached being the hash-values of (org-tasksync--cache)
                    collect (org-tasksync--absolute (org-tasksync-cached-file cached)))
           (list (org-tasksync--absolute org-tasksync-inbox-file)))))

(defun org-tasksync--files-to-read (run)
  "Return the absolute names of the org files RUN looks at, and set the
`archives' of RUN.
Files outside the org directory, and archive files of the others, are
left out (protocol §3.1).  Every archive file, including a file that is
its own archive location (\"::* Archive\"), goes to the `archives' of RUN."
  (let* ((files (cl-remove-if-not
                 (lambda (f) (org-tasksync-valid-file-p (org-tasksync--relative f)))
                 (org-tasksync--candidate-files (org-tasksync--run-state run))))
         (archives-by-file (cl-loop for f in files
                                    when (file-exists-p f)
                                    collect (cons f (with-current-buffer (org-tasksync--file-buffer f)
                                                      (org-tasksync--archive-files)))))
         (archives-of-others (cl-loop for (f . archives) in archives-by-file
                                      append (remove f archives)))
         (archive-like (cl-remove-if-not #'org-tasksync--looks-like-archive-file-p files)))
    (setf (org-tasksync--run-archives run)
          (delete-dups (append (apply #'append (mapcar #'cdr archives-by-file)) archive-like)))
    (cl-remove-if (lambda (f) (or (member f archives-of-others) (member f archive-like))) files)))

(defun org-tasksync--looks-like-archive-file-p (file)
  "Non-nil if FILE's content shows it is an archive file.
This is for when no `org-archive-location', #+ARCHIVE or ARCHIVE property
in the files read names it any more: every top-level heading has
ARCHIVE_TIME and at least one has an ARCHIVE_FILE other than FILE."
  (and (file-exists-p file)
       (with-current-buffer (org-tasksync--file-buffer file)
         (org-with-wide-buffer
          (goto-char (point-min))
          (let ((archived 0) (other nil) (live nil))
            (while (and (not live) (re-search-forward "^\\* " nil t))
              (let ((time (org-entry-get nil "ARCHIVE_TIME"))
                    (from (org-entry-get nil "ARCHIVE_FILE")))
                (if (not time)
                    (setq live t)
                  (cl-incf archived)
                  (when (and from (not (equal (expand-file-name from) file)))
                    (setq other t))))
              (end-of-line))
            (and (not live) (> archived 0) other))))))

(defun org-tasksync--known-files ()
  "Relative names of the files the cache has headings in."
  (delete-dups (cl-loop for cached being the hash-values of (org-tasksync--cache)
                        collect (org-tasksync-cached-file cached))))

(defun org-tasksync--buffer-keywords ()
  "TODO keywords of the current buffer, as (:active LIST :done LIST)."
  (list :active (cl-set-difference org-todo-keywords-1 org-done-keywords :test #'equal)
        :done org-done-keywords))

(defun org-tasksync--merge-keywords (a b)
  ;; `append' with a final nil copies B too: `delete-dups' must not modify
  ;; a buffer's `org-done-keywords'.
  (list :active (delete-dups (append (plist-get a :active) (plist-get b :active) nil))
        :done (delete-dups (append (plist-get a :done) (plist-get b :done) nil))))

(defun org-tasksync--take-file (run file)
  "Add FILE to the files RUN reads, unless its buffer has unsaved changes.
Headings without an ID get one, and the file is saved with them.  The
TODO keywords of its buffer join those of RUN."
  (with-current-buffer (org-tasksync--file-buffer file)
    (let ((rel (org-tasksync--relative file)))
      (cond
       ;; Another name of a file read already, as "Work.org" and "work.org"
       ;; on a case-insensitive file system
       ((assq (current-buffer) (org-tasksync--run-buffers run)))
       ((buffer-modified-p)
        (push rel (org-tasksync--run-deferred run)))
       (t
        ;; A buffer not modified since its last parse has all its IDs.
        (unless (and org-tasksync--parsed
                     (= (car org-tasksync--parsed) (buffer-chars-modified-tick)))
          (let ((tick (buffer-modified-tick)))
            (org-tasksync--ensure-ids)
            (unless (= tick (buffer-modified-tick))
              ;; Hooks that reformat on save would make the file differ from what was read
              (let ((before-save-hook nil)) (save-buffer)))))
        (push (cons (current-buffer) rel) (org-tasksync--run-buffers run))
        (setf (org-tasksync--run-keywords run)
              (org-tasksync--merge-keywords (org-tasksync--run-keywords run)
                                            (org-tasksync--buffer-keywords))))))))

(defun org-tasksync--ignore-mass-missing (run known)
  "Treat no file of RUN as deleted when too many of the KNOWN files are missing.
That is when all of them are missing, or two or more that are at least
half of them: a wrong `org-tasksync-org-directory' or an unmounted disk
far more often than deletion.  The files are then written again from the
logs."
  (let ((n (length (org-tasksync--run-missing run)))
        (k (length known)))
    (unless (and (< n k) (or (= n 1) (< (* 2 n) k)))
      (setf (org-tasksync--run-missing run) nil))))

(defun org-tasksync--entries-of (run)
  "Entries of the buffers RUN read, in document order."
  (cl-loop for (buf . rel) in (org-tasksync--run-buffers run)
           append (with-current-buffer buf (org-tasksync--parse-buffer rel))))

(cl-defstruct (org-tasksync--heading-pos (:constructor org-tasksync--heading-pos-make) (:copier nil))
  "Where a heading with a given ID is."
  buffer file marker level)

(defun org-tasksync--heading-pos-parent (pos)
  (with-current-buffer (org-tasksync--heading-pos-buffer pos)
    (org-with-wide-buffer
     (goto-char (org-tasksync--heading-pos-marker pos))
     (org-tasksync--parent-id))))

(defun org-tasksync--id-positions (buffers)
  "Hash table id -> positions of its headings in BUFFERS, in document order.
BUFFERS is a list of (BUFFER . RELFILE)."
  (let ((positions (make-hash-table :test 'equal)))
    (pcase-dolist (`(,buf . ,relfile) buffers)
      (with-current-buffer buf
        (org-tasksync--do-headings
          (when-let* ((id (org-entry-get nil "ID")))
            (push (org-tasksync--heading-pos-make :buffer buf :file relfile
                                            :marker (point-marker) :level (org-current-level))
                  (gethash id positions))))))
    (maphash (lambda (id ps) (puthash id (nreverse ps) positions)) positions)
    positions))

(defun org-tasksync--position-to-keep (id positions renamed)
  "The position among POSITIONS that keeps ID; the others get new IDs.
It is the one whose file and parent match the cache, else the first one
whose parent kept its ID (RENAMED holds the new IDs given so far), else
the first one.  The prior place (`org-tasksync--shown-places') does not
count: an unedited copy that a stopped move left there is deleted before
\(`org-tasksync--move-leftover'), and an edited one gets the new ID, which
keeps its edits as a new heading."
  (let* ((cached (gethash id (org-tasksync--cache)))
         (matching (and cached (cl-remove-if-not
                              (lambda (p)
                                (and (equal (org-tasksync--heading-pos-file p) (org-tasksync-cached-file cached))
                                     (equal (org-tasksync--heading-pos-parent p)
                                            (org-tasksync-cached-parent cached))))
                              positions))))
    (or (and (= (length matching) 1) (car matching))
        (cl-find-if-not (lambda (p) (gethash (org-tasksync--heading-pos-parent p) renamed)) positions)
        (car positions))))

(defun org-tasksync--subtree-ids ()
  "IDs of the heading at point and of the headings below it, in order."
  (save-excursion
    (org-back-to-heading t)
    (let ((end (save-excursion (org-tasksync--end-of-subtree) (point)))
          ids)
      (while (and (< (point) end) (not (eobp)))
        (when-let* ((id (org-entry-get nil "ID"))) (push id ids))
        (outline-next-heading))
      (nreverse ids))))

(defun org-tasksync--unedited-subtree-p (pos)
  "Non-nil if every heading of the subtree at POS reads as the cache says.
Such a copy holds no edit made since the last sync."
  (with-current-buffer (org-tasksync--heading-pos-buffer pos)
    (org-with-wide-buffer
     (goto-char (org-tasksync--heading-pos-marker pos))
     (let ((end (save-excursion (org-tasksync--end-of-subtree) (point)))
           (ok t))
       (while (and ok (< (point) end) (not (eobp)))
         (let* ((entry (org-tasksync--read-entry (org-tasksync--heading-pos-file pos)))
                (cached (gethash (org-tasksync-entry-id entry) (org-tasksync--cache))))
           (setq ok (and cached
                         (cl-every (lambda (f) (org-tasksync--unchanged-field-p
                                                cached f (org-tasksync-entry-get entry f)))
                                   org-tasksync-fields))))
         (outline-next-heading))
       ok))))

(defun org-tasksync--heading-pos-subtree-ids (pos)
  (with-current-buffer (org-tasksync--heading-pos-buffer pos)
    (org-with-wide-buffer
     (goto-char (org-tasksync--heading-pos-marker pos))
     (org-tasksync--subtree-ids))))

(defun org-tasksync--move-leftover (state positions-by-id)
  "A position that a sync interrupted while moving a heading left behind, or nil.
Writing a heading moved by another device cuts it from one buffer and
inserts it into another; Emacs stopping after saving only the second
leaves two copies.  The leftover is the copy where the cache says the
heading was, when the other copy is where the merged state wants it, the
leftover holds no edit since the last sync, and every heading of its
subtree is in the other copy too.  While `org-tasksync--maybe-unsaved-p',
only the prior place counts: a copy at the place recorded since may have
been made on purpose after the stop."
  (catch 'found
    (maphash
     (lambda (id positions)
       (let ((cached (gethash id (org-tasksync--cache))))
         (when (and (= (length positions) 2) cached (org-tasksync--created-p state id))
           (let* ((at (lambda (parent file)
                        (cl-remove-if-not
                         (lambda (p) (org-tasksync--same-place-p
                                      (org-tasksync--heading-pos-parent p) (org-tasksync--heading-pos-file p)
                                      parent file))
                         positions)))
                  (merged (funcall at (org-tasksync-effective-parent state id)
                                   (org-tasksync-effective-file state id)))
                  (old (if (org-tasksync--maybe-unsaved-p cached)
                           (funcall at (org-tasksync-cached-prior-parent cached)
                                    (org-tasksync-cached-prior-file cached))
                         (funcall at (org-tasksync-cached-parent cached)
                                  (org-tasksync-cached-file cached)))))
             (when (and (= (length merged) 1) (= (length old) 1)
                        (not (eq (car merged) (car old)))
                        (org-tasksync--unedited-subtree-p (car old))
                        (cl-subsetp (org-tasksync--heading-pos-subtree-ids (car old))
                                    (org-tasksync--heading-pos-subtree-ids (car merged))
                                    :test #'equal))
               (throw 'found (car old)))))))
     positions-by-id)
    nil))

(defun org-tasksync--remove-move-leftovers (state buffers)
  "Delete the copies of moved headings that an interrupted sync left behind.
BUFFERS is a list of (BUFFER . RELFILE)."
  (let (pos)
    (while (setq pos (org-tasksync--move-leftover state (org-tasksync--id-positions buffers)))
      (with-current-buffer (org-tasksync--heading-pos-buffer pos)
        (org-with-wide-buffer
         (goto-char (org-tasksync--heading-pos-marker pos))
         (org-tasksync--cut-subtree))))))

(defun org-tasksync--fix-duplicate-ids (buffers)
  "Give a new ID to all but one heading of each ID used twice in BUFFERS.
Copying a subtree in org copies its IDs.  IDs are decided from the top
level down, so that the children of a heading that got a new ID get new
IDs too.  Return the number of headings that got a new ID."
  (let ((renamed (make-hash-table :test 'equal))
        (fixed 0)
        dups)
    (maphash (lambda (id ps) (when (cdr ps) (push (cons id ps) dups)))
             (org-tasksync--id-positions buffers))
    (setq dups (sort dups (lambda (a b)
                            (< (apply #'min (mapcar #'org-tasksync--heading-pos-level (cdr a)))
                               (apply #'min (mapcar #'org-tasksync--heading-pos-level (cdr b)))))))
    (pcase-dolist (`(,id . ,positions) dups)
      (let ((keep (org-tasksync--position-to-keep id positions renamed)))
        (dolist (p positions)
          (unless (eq p keep)
            (let ((new (org-tasksync--new-id)))
              (with-current-buffer (org-tasksync--heading-pos-buffer p)
                (org-with-wide-buffer
                 (goto-char (org-tasksync--heading-pos-marker p))
                 (org-entry-put nil "ID" new)))
              (puthash new t renamed)
              (cl-incf fixed))))))
    fixed))

(defun org-tasksync--resolve-duplicates (run)
  "Give copied IDs new values, when the buffers RUN read contain some."
  (let ((seen (make-hash-table :test 'equal)))
    (when (cl-some (lambda (e)
                     (let ((id (org-tasksync-entry-id e)))
                       (prog1 (gethash id seen) (puthash id t seen))))
                   (org-tasksync--entries-of run))
      (org-tasksync--remove-move-leftovers (org-tasksync--run-state run)
                                           (org-tasksync--run-buffers run))
      (setf (org-tasksync--run-duplicates run)
            (org-tasksync--fix-duplicate-ids (org-tasksync--run-buffers run)))
      ;; Only unmodified buffers are read, so a modified one was changed here
      (dolist (b (org-tasksync--run-buffers run))
        (when (buffer-modified-p (car b)) (org-tasksync--touch run (car b)))))))

(defun org-tasksync--split-unknown-keyword (entry node buf)
  "Return ENTRY, or a corrected copy.
When the todo this device last wrote for the heading is not in
`org-todo-keywords-1' of BUF, the buffer of ENTRY, org reads
`KEYWORD [#P] title' as the title; the copy has that keyword as todo,
the cookie as priority and the rest as title.  The values written are
the cache's merged ones, else NODE's.  Keywords set with #+TODO differ
from file to file, and an archive file usually has none."
  (let* ((merged (let ((cached (gethash (org-tasksync-entry-id entry) (org-tasksync--cache))))
                   (and cached (org-tasksync-cached-merged cached))))
         (written (lambda (f) (if merged (cdr (assoc f merged))
                                (and node (org-tasksync-node-get node f)))))
         (todo (funcall written "todo"))
         (prio (funcall written "priority"))
         (title (org-tasksync-entry-get entry "title")))
    (if (not (and todo buf (not (org-tasksync-entry-get entry "todo"))
                  (not (member todo (buffer-local-value 'org-todo-keywords-1 buf)))
                  (string-prefix-p (concat todo " ") title)))
        entry
      (let ((values (copy-hash-table (org-tasksync-entry-values entry)))
            (title (substring title (1+ (length todo)))))
        (when (and prio (not (org-tasksync-entry-get entry "priority"))
                   (string-match (concat "\\`" (regexp-quote (format "[#%s]" prio)) "\\(?: +\\|\\'\\)")
                                 title))
          (puthash "priority" prio values)
          (setq title (substring title (match-end 0))))
        (puthash "title" title values)
        (puthash "todo" todo values)
        (org-tasksync-entry--make
         :id (org-tasksync-entry-id entry) :parent (org-tasksync-entry-parent entry)
         :file (org-tasksync-entry-file entry) :values values
         :conflict-drawers (org-tasksync-entry-conflict-drawers entry))))))

(defun org-tasksync--collect (run)
  "Read the org files into RUN.  Buffers with unsaved changes are skipped.
Before reading, it changes the files where needed: headings without an
ID get one (and the file is saved), the copy a stopped sync left behind
is deleted, and copied IDs get new values.  An entry whose title starts
with a TODO keyword org does not know in its buffer is corrected
\(`org-tasksync--split-unknown-keyword')."
  (let ((known (org-tasksync--known-files)))
    (dolist (file (org-tasksync--files-to-read run))
      (if (or (file-exists-p file)
              ;; A buffer not saved yet may hold a heading cut from another file
              (let ((buf (find-buffer-visiting file))) (and buf (buffer-modified-p buf))))
          (org-tasksync--take-file run file)
        (let ((rel (org-tasksync--relative file)))
          (when (member rel known)
            (push rel (org-tasksync--run-missing run))))))
    (org-tasksync--ignore-mass-missing run known)
    (setf (org-tasksync--run-buffers run) (nreverse (org-tasksync--run-buffers run)))
    (org-tasksync--resolve-duplicates run)
    (dolist (e (org-tasksync--entries-of run))
      (let ((id (org-tasksync-entry-id e)))
        (unless (gethash id (org-tasksync--run-entries run))
          (setq e (org-tasksync--split-unknown-keyword
                   e (org-tasksync--node (org-tasksync--run-state run) id)
                   (car (rassoc (org-tasksync-entry-file e) (org-tasksync--run-buffers run)))))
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

(defun org-tasksync--field-ops (id entry cached node &optional fields)
  "`set' operations for the FIELDS of ENTRY edited since CACHED was written.
FIELDS defaults to `org-tasksync-fields'.  A field counts as edited when
it differs from what org read back after writing, and from NODE, the
merged state, when there is one (otherwise the edit is known already)."
  (cl-loop for f in (or fields org-tasksync-fields)
           for v = (org-tasksync-entry-get entry f)
           unless (or (org-tasksync--unchanged-field-p cached f v)
                      (and node (org-tasksync--same-in-org-p f v (org-tasksync-node-get node f))))
           collect (org-tasksync--make-op
                    "set" id :field f :value v
                    :base (and (equal f "body") (org-tasksync-cached-body-key cached)))))

(defun org-tasksync--resolve-ops (id entry cached node)
  "Operations for the CONFLICT drawers written for CACHED and deleted since.
A drawer that the last sync wrote is missing without being deleted while
the org files may not have been saved since."
  (cl-loop for key in (org-tasksync--shown-conflicts cached)
           unless (or (member key (org-tasksync-entry-conflict-drawers entry))
                      (org-tasksync--resolved-p node key)
                      (not (cl-find key (org-tasksync-node-conflicts node)
                                    :key (lambda (c) (plist-get c :key)) :test #'equal)))
           collect (org-tasksync--make-op "set" id :field (org-tasksync--conflict-field key)
                                          :value org-tasksync--resolved)))

(defun org-tasksync--move-ops (state id entry cached)
  "A `move' operation if ENTRY was moved since CACHED was written."
  (let* ((parent (org-tasksync-entry-parent entry))
         (file (org-tasksync-entry-file entry))
         (at (lambda (p f) (org-tasksync--same-place-p parent file p f))))
    (unless (or (org-tasksync--shown-place-p cached parent file)
                (org-tasksync--merged-place-p state id at))
      (list (org-tasksync--make-op "move" id :parent parent :file file)))))

(defun org-tasksync--merged-place-p (state id at)
  "Non-nil if the merged state already puts ID where AT says it is.
AT is a function of a parent and a file.  This uses the parent link of the
merged state, not the effective parent: a heading that a broken cycle
shows at the top level is not at the top level in the merged state, and a
move there must still be recorded.  A parent without a create counts as
no parent, as in `org-tasksync--tree'."
  (let* ((node (org-tasksync--node state id))
         (link (org-tasksync-node-parent node)))
    (funcall at (and link (org-tasksync--created-p state link) link)
             (or (org-tasksync-node-file node) org-tasksync-inbox-file))))

(defun org-tasksync--diff-entry (run entry cached node)
  "Operations for the local edits of ENTRY.
CACHED is what this device last wrote for the same id (or nil) and NODE
the merged state of the id (or nil).  Besides returning them, it only
records in RUN the local body that the merged state will replace."
  (let ((id (org-tasksync-entry-id entry)))
    (cond
     ;; Written before, but its create is missing from the logs read now, as
     ;; when a log file has fewer lines after a branch reset: a second create
     ;; would lose to the first one once it is back, so edits go as set and
     ;; move operations.
     ((and cached (not (and node (org-tasksync-node-created node))))
      ;; NODE, when there is one, holds the sets read so far, ours included
      (append (org-tasksync--field-ops id entry cached node)
              (unless (org-tasksync--shown-place-p
                       cached (org-tasksync-entry-parent entry) (org-tasksync-entry-file entry))
                (list (org-tasksync--make-op "move" id :parent (org-tasksync-entry-parent entry)
                                             :file (org-tasksync-entry-file entry))))))
     ((not (and node (org-tasksync-node-created node)))
      (list (org-tasksync--make-op
             "create" id
             :parent (org-tasksync-entry-parent entry)
             :file (org-tasksync-entry-file entry)
             :fields (cl-loop for f in org-tasksync-fields
                              collect (cons f (org-tasksync-entry-get entry f))))))
     ;; Nothing to compare with (a new device, a deleted cache), or the user
     ;; chose to discard local changes: the merged state wins, and a
     ;; different local body is kept in a CONFLICT drawer without an op key.
     ((or (null cached) (eq (org-tasksync--run-bulk-decision run) 'discard))
      (let ((local (org-tasksync-entry-get entry "body")))
        (unless (or (string-empty-p local)
                    (org-tasksync--same-in-org-p "body" local (org-tasksync-node-get node "body")))
          (puthash id local (org-tasksync--run-overwritten-bodies run))))
      nil)
     (t
      (append (org-tasksync--field-ops id entry cached node)
              (org-tasksync--resolve-ops id entry cached node)
              (org-tasksync--move-ops (org-tasksync--run-state run) id entry cached))))))

(defun org-tasksync--moved-away-with-ancestor-p (id entries)
  "Non-nil if ID left the org files inside an archived ancestor's subtree.
That ancestor was archived when last written and is not in ENTRIES
either, as after `org-archive-subtree'.  An ancestor archived with the
ARCHIVE tag stays in place, so a child missing below it was deleted.
Only the archived value recorded for the ancestor counts, not the prior
one (`org-tasksync--shown-values'): an ancestor recorded as not archived
counts as vanished, and ID is archived with it or by an operation of its
own."
  (let ((seen nil)
        (p (let ((cached (gethash id (org-tasksync--cache)))) (and cached (org-tasksync-cached-parent cached)))))
    (catch 'done
      (while (and p (not (member p seen)))
        (push p seen)
        (let ((cached (gethash p (org-tasksync--cache))))
          (unless cached (throw 'done nil))
          (when (and (org-tasksync-cached-get cached "archived") (not (gethash p entries)))
            (throw 'done t))
          (setq p (org-tasksync-cached-parent cached))))
      nil)))

(defun org-tasksync--vanished-p (run id cached checked-files)
  "Non-nil if the heading ID, cached as CACHED, vanished from the org files.
It is not archived in the cache, its file is one of CHECKED-FILES, the
files RUN read in full or found gone, and RUN did not find it."
  (and (not (gethash id (org-tasksync--run-entries run)))
       (member (org-tasksync-cached-file cached) checked-files)
       (not (org-tasksync-cached-get cached "archived"))
       ;; Being moved by a sync that stopped before saving every file: step
       ;; 4 writes it again.
       (cl-every (lambda (place) (org-tasksync--same-place-p
                                  (car place) (cdr place)
                                  (org-tasksync-cached-parent cached)
                                  (org-tasksync-cached-file cached)))
                 (org-tasksync--shown-places cached))
       (org-tasksync--created-p (org-tasksync--run-state run) id)))

(defun org-tasksync--vanished-ops (run)
  "Operations for the headings that vanished from the org files.
A heading vanishes when it is deleted, moved out by
`org-archive-subtree', or its file is deleted.  The edits found in an
archive file are recorded even when the merged state archived the
heading already: once unarchived, it is written from the merged state.
Nothing counts as vanished while a buffer has unsaved changes: a heading
cut from one file may be waiting there to be saved.  Nothing counts as
vanished either when the user chose to discard local changes: step 4
writes those headings again."
  (unless (or (org-tasksync--run-deferred run)
              (eq (org-tasksync--run-bulk-decision run) 'discard))
    (let ((state (org-tasksync--run-state run))
          (entries (org-tasksync--run-entries run))
          ;; Files read in full, or gone: a cached heading of one of them
          ;; that is not among the entries is no longer in it
          (checked-files (append (mapcar #'cdr (org-tasksync--run-buffers run))
                                 (org-tasksync--run-missing run)))
          vanished)
      (maphash (lambda (id cached)
                 (when (org-tasksync--vanished-p run id cached checked-files)
                   (push id vanished)))
               (org-tasksync--cache))
      (append
       (cl-loop for id in vanished append (org-tasksync--archived-edit-ops run id))
       (let ((gets-op (make-hash-table :test 'equal)))
         (dolist (id vanished) (puthash id 'unknown gets-op))
         (cl-labels
             ((gets-op-p (id)
                (let ((known (gethash id gets-op)))
                  (if (eq known 'unknown)
                      (puthash id (not (covered-p id)) gets-op)
                    known)))
              ;; Archiving the topmost heading of the merged state is
              ;; enough: it covers its subtree there.  A parent archived in
              ;; the merged state and gone from the org files took the
              ;; heading with it.
              (covered-p (id)
                (let ((parent (org-tasksync-effective-parent state id)))
                  (or (org-tasksync-node-get (org-tasksync--node state id) "archived")
                      ;; Moved away inside an archived subtree, not deleted.
                      (org-tasksync--moved-away-with-ancestor-p id entries)
                      (and parent (gethash parent gets-op) (gets-op-p parent))
                      (and parent (org-tasksync-effectively-archived-p state parent)
                           (not (gethash parent entries)))))))
           (cl-loop for id in vanished
                    when (gets-op-p id)
                    collect (org-tasksync--make-op "set" id :field "archived" :value t))))))))

(defun org-tasksync--archived-edit-ops (run id)
  "Edits made to ID before `org-archive-subtree' moved it to an archive file.
The ARCHIVE_* properties the archive adds are not edits."
  (when-let* ((buf (org-tasksync--find-in-archives id run)))
    (with-current-buffer buf
      (org-with-wide-buffer
       (org-tasksync--goto-id id)
       (let* ((entry (org-tasksync--split-unknown-keyword
                      (org-tasksync--read-entry (org-tasksync--relative buffer-file-name))
                      (org-tasksync--node (org-tasksync--run-state run) id)
                      (current-buffer)))
              (values (org-tasksync-entry-values entry)))
         (puthash "properties"
                  (cl-remove-if (lambda (p) (string-prefix-p "ARCHIVE_" (car p)))
                                (gethash "properties" values))
                  values)
         (org-tasksync--field-ops id entry (gethash id (org-tasksync--cache))
                                  (org-tasksync--node (org-tasksync--run-state run) id)
                                  (remove "archived" org-tasksync-fields)))))))

(defconst org-tasksync--config-refresh-ms (* 30 24 3600 1000)
  "Age after which this device writes its keywords again.
It must stay below the 60 days after which other devices ignore them
\(protocol §3.3).")

(defun org-tasksync--keyword-ops (run)
  "An operation for this device's TODO keywords, when other devices need it.
It is written when the keywords change, and again after
`org-tasksync--config-refresh-ms'."
  (let* ((kw (org-tasksync--run-keywords run))
         (node (org-tasksync--node (org-tasksync--run-state run) (org-tasksync--config-id)))
         (op (and node (gethash "keywords" (org-tasksync-node-set-by node)))))
    (unless (and op (equal kw (org-tasksync-node-get node "keywords"))
                 ;; Other devices expire settings against the newest op, which
                 ;; a device with a fast clock can put ahead of this clock
                 (< (- (max (org-tasksync--now-ms)
                            (org-tasksync--ts-to-ms
                             (org-tasksync-state-max-ts (org-tasksync--run-state run))))
                       (org-tasksync--ts-to-ms (org-tasksync-op-ts op)))
                    org-tasksync--config-refresh-ms))
      (list (org-tasksync--make-op "set" (org-tasksync--config-id)
                                   :field "keywords" :value kw)))))

(defun org-tasksync--local-ops (run)
  "Operations for everything edited locally since the last sync."
  (let ((state (org-tasksync--run-state run)))
    (append (org-tasksync--keyword-ops run)
            (cl-loop for e in (org-tasksync--run-entry-list run)
                     for id = (org-tasksync-entry-id e)
                     append (org-tasksync--diff-entry run e (gethash id (org-tasksync--cache))
                                                      (org-tasksync--node state id)))
            (org-tasksync--vanished-ops run))))

(defun org-tasksync--note-ts (ts)
  "Remember TS as seen, when it is later than the largest operation
timestamp seen so far, the `ts' slot of `org-tasksync--cache-data'."
  (when (string< (org-tasksync--cache-data-ts org-tasksync--cache-data) ts)
    (setf (org-tasksync--cache-data-ts org-tasksync--cache-data) ts)))

(defun org-tasksync--number-ops (ops all-ops)
  "Give OPS this device's writer id, sequence numbers and timestamps.
The sequence numbers follow the largest of this writer's in ALL-OPS and
the `seq' slot of `org-tasksync--cache-data'.  The first timestamp is the
later of now and 1 ms after the largest timestamp seen, the `ts' slot,
and each further op gets 1 ms more (protocol §5.1).  Both slots are
updated."
  (let* ((writer (org-tasksync--writer))
         (seq (max (org-tasksync--cache-data-seq org-tasksync--cache-data)
                   (or (cl-loop for op in all-ops
                                when (equal (org-tasksync-op-dev op) writer)
                                maximize (org-tasksync-op-seq op))
                       0)))
         (ms (max (org-tasksync--now-ms) (1+ (org-tasksync--ts-to-ms (org-tasksync--cache-data-ts org-tasksync--cache-data))))))
    (dolist (op ops)
      (setf (org-tasksync-op-seq op) (cl-incf seq)
            (org-tasksync-op-dev op) writer
            (org-tasksync-op-ts op) (org-tasksync--ms-to-ts ms))
      (cl-incf ms))
    (setf (org-tasksync--cache-data-seq org-tasksync--cache-data) seq)
    (org-tasksync--note-ts (org-tasksync--ms-to-ts (1- ms)))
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

(defun org-tasksync--conflicts-seen (id entry)
  "Op keys of the conflicts of ID that need no new CONFLICT drawer.
They are the `org-tasksync--shown-conflicts' of the cache and the drawers
of ENTRY, the heading as read now, or nil.  A drawer that the cache does
not count as shown, as one written by a sync that stopped before saving
it, comes back with its heading, as from an archive file, when it was
saved after all, and then counts as shown."
  (let ((cached (gethash id (org-tasksync--cache))))
    (cl-union (and cached (org-tasksync--shown-conflicts cached))
              (and entry (org-tasksync-entry-conflict-drawers entry))
              :test #'equal)))

(defun org-tasksync--cache-current-p (id node entry)
  "Non-nil if the cache records NODE as written for ID, and ENTRY as read back."
  (let ((cached (gethash id (org-tasksync--cache))))
    (and cached (not (org-tasksync--recorded-as-read-p cached))
         (equal (org-tasksync-cached-parent cached) (org-tasksync-entry-parent entry))
         (equal (org-tasksync-cached-file cached) (org-tasksync-entry-file entry))
         (equal (org-tasksync-cached-body-key cached) (org-tasksync--body-key node))
         ;; MERGED and the node both hold values from the logs, READ-BACK and
         ;; ENTRY both values read from org: no `org-tasksync--same-in-org-p'.
         (cl-every (lambda (cell) (equal (cdr cell) (org-tasksync-node-get node (car cell))))
                   (org-tasksync-cached-merged cached))
         (cl-every (lambda (cell) (equal (cdr cell) (org-tasksync-entry-get entry (car cell))))
                   (org-tasksync-cached-read-back cached)))))

(defun org-tasksync--shown-as-merged-p (run id entry cache-matches)
  "Non-nil if ENTRY needs no writing to show ID as in the merged state.
Its place, values and CONFLICT drawers must be those of the merged state.
The values match when ENTRY has the merged values, or when CACHE-MATCHES says
the merged values were written last time and ENTRY is what org read back."
  (let ((state (org-tasksync--run-state run))
        (node (org-tasksync--node (org-tasksync--run-state run) id))
        (seen (org-tasksync--conflicts-seen id entry)))
    (and (equal (org-tasksync-entry-parent entry) (org-tasksync-effective-parent state id))
         (equal (org-tasksync-entry-file entry) (org-tasksync-effective-file state id))
         (not (and (org-tasksync-node-get node "archived")
                   (eq org-tasksync-archive-method 'move)))
         (not (gethash id (org-tasksync--run-overwritten-bodies run)))
         (cl-every (lambda (c) (member (plist-get c :key) seen))
                   (org-tasksync--open-conflicts node))
         (not (cl-some (lambda (key) (org-tasksync--resolved-p node key))
                       (org-tasksync-entry-conflict-drawers entry)))
         (or cache-matches
             (cl-every (lambda (f) (org-tasksync--same-in-org-p
                                    f (org-tasksync-node-get node f) (org-tasksync-entry-get entry f)))
                       org-tasksync-fields)))))

(cl-defstruct (org-tasksync--outcome (:constructor org-tasksync--outcome (kind &optional entry))
                                     (:copier nil))
  "What writing the merged state of one heading did.  KIND is one of:
  `unchanged'       neither the org files nor the cache need a change;
  `shown'           the org files show the merged state, after writing it or
                    because they did already; ENTRY is what org reads back,
                    or nil when the heading cannot be found after writing;
  `hidden'          the heading is archived and not in the org files;
  `waiting'         its parent is not in the target file yet; ENTRY is what
                    org reads where the heading is, after writing its
                    fields there, or nil when it is not in the org files;
  `deferred'        nothing was written: the file the heading is in, or its
                    effective file, has unsaved changes, or the heading is
                    absent while some file has unsaved changes; ENTRY is what
                    was read of the heading, when its own file was read."
  kind entry)

(defun org-tasksync--shown-outcome (buf id file)
  "A `shown' outcome with the entry of ID as org reads it in BUF now."
  (org-tasksync--outcome
   'shown (with-current-buffer buf
              (and (org-tasksync--goto-id id) (org-tasksync--read-entry file)))))

(defun org-tasksync--buffer-with-id (run id buffers)
  "The first of BUFFERS, or else of the buffers RUN changed, with a heading ID.
A moved ancestor may have carried the heading to one of the latter."
  (cl-find-if (lambda (b) (with-current-buffer b (org-tasksync--goto-id id)))
              ;; The final nil copies the touched list, which `delete-dups' would modify.
              (delete-dups (append buffers (org-tasksync--run-touched run) nil))))

(defun org-tasksync--move-into-place (run id entry target parent)
  "Make the heading of ID a child of PARENT (nil: top level) in buffer TARGET.
ENTRY tells where it was when the files were read.  Return t when it is
in place, or nil, leaving it where it was, when it is not found or
PARENT is not in TARGET (yet)."
  (when-let* ((here (org-tasksync--buffer-with-id
                     run id (list target (org-tasksync--file-buffer
                                          (org-tasksync--absolute
                                           (org-tasksync-entry-file entry)))))))
    (with-current-buffer here
      (org-tasksync--goto-id id)
      (or (and (eq here target) (equal (org-tasksync--parent-id) parent))
          (progn
            (org-tasksync--touch run here)
            (org-tasksync--touch run target)
            (org-tasksync--move-subtree
             (lambda (cut) (with-current-buffer target (org-tasksync--insert-subtree cut parent)))))))))

(defun org-tasksync--archive-by-moving (run id buf)
  "Move the subtree of ID in BUF with `org-archive-subtree'."
  (with-current-buffer buf
    (org-tasksync--goto-id id)
    (let ((archive (org-tasksync--archive-file)))
      (org-archive-subtree)
      (when archive (org-tasksync--touch run (org-tasksync--file-buffer archive))))
    (org-tasksync--touch run buf))
  (org-tasksync--outcome 'hidden))

(defun org-tasksync--write-merged-here (run id &optional entry)
  "Make the heading at point show the merged state of ID.
ENTRY is what the heading contains, or nil to read it now.  A local body
that the merged state replaces goes to a CONFLICT drawer, and the buffer
is saved at the end of RUN when it changed."
  (let ((entry (or entry (org-tasksync--read-entry (org-tasksync--relative buffer-file-name))))
        (tick (buffer-modified-tick)))
    (org-tasksync--write-entry (org-tasksync--node (org-tasksync--run-state run) id)
                               entry (org-tasksync--conflicts-seen id entry))
    (org-tasksync--write-overwritten-body run id)
    (unless (= tick (buffer-modified-tick)) (org-tasksync--touch run (current-buffer)))))

(defun org-tasksync--update-present (run id entry)
  "Move the heading of ID, read as ENTRY, under its effective parent in its
effective file (protocol §3.1), and update it.
Return an `org-tasksync--outcome'."
  (let* ((state (org-tasksync--run-state run))
         (node (org-tasksync--node state id))
         (file (org-tasksync-effective-file state id))
         (deferred (org-tasksync--run-deferred run))
         (target (and (not (member (org-tasksync-entry-file entry) deferred))
                      (not (member file deferred))
                      (org-tasksync--file-buffer (org-tasksync--absolute file)))))
    (cond
     ((not target) (org-tasksync--outcome 'deferred entry))
     ((org-tasksync--move-into-place run id entry target (org-tasksync-effective-parent state id))
      (with-current-buffer target
        (org-tasksync--goto-id id)
        (org-tasksync--write-merged-here run id entry))
      (if (and (org-tasksync-node-get node "archived") (eq org-tasksync-archive-method 'move))
          (org-tasksync--archive-by-moving run id target)
        (org-tasksync--shown-outcome target id file)))
     (t (org-tasksync--update-in-place
         run id (list target (org-tasksync--file-buffer
                              (org-tasksync--absolute (org-tasksync-entry-file entry)))))))))

(defun org-tasksync--update-in-place (run id buffers)
  "Write the fields of ID into its heading in BUFFERS, where it is.
Its effective parent is not in its effective file yet.  Return a
`waiting' outcome."
  (if-let* ((buf (org-tasksync--buffer-with-id run id buffers)))
    (with-current-buffer buf
      (org-tasksync--goto-id id)
      (org-tasksync--write-merged-here run id)
      (org-tasksync--goto-id id)
      (org-tasksync--outcome 'waiting (org-tasksync--read-entry
                                       (org-tasksync--relative buffer-file-name))))
    (org-tasksync--outcome 'waiting)))

(defun org-tasksync--bring-back (run id target)
  "Move the subtree of ID from an archive file into buffer TARGET.
Return `:placed', `:waiting' when its parent is not in TARGET (the
subtree stays in the archive file), or `:absent' when it is in no
archive file."
  (let* ((state (org-tasksync--run-state run))
         (from (org-tasksync--find-in-archives id run)))
    (if (not from)
        :absent
      (org-tasksync--touch run from)
      (if (with-current-buffer from
            (org-tasksync--goto-id id)
            (org-tasksync--move-subtree
             (lambda (cut)
               (with-current-buffer target
                 (org-tasksync--insert-subtree cut (org-tasksync-effective-parent state id))))))
          (with-current-buffer target
            (org-tasksync--write-merged-here run id)
            :placed)
        :waiting))))

(defun org-tasksync--insert-absent (run id)
  "Put the heading of ID, missing from the org files, under its effective
parent in its effective file.
Return an `org-tasksync--outcome'."
  (let* ((state (org-tasksync--run-state run))
         (node (org-tasksync--node state id))
         (cached (gethash id (org-tasksync--cache)))
         (file (org-tasksync-effective-file state id))
         (deferred (org-tasksync--run-deferred run)))
    (if (member file deferred)
        (org-tasksync--outcome 'deferred)
      (let* ((target (org-tasksync--file-buffer (org-tasksync--absolute file)))
             (placed
              (cond
               ;; Carried here already, inside an ancestor brought back; that
               ;; ancestor may not be its effective parent any more
               ((with-current-buffer target
                  (and (org-tasksync--goto-id id) (not (org-tasksync--in-own-archive-p))))
                (let ((entry (with-current-buffer target (org-tasksync--read-entry file))))
                  (and (org-tasksync--move-into-place
                        run id entry target (org-tasksync-effective-parent state id))
                       (with-current-buffer target
                         (org-tasksync--goto-id id)
                         (org-tasksync--write-merged-here run id)
                         t))))
               (t
                (pcase (if (and cached (org-tasksync-cached-get cached "archived"))
                           (org-tasksync--bring-back run id target)
                         :absent)
                  (:placed t)
                  (:waiting nil)
                  (:absent (with-current-buffer target
                             (when (org-tasksync--insert-new node (org-tasksync-effective-parent state id))
                               (org-tasksync--write-entry node nil nil)
                               t))))))))
        (if (not placed)
            (org-tasksync--outcome 'waiting)
          (org-tasksync--touch run target)
          (org-tasksync--shown-outcome target id file))))))

(defun org-tasksync--in-deferred-file-p (run id)
  "Non-nil if the heading of ID was last written to a file skipped by RUN."
  (let ((cached (gethash id (org-tasksync--cache))))
    (and cached (member (org-tasksync-cached-file cached) (org-tasksync--run-deferred run)))))

(defun org-tasksync--apply-node (run id)
  "Write the merged state of ID into the org files.
Return an `org-tasksync--outcome'."
  (let* ((state (org-tasksync--run-state run))
         (entry (gethash id (org-tasksync--run-entries run)))
         (cache-matches (and entry (org-tasksync--cache-current-p
                              id (org-tasksync--node state id) entry)))
         (cached (gethash id (org-tasksync--cache))))
    (cond
     ((and entry (org-tasksync--shown-as-merged-p run id entry cache-matches))
      (if cache-matches (org-tasksync--outcome 'unchanged) (org-tasksync--outcome 'shown entry)))
     (entry (org-tasksync--update-present run id entry))
     ;; The heading in a file with unsaved changes was not read, so its
     ;; cache entry must stay until it can be compared again.
     ((org-tasksync--in-deferred-file-p run id) (org-tasksync--outcome 'deferred))
     ;; Gone from the saved files, maybe cut to be pasted into a buffer not
     ;; saved yet: wait for that buffer.
     ((and (org-tasksync--run-deferred run)
           cached (not (org-tasksync-cached-get cached "archived")))
      (org-tasksync--outcome 'deferred))
     ;; A heading written before and now gone (deleted, or moved to an
     ;; archive file) is cached as archived.  One never written is not
     ;; cached, or it would look deleted once unarchived.
     ((org-tasksync-effectively-archived-p state id)
      (org-tasksync--outcome (if cached 'hidden 'unchanged)))
     (t (org-tasksync--insert-absent run id)))))

(defun org-tasksync--write-overwritten-body (run id)
  "Keep the local body that the merged state replaced in a CONFLICT drawer.
Its label has no op key, so no sync records it as resolved or deletes it;
only this device has it."
  (when-let* ((body (gethash id (org-tasksync--run-overwritten-bodies run))))
    (org-tasksync--write-conflict
     body (format "Local body replaced by the synced one (%s)" (format-time-string "%F %R")))))

(defun org-tasksync--apply (run)
  "Write the merged state into the org files and record it in the cache."
  (let ((state (org-tasksync--run-state run)))
    (dolist (id (org-tasksync--ids-to-write state))
      (let* ((outcome (org-tasksync--apply-node run id))
             (entry (org-tasksync--outcome-entry outcome)))
        (pcase (org-tasksync--outcome-kind outcome)
          ('shown (org-tasksync--record-in-cache state id entry))
          ('hidden (org-tasksync--record-hidden state id))
          ;; Read, and its edits recorded, but its target file is unsaved:
          ;; cached where it is and as read, like a waiting heading.  Nothing
          ;; was written: no merged values, so the cache does not count as
          ;; current, and the CONFLICT drawers stay as before.
          ('deferred
           (when entry
             (let* ((before (gethash id (org-tasksync--cache)))
                    (seen (org-tasksync--conflicts-seen id entry))
                    (cached (org-tasksync--record-in-cache state id entry t)))
               (setf (org-tasksync-cached-merged cached) nil
                     (org-tasksync-cached-conflicts-seen cached) seen)
               ;; body-key becomes the base of the next local body edit.  When
               ;; the file's body differs from the merged body, the file still
               ;; shows the body cached before, so that body's op key stays.
               (unless (org-tasksync--same-in-org-p
                        "body" (org-tasksync-entry-get entry "body")
                        (org-tasksync-node-get (org-tasksync--node state id) "body"))
                 (setf (org-tasksync-cached-body-key cached)
                       (and before (org-tasksync-cached-body-key before)))))))
          ('waiting
           (cl-incf (org-tasksync--run-waiting run))
           ;; Cached where it is, so that its place does not look like a
           ;; local move, nor its values like local edits.
           (when entry (org-tasksync--record-in-cache state id entry t))))))))

(defun org-tasksync--save-touched (run)
  "Save the buffers RUN changed, and drop their undo history.
Undoing a change written from another device would record its reversal as
a local edit on the next save, and send it to every device."
  (dolist (buf (delete-dups (org-tasksync--run-touched run)))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (unless (eq buffer-undo-list t) (setq buffer-undo-list nil)))))
  (dolist (buf (delete-dups (org-tasksync--run-touched run)))
    (when (and (buffer-live-p buf) (buffer-modified-p buf) (buffer-file-name buf))
      (with-current-buffer buf
        ;; Hooks that reformat on save would make the file differ from what is cached
        (let ((before-save-hook nil))
          (save-buffer))))))

;;;;; The whole sync

(defmacro org-tasksync--keeping-views (&rest body)
  "Run BODY, then give each org buffer back its narrowing and point.
Moving to headings widens buffers and moves point."
  (declare (indent 0))
  (let ((views (make-symbol "views")))
    `(let ((,views (cl-loop for buf in (buffer-list)
                            when (with-current-buffer buf (derived-mode-p 'org-mode))
                            collect (with-current-buffer buf
                                      (list buf (point-marker)
                                            (and (buffer-narrowed-p)
                                                 (cons (copy-marker (point-min))
                                                       (copy-marker (point-max) t))))))))
       (unwind-protect (progn ,@body)
         (pcase-dolist (`(,buf ,pt ,narrow) ,views)
           (when (buffer-live-p buf)
             (with-current-buffer buf
               (if narrow (narrow-to-region (car narrow) (cdr narrow)) (widen))
               (goto-char pt))))))))

(defun org-tasksync--sync-steps (run all-ops)
  "Steps 2 to 4 of `org-tasksync-sync-local' on RUN.  Return the ops recorded.
ALL-OPS are the ops read in step 1."
  ;; The writes that reach the disk, in this order, and what Emacs stopping
  ;; after each one leaves for the next sync:
  ;;   (a) org files that got new IDs (`org-tasksync--take-file'): the
  ;;       headings keep these IDs, which the creates of the next sync carry.
  ;;   (b) log lines, fsynced (`org-tasksync--append-ops'): the edits are in
  ;;       the merged state, so they are not recorded again.
  ;;   (c) the cache with the prior slots set, if a buffer changed: the org
  ;;       files still show the prior values, places and CONFLICT drawers,
  ;;       which step 3 does not take for local edits.
  ;;   (d) the changed org files (`org-tasksync--save-touched'): stopping
  ;;       between two files leaves a moved heading in both, which step 2
  ;;       deletes (`org-tasksync--move-leftover'), or in neither, which is
  ;;       not vanished; step 4 writes it again.
  ;;   (e) the cache with the prior slots cleared.
  (let (local-ops)
    ;; Step 2.  Org checks the structure around folded text after each
    ;; change and can fail on the edits made here (a folded heading at the
    ;; start of a buffer signals beginning-of-buffer); those checks are for
    ;; typing.
    (org-fold-core-ignore-fragility-checks
      (org-tasksync--collect run))
    ;; Step 3.
    (setq local-ops (org-tasksync--local-ops run))
    (when (org-tasksync--hold-bulk-p run local-ops)
      (org-tasksync--warn-bulk local-ops)
      (setq local-ops nil)
      (setf (org-tasksync--run-held run) t))
    (org-tasksync--note-ts (org-tasksync-state-max-ts (org-tasksync--run-state run)))
    (when local-ops
      (org-tasksync--number-ops local-ops all-ops)
      (org-tasksync--append-ops local-ops)
      (setf (org-tasksync--run-state run) (org-tasksync-reduce (append all-ops local-ops))))
    ;; Step 4.  Held changes stay in the org files until the user decides,
    ;; but what step 2 changed (IDs, copies left by a stopped sync) is saved.
    (unless (org-tasksync--run-held run)
      (org-fold-core-ignore-fragility-checks
        (org-tasksync--apply run))
      (when (org-tasksync--run-touched run) (org-tasksync--save-cache)))
    (org-tasksync--save-touched run)
    (unless (org-tasksync--run-held run)
      (maphash (lambda (_id cached)
                 (setf (org-tasksync-cached-prior-read-back cached) nil
                       (org-tasksync-cached-prior-parent cached) nil
                       (org-tasksync-cached-prior-file cached) nil
                       (org-tasksync-cached-prior-conflicts-seen cached) nil))
               (org-tasksync--cache))
      (org-tasksync--save-cache)
      (when (org-tasksync--run-touched run) (org-tasksync--redo-agendas)))
    local-ops))

(defun org-tasksync-sync-local ()
  "Exchange changes between the org files and the logs on disk.
Return the number of local changes recorded."
  (interactive)
  (unless org-tasksync-directory
    (user-error "Set `org-tasksync-directory' first"))
  (org-tasksync--checked-device-name)
  (org-tasksync--ensure-cache)
  (let* ((org-tasksync--inhibit-save-hooks t)
         ;; Step 1.
         (logs (org-tasksync--read-logs))
         (all-ops (cl-loop for log in logs append (org-tasksync--log-ops log)))
         (run (org-tasksync--run-make :state (org-tasksync-reduce all-ops)
                                      :bulk-decision org-tasksync--bulk-decision))
         local-ops)
    ;; Without the key, headings created in encrypted lines look new, and
    ;; their creates would go out in plaintext.
    (when (and (null (org-tasksync--encryption-key))
               (cl-some (lambda (log) (> (org-tasksync--log-undecryptable log) 0)) logs))
      (user-error "org-tasksync: the logs are encrypted; set `org-tasksync-encryption-key' or `org-tasksync-encryption-key-file'"))
    ;; A wrong key is as bad as none.  Lines of an old key next to lines
    ;; the key opens are not a reason to stop.
    (let ((others (cl-remove (org-tasksync--writer) logs
                             :key #'org-tasksync--log-writer :test #'equal)))
      (when (and (cl-some (lambda (log) (> (org-tasksync--log-undecryptable log) 0)) others)
                 (cl-every (lambda (log) (= (org-tasksync--log-decrypted log) 0)) others))
        (user-error "org-tasksync: the key opens no encrypted line of the other devices; check `org-tasksync-encryption-key' or `org-tasksync-encryption-key-file'")))
    (setq local-ops (org-tasksync--keeping-views (org-tasksync--sync-steps run all-ops)))
    (setq org-tasksync--last-sync (current-time)
          org-tasksync--last-error nil
          org-tasksync--last-report (org-tasksync--report run logs (length local-ops)))
    (when (> (plist-get org-tasksync--last-report :unsupported) 0)
      (org-tasksync--warn-once
       'unsupported
       "Skipping log lines this version cannot read: another format version, an unknown operation or values of the wrong type. A device may run a newer org-tasksync."))
    (when (or org-tasksync-verbose (called-interactively-p 'interactive))
      (message "org-tasksync: %s" (org-tasksync--report-summary)))
    (length local-ops)))

(defun org-tasksync--edited-ids (ops)
  "IDs of the existing headings that OPS change."
  (delete-dups (cl-loop for op in ops
                        unless (or (equal (org-tasksync-op-op op) "create")
                                   (org-tasksync--internal-id-p (org-tasksync-op-id op)))
                        collect (org-tasksync-op-id op))))

(defun org-tasksync--hold-bulk-p (run ops)
  "Non-nil if OPS change too many headings to record without asking."
  (and org-tasksync-bulk-limit
       (not (eq (org-tasksync--run-bulk-decision run) 'accept))
       (> (length (org-tasksync--edited-ids ops)) org-tasksync-bulk-limit)))

(defun org-tasksync--warn-bulk (ops)
  (display-warning
   'org-tasksync
   (format "Held back changes to %d headings. If the org files were restored from an older copy, recording them would revert newer changes from other devices. To record them, run M-x org-tasksync-accept-bulk-changes; to overwrite the org files from the logs, run M-x org-tasksync-discard-local-changes."
           (length (org-tasksync--edited-ids ops)))))

(defun org-tasksync-accept-bulk-changes ()
  "Record the local changes the last sync held back, and sync."
  (interactive)
  (let ((org-tasksync--bulk-decision 'accept))
    (org-tasksync-sync)))

(defun org-tasksync-discard-local-changes ()
  "Write the merged state over the local changes held back, and sync.
Bodies that differ are kept in CONFLICT drawers."
  (interactive)
  (let ((org-tasksync--bulk-decision 'discard))
    (org-tasksync-sync)))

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

(defconst org-tasksync--future-warning-ms (* 24 3600 1000)
  "How far ahead of this clock an operation timestamp makes the report warn
\(protocol §5.1).")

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
                      (org-tasksync-state-duplicate-key-ops state))
          :held (org-tasksync--run-held run)
          :future (> (org-tasksync--ts-to-ms (org-tasksync-state-max-ts state))
                     (+ (org-tasksync--now-ms) org-tasksync--future-warning-ms)))))

(defun org-tasksync--report-summary ()
  (let ((r org-tasksync--last-report))
    (string-join
     (delq nil
           (list (if (plist-get r :held)
                     "held back too many changes"
                   (format "recorded %d local changes" (plist-get r :recorded)))
                 (and (plist-get r :deferred)
                      (format "deferred (unsaved): %s" (string-join (plist-get r :deferred) " ")))
                 (and (> (plist-get r :duplicates) 0)
                      (format "reassigned %d duplicate IDs" (plist-get r :duplicates)))
                 (and (> (plist-get r :waiting) 0)
                      (format "%d headings waiting for their parent" (plist-get r :waiting)))
                 (and (> (plist-get r :undecryptable) 0)
                      (format "%d undecryptable lines (check the key)" (plist-get r :undecryptable)))
                 (and (> (plist-get r :unsupported) 0)
                      (format "%d lines this version cannot read"
                              (plist-get r :unsupported)))
                 (and (> (plist-get r :invalid) 0)
                      (format "%d invalid lines" (plist-get r :invalid)))
                 (and (plist-get r :future)
                      "a device clock is more than a day ahead")))
     ", ")))

;;;; Git transport

(defconst org-tasksync--git-script "
set -u
# Only this device's files are committed, including those of an earlier
# writer id of this device whose lines were not pushed yet.  With none, the
# glob stays as is.
set -- log/\"$ORG_TASKSYNC_DEVICE\"@*.jsonl
if [ -e \"$1\" ]; then git add -- \"$@\" || exit 1; fi
# Other changes staged in the repository stay out of the commit
git diff --cached --quiet -- \"$@\" || git commit -q -m \"org-tasksync: $ORG_TASKSYNC_WRITER\" -- \"$@\" || exit 1
# Another device can push between our pull and our push: try again.
for i in 1 2 3; do
  if git rev-parse --abbrev-ref --symbolic-full-name '@{u}' >/dev/null 2>&1; then
    # Never leave the repository in the middle of a rebase.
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

(defvar org-tasksync--push-pending nil
  "Non-nil when a push was asked for while git was running.")

(defun org-tasksync--after-git (ok)
  "Merge what git pulled into the org files, then push again when needed.
OK is whether git succeeded.  Another push is needed when this merge
recorded local changes, or a sync found git running meanwhile."
  ;; `org-tasksync-sync-local' clears the error on success; keep git's
  (let ((git-error org-tasksync--last-error)
        (recorded (org-tasksync--safe #'org-tasksync-sync-local)))
    (cond ((not ok) (setq org-tasksync--last-error git-error))
          ((or (> (or recorded 0) 0) org-tasksync--push-pending)
           (setq org-tasksync--push-pending nil)
           (org-tasksync--git #'org-tasksync--after-git)))))

(defun org-tasksync--git (callback)
  "Commit, pull and push the log repository, then call CALLBACK with success."
  (if (process-live-p org-tasksync--git-process)
      ;; The running process pushes again when it ends
      (setq org-tasksync--push-pending t)
    (let* ((default-directory (file-name-as-directory (expand-file-name org-tasksync-directory)))
           (process-environment (append (list (concat "ORG_TASKSYNC_WRITER=" (org-tasksync--writer))
                                              (concat "ORG_TASKSYNC_DEVICE=" (org-tasksync--checked-device-name))
                                              (concat "GIT=" org-tasksync-git-program)
                                              "GIT_TERMINAL_PROMPT=0")
                                        process-environment))
           (buf (get-buffer-create org-tasksync--git-buffer)))
      (with-current-buffer buf (erase-buffer))
      (setq org-tasksync--git-process
            (make-process
             :name "org-tasksync-git"
             :buffer buf
             ;; `git' in the script runs `org-tasksync-git-program'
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
                     (message "org-tasksync: git failed (see %s)"
                              org-tasksync--git-buffer))
                   (funcall callback ok)))))))))

;;;; Commands and mode

(defun org-tasksync--safe (fn)
  "Call FN; on an error, keep its message in the status, show it and return nil."
  (condition-case err
      (funcall fn)
    (error
     (setq org-tasksync--last-error (error-message-string err))
     (message "org-tasksync: %s" org-tasksync--last-error)
     nil)))

(defvar org-capture-mode)

(defun org-tasksync--save-synced-buffers ()
  "Save synced org buffers with unsaved changes (`org-tasksync-save-buffers')."
  ;; `this-command' is nil when a timer runs this, so the user may be typing
  ;; in the selected window; it is non-nil under M-x
  (let ((typing (let ((buf (and (null this-command) (window-buffer (selected-window)))))
                  ;; Typing in an indirect buffer, as from `org-tree-to-indirect-buffer',
                  ;; modifies its base buffer
                  (and buf (or (buffer-base-buffer buf) buf))))
        (drafts (cl-loop for b in (buffer-list)
                         when (and (buffer-base-buffer b) (boundp 'org-capture-mode)
                                   (buffer-local-value 'org-capture-mode b))
                         collect (buffer-base-buffer b)))
        (org-tasksync--inhibit-save-hooks t))     ; the sync follows; no extra one from the save
    (dolist (buf (buffer-list))
      (with-current-buffer buf
        (when (and (buffer-modified-p) (not (eq buf typing)) (not (memq buf drafts))
                   (org-tasksync--synced-buffer-p))
          (save-buffer))))))

;;;###autoload
(defun org-tasksync-sync ()
  "Synchronize now.
Save the modified synced buffers (`org-tasksync-save-buffers') and run
`org-tasksync-sync-local'.  With the git transport, then commit, pull
and push in the background, and run `org-tasksync-sync-local' again when
git finishes."
  (interactive)
  (when org-tasksync-save-buffers
    (org-tasksync--safe #'org-tasksync--save-synced-buffers))
  (org-tasksync--safe #'org-tasksync-sync-local)
  (when (eq org-tasksync-transport 'git)
    (org-tasksync--git #'org-tasksync--after-git)))

(defun org-tasksync--synced-buffer-p ()
  "Non-nil if a sync reads the file of the current buffer.
That is a file of `org-tasksync-files', `org-tasksync-inbox-file', a new
file in the org directory, or a file the loaded cache has headings in.
The cache is not loaded here: before the first sync, the files the logs
name are not known."
  (and buffer-file-name
       (derived-mode-p 'org-mode)
       org-tasksync-directory
       (let ((file (expand-file-name buffer-file-name)))
         (or (member file (org-tasksync--configured-files))
             (equal file (org-tasksync--absolute org-tasksync-inbox-file))
             (org-tasksync--new-file-in-org-dir-p file)
             (and org-tasksync--cache-data
                  (member (org-tasksync--relative file) (org-tasksync--known-files)))))))

(defun org-tasksync--before-save ()
  (when (and (not org-tasksync--inhibit-save-hooks) (org-tasksync--synced-buffer-p))
    (org-tasksync--ensure-ids)))

(defun org-tasksync--after-save ()
  (when (and (not org-tasksync--inhibit-save-hooks) (org-tasksync--synced-buffer-p))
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
        (org-tasksync--checked-device-name)
        (add-hook 'before-save-hook #'org-tasksync--before-save)
        (add-hook 'after-save-hook #'org-tasksync--after-save)
        (when org-tasksync-interval
          (setq org-tasksync--timer
                ;; Soon after enabling, but after the rest of the init file has run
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
         (writers (make-hash-table :test 'equal)))
    (dolist (op ops)
      (let ((cur (gethash (org-tasksync-op-dev op) writers)))
        (when (or (not cur) (> (org-tasksync-op-seq op) (car cur)))
          (puthash (org-tasksync-op-dev op)
                   (cons (org-tasksync-op-seq op) (org-tasksync-op-ts op)) writers))))
    (with-help-window "*org-tasksync*"
      (princ (format "Writer:      %s\nDirectory:   %s\nLast sync:   %s\nLast result: %s\nLast error:  %s\n\n"
                     (org-tasksync--writer) org-tasksync-directory
                     (if org-tasksync--last-sync
                         (format-time-string "%F %T" org-tasksync--last-sync) "-")
                     (if org-tasksync--last-report (org-tasksync--report-summary) "-")
                     (or org-tasksync--last-error "-")))
      (princ "Writer                   seq   Last op (UTC)\n")
      (maphash (lambda (writer v) (princ (format "%-22s %5d   %s\n" writer (car v) (cdr v)))) writers))))

(provide 'org-tasksync)
;;; org-tasksync.el ends here
