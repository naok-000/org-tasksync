;;; org-tasksync-org.el --- Read and write org files for org-tasksync  -*- lexical-binding: t -*-

;;; Commentary:

;; The only module that knows Org.  Files are read and written through the
;; buffers that visit them, so the view is what the user sees.  Every field
;; is read and written by the functions the registry names.  A reader runs
;; with point at the start of a heading and takes no argument; a writer runs
;; the same way and takes the new value.  Writers edit text directly, so
;; Org's state-change logging and hooks never run.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'org)
(require 'org-archive)
(require 'org-tasksync-field)
(require 'org-tasksync-event)

(defconst org-tasksync-org--backup-re "\\`org-tasksync-backup-"
  "Regexp matching the name of a backup folder inside `org-directory'.")

(defun org-tasksync-org--in-backup-p (file)
  "Non-nil when FILE sits inside a backup folder of `org-directory'."
  (string-match-p (concat org-tasksync-org--backup-re ".*/")
                  (file-relative-name file org-directory)))

(defun org-tasksync-org--archive-location (file)
  "Return the archive file that `org-archive-location' gives for FILE, or nil.
A `#+ARCHIVE:' line of FILE counts.  A heading's own `ARCHIVE' property is
not looked at.  The result may be FILE itself."
  (with-temp-buffer
    (when (file-exists-p file) (insert-file-contents file))
    (delay-mode-hooks (org-mode))
    (setq default-directory (file-name-directory file))
    (let* ((buffer-file-name file)
           (archive (car (org-archive--compute-location org-archive-location))))
      (and (org-string-nw-p archive) archive))))

(defun org-tasksync-org-archive-file (file)
  "Return the archive file that `org-archive-location' gives for FILE, or nil.
The result is nil when the location names FILE itself."
  (let ((archive (org-tasksync-org--archive-location file)))
    (and archive (not (equal (file-truename archive) (file-truename file)))
         archive)))

(defun org-tasksync-org-check-archive-locations (files)
  "Signal a `user-error' when the archive location of any of FILES is that file.
Archived headings would stay in a synced file and be read back as active."
  (dolist (file files)
    (when-let* ((archive (org-tasksync-org--archive-location file)))
      (when (equal (file-truename archive) (file-truename file))
        (user-error "The archive location of %s is the file itself; it must be another file"
                    file)))))

(defun org-tasksync-org-files ()
  "Return the synced files: `org-agenda-files' that are under `org-directory'.
Files inside a backup folder `org-tasksync-backup-*' are never synced, and
neither is any archive file that `org-archive-location' gives for one of the
other files, even when it ends in `.org'.  Agenda files outside
`org-directory' are left out and reported once with `message'."
  (let (inside outside)
    (dolist (file (org-agenda-files))
      (cond ((not (file-in-directory-p file org-directory)) (push file outside))
            ((org-tasksync-org--in-backup-p file))
            (t (push file inside))))
    (when outside
      (message "org-tasksync: agenda files outside `org-directory' are not synced: %s"
               (string-join (nreverse outside) ", ")))
    (setq inside (nreverse inside))
    (let ((archives (delq nil (mapcar (lambda (f)
                                        (when-let* ((a (org-tasksync-org-archive-file f)))
                                          (file-truename a)))
                                      inside))))
      (cl-remove-if (lambda (f) (member (file-truename f) archives)) inside))))

(defconst org-tasksync-org--heading-re "^\\*+\\(?:[ \t]\\|$\\)"
  "Regexp matching the start of a heading.")

(defconst org-tasksync-org--planning-re "^[ \t]*\\(?:SCHEDULED\\|DEADLINE\\|CLOSED\\):"
  "Regexp matching a planning line.")

(defconst org-tasksync-org--item-re
  "\\(SCHEDULED\\|DEADLINE\\|CLOSED\\):[ \t]*\\(<[^>\n]*>\\|\\[[^]\n]*\\]\\)"
  "Regexp matching one keyword and timestamp of a planning line.")

(defconst org-tasksync-org--drawers-re
  "^[ \t]*:\\(?:LOGBOOK\\|CONFLICT\\):[ \t]*\n\\(?:.*\n\\)*?[ \t]*:END:[ \t]*\\(?:\n\\|\\'\\)"
  "Regexp matching a LOGBOOK or CONFLICT drawer, which are not part of the body.")

(defconst org-tasksync-org--conflict-re
  "^[ \t]*:CONFLICT:[ \t]*\n\\(?:.*\n\\)*?[ \t]*:END:[ \t]*\\(?:\n\\|\\'\\)"
  "Regexp matching a CONFLICT drawer.")

;;; The heading line

(defun org-tasksync-org--parts ()
  "Return the parts of the heading line at point as a plist.
The keys are :stars, :todo, :priority, :title and :tags."
  (let* ((line (buffer-substring-no-properties (line-beginning-position)
                                               (line-end-position)))
         (stars (progn (string-match "\\`\\*+" line) (match-string 0 line)))
         (rest (string-trim (substring line (length stars))))
         tags todo priority)
    (when (string-match "\\(?:\\`\\|[ \t]+\\)\\(:[[:alnum:]_@#%:]+:\\)\\'" rest)
      (setq rest (prog1 (substring rest 0 (match-beginning 0))
                   (setq tags (split-string (match-string 1 rest) ":" t)))))
    (when (and org-todo-keywords-1
               (string-match (concat "\\`" (regexp-opt org-todo-keywords-1 t)
                                     "\\(?:[ \t]+\\|\\'\\)")
                             rest))
      (setq todo (match-string 1 rest)
            rest (substring rest (match-end 0))))
    (when (string-match "\\`\\[#\\([ABC]\\)\\]\\(?:[ \t]+\\|\\'\\)" rest)
      (setq priority (match-string 1 rest)
            rest (substring rest (match-end 0))))
    (list :stars stars :todo todo :priority priority :title rest :tags tags)))

(defun org-tasksync-org--set-part (key value)
  "Rewrite the heading line at point with KEY of its parts set to VALUE."
  (let* ((parts (plist-put (org-tasksync-org--parts) key value))
         (tags (plist-get parts :tags))
         (line (concat (plist-get parts :stars)
                       (when-let* ((todo (plist-get parts :todo))) (concat " " todo))
                       (when-let* ((p (plist-get parts :priority))) (format " [#%s]" p))
                       (unless (string-empty-p (plist-get parts :title))
                         (concat " " (plist-get parts :title))))))
    (delete-region (line-beginning-position) (line-end-position))
    (insert line)
    (when tags
      (insert " :" (mapconcat #'identity tags ":") ":")
      (org-align-tags))))

(defun org-tasksync-org--read-title () "Return the title." (plist-get (org-tasksync-org--parts) :title))
(defun org-tasksync-org--read-todo () "Return the TODO keyword." (plist-get (org-tasksync-org--parts) :todo))
(defun org-tasksync-org--read-priority () "Return the priority letter." (plist-get (org-tasksync-org--parts) :priority))
(defun org-tasksync-org--read-tags ()
  "Return the heading's own tags, sorted."
  (sort (plist-get (org-tasksync-org--parts) :tags) #'string<))

(defun org-tasksync-org--write-title (v) "Set the title to V." (org-tasksync-org--set-part :title v))
(defun org-tasksync-org--write-todo (v) "Set the TODO keyword to V." (org-tasksync-org--set-part :todo v))
(defun org-tasksync-org--write-priority (v) "Set the priority to V." (org-tasksync-org--set-part :priority v))
(defun org-tasksync-org--write-tags (v)
  "Set the tags to V, sorted."
  (org-tasksync-org--set-part :tags (sort (copy-sequence v) #'string<)))

(defun org-tasksync-org--read-parent ()
  "Return the parent's ID, or `file:NAME' for a top-level heading."
  (save-excursion
    (if (org-up-heading-safe)
        (org-entry-get nil "ID")
      (org-tasksync-org--key buffer-file-name))))

(defvar org-tasksync-org--write-tops nil
  "While writing: hash table of `file:NAME' to the buffer of each synced file.")
(defvar org-tasksync-org--write-buffers nil
  "While writing: the buffers of the synced files.")
(defvar org-tasksync-org--write-view nil
  "While writing: the view being written.")

(defun org-tasksync-org--buffer-of (id)
  "Return the synced buffer that has a heading with ID, moving point there."
  (cl-find-if (lambda (buffer)
                (with-current-buffer buffer (goto-char (point-min))
                                     (org-tasksync-org--find-id id)))
              org-tasksync-org--write-buffers))

(defun org-tasksync-org--home-synced-p (parent)
  "Non-nil when the chain of PARENT leads to a synced file, or breaks.
Such a parent is not a reason to remove a heading from the files."
  (let ((seen nil) (home parent))
    (while (and home (not (string-prefix-p "file:" home)) (not (member home seen)))
      (push home seen)
      (setq home (cdr (assq 'parent (gethash home org-tasksync-org--write-view)))))
    (or (null home)
        (not (string-prefix-p "file:" home))
        (gethash home org-tasksync-org--write-tops))))

(defun org-tasksync-org--shift-levels (text delta)
  "Return TEXT with DELTA stars added to every heading line in it."
  (with-temp-buffer
    (insert text)
    (goto-char (point-min))
    (while (re-search-forward org-tasksync-org--heading-re nil t)
      (goto-char (match-beginning 0))
      (if (> delta 0) (insert (make-string delta ?*)) (delete-char (- delta)))
      (forward-line 1))
    (buffer-string)))

(defun org-tasksync-org--write-parent (value)
  "Move the subtree at point to be the last child of the heading VALUE names.
VALUE is a task ID, or `file:NAME' for the end of that file as a top-level
heading.  When no synced file has the parent and the parent's chain leads to
a file that is not synced, the subtree is removed from the files.  A move
under the subtree itself, or under a parent that cannot be placed, does
nothing; `org-tasksync-org-write' retries it after the other moves.
Only text is moved, so the heading's other lines are unchanged."
  (let* ((source (current-buffer))
         (beg (line-beginning-position))
         (end (save-excursion (org-end-of-subtree t t) (point)))
         (level (length (plist-get (org-tasksync-org--parts) :stars)))
         (top (string-prefix-p "file:" value))
         (target (if top
                     (gethash value org-tasksync-org--write-tops)
                   (org-tasksync-org--buffer-of value)))
         (target-point (and target (not top)
                            (with-current-buffer target (point)))))
    (cond
     ((and (null target) (org-tasksync-org--home-synced-p value)))
     ((and (eq target source) target-point (<= beg target-point) (< target-point end)))
     (t (let ((text (buffer-substring-no-properties beg end)))
          (unless (string-suffix-p "\n" text) (setq text (concat text "\n")))
          (delete-region beg end)
          (when target
            (with-current-buffer target
              (save-excursion
                (save-restriction
                  (widen)
                  (let ((stars 1))
                    (if top
                        (goto-char (point-max))
                      (org-tasksync-org--find-id value)
                      (setq stars (1+ (length (plist-get (org-tasksync-org--parts) :stars))))
                      (org-end-of-subtree t t))
                    (unless (bolp) (insert "\n"))
                    (insert (org-tasksync-org--shift-levels text (- stars level)))))))))))))

(defun org-tasksync-org--write-archived (value)
  "When VALUE is t, archive the subtree at point with `org-archive-subtree'.
It lands where `org-archive-location' says, as after `C-c C-x C-a', and the
archive file is saved.  The kill ring is left alone."
  (when value
    (let ((org-archive-subtree-save-file-p t)
          (kill-ring kill-ring)
          (kill-ring-yank-pointer kill-ring-yank-pointer)
          (inhibit-message t))
      (org-archive-subtree))))

;;; Planning line

(defun org-tasksync-org--ensure-newline ()
  "Make sure the heading line at point ends with a newline."
  (save-excursion
    (end-of-line)
    (when (eobp) (insert "\n"))))

(defun org-tasksync-org--planning-bounds ()
  "Return (BEG . END) of the planning line under the heading at point, or nil."
  (save-excursion
    (forward-line 1)
    (when (and (not (eobp)) (looking-at org-tasksync-org--planning-re))
      (cons (point) (line-end-position)))))

(defun org-tasksync-org--planning-items ()
  "Return the (KEYWORD . TIMESTAMP) pairs of the planning line, in order."
  (when-let* ((bounds (org-tasksync-org--planning-bounds)))
    (let ((text (buffer-substring-no-properties (car bounds) (cdr bounds)))
          (start 0) items)
      (while (string-match org-tasksync-org--item-re text start)
        (push (cons (match-string 1 text) (match-string 2 text)) items)
        (setq start (match-end 0)))
      (nreverse items))))

(defun org-tasksync-org--read-planning (keyword)
  "Return the timestamp of KEYWORD on the planning line, or nil."
  (cdr (assoc keyword (org-tasksync-org--planning-items))))

(defun org-tasksync-org--write-planning (keyword value)
  "Set the timestamp of KEYWORD on the planning line to VALUE, or remove it."
  (org-tasksync-org--ensure-newline)
  (let* ((items (org-tasksync-org--planning-items))
         (bounds (org-tasksync-org--planning-bounds))
         (indent (if bounds
                     (save-excursion (goto-char (car bounds))
                                     (buffer-substring (point) (progn (skip-chars-forward " \t") (point))))
                   (if org-adapt-indentation
                       (make-string (1+ (length (plist-get (org-tasksync-org--parts) :stars))) ?\s)
                     "")))
         (cell (assoc keyword items)))
    (cond (cell (setq items (if value
                                (mapcar (lambda (i) (if (eq i cell) (cons keyword value) i)) items)
                              (delq cell items))))
          (value (setq items (append items (list (cons keyword value))))))
    (let ((line (when items
                  (concat indent (mapconcat (lambda (i) (concat (car i) ": " (cdr i)))
                                            items " ")))))
      (save-excursion
        (cond (bounds (delete-region (car bounds) (1+ (cdr bounds)))
                      (goto-char (car bounds)))
              (t (forward-line 1)))
        (when line (insert line "\n"))))))

(defun org-tasksync-org--read-scheduled () "Return the SCHEDULED timestamp." (org-tasksync-org--read-planning "SCHEDULED"))
(defun org-tasksync-org--read-deadline () "Return the DEADLINE timestamp." (org-tasksync-org--read-planning "DEADLINE"))
(defun org-tasksync-org--write-scheduled (v) "Set SCHEDULED to V." (org-tasksync-org--write-planning "SCHEDULED" v))
(defun org-tasksync-org--write-deadline (v) "Set DEADLINE to V." (org-tasksync-org--write-planning "DEADLINE" v))

;;; Body

(defun org-tasksync-org--body-bounds ()
  "Return (BEG . END) of the body of the heading at point.
It starts after the planning line and the property drawer and ends at the
next heading."
  (save-excursion
    (forward-line 1)
    (when (and (not (eobp)) (looking-at org-tasksync-org--planning-re))
      (forward-line 1))
    (when (and (not (eobp)) (looking-at "[ \t]*:PROPERTIES:[ \t]*$"))
      (re-search-forward "^[ \t]*:END:[ \t]*$" nil 'move)
      (forward-line 1))
    (let ((beg (point)))
      (cons beg (if (re-search-forward org-tasksync-org--heading-re nil t)
                    (match-beginning 0)
                  (point-max))))))

(defun org-tasksync-org--read-body ()
  "Return the body text without LOGBOOK and CONFLICT drawers."
  (let ((bounds (org-tasksync-org--body-bounds)))
    (replace-regexp-in-string
     org-tasksync-org--drawers-re ""
     (buffer-substring-no-properties (car bounds) (cdr bounds)))))

(defun org-tasksync-org--write-body (value)
  "Replace the body with VALUE, keeping the LOGBOOK and CONFLICT drawers."
  (org-tasksync-org--ensure-newline)
  (let* ((bounds (org-tasksync-org--body-bounds))
         (old (buffer-substring-no-properties (car bounds) (cdr bounds)))
         (logbooks (let ((start 0) found)
                     (while (string-match org-tasksync-org--drawers-re old start)
                       (push (match-string 0 old) found)
                       (setq start (match-end 0)))
                     (apply #'concat (nreverse found))))
         (text (concat logbooks value)))
    (when (and (not (string-empty-p text))
               (not (string-suffix-p "\n" text))
               (< (cdr bounds) (point-max)))
      (setq text (concat text "\n")))
    (save-excursion
      (delete-region (car bounds) (cdr bounds))
      (goto-char (car bounds))
      (insert text))))

;;; Conflict drawer

(defvar org-tasksync-org--conflicts nil
  "While writing: the conflicts table of `org-tasksync-conflicts', or nil.
Nil means the CONFLICT drawers are left as they are.")

(defun org-tasksync-org--conflict-bounds ()
  "Return (BEG . END) of the CONFLICT drawer in the body at point, or nil."
  (let ((bounds (org-tasksync-org--body-bounds)))
    (save-excursion
      (goto-char (car bounds))
      (when (re-search-forward org-tasksync-org--conflict-re (cdr bounds) t)
        (cons (match-beginning 0) (match-end 0))))))

(defun org-tasksync-org--read-conflict-fields ()
  "Return the symbols of the fields that have an item in the CONFLICT drawer."
  (when-let* ((bounds (org-tasksync-org--conflict-bounds)))
    (let ((text (buffer-substring-no-properties (car bounds) (cdr bounds)))
          (start 0) fields)
      (while (string-match "^- \\([a-z]+\\) (" text start)
        (cl-pushnew (intern (match-string 1 text)) fields)
        (setq start (match-end 0)))
      (nreverse fields))))

(defun org-tasksync-org--show-value (field value)
  "Return VALUE of FIELD as text for a CONFLICT item.
A `parent' is shown by the title the parent task has in the view being
written, or by its ID when that task is unknown."
  (cond ((and (eq field 'parent) (stringp value))
         (if (string-prefix-p "file:" value)
             (format "top level of %s" (substring value 5))
           (let ((title (cdr (assq 'title (gethash value org-tasksync-org--write-view)))))
             (if (stringp title)
                 (concat "under: " (car (split-string title "\n")))
               value))))
        ((eq field 'archived) (if value "true" "false"))
        ((eq field 'tags) (if value (mapconcat #'identity value ":") "(none)"))
        ((null value) "(none)")
        (t (let ((text (string-remove-suffix "\n" value)))
             (if (string-empty-p text) "(empty)" text)))))

(defun org-tasksync-org--conflict-text (items)
  "Return the CONFLICT drawer for ITEMS, an alist of (FIELD . EVENTS).
Every line after the first of a value starts with two spaces and a bar, so
no line of a value can read as `:END:', a drawer or a heading."
  (concat
   ":CONFLICT:\n"
   (mapconcat
    (lambda (item)
      (mapconcat
       (lambda (e)
         (let ((lines (split-string (org-tasksync-org--show-value
                                     (car item) (org-tasksync-event-value e))
                                    "\n")))
           (concat (format "- %s (%s, %s) :: %s\n" (car item)
                           (org-tasksync-event-device e)
                           (format-time-string "%Y-%m-%d %H:%M"
                                               (date-to-time (org-tasksync-event-at e)))
                           (car lines))
                   (mapconcat (lambda (l) (concat (if (string-empty-p l) "  |" (concat "  | " l)) "\n"))
                              (cdr lines) ""))))
       (cdr item) ""))
    items "")
   ":END:\n"))

(defun org-tasksync-org--write-conflicts ()
  "Make the CONFLICT drawer of the heading at point match its conflicts.
Nothing changes when the drawer already reads as it should, or when there
is no conflicts table."
  (when org-tasksync-org--conflicts
    (let* ((items (gethash (org-tasksync-org--id) org-tasksync-org--conflicts))
           (text (and items (org-tasksync-org--conflict-text items)))
           (old (org-tasksync-org--conflict-bounds)))
      (unless (equal text (and old (buffer-substring-no-properties (car old) (cdr old))))
        (org-tasksync-org--ensure-newline)
        (save-excursion
          (when old (delete-region (car old) (cdr old)))
          (when text
            (goto-char (car (org-tasksync-org--body-bounds)))
            (insert text)))))))

;;; Buffers

(defun org-tasksync-org--buffer (file)
  "Return the org buffer visiting FILE, opening it if needed.
A buffer without unsaved changes is first reverted if FILE changed on disk.
A missing directory of FILE is created: a buffer in one is read-only."
  (when-let* ((old (find-buffer-visiting file)))
    (with-current-buffer old
      (when (and (not (buffer-modified-p)) (not (verify-visited-file-modtime)))
        (revert-buffer t t t))))
  (make-directory (file-name-directory file) t)
  (let ((buffer (find-file-noselect file)))
    (with-current-buffer buffer
      (unless (derived-mode-p 'org-mode) (org-mode)))
    buffer))

(defun org-tasksync-org--map-headings (fn)
  "Call FN with point at the start of each heading of the current buffer."
  (save-excursion
    (save-restriction
      (widen)
      (goto-char (point-min))
      (while (re-search-forward org-tasksync-org--heading-re nil t)
        (beginning-of-line)
        (funcall fn)
        (forward-line 1)))))

(defun org-tasksync-org--save (buffer)
  "Save BUFFER quietly, creating its directory if needed."
  (with-current-buffer buffer
    (make-directory (file-name-directory buffer-file-name) t)
    (let ((inhibit-message t)) (save-buffer))))

(defun org-tasksync-org--id ()
  "Return the ID of the heading at point, or nil."
  (let ((id (org-entry-get nil "ID")))
    (and id (not (string-empty-p id)) id)))

;;; The version line

(defconst org-tasksync-org--version-re "^#\\+TASKSYNC:[ \t]*\\(.*?\\)[ \t]*$"
  "Regexp matching the version line; group 1 is the version.")

(defun org-tasksync-org--key (file)
  "Return the `file:NAME' key of FILE: its path relative to `org-directory'."
  (concat "file:" (file-relative-name file org-directory)))

(defun org-tasksync-org--version-line ()
  "Return (BEG END VERSION) of the version line of the current buffer, or nil.
Only the text before the first heading is searched, so the line is never
part of a task."
  (save-excursion
    (save-restriction
      (widen)
      (goto-char (point-min))
      (let ((limit (if (re-search-forward org-tasksync-org--heading-re nil t)
                       (match-beginning 0)
                     (point-max)))
            (case-fold-search t))
        (goto-char (point-min))
        (when (re-search-forward org-tasksync-org--version-re limit t)
          (list (match-beginning 0) (match-end 0) (match-string-no-properties 1)))))))

(defun org-tasksync-org--set-version (version)
  "Make the version line of the current buffer say VERSION, adding it at the top."
  (let ((line (org-tasksync-org--version-line)))
    (cond ((equal (nth 2 line) version))
          (line (save-excursion
                  (save-restriction
                    (widen)
                    (delete-region (nth 0 line) (nth 1 line))
                    (goto-char (nth 0 line))
                    (insert "#+TASKSYNC: " version))))
          (t (save-excursion
               (save-restriction
                 (widen)
                 (goto-char (point-min))
                 (insert "#+TASKSYNC: " version "\n")))))))

(defun org-tasksync-org-versions (files)
  "Return the alist of (FILE-KEY . VERSION) of FILES, a list of file names.
FILE-KEY is `file:NAME' and VERSION comes from the file's `#+TASKSYNC:' line.
A file without the line, or that does not exist, is absent."
  (let (versions)
    (dolist (file files)
      (when (file-exists-p file)
        (with-current-buffer (org-tasksync-org--buffer file)
          (let ((version (nth 2 (org-tasksync-org--version-line))))
            (when (and version (not (string-empty-p version)))
              (push (cons (org-tasksync-org--key file) version) versions))))))
    (nreverse versions)))

(defun org-tasksync-org-snapshot (files)
  "Return a value that changes when anything in FILES changes.
That is a change on disk, a change in a buffer visiting a file, or a visiting
buffer gaining unsaved changes."
  (mapcar (lambda (file)
            (let ((buffer (find-buffer-visiting file)))
              (list file
                    (and (file-exists-p file)
                         (with-temp-buffer
                           (insert-file-contents-literally file)
                           (buffer-hash)))
                    (and buffer (with-current-buffer buffer
                                  (cons (buffer-modified-p) (buffer-hash)))))))
          files))

;;; Read

(defun org-tasksync-org--read-heading ()
  "Return the alist of (FIELD . VALUE) for the heading at point."
  (cl-loop for field in org-tasksync-fields
           for reader = (org-tasksync-field-reader field)
           when reader collect (cons (org-tasksync-field-symbol field) (funcall reader))))

(defun org-tasksync-org--check-drawers (files)
  "Signal a `user-error' when a heading of FILES hides its `:ID:' line from Org.
Org reads no `:ID:' for the heading, but an `:ID:' line with a value sits
before the next heading.  Org reads only a drawer right under the heading
with nothing else typed in it.  The heading would get a new ID and its task
would be replaced by a copy."
  (dolist (file files)
    (when (file-exists-p file)
      (with-current-buffer (org-tasksync-org--buffer file)
        (org-tasksync-org--map-headings
         (lambda ()
           (when-let* (((not (org-tasksync-org--id)))
                       (line (save-excursion
                               (forward-line 1)
                               (and (re-search-forward
                                     "^[ \t]*:ID:[ \t]*[^ \t\n]"
                                     (save-excursion
                                       (and (re-search-forward org-tasksync-org--heading-re nil t)
                                            (match-beginning 0)))
                                     t)
                                    (line-number-at-pos)))))
             (user-error "%s, line %d: the ID of \"%s\" is not in a drawer Org can read; put the :PROPERTIES: drawer right under the heading, with nothing typed inside it"
                         file line (org-tasksync-org--read-title)))))))))

(defun org-tasksync-org-read (files)
  "Return (VIEW PLACES DRAWERS) for FILES, a list of file names.
VIEW maps each task ID to an alist of (FIELD . VALUE).  PLACES maps each task
ID to the `file:NAME' of the file it sits in.  DRAWERS maps each task ID whose
CONFLICT drawer has items to the fields that have an item.  A heading without
`:ID:' gets a new one first, and the buffer is saved if it had no unsaved
changes before.  A heading without `:ID:' that has an `:ID:' line before the
next heading signals a `user-error' before any file changes."
  (org-tasksync-org--check-drawers files)
  (let ((view (make-hash-table :test #'equal))
        (places (make-hash-table :test #'equal))
        (drawers (make-hash-table :test #'equal)))
    (dolist (file files)
      (when (file-exists-p file)
        (with-current-buffer (org-tasksync-org--buffer file)
          (let ((was-modified (buffer-modified-p))
                (key (org-tasksync-org--key file)))
            (org-tasksync-org--map-headings
             (lambda ()
               (unless (org-tasksync-org--id)
                 (org-entry-put nil "ID" (org-tasksync--uuid)))
               (puthash (org-tasksync-org--id) (org-tasksync-org--read-heading) view)
               (puthash (org-tasksync-org--id) key places)
               (when-let* ((fields (org-tasksync-org--read-conflict-fields)))
                 (puthash (org-tasksync-org--id) fields drawers))))
            (when (and (not was-modified) (buffer-modified-p))
              (org-tasksync-org--save (current-buffer)))))))
    (list view places drawers)))

;;; Write

(defun org-tasksync-org--apply (fields)
  "Write the values in FIELDS, an alist, that differ from the heading at point.
`parent' is left to `org-tasksync-org--write-parent', which moves text across
the whole buffer, and `archived' to `org-tasksync-org--write-archived', which
removes the subtree; both run after all headings are visited.  The CONFLICT
drawer is written last."
  (dolist (field org-tasksync-fields)
    (let* ((symbol (org-tasksync-field-symbol field))
           (writer (org-tasksync-field-writer field))
           (reader (org-tasksync-field-reader field))
           (cell (assq symbol fields)))
      (when (and cell writer (not (memq symbol '(parent archived)))
                 (not (equal (funcall reader) (cdr cell))))
        (funcall writer (cdr cell)))))
  (org-tasksync-org--write-conflicts))

(defun org-tasksync-org--find-id (id)
  "Move point to the heading with ID in the current buffer, or return nil."
  (let (found)
    (save-restriction
      (widen)
      (goto-char (point-min))
      (while (and (not found) (re-search-forward org-tasksync-org--heading-re nil t))
        (beginning-of-line)
        (if (equal (org-tasksync-org--id) id)
            (setq found t)
          (forward-line 1))))
    found))

(defun org-tasksync-org--insert (buffer parent id fields)
  "Insert a task with ID and FIELDS at the end of PARENT in BUFFER.
PARENT is the parent's task ID, or nil for a top-level heading."
  (with-current-buffer buffer
    (save-excursion
      (save-restriction
        (widen)
        (let ((stars "*"))
          (if parent
              (progn (org-tasksync-org--find-id parent)
                     (setq stars (concat (plist-get (org-tasksync-org--parts) :stars) "*"))
                     (org-end-of-subtree t t))
            (goto-char (point-max)))
          (unless (bolp) (insert "\n"))
          (let ((start (point)))
            (insert stars " \n")
            (goto-char start)
            (org-entry-put nil "ID" id)
            (goto-char start)
            (org-tasksync-org--apply fields)))))))

(defun org-tasksync-org-write (files view version &optional conflicts)
  "Write VIEW into FILES, a list of file names, and mark them as VERSION.
Fields of headings whose `:ID:' is in VIEW are updated.  Tasks in VIEW that no
file has yet are inserted as the last child of their parent; a `file:NAME'
parent means the path NAME under `org-directory', which must be in FILES (it
is created if missing); tasks of any other file are not inserted.  Tasks
whose `archived' is t are not inserted, and a heading that is present is
archived with `org-archive-subtree' after the moves.  A heading whose
`parent' differs is moved with its subtree (see
`org-tasksync-org--write-parent').  The `#+TASKSYNC:' line of each file is
set to VERSION, unless that is nil.  CONFLICTS is the table of
`org-tasksync-conflicts': each task's CONFLICT drawer is made to match it,
and is removed when the task has no conflict.  When CONFLICTS is nil the
drawers are left alone.
The caller has checked that no file has unsaved changes; this writes
unconditionally."
  (let ((org-tasksync-org--conflicts conflicts)
        (org-tasksync-org--write-view view)
        (buffers (mapcar #'org-tasksync-org--buffer files))
        (ticks (make-hash-table :test #'eq))
        (tops (make-hash-table :test #'equal))
        (owner (make-hash-table :test #'equal))
        (moves nil)
        (archives nil))
    (cl-mapc (lambda (file buffer)
               (puthash (org-tasksync-org--key file) buffer tops)
               (puthash buffer (buffer-chars-modified-tick buffer) ticks))
             files buffers)
    (dolist (buffer buffers)
      (with-current-buffer buffer
        (org-tasksync-org--map-headings
         (lambda ()
           (when-let* ((id (org-tasksync-org--id)))
             (puthash id buffer owner)
             (when-let* ((fields (gethash id view)))
               (org-tasksync-org--apply fields)
               (when (eq (cdr (assq 'archived fields)) t)
                 (push (cons (org-outline-level) id) archives))
               (let ((parent (cdr (assq 'parent fields))))
                 (when (and (stringp parent)
                            (not (equal parent (org-tasksync-org--read-parent))))
                   (push id moves)))))))))
    (let ((pending (sort (cl-remove-if
                          (lambda (id)
                            (or (gethash id owner)
                                (eq (cdr (assq 'archived (gethash id view))) t)))
                          (hash-table-keys view))
                         #'string<))
          (progress t))
      (while (and pending progress)
        (setq progress nil)
        (dolist (id pending)
          (let* ((fields (gethash id view))
                 (parent (cdr (assq 'parent fields)))
                 (top (and parent (string-prefix-p "file:" parent)))
                 (buffer (cond (top (gethash parent tops))
                               (parent (gethash parent owner)))))
            (when buffer
              (org-tasksync-org--insert buffer (unless top parent) id fields)
              (puthash id buffer owner)
              (setq pending (remove id pending) progress t))))))
    (let ((org-tasksync-org--write-tops tops)
          (org-tasksync-org--write-buffers buffers)
          (writer (org-tasksync-field-writer (org-tasksync-field-get 'parent)))
          (archiver (org-tasksync-field-writer (org-tasksync-field-get 'archived))))
      (let ((pending (sort moves #'string<))
            before)
        (while (and pending (not (equal pending before)))
          (setq before pending
                pending
                (cl-remove-if-not
                 (lambda (id)
                   (let ((parent (cdr (assq 'parent (gethash id view)))))
                     (when-let* ((buffer (org-tasksync-org--buffer-of id)))
                       (with-current-buffer buffer
                         (beginning-of-line)
                         (funcall writer parent)))
                     (when-let* ((buffer (org-tasksync-org--buffer-of id)))
                       (with-current-buffer buffer
                         (not (equal parent (org-tasksync-org--read-parent)))))))
                 pending))))
      (pcase-dolist (`(,_ . ,id) (sort archives (lambda (a b) (or (< (car a) (car b))
                                                                  (and (= (car a) (car b))
                                                                       (string< (cdr a) (cdr b)))))))
        (when-let* ((buffer (org-tasksync-org--buffer-of id)))
          (with-current-buffer buffer
            (beginning-of-line)
            (funcall archiver t)))))
    (dolist (buffer buffers)
      (with-current-buffer buffer
        (when version (org-tasksync-org--set-version version))
        (unless (eql (buffer-chars-modified-tick) (gethash buffer ticks))
          (org-tasksync-org--save buffer))))))

;;; Copies of deleted headings

(defun org-tasksync-org--file-text (file)
  "Return the text of FILE, from its buffer if visited, or nil if missing."
  (if-let* ((buffer (find-buffer-visiting file)))
      (with-current-buffer buffer (buffer-substring-no-properties (point-min) (point-max)))
    (when (file-exists-p file)
      (with-temp-buffer (insert-file-contents file) (buffer-string)))))

(defun org-tasksync-org--insert-tree (buffer id view tasks)
  "Insert task ID of TASKS from VIEW into BUFFER, then its children in TASKS."
  (let* ((fields (gethash id view))
         (parent (cdr (assq 'parent fields))))
    (org-tasksync-org--insert buffer (and (member parent tasks) parent) id fields)
    (dolist (child (sort (copy-sequence tasks) #'string<))
      (when (equal (cdr (assq 'parent (gethash child view))) id)
        (org-tasksync-org--insert-tree buffer child view tasks)))))

(defun org-tasksync-org-archive-copies (deleted view)
  "Archive copies of deleted tasks that no archive file has yet.
DELETED is an alist of (TASK . FILE-KEY), the `file:NAME' each task was in.
For each task whose ID is in no archive file of its file, append a copy
rebuilt from its values in VIEW: a heading is inserted in a scratch buffer
that stands for the file, and `org-archive-subtree' moves it, so the copy
looks like a manual archive.  A task whose parent is also copied goes under
its parent."
  (let ((groups nil))
    (dolist (entry deleted)
      (push (car entry) (alist-get (cdr entry) groups nil nil #'equal)))
    (pcase-dolist (`(,key . ,tasks) groups)
      (let* ((file (expand-file-name (substring key 5) org-directory))
             (afile (org-tasksync-org-archive-file file))
             (text (and afile (org-tasksync-org--file-text afile)))
             (missing (cl-remove-if
                       (lambda (id)
                         (and text (string-match-p
                                    (concat "^[ \t]*:ID:[ \t]+" (regexp-quote id) "[ \t]*$")
                                    text)))
                       tasks))
             (roots (cl-remove-if (lambda (id)
                                    (member (cdr (assq 'parent (gethash id view))) missing))
                                  missing)))
        (when (and afile missing)
          (with-temp-buffer
            (delay-mode-hooks (org-mode))
            (setq default-directory (file-name-directory file))
            (let ((buffer-file-name file))
              (dolist (root (sort roots #'string<))
                (org-tasksync-org--insert-tree (current-buffer) root view missing)
                (goto-char (point-min))
                (org-tasksync-org--find-id root)
                (org-tasksync-org--write-archived t)))
            (set-buffer-modified-p nil)))))))

(provide 'org-tasksync-org)
;;; org-tasksync-org.el ends here
