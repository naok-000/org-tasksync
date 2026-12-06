;;; org-tasksync-diff.el --- Import and export comparison  -*- lexical-binding: t -*-

;;; Commentary:

;; Pure functions for DESIGN section 6.1.  Org files are not touched here.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'org-tasksync-field)
(require 'org-tasksync-event)

(defun org-tasksync--recorded-file (task recorded)
  "Return the `file:NAME' that TASK was last in, following RECORDED, or nil.
The recorded `parent' values are followed up from TASK; nil when the chain
breaks or loops."
  (let ((seen nil) file)
    (while (and task (not file) (not (member task seen)))
      (push task seen)
      (let ((parent (car (gethash (cons task 'parent) recorded))))
        (cond ((not (stringp parent)) (setq task nil))
              ((string-prefix-p "file:" parent) (setq file parent))
              (t (setq task parent)))))
    file))

(defun org-tasksync-import-events (org-view recorded files)
  "Return (EVENTS . RECORDED) for the edits ORG-VIEW shows against RECORDED.
A field whose value differs from the recorded one, or has none recorded,
makes an event replacing the recorded IDs.  A recorded task that ORG-VIEW
lacks was deleted: it gets an `archived' event with value t, unless its
recorded `archived' value is already t, or the file it was last in is not
among FILES, the `file:NAME' keys of the files read.  That file is found by
following the recorded `parent' values; a broken chain archives nothing.
The returned table, a copy of RECORDED, holds the org values with the new
event IDs."
  (let ((new (copy-hash-table recorded))
        (events nil)
        (gone (make-hash-table :test #'equal))
        (tasks (sort (hash-table-keys org-view) #'string<)))
    (dolist (task tasks)
      (let ((fields (gethash task org-view)))
        (dolist (field org-tasksync-fields)
          (let* ((symbol (org-tasksync-field-symbol field))
                 (cell (assq symbol fields)))
            (when cell
              (let* ((key (cons task symbol))
                     (old (gethash key recorded)))
                (unless (and old (equal (car old) (cdr cell)))
                  (let ((e (org-tasksync-event-new task symbol (cdr cell) (cdr old))))
                    (push e events)
                    (puthash key (cons (cdr cell) (list (org-tasksync-event-id e)))
                             new)))))))))
    (maphash (lambda (key _)
               (unless (gethash (car key) org-view) (puthash (car key) t gone)))
             recorded)
    (dolist (task (sort (hash-table-keys gone) #'string<))
      (let* ((key (cons task 'archived))
             (old (gethash key recorded)))
        (when (and (not (eq (car old) t))
                   (member (org-tasksync--recorded-file task recorded) files))
          (let ((e (org-tasksync-event-new task 'archived t (cdr old))))
            (push e events)
            (puthash key (list t (org-tasksync-event-id e)) new)))))
    (cons (nreverse events) new)))

(defun org-tasksync-recorded-after-export (org-view view ids recorded)
  "Return the recorded table after export wrote VIEW.
ORG-VIEW is read from the org files again after writing.  IDS is the second
element of `org-tasksync-picked-view': it maps each (TASK . FIELD) to the IDs
of the candidates behind its value.  Where ORG-VIEW holds VIEW's value, that
value is recorded with its candidate IDs; everywhere else the entry of
RECORDED stays.  RECORDED is not changed."
  (let ((table (copy-hash-table recorded)))
    (maphash (lambda (task fields)
               (let ((shown (gethash task org-view)))
                 (dolist (cell fields)
                   (let ((have (assq (car cell) shown)))
                     (when (and have (equal (cdr have) (cdr cell)))
                       (let ((key (cons task (car cell))))
                         (puthash key (cons (cdr cell) (gethash key ids)) table)))))))
             view)
    table))

(provide 'org-tasksync-diff)
;;; org-tasksync-diff.el ends here
