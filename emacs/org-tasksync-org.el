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
(require 'org-tasksync-field)
(require 'org-tasksync-event)

(defun org-tasksync-org-files ()
  "Return the synced files: `org-agenda-files' that are under `org-directory'.
Agenda files outside it are left out and reported once with `message'."
  (let (inside outside)
    (dolist (file (org-agenda-files))
      (if (file-in-directory-p file org-directory)
          (push file inside)
        (push file outside)))
    (when outside
      (message "org-tasksync: agenda files outside `org-directory' are not synced: %s"
               (string-join (nreverse outside) ", ")))
    (nreverse inside)))

(defconst org-tasksync-org--heading-re "^\\*+\\(?:[ \t]\\|$\\)"
  "Regexp matching the start of a heading.")

(defconst org-tasksync-org--planning-re "^[ \t]*\\(?:SCHEDULED\\|DEADLINE\\|CLOSED\\):"
  "Regexp matching a planning line.")

(defconst org-tasksync-org--item-re
  "\\(SCHEDULED\\|DEADLINE\\|CLOSED\\):[ \t]*\\(<[^>\n]*>\\|\\[[^]\n]*\\]\\)"
  "Regexp matching one keyword and timestamp of a planning line.")

(defconst org-tasksync-org--logbook-re
  "^[ \t]*:LOGBOOK:[ \t]*\n\\(?:.*\n\\)*?[ \t]*:END:[ \t]*\\(?:\n\\|\\'\\)"
  "Regexp matching a LOGBOOK drawer.")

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
      (concat "file:" (file-relative-name buffer-file-name org-directory)))))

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
  "Return the body text without LOGBOOK drawers."
  (let ((bounds (org-tasksync-org--body-bounds)))
    (replace-regexp-in-string
     org-tasksync-org--logbook-re ""
     (buffer-substring-no-properties (car bounds) (cdr bounds)))))

(defun org-tasksync-org--write-body (value)
  "Replace the body with VALUE, keeping the LOGBOOK drawers."
  (org-tasksync-org--ensure-newline)
  (let* ((bounds (org-tasksync-org--body-bounds))
         (old (buffer-substring-no-properties (car bounds) (cdr bounds)))
         (logbooks (let ((start 0) found)
                     (while (string-match org-tasksync-org--logbook-re old start)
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

;;; Buffers

(defun org-tasksync-org--buffer (file)
  "Return the org buffer visiting FILE, opening it if needed.
A missing directory of FILE is created: a buffer in one is read-only."
  (let ((buffer (progn (make-directory (file-name-directory file) t)
                       (find-file-noselect file))))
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

;;; Read

(defun org-tasksync-org--read-heading ()
  "Return the alist of (FIELD . VALUE) for the heading at point."
  (cl-loop for field in org-tasksync-fields
           for reader = (org-tasksync-field-reader field)
           when reader collect (cons (org-tasksync-field-symbol field) (funcall reader))))

(defun org-tasksync-org-read (files)
  "Return the org view of FILES, a list of file names.
The view maps each task ID to an alist of (FIELD . VALUE).  A heading without
`:ID:' gets a new one first, and the buffer is saved if it had no unsaved
changes before."
  (let ((view (make-hash-table :test #'equal)))
    (dolist (file files)
      (when (file-exists-p file)
        (with-current-buffer (org-tasksync-org--buffer file)
          (let ((was-modified (buffer-modified-p)))
            (org-tasksync-org--map-headings
             (lambda ()
               (unless (org-tasksync-org--id)
                 (org-entry-put nil "ID" (org-tasksync--uuid)))
               (puthash (org-tasksync-org--id) (org-tasksync-org--read-heading) view)))
            (when (and (not was-modified) (buffer-modified-p))
              (org-tasksync-org--save (current-buffer)))))))
    view))

;;; Write

(defun org-tasksync-org--apply (fields)
  "Write the values in FIELDS, an alist, that differ from the heading at point."
  (dolist (field org-tasksync-fields)
    (let* ((symbol (org-tasksync-field-symbol field))
           (writer (org-tasksync-field-writer field))
           (reader (org-tasksync-field-reader field))
           (cell (assq symbol fields)))
      (when (and cell writer
                 (not (equal (funcall reader) (cdr cell))))
        (funcall writer (cdr cell))))))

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

(defun org-tasksync-org-write (files view)
  "Write VIEW into FILES, a list of file names.
Fields of headings whose `:ID:' is in VIEW are updated.  Tasks in VIEW that no
file has yet are inserted as the last child of their parent; a `file:NAME'
parent means the path NAME under `org-directory', created if missing.
Tasks whose `archived' is t are not inserted.  Nothing is written to a
file whose buffer has unsaved changes.  Return the list of such files, which
is also reported with `message'."
  (let ((buffers (mapcar #'org-tasksync-org--buffer files))
        (owner (make-hash-table :test #'equal))
        (skipped nil)
        (written nil))
    (cl-flet ((open-buffer (buffer)
                (unless (memq buffer buffers)
                  (push buffer buffers)
                  (when (buffer-modified-p buffer) (push buffer skipped)))
                buffer))
      (dolist (buffer buffers)
        (when (buffer-modified-p buffer) (push buffer skipped))
        (with-current-buffer buffer
          (org-tasksync-org--map-headings
           (lambda ()
             (when-let* ((id (org-tasksync-org--id)))
               (puthash id buffer owner)
               (when-let* ((fields (and (not (memq buffer skipped)) (gethash id view))))
                 (org-tasksync-org--apply fields)
                 (cl-pushnew buffer written)))))))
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
                   (buffer (cond (top (open-buffer (org-tasksync-org--buffer
                                             (expand-file-name (substring parent 5)
                                                               org-directory))))
                                 (parent (gethash parent owner)))))
              (when (and buffer (not (memq buffer skipped)))
                (org-tasksync-org--insert buffer (unless top parent) id fields)
                (puthash id buffer owner)
                (cl-pushnew buffer written)
                (setq pending (remove id pending) progress t)))))))
    (dolist (buffer written) (org-tasksync-org--save buffer))
    (let ((files (mapcar #'buffer-file-name skipped)))
      (when files
        (message "org-tasksync: not writing files with unsaved changes: %s"
                 (string-join files ", ")))
      files)))

(provide 'org-tasksync-org)
;;; org-tasksync-org.el ends here
