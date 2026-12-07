;;; org-tasksync-diff.el --- Import comparison  -*- lexical-binding: t -*-

;;; Commentary:

;; Pure functions for DESIGN section 6.1.  Org files and the store are not
;; touched here.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'org-tasksync-field)
(require 'org-tasksync-event)
(require 'org-tasksync-pick)

(defun org-tasksync--home (task view)
  "Return the `file:NAME' that the `parent' chain of TASK in VIEW leads to.
VIEW is a view of picked values.  Return nil when the chain breaks or loops."
  (let ((seen nil) file)
    (while (and task (not file) (not (member task seen)))
      (push task seen)
      (let ((parent (cdr (assq 'parent (gethash task view)))))
        (cond ((not (stringp parent)) (setq task nil))
              ((string-prefix-p "file:" parent) (setq file parent))
              (t (setq task parent)))))
    file))

(defun org-tasksync--same-ids-p (a b)
  "Return non-nil when the lists of IDs A and B hold the same IDs."
  (and (null (cl-set-difference a b :test #'equal))
       (null (cl-set-difference b a :test #'equal))))

(defun org-tasksync--move-base-along-own (base own tasks)
  "Move BASE forward along OWN, this device's events, for the tasks in TASKS.
This is the base rule of DESIGN section 6.1.  For each (TASK . FIELD), while
an event of OWN replaces exactly the IDs that BASE has behind its value, BASE
takes that event's value with that event's ID alone, and the field loses its
conflict mark.  A key BASE lacks has no IDs, so an event replacing nothing
counts.  When several events qualify, the one picked first by DESIGN section
4 counts: the latest, then the greater ID."
  (let ((by-key (make-hash-table :test #'equal)))
    (dolist (e own)
      (push e (gethash (cons (org-tasksync-event-task e) (org-tasksync-event-field e))
                       by-key)))
    (maphash
     (lambda (key events)
       (when (or (gethash key base) (member (car key) tasks))
         (let ((used nil) next)
           (while (setq next
                        (car (sort (cl-remove-if
                                    (lambda (e)
                                      (or (member (org-tasksync-event-id e) used)
                                          (not (org-tasksync--same-ids-p
                                                (org-tasksync-event-replaces e)
                                                (cdr (gethash key base))))))
                                    events)
                                   #'org-tasksync--newer-p)))
             (push (org-tasksync-event-id next) used)
             (puthash key (list (org-tasksync-event-value next)
                                (org-tasksync-event-id next))
                      base)
             (puthash (cons 'conflict key) nil base)))))
     by-key)))

(defun org-tasksync-base (places versions events-at &optional own)
  "Return (BASE . HOMES): what the org files showed after the last sync.
PLACES maps each task ID to the `file:NAME' of the file it sits in.  VERSIONS
is the alist from `org-tasksync-org-versions'.  EVENTS-AT is an alist of
\(VERSION . EVENTS) with the events at each version in VERSIONS.

BASE maps (TASK . FIELD) to (VALUE . IDS): the picked value and the IDs of
the candidates behind it.  It maps (conflict TASK . FIELD) to t when those
candidates are in conflict.  For a task in PLACES they are taken at the
version of the file it sits in, or, when that version lacks the task, at the
version of another file that has it.  HOMES maps each task that the version
of a file in VERSIONS placed in that file, by its `parent' chain, to that
`file:NAME'.  BASE also holds the entries of such a task at that version, so
a deleted task can be archived.

OWN is the list of this device's events that the store knows.  BASE is moved
forward along them by `org-tasksync--move-base-along-own'."
  (let ((base (make-hash-table :test #'equal))
        (homes (make-hash-table :test #'equal))
        (picked (mapcar (lambda (version)
                          (let ((events (cdr (assoc version events-at))))
                            (list version (org-tasksync-picked-view events)
                                  (org-tasksync-conflicts events))))
                        (delete-dups (mapcar #'cdr versions))))
        (took (make-hash-table :test #'equal)))
    (cl-flet ((take (task version)
                (pcase-let ((`((,view . ,ids) ,conflicts) (cdr (assoc version picked))))
                  (when-let* ((fields (gethash task view)))
                    (dolist (cell fields)
                      (let ((key (cons task (car cell))))
                        (puthash key (cons (cdr cell) (gethash key ids)) base)
                        (puthash (cons 'conflict key)
                                 (and (assq (car cell) (gethash task conflicts)) t)
                                 base)))
                    (puthash task t took)))))
      (dolist (entry versions)
        (pcase-let ((`((,view . ,_) ,_) (cdr (assoc (cdr entry) picked))))
          (dolist (task (hash-table-keys view))
            (when (equal (org-tasksync--home task view) (car entry))
              (puthash task (car entry) homes)
              (take task (cdr entry))))))
      (dolist (task (sort (hash-table-keys places) #'string<))
        (let ((mine (cdr (assoc (gethash task places) versions))))
          (when mine (take task mine))
          (unless (gethash task took)
            (dolist (entry versions)
              (unless (gethash task took) (take task (cdr entry))))))))
    (when own
      (org-tasksync--move-base-along-own base own (hash-table-keys places)))
    (cons base homes)))

(defun org-tasksync-import-events (org-view base homes &optional drawers)
  "Return the new events for the edits ORG-VIEW shows against BASE.
BASE and HOMES come from `org-tasksync-base'.  A field whose value differs
from BASE makes an event replacing BASE's IDs.  A task without BASE entries
is new: each field makes an event replacing nothing.  A task in HOMES that
ORG-VIEW lacks was deleted: it gets an `archived' event with value t, unless
BASE already says t.  A present heading counts as `archived' nil, so one that
the user moved back from an archive file makes an `archived' event setting nil.
DRAWERS maps each task to the fields that still have an item in its CONFLICT
drawer.  A field that BASE has in conflict, whose value is unchanged but has
no item left, makes an event with that value replacing BASE's IDs: the user
kept the shown value."
  (let (events)
    (dolist (task (sort (hash-table-keys org-view) #'string<))
      (let ((fields (gethash task org-view)))
        (dolist (field org-tasksync-fields)
          (let* ((symbol (org-tasksync-field-symbol field))
                 (cell (assq symbol fields))
                 (old (gethash (cons task symbol) base)))
            (when (and cell
                       (or (not (and old (equal (car old) (cdr cell))))
                           (and drawers
                                (gethash (cons 'conflict (cons task symbol)) base)
                                (not (memq symbol (gethash task drawers))))))
              (push (org-tasksync-event-new task symbol (cdr cell) (cdr old))
                    events))))))
    (dolist (task (sort (hash-table-keys homes) #'string<))
      (let ((old (gethash (cons task 'archived) base)))
        (unless (or (gethash task org-view) (eq (car old) t))
          (push (org-tasksync-event-new task 'archived t (cdr old)) events))))
    (nreverse events)))

(provide 'org-tasksync-diff)
;;; org-tasksync-diff.el ends here
