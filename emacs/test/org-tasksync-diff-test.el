;;; org-tasksync-diff-test.el --- Tests for import, export and local state  -*- lexical-binding: t -*-

;;; Code:

(require 'ert)
(require 'org-tasksync-diff)
(require 'org-tasksync-local)

(defun org-tasksync-test--view (&rest tasks)
  "Build a view from TASKS, each (ID . ALIST)."
  (let ((view (make-hash-table :test #'equal)))
    (dolist (task tasks) (puthash (car task) (cdr task) view))
    view))

(defun org-tasksync-test--recorded (&rest entries)
  "Build a recorded table from ENTRIES, each (KEY VALUE . IDS)."
  (let ((table (make-hash-table :test #'equal)))
    (dolist (entry entries) (puthash (car entry) (cdr entry) table))
    table))

(ert-deftest org-tasksync-import-edited-field-replaces-recorded-ids ()
  (let* ((view (org-tasksync-test--view '("t1" (title . "B") (todo . "DONE"))))
         (rec (org-tasksync-test--recorded '(("t1" . title) "A" "e1" "e2")
                                           '(("t1" . todo) "DONE" "e3")))
         (res (org-tasksync-import-events view rec))
         (e (car (car res))))
    (should (= (length (car res)) 1))
    (should (eq (org-tasksync-event-field e) 'title))
    (should (equal (org-tasksync-event-value e) "B"))
    (should (equal (org-tasksync-event-replaces e) '("e1" "e2")))
    (should (equal (gethash '("t1" . title) (cdr res))
                   (list "B" (org-tasksync-event-id e))))
    (should (equal (gethash '("t1" . todo) (cdr res)) '("DONE" "e3")))
    (should (equal (gethash '("t1" . title) rec) '("A" "e1" "e2")))))

(ert-deftest org-tasksync-import-new-heading-makes-event-per-field ()
  (let* ((view (org-tasksync-test--view '("t1" (title . "A") (todo) (tags "x"))))
         (res (org-tasksync-import-events view (make-hash-table :test #'equal))))
    (should (equal (mapcar #'org-tasksync-event-field (car res)) '(title todo tags)))
    (should (cl-every (lambda (e) (null (org-tasksync-event-replaces e))) (car res)))
    (should (= (hash-table-count (cdr res)) 3))))

(ert-deftest org-tasksync-import-unchanged-view-makes-no-events ()
  (let* ((view (org-tasksync-test--view '("t1" (title . "A") (tags "x" "y"))))
         (rec (org-tasksync-test--recorded '(("t1" . title) "A" "e1")
                                           '(("t1" . tags) ("x" "y") "e2")))
         (res (org-tasksync-import-events view rec)))
    (should-not (car res))
    (should (equal (hash-table-count (cdr res)) 2))))

(ert-deftest org-tasksync-recorded-after-export-records-candidate-ids ()
  (let* ((view (org-tasksync-test--view '("t1" (title . "A") (todo))))
         (ids (org-tasksync-test--recorded '(("t1" . title) "e1" "e2")))
         (rec (org-tasksync-recorded-after-export view ids)))
    (should (equal (gethash '("t1" . title) rec) '("A" "e1" "e2")))
    (should (equal (gethash '("t1" . todo) rec) '(nil)))))

(ert-deftest org-tasksync-local-state-round-trips ()
  (let* ((dir (make-temp-file "tasksync" t))
         (org-tasksync-state-directory (expand-file-name "state/" dir)))
    (unwind-protect
        (let ((e1 (org-tasksync-event-new "t1" 'tags '("a") nil))
              (e2 (org-tasksync-event-new "t1" 'todo nil nil)))
          (should-not (org-tasksync-local-events))
          (org-tasksync-local-add (list e1))
          (org-tasksync-local-add (list e1 e2))
          (should (equal (mapcar #'org-tasksync-event-id (org-tasksync-local-events))
                         (list (org-tasksync-event-id e1) (org-tasksync-event-id e2))))
          (should (= (hash-table-count (org-tasksync-local-recorded)) 0))
          (let ((table (org-tasksync-test--recorded '(("t1" . tags) ("a" "b") "x")
                                                    '(("t1" . todo) nil)
                                                    '(("t1" . title) "T" "y"))))
            (org-tasksync-local-set-recorded table)
            (let ((back (org-tasksync-local-recorded)))
              (should (equal (gethash '("t1" . tags) back) '(("a" "b") "x")))
              (should (equal (gethash '("t1" . todo) back) '(nil)))
              (should (equal (gethash '("t1" . title) back) '("T" "y"))))))
      (delete-directory dir t))))

(provide 'org-tasksync-diff-test)
;;; org-tasksync-diff-test.el ends here
