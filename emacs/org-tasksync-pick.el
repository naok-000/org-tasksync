;;; org-tasksync-pick.el --- Pick the value to show  -*- lexical-binding: t -*-

;;; Commentary:

;; Pure functions implementing DESIGN section 4.  They trust their input.

;;; Code:

(require 'cl-lib)
(require 'org-tasksync-field)
(require 'org-tasksync-event)

(defun org-tasksync--newer-p (a b)
  "Non-nil when event A is shown in preference to event B."
  (let ((at-a (org-tasksync-event-at a))
        (at-b (org-tasksync-event-at b)))
    (if (string= at-a at-b)
        (string> (org-tasksync-event-id a) (org-tasksync-event-id b))
      (string> at-a at-b))))

(defun org-tasksync-candidates (events)
  "Return a table mapping (TASK . FIELD) to its candidate events in EVENTS.
Candidates are the events no event lists in its `replaces'.  They are sorted
with the one to show first.  IDs in `replaces' that match no event are ignored."
  (let ((replaced (make-hash-table :test #'equal))
        (seen (make-hash-table :test #'equal))
        (table (make-hash-table :test #'equal)))
    (dolist (e events)
      (dolist (id (org-tasksync-event-replaces e))
        (puthash id t replaced)))
    (dolist (e events)
      (let ((id (org-tasksync-event-id e)))
        (unless (or (gethash id replaced) (gethash id seen))
          (puthash id t seen)
          (push e (gethash (cons (org-tasksync-event-task e)
                                 (org-tasksync-event-field e))
                           table)))))
    (maphash (lambda (k v) (puthash k (sort v #'org-tasksync--newer-p) table))
             table)
    table))

(defun org-tasksync-shown (cands)
  "Return the event to show among CANDS, a list of candidate events.
That is the one with the latest `at', or on equal `at' the greater `id'."
  (car (sort (copy-sequence cands) #'org-tasksync--newer-p)))

(defun org-tasksync-conflict-p (cands)
  "Non-nil when the events in CANDS do not all have the same value."
  (let ((first (org-tasksync-event-value (car cands))))
    (cl-notevery (lambda (e) (equal (org-tasksync-event-value e) first))
                 (cdr cands))))

(defun org-tasksync-conflicts (events)
  "Return a table of the conflicts in EVENTS.
It maps each task ID that has a conflicting field to an alist of
\(FIELD . OTHERS), in the order of `org-tasksync-fields'.  OTHERS are the
candidates of that field that are not shown and whose value differs from
the shown one, the newest first."
  (let ((table (make-hash-table :test #'equal)))
    (maphash
     (lambda (key cands)
       (when (org-tasksync-conflict-p cands)
         (let ((shown (org-tasksync-event-value (car cands))))
           (push (cons (cdr key)
                       (cl-remove-if (lambda (e) (equal (org-tasksync-event-value e) shown))
                                     (cdr cands)))
                 (gethash (car key) table)))))
     (org-tasksync-candidates events))
    (maphash (lambda (task items)
               (puthash task
                        (sort items (lambda (a b)
                                      (< (cl-position (car a) org-tasksync-fields
                                                      :key #'org-tasksync-field-symbol)
                                         (cl-position (car b) org-tasksync-fields
                                                      :key #'org-tasksync-field-symbol))))
                        table))
             table)
    table))

(defun org-tasksync-picked-view (events)
  "Return (VIEW . IDS) for EVENTS.
VIEW maps each task ID to an alist of (FIELD . VALUE) of the shown values.
IDS maps (TASK . FIELD) to the IDs of all its candidates, which are what an
edit of that value replaces."
  (let ((view (make-hash-table :test #'equal))
        (ids (make-hash-table :test #'equal)))
    (maphash (lambda (key cands)
               (let ((shown (org-tasksync-shown cands)))
                 (push (cons (cdr key) (org-tasksync-event-value shown))
                       (gethash (car key) view))
                 (puthash key (mapcar #'org-tasksync-event-id cands) ids)))
             (org-tasksync-candidates events))
    (cons view ids)))

(provide 'org-tasksync-pick)
;;; org-tasksync-pick.el ends here
