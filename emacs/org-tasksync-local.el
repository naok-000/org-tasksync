;;; org-tasksync-local.el --- What a device keeps  -*- lexical-binding: t -*-

;;; Commentary:

;; The local copy of the events and the recorded table (DESIGN section 6).

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'org-tasksync-field)
(require 'org-tasksync-event)

(defcustom org-tasksync-state-directory
  (locate-user-emacs-file "org-tasksync/")
  "Directory where this device keeps its events and recorded table."
  :type 'directory
  :group 'org-tasksync)

(defun org-tasksync--state-file (name)
  "Return the path of NAME inside `org-tasksync-state-directory'."
  (expand-file-name name org-tasksync-state-directory))

(defun org-tasksync-local-events ()
  "Return the events in the local copy, in file order."
  (let ((file (org-tasksync--state-file "events.jsonl")))
    (when (file-exists-p file)
      (with-temp-buffer
        (insert-file-contents file)
        (let (events)
          (dolist (line (split-string (buffer-string) "\n" t))
            (push (org-tasksync-event-read line) events))
          (nreverse events))))))

(defun org-tasksync-local-add (events)
  "Append the events in EVENTS the local copy does not have yet, by `id'."
  (let ((seen (make-hash-table :test #'equal))
        (lines nil))
    (dolist (e (org-tasksync-local-events))
      (puthash (org-tasksync-event-id e) t seen))
    (dolist (e events)
      (unless (gethash (org-tasksync-event-id e) seen)
        (puthash (org-tasksync-event-id e) t seen)
        (push (org-tasksync-event-write e) lines)))
    (when lines
      (make-directory org-tasksync-state-directory t)
      (write-region (concat (mapconcat #'identity (nreverse lines) "\n") "\n")
                    nil (org-tasksync--state-file "events.jsonl") t 'silent))))

(defun org-tasksync-local-recorded ()
  "Return the recorded table: (TASK . FIELD) to (VALUE . IDS)."
  (let ((table (make-hash-table :test #'equal))
        (file (org-tasksync--state-file "recorded.json")))
    (when (file-exists-p file)
      (let ((rows (with-temp-buffer
                    (insert-file-contents file)
                    (json-parse-buffer :object-type 'hash-table
                                       :null-object :null :false-object :false))))
        (mapc (lambda (row)
                (let* ((name (gethash "field" row))
                       (field (cl-find name org-tasksync-fields
                                       :key (lambda (f) (symbol-name (org-tasksync-field-symbol f)))
                                       :test #'equal)))
                  (puthash (cons (gethash "task" row) (org-tasksync-field-symbol field))
                           (cons (org-tasksync--decode-value field (gethash "value" row))
                                 (append (gethash "ids" row) nil))
                           table)))
              rows)))
    table))

(defun org-tasksync-local-set-recorded (table)
  "Replace the recorded table with TABLE."
  (let (rows)
    (maphash
     (lambda (key entry)
       (let* ((field (org-tasksync-field-get (cdr key)))
              (value (car entry)))
         (push `((task . ,(car key))
                 (field . ,(symbol-name (cdr key)))
                 (value . ,(cond ((null value) (org-tasksync-field-empty field))
                                 ((consp value) (vconcat value))
                                 (t value)))
                 (ids . ,(vconcat (cdr entry))))
               rows)))
     table)
    (make-directory org-tasksync-state-directory t)
    (write-region (json-serialize (vconcat (nreverse rows))) nil
                  (org-tasksync--state-file "recorded.json") nil 'silent)))

(provide 'org-tasksync-local)
;;; org-tasksync-local.el ends here
