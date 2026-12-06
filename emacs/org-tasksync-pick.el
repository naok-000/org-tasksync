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

(defun org-tasksync--loop-tasks (parents)
  "Return the tasks on a loop of PARENTS, a table of task ID to its parent event."
  (let ((walk (make-hash-table :test #'equal))
        loop)
    (maphash
     (lambda (start _)
       (let ((task start))
         (while (and (gethash task parents) (not (gethash task walk)))
           (puthash task start walk)
           (setq task (org-tasksync-event-value (gethash task parents))))
         (when (and (gethash task parents) (equal (gethash task walk) start))
           (let ((member task))
             (while (progn (push member loop)
                           (setq member (org-tasksync-event-value (gethash member parents)))
                           (not (equal member task))))))))
     parents)
    loop))

(defun org-tasksync--replaced-pick (event by-id)
  "Return the shown one of the events EVENT replaced, among those in BY-ID.
BY-ID maps IDs to the `parent' events present.  Return nil when none is."
  (let (found)
    (dolist (id (org-tasksync-event-replaces event))
      (let ((old (gethash id by-id)))
        (when (and old (equal (org-tasksync-event-task old) (org-tasksync-event-task event))
                   (or (null found) (org-tasksync--newer-p old found)))
          (setq found old))))
    found))

(defun org-tasksync--break-loops (parents by-id)
  "Break the loops of PARENTS, a table of task ID to its picked parent event.
Update PARENTS in place and return the events set aside, last first.
Each round sets aside the newest event on a loop that replaces a present
event, and gives its task the shown one of the events it replaced.  An event
that replaces nothing present is skipped, so a loop of only such events stays."
  (let (aside)
    (catch 'done
      (dotimes (_ (hash-table-count by-id))
        (let ((loop (org-tasksync--loop-tasks parents))
              best)
          (dolist (task loop)
            (let ((e (gethash task parents)))
              (when (and (or (null best) (org-tasksync--newer-p e (car best)))
                         (org-tasksync--replaced-pick e by-id))
                (setq best (cons e task)))))
          (unless best (throw 'done nil))
          (push (car best) aside)
          (puthash (cdr best) (org-tasksync--replaced-pick (car best) by-id) parents))))
    aside))

(defun org-tasksync--picked-parents (events cands)
  "Return (PARENTS . ASIDE) for EVENTS whose candidates are CANDS.
PARENTS maps each task ID that has a `parent' event to the event giving its
parent once loops are broken; ASIDE lists the events set aside, last first."
  (let ((parents (make-hash-table :test #'equal))
        (by-id (make-hash-table :test #'equal)))
    (dolist (e events)
      (when (and (eq (org-tasksync-event-field e) 'parent)
                 (not (gethash (org-tasksync-event-id e) by-id)))
        (puthash (org-tasksync-event-id e) e by-id)))
    (maphash (lambda (key list)
               (when (eq (cdr key) 'parent) (puthash (car key) (car list) parents)))
             cands)
    (cons parents (org-tasksync--break-loops parents by-id))))

(defun org-tasksync-set-aside (events)
  "Return the `parent' events of EVENTS that the loop rule sets aside.
They are in the order they were set aside.  See DESIGN section 4, \"Loops\"."
  (reverse (cdr (org-tasksync--picked-parents events (org-tasksync-candidates events)))))

(defun org-tasksync--pick-from (events cands)
  "Return `org-tasksync-pick' for EVENTS, whose candidates are CANDS."
  (let ((table (copy-hash-table cands))
        (parents (car (org-tasksync--picked-parents events cands))))
    (maphash (lambda (task shown)
               (let ((key (cons task 'parent)))
                 (puthash key
                          (cons shown (cl-remove (org-tasksync-event-id shown)
                                                 (gethash key cands)
                                                 :key #'org-tasksync-event-id
                                                 :test #'equal))
                          table)))
             parents)
    table))

(defun org-tasksync-pick (events)
  "Return a table mapping (TASK . FIELD) to the events picked from EVENTS.
Each list starts with the event whose value is shown, followed by the other
candidates, newest first.  They are the candidates of
`org-tasksync-candidates', except that the loop rule can put the event a
set-aside `parent' event replaced first; that event is not a candidate."
  (org-tasksync--pick-from events (org-tasksync-candidates events)))

(defun org-tasksync-conflicts (events)
  "Return a table of the conflicts in EVENTS.
It maps each task ID that has a conflicting field to an alist of
\(FIELD . OTHERS), in the order of `org-tasksync-fields'.  OTHERS are the
picked events of that field that are not shown and whose value differs
from the shown one, the newest first."
  (let ((table (make-hash-table :test #'equal)))
    (maphash
     (lambda (key cands)
       (when (org-tasksync-conflict-p cands)
         (let ((shown (org-tasksync-event-value (car cands))))
           (push (cons (cdr key)
                       (cl-remove-if (lambda (e) (equal (org-tasksync-event-value e) shown))
                                     (cdr cands)))
                 (gethash (car key) table)))))
     (org-tasksync-pick events))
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
  (let* ((view (make-hash-table :test #'equal))
         (ids (make-hash-table :test #'equal))
         (cands (org-tasksync-candidates events)))
    (maphash (lambda (key picked)
               (push (cons (cdr key) (org-tasksync-event-value (car picked)))
                     (gethash (car key) view))
               (puthash key (mapcar #'org-tasksync-event-id (gethash key cands)) ids))
             (org-tasksync--pick-from events cands))
    (cons view ids)))

(provide 'org-tasksync-pick)
;;; org-tasksync-pick.el ends here
