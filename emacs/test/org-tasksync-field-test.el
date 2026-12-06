;;; org-tasksync-field-test.el --- Tests for the field registry  -*- lexical-binding: t -*-

;;; Code:

(require 'ert)
(require 'org-tasksync-field)

(ert-deftest org-tasksync-field-registry-lists-design-fields ()
  (should (equal (mapcar #'org-tasksync-field-symbol org-tasksync-fields)
                 '(title body todo priority tags scheduled deadline parent archived))))

(ert-deftest org-tasksync-field-get-finds-and-misses ()
  (should (eq (org-tasksync-field-symbol (org-tasksync-field-get 'tags)) 'tags))
  (should-not (org-tasksync-field-get 'nope)))

(ert-deftest org-tasksync-field-empty-forms ()
  (should (eq (org-tasksync-field-empty (org-tasksync-field-get 'todo)) :null))
  (should (eq (org-tasksync-field-empty (org-tasksync-field-get 'archived)) :false))
  (should (equal (org-tasksync-field-empty (org-tasksync-field-get 'tags)) [])))

(ert-deftest org-tasksync-field-type-checks ()
  (let ((ok (lambda (f v) (funcall (org-tasksync-field-valid-p (org-tasksync-field-get f)) v))))
    (should (funcall ok 'title "x"))
    (should-not (funcall ok 'title nil))
    (should (funcall ok 'todo nil))
    (should-not (funcall ok 'todo 3))
    (should (funcall ok 'priority "B"))
    (should-not (funcall ok 'priority "D"))
    (should (funcall ok 'tags '("a" "b")))
    (should-not (funcall ok 'tags '("a" 1)))
    (should (funcall ok 'archived t))
    (should-not (funcall ok 'archived "yes"))))

(provide 'org-tasksync-field-test)
;;; org-tasksync-field-test.el ends here
