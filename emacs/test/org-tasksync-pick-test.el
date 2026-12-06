;;; org-tasksync-pick-test.el --- Tests for picking, and the shared vectors  -*- lexical-binding: t -*-

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'org-tasksync-pick)

(defconst org-tasksync-test--vectors-dir
  (expand-file-name "../../spec/vectors/"
                    (file-name-directory (or load-file-name buffer-file-name))))

(defun org-tasksync-test--read-vector (file)
  "Return (EVENTS . EXPECTED) from the vector FILE.
Expected values are decoded like event values: null and false are nil."
  (let* ((json (with-temp-buffer
                 (insert-file-contents file)
                 (json-parse-string (buffer-string) :object-type 'alist
                                    :null-object :null :false-object :false
                                    :array-type 'array)))
         (events (mapcar (lambda (e) (org-tasksync-event-read (json-serialize e)))
                         (alist-get 'events json)))
         (expected (with-temp-buffer
                     (insert-file-contents file)
                     (alist-get 'expected
                                (json-parse-string (buffer-string) :object-type 'alist
                                                   :null-object nil :false-object nil
                                                   :array-type 'list)))))
    (cons events expected)))

(defun org-tasksync-test--results (events)
  "Return a sorted list of ((TASK . FIELD) SHOWN CONFLICT OTHERS) for EVENTS."
  (let (rows)
    (maphash (lambda (key picked)
               (push (list key
                           (org-tasksync-event-value (car picked))
                           (and (org-tasksync-conflict-p picked) t)
                           (mapcar #'org-tasksync-event-value (cdr picked)))
                     rows))
             (org-tasksync-pick events))
    (sort rows (lambda (a b) (string< (format "%S" (car a)) (format "%S" (car b)))))))

(defun org-tasksync-test--expected-rows (expected)
  "Return EXPECTED, from a vector, in the shape of `org-tasksync-test--results'."
  (let ((rows (mapcar (lambda (x)
                        (list (cons (alist-get 'task x)
                                    (intern (alist-get 'field x)))
                              (alist-get 'shown x)
                              (and (alist-get 'conflict x) t)
                              (alist-get 'others x)))
                      expected)))
    (sort rows (lambda (a b) (string< (format "%S" (car a)) (format "%S" (car b)))))))

(defun org-tasksync-test--shuffle (list seed)
  "Return LIST in an order that depends only on SEED."
  (let* ((v (vconcat list)) (n (length v)) (state seed))
    (cl-loop for i from (1- n) downto 1
             do (setq state (mod (+ (* state 1103515245) 12345) 2147483648))
             (cl-rotatef (aref v i) (aref v (mod (ash state -8) (1+ i)))))
    (append v nil)))

(ert-deftest org-tasksync-vectors-match-in-every-arrival-order ()
  (let ((files (directory-files org-tasksync-test--vectors-dir t "\\.json\\'")))
    (should (>= (length files) 9))
    (dolist (file files)
      (let* ((vec (org-tasksync-test--read-vector file))
             (events (car vec))
             (want (org-tasksync-test--expected-rows (cdr vec))))
        (dolist (order (cons (reverse events)
                             (cons events
                                   (mapcar (lambda (s) (org-tasksync-test--shuffle events s))
                                           '(1 2 3 4 5 6 7 8)))))
          (should (equal (list file (org-tasksync-test--results order))
                         (list file want))))))))

(ert-deftest org-tasksync-picked-view-gives-shown-values-and-candidate-ids ()
  (let* ((vec (org-tasksync-test--read-vector
               (expand-file-name "conflict-later-at-shown.json"
                                 org-tasksync-test--vectors-dir)))
         (picked (org-tasksync-picked-view (car vec)))
         (task "6c1e0000-0000-4000-8000-000000000001"))
    (should (equal (gethash task (car picked)) '((title . "Buy soy milk"))))
    (should (equal (sort (copy-sequence (gethash (cons task 'title) (cdr picked))) #'string<)
                   '("00000000-0000-4000-8000-000000000002"
                     "00000000-0000-4000-8000-000000000003")))))

(ert-deftest org-tasksync-duplicate-events-count-once ()
  (let* ((vec (org-tasksync-test--read-vector
               (expand-file-name "one-edit.json" org-tasksync-test--vectors-dir)))
         (events (append (car vec) (car vec))))
    (should (equal (org-tasksync-test--results events)
                   (org-tasksync-test--expected-rows (cdr vec))))))

(defun org-tasksync-test--ev (id field value at &optional replaces)
  "Return an event with ID for FIELD of task t1, made at AT on device dev-ID."
  (org-tasksync-event-create :id id :task "t1" :field field :value value
                             :replaces replaces :at at :device (concat "dev-" id)))

(ert-deftest org-tasksync-conflicts-lists-the-other-values-of-conflicting-fields ()
  (let* ((table (org-tasksync-conflicts
                 (list (org-tasksync-test--ev "a" 'title "A" "2026-12-06T01:00:00.000Z")
                       (org-tasksync-test--ev "b" 'title "B" "2026-12-06T02:00:00.000Z")
                       (org-tasksync-test--ev "c" 'todo "TODO" "2026-12-06T01:00:00.000Z"))))
         (items (gethash "t1" table)))
    (should (equal (mapcar #'car items) '(title)))
    (should (equal (mapcar #'org-tasksync-event-id (cdar items)) '("a")))))

(ert-deftest org-tasksync-conflicts-ignores-candidates-with-the-same-value ()
  (should (= 0 (hash-table-count
                (org-tasksync-conflicts
                 (list (org-tasksync-test--ev "a" 'title "A" "2026-12-06T01:00:00.000Z")
                       (org-tasksync-test--ev "b" 'title "A" "2026-12-06T02:00:00.000Z")))))))

(defconst org-tasksync-test--loop-task-a "6c1e0000-0000-4000-8000-000000000001")

(ert-deftest org-tasksync-loop-sets-aside-the-newest-move-and-keeps-it-as-a-conflict ()
  (let* ((events (car (org-tasksync-test--read-vector
                       (expand-file-name "loop-two-tasks.json" org-tasksync-test--vectors-dir))))
         (aside (org-tasksync-set-aside events))
         (picked (org-tasksync-picked-view events))
         (key (cons org-tasksync-test--loop-task-a 'parent)))
    (should (equal (mapcar #'org-tasksync-event-id aside)
                   '("00000000-0000-4000-8000-000000000003")))
    (should (equal (gethash org-tasksync-test--loop-task-a (car picked))
                   '((parent . "file:inbox.org"))))
    (should (equal (gethash key (cdr picked)) '("00000000-0000-4000-8000-000000000003")))
    (should (equal (mapcar #'org-tasksync-event-id
                           (cdar (gethash org-tasksync-test--loop-task-a
                                          (org-tasksync-conflicts events))))
                   '("00000000-0000-4000-8000-000000000003")))))

(provide 'org-tasksync-pick-test)
;;; org-tasksync-pick-test.el ends here
