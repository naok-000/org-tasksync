;;; org-tasksync-diff-test.el --- Tests for the base and for import  -*- lexical-binding: t -*-

;;; Code:

(require 'ert)
(require 'org-tasksync-diff)

(defun org-tasksync-test--view (&rest tasks)
  "Build a view from TASKS, each (ID . ALIST)."
  (let ((view (make-hash-table :test #'equal)))
    (dolist (task tasks) (puthash (car task) (cdr task) view))
    view))

(defun org-tasksync-test--base (&rest entries)
  "Build a base from ENTRIES, each (KEY VALUE . IDS)."
  (let ((table (make-hash-table :test #'equal)))
    (dolist (entry entries) (puthash (car entry) (cdr entry) table))
    table))

(defun org-tasksync-test--homes (&rest entries)
  "Build a homes table from ENTRIES, each (TASK . FILE)."
  (let ((table (make-hash-table :test #'equal)))
    (dolist (entry entries) (puthash (car entry) (cdr entry) table))
    table))

(defun org-tasksync-test--none ()
  "Return an empty table."
  (make-hash-table :test #'equal))

(ert-deftest org-tasksync-import-edited-field-replaces-base-ids ()
  (let* ((view (org-tasksync-test--view '("t1" (title . "B") (todo . "DONE"))))
         (base (org-tasksync-test--base '(("t1" . title) "A" "e1" "e2")
                                        '(("t1" . todo) "DONE" "e3")))
         (events (org-tasksync-import-events view base (org-tasksync-test--none)))
         (e (car events)))
    (should (= (length events) 1))
    (should (eq (org-tasksync-event-field e) 'title))
    (should (equal (org-tasksync-event-value e) "B"))
    (should (equal (org-tasksync-event-replaces e) '("e1" "e2")))
    (should (equal (gethash '("t1" . title) base) '("A" "e1" "e2")))))

(ert-deftest org-tasksync-import-new-heading-makes-event-per-field ()
  (let* ((view (org-tasksync-test--view '("t1" (title . "A") (todo) (tags "x"))))
         (events (org-tasksync-import-events view (org-tasksync-test--none)
                                             (org-tasksync-test--none))))
    (should (equal (mapcar #'org-tasksync-event-field events) '(title todo tags)))
    (should (cl-every (lambda (e) (null (org-tasksync-event-replaces e))) events))))

(ert-deftest org-tasksync-import-unchanged-view-makes-no-events ()
  (let* ((view (org-tasksync-test--view '("t1" (title . "A") (tags "x" "y"))))
         (base (org-tasksync-test--base '(("t1" . title) "A" "e1")
                                        '(("t1" . tags) ("x" "y") "e2"))))
    (should-not (org-tasksync-import-events view base (org-tasksync-test--none)))))

(ert-deftest org-tasksync-import-present-heading-with-archived-base-un-archives ()
  (let* ((view (org-tasksync-test--view '("t1" (title . "A") (archived))))
         (base (org-tasksync-test--base '(("t1" . title) "A" "e1")
                                        '(("t1" . archived) t "e2")))
         (events (org-tasksync-import-events view base (org-tasksync-test--none)))
         (e (car events)))
    (should (= (length events) 1))
    (should (eq (org-tasksync-event-field e) 'archived))
    (should-not (org-tasksync-event-value e))
    (should (equal (org-tasksync-event-replaces e) '("e2")))))

(ert-deftest org-tasksync-import-deleted-task-is-archived ()
  (let* ((view (org-tasksync-test--view '("t1" (title . "A"))))
         (base (org-tasksync-test--base '(("t1" . title) "A" "e1")
                                        '(("t2" . title) "B" "e2")
                                        '(("t2" . archived) nil "e3")))
         (homes (org-tasksync-test--homes '("t2" . "file:a.org")))
         (events (org-tasksync-import-events view base homes))
         (e (car events)))
    (should (= (length events) 1))
    (should (equal (org-tasksync-event-task e) "t2"))
    (should (eq (org-tasksync-event-field e) 'archived))
    (should (eq (org-tasksync-event-value e) t))
    (should (equal (org-tasksync-event-replaces e) '("e3")))))

(ert-deftest org-tasksync-import-does-not-archive-twice-or-a-task-still-there ()
  (let ((base (org-tasksync-test--base '(("t2" . archived) t "e3")
                                       '(("t1" . archived) nil "e4")))
        (homes (org-tasksync-test--homes '("t1" . "file:a.org") '("t2" . "file:a.org"))))
    (should-not (org-tasksync-import-events
                 (org-tasksync-test--view '("t1" (archived))) base homes))))

(defun org-tasksync-test--event (id task field value &optional replaces)
  "Return an event with ID for FIELD of TASK."
  (org-tasksync-event-create :id id :task task :field field :value value
                             :replaces replaces :at "2026-12-06T00:00:00.000Z"
                             :device "d"))

(defun org-tasksync-test--parent-events (version-prefix &rest tasks)
  "Return events that give each (TASK . PARENT) of TASKS a parent and a title."
  (cl-loop for (task . parent) in tasks
           append (list (org-tasksync-test--event
                         (concat version-prefix task "p") task 'parent parent)
                        (org-tasksync-test--event
                         (concat version-prefix task "t") task 'title (upcase task)))))

(ert-deftest org-tasksync-base-takes-values-at-the-version-of-the-file ()
  (let* ((old (list (org-tasksync-test--event "e1" "a" 'title "Old")
                    (org-tasksync-test--event "e2" "a" 'parent "file:a.org")))
         (new (append old (list (org-tasksync-test--event "e3" "a" 'title "New" '("e1")))))
         (places (org-tasksync-test--homes '("a" . "file:a.org")))
         (res (org-tasksync-base places '(("file:a.org" . "v1"))
                                 `(("v1" . ,old) ("v2" . ,new))))
         (base (car res)))
    (should (equal (gethash '("a" . title) base) '("Old" "e1")))
    (should (equal (gethash '("a" . parent) base) '("file:a.org" "e2")))
    (should (equal (gethash "a" (cdr res)) "file:a.org"))))

(ert-deftest org-tasksync-base-uses-another-files-version-when-the-task-is-missing ()
  "Task a sits in b.org, but b.org's version lacks it; a.org's version has it."
  (let* ((at-a (org-tasksync-test--parent-events "x" '("a" . "file:b.org")))
         (at-b (org-tasksync-test--parent-events "y" '("b" . "file:b.org")))
         (places (org-tasksync-test--homes '("a" . "file:b.org") '("b" . "file:b.org")))
         (res (org-tasksync-base places '(("file:a.org" . "va") ("file:b.org" . "vb"))
                                 `(("va" . ,at-a) ("vb" . ,at-b))))
         (base (car res)))
    (should (equal (gethash '("a" . title) base) '("A" "xat")))
    (should (equal (gethash '("b" . title) base) '("B" "ybt")))))

(ert-deftest org-tasksync-base-takes-each-task-from-the-version-of-its-own-file ()
  "Task t sits in b.org.  a.org's version is older and also has t, with another title."
  (let* ((old (list (org-tasksync-test--event "e1" "t" 'title "Old")
                    (org-tasksync-test--event "e2" "t" 'parent "file:b.org")))
         (new (append old (list (org-tasksync-test--event "e3" "t" 'title "New" '("e1")))))
         (places (org-tasksync-test--homes '("t" . "file:b.org")))
         (base (car (org-tasksync-base places '(("file:a.org" . "va") ("file:b.org" . "vb"))
                                       `(("va" . ,old) ("vb" . ,new))))))
    (should (equal (gethash '("t" . title) base) '("New" "e3")))))

(ert-deftest org-tasksync-base-homes-follow-the-parent-chain-in-files-with-versions ()
  (let* ((events (org-tasksync-test--parent-events
                  "x" '("a" . "file:a.org") '("a1" . "a") '("c" . "file:c.org")
                  '("loose" . "nowhere")))
         (res (org-tasksync-base (org-tasksync-test--none) '(("file:a.org" . "va"))
                                 `(("va" . ,events)))))
    (should (equal (gethash "a" (cdr res)) "file:a.org"))
    (should (equal (gethash "a1" (cdr res)) "file:a.org"))
    (should-not (gethash "c" (cdr res)))
    (should-not (gethash "loose" (cdr res)))
    (should (equal (gethash '("a1" . title) (car res)) '("A1" "xa1t")))))

(ert-deftest org-tasksync-base-is-empty-for-a-task-no-version-has ()
  "A file without a version line has no base: its tasks are sent as new."
  (let* ((places (org-tasksync-test--homes '("a" . "file:a.org")))
         (at-b (org-tasksync-test--parent-events "y" '("b" . "file:b.org")))
         (res (org-tasksync-base places '(("file:b.org" . "vb")) `(("vb" . ,at-b))))
         (events (org-tasksync-import-events
                  (org-tasksync-test--view '("a" (title . "A") (parent . "file:a.org"))
                                           '("b" (title . "B") (parent . "file:b.org")))
                  (car res) (cdr res))))
    (should-not (gethash '("a" . title) (car res)))
    (should (equal (mapcar #'org-tasksync-event-field events) '(title parent)))
    (should (equal (delete-dups (mapcar #'org-tasksync-event-task events)) '("a")))
    (should (cl-every (lambda (e) (null (org-tasksync-event-replaces e))) events))))

(ert-deftest org-tasksync-base-flags-fields-whose-candidates-conflict ()
  (let* ((events (list (org-tasksync-test--event "e1" "a" 'title "A")
                       (org-tasksync-test--event "e2" "a" 'title "B")
                       (org-tasksync-test--event "e3" "a" 'todo "TODO")
                       (org-tasksync-test--event "e4" "a" 'todo "TODO")
                       (org-tasksync-test--event "e5" "a" 'parent "file:a.org")))
         (base (car (org-tasksync-base (org-tasksync-test--homes '("a" . "file:a.org"))
                                       '(("file:a.org" . "v")) `(("v" . ,events))))))
    (should (gethash '(conflict "a" . title) base))
    (should-not (gethash '(conflict "a" . todo) base))
    (should-not (gethash '(conflict "a" . parent) base))))

(defun org-tasksync-test--drawers (&rest entries)
  "Build a drawers table from ENTRIES, each (TASK . FIELDS)."
  (let ((table (make-hash-table :test #'equal)))
    (dolist (entry entries) (puthash (car entry) (cdr entry) table))
    table))

(ert-deftest org-tasksync-import-conflict-item-gone-keeps-the-value-replacing-every-id ()
  (let* ((view (org-tasksync-test--view '("t1" (title . "A") (todo . "TODO"))))
         (base (org-tasksync-test--base '(("t1" . title) "A" "e1" "e2")
                                        '((conflict "t1" . title) . t)
                                        '(("t1" . todo) "TODO" "e3")))
         (events (org-tasksync-import-events view base (org-tasksync-test--none)
                                             (org-tasksync-test--drawers))))
    (should (= (length events) 1))
    (should (eq (org-tasksync-event-field (car events)) 'title))
    (should (equal (org-tasksync-event-value (car events)) "A"))
    (should (equal (org-tasksync-event-replaces (car events)) '("e1" "e2")))))

(ert-deftest org-tasksync-import-conflict-item-still-there-makes-no-event ()
  (let ((view (org-tasksync-test--view '("t1" (title . "A"))))
        (base (org-tasksync-test--base '(("t1" . title) "A" "e1" "e2")
                                       '((conflict "t1" . title) . t))))
    (should-not (org-tasksync-import-events
                 view base (org-tasksync-test--none)
                 (org-tasksync-test--drawers '("t1" title))))))

(ert-deftest org-tasksync-import-edited-conflicting-field-replaces-every-id ()
  (let* ((view (org-tasksync-test--view '("t1" (title . "C"))))
         (base (org-tasksync-test--base '(("t1" . title) "A" "e1" "e2")
                                        '((conflict "t1" . title) . t)))
         (events (org-tasksync-import-events view base (org-tasksync-test--none)
                                             (org-tasksync-test--drawers '("t1" title)))))
    (should (equal (org-tasksync-event-replaces (car events)) '("e1" "e2")))))

(ert-deftest org-tasksync-import-unconflicted-field-without-an-item-makes-no-event ()
  (let ((view (org-tasksync-test--view '("t1" (title . "A"))))
        (base (org-tasksync-test--base '(("t1" . title) "A" "e1" "e2"))))
    (should-not (org-tasksync-import-events
                 view base (org-tasksync-test--none) (org-tasksync-test--drawers)))))

;;; The base rule (DESIGN section 6.1, model/autosync)

(defun org-tasksync-test--own (id field value replaces &optional at)
  "Return an event of this device with ID for FIELD of task \"a\", made at AT."
  (org-tasksync-event-create :id id :task "a" :field field :value value
                             :replaces replaces :device "me"
                             :at (or at "2026-12-06T00:00:00.000Z")))

(defun org-tasksync-test--base-with-own (events own)
  "Return the base of task \"a\" in file a.org at version v1 of EVENTS, moved along OWN."
  (car (org-tasksync-base (org-tasksync-test--homes '("a" . "file:a.org"))
                          '(("file:a.org" . "v1")) `(("v1" . ,events)) own)))

(ert-deftest org-tasksync-base-rule-follows-an-own-event-that-replaces-the-base ()
  "The user's second edit replaces the first, so the two never conflict."
  (let* ((events (list (org-tasksync-test--event "e1" "a" 'title "A")
                       (org-tasksync-test--event "e2" "a" 'parent "file:a.org")))
         (first (org-tasksync-test--own "m1" 'title "B" '("e1")))
         (base (org-tasksync-test--base-with-own events (list first)))
         (edit (org-tasksync-import-events
                (org-tasksync-test--view '("a" (title . "C") (parent . "file:a.org")))
                base (org-tasksync-test--homes '("a" . "file:a.org")))))
    (should (equal (gethash '("a" . title) base) '("B" "m1")))
    (should (equal (mapcar #'org-tasksync-event-replaces edit) '(("m1"))))))

(ert-deftest org-tasksync-base-rule-follows-a-chain-of-own-events ()
  (let* ((events (list (org-tasksync-test--event "e1" "a" 'title "A")))
         (own (list (org-tasksync-test--own "m2" 'title "C" '("m1"))
                    (org-tasksync-test--own "m1" 'title "B" '("e1"))))
         (base (org-tasksync-test--base-with-own events own)))
    (should (equal (gethash '("a" . title) base) '("C" "m2")))))

(ert-deftest org-tasksync-base-rule-needs-exactly-the-base-candidates ()
  (let* ((events (list (org-tasksync-test--event "e1" "a" 'title "A")
                       (org-tasksync-test--event "e2" "a" 'title "A2")))
         (partial (org-tasksync-test--own "m1" 'title "B" '("e1")))
         (base (org-tasksync-test--base-with-own events (list partial))))
    (should (equal (sort (copy-sequence (cdr (gethash '("a" . title) base))) #'string<)
                   '("e1" "e2")))
    (let ((exact (org-tasksync-test--own "m2" 'title "B" '("e2" "e1"))))
      (should (equal (gethash '("a" . title)
                              (org-tasksync-test--base-with-own events (list exact)))
                     '("B" "m2"))))))

(ert-deftest org-tasksync-base-rule-clears-the-conflict-mark ()
  (let* ((events (list (org-tasksync-test--event "e1" "a" 'title "A")
                       (org-tasksync-test--event "e2" "a" 'title "A2")))
         (plain (org-tasksync-test--base-with-own events nil))
         (moved (org-tasksync-test--base-with-own
                 events (list (org-tasksync-test--own "m1" 'title "B" '("e1" "e2"))))))
    (should (gethash '(conflict "a" . title) plain))
    (should-not (gethash '(conflict "a" . title) moved))))

(ert-deftest org-tasksync-base-rule-counts-the-events-that-created-a-new-task ()
  "A task no version has starts from no candidates."
  (let* ((own (list (org-tasksync-test--own "m1" 'title "New" nil)
                    (org-tasksync-test--own "m2" 'parent "file:a.org" nil)))
         (res (org-tasksync-base (org-tasksync-test--homes '("a" . "file:a.org"))
                                 nil nil own))
         (base (car res)))
    (should (equal (gethash '("a" . title) base) '("New" "m1")))
    (should-not (org-tasksync-import-events
                 (org-tasksync-test--view '("a" (title . "New") (parent . "file:a.org")))
                 base (cdr res)))))

(ert-deftest org-tasksync-base-rule-takes-the-event-picked-first ()
  (let* ((events (list (org-tasksync-test--event "e1" "a" 'title "A")))
         (early (org-tasksync-test--own "m1" 'title "X" '("e1") "2026-12-06T00:00:01.000Z"))
         (late (org-tasksync-test--own "m2" 'title "Y" '("e1") "2026-12-06T00:00:02.000Z"))
         (base (org-tasksync-test--base-with-own events (list early late))))
    (should (equal (gethash '("a" . title) base) '("Y" "m2")))))

(provide 'org-tasksync-diff-test)
;;; org-tasksync-diff-test.el ends here
