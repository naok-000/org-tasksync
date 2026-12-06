;;; org-tasksync-diff.el --- Import and export comparison  -*- lexical-binding: t -*-

;;; Commentary:

;; Pure functions for DESIGN section 6.1.  Org files are not touched here.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'org-tasksync-field)
(require 'org-tasksync-event)

(defun org-tasksync-import-events (org-view recorded)
  "Return (EVENTS . RECORDED) for the edits ORG-VIEW shows against RECORDED.
A field whose value differs from the recorded one, or has none recorded,
makes an event replacing the recorded IDs.  The returned table, a copy of
RECORDED, holds the org values with the new event IDs."
  (let ((new (copy-hash-table recorded))
        (events nil)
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
    (cons (nreverse events) new)))

(defun org-tasksync-recorded-after-export (view ids)
  "Return the recorded table after export writes VIEW.
IDS is the second element of `org-tasksync-picked-view': it maps each
\(TASK . FIELD) to the IDs of the candidates behind its value."
  (let ((table (make-hash-table :test #'equal)))
    (maphash (lambda (task fields)
               (dolist (cell fields)
                 (let ((key (cons task (car cell))))
                   (puthash key (cons (cdr cell) (gethash key ids)) table))))
             view)
    table))

(provide 'org-tasksync-diff)
;;; org-tasksync-diff.el ends here
