;;; org-tasksync-store-test.el --- Tests for the git store  -*- lexical-binding: t -*-

;;; Code:

(require 'ert)
(require 'org-tasksync-store)

(defvar org-tasksync-store-test--env
  '("GIT_CONFIG_GLOBAL=/dev/null" "GIT_CONFIG_NOSYSTEM=1"
    "GIT_AUTHOR_NAME=t" "GIT_AUTHOR_EMAIL=t@example.com"
    "GIT_COMMITTER_NAME=t" "GIT_COMMITTER_EMAIL=t@example.com"))

(defun org-tasksync-store-test--git (dir &rest args)
  "Run git with ARGS in DIR and return stdout; fail the test on error."
  (let ((default-directory (file-name-as-directory dir)))
    (with-temp-buffer
      (unless (eq 0 (apply #'process-file "git" nil t nil args))
        (error "git %s: %s" args (buffer-string)))
      (buffer-string))))

(defun org-tasksync-store-test--commits (dir)
  "Return the number of commits in the clone DIR."
  (string-to-number
   (org-tasksync-store-test--git dir "rev-list" "--count" "HEAD")))

(defun org-tasksync-store-test--event (n device)
  "Return a valid event numbered N written by DEVICE."
  (org-tasksync-event-read
   (format "{\"id\":\"id-%s\",\"task\":\"t\",\"field\":\"title\",\"value\":\"v%s\",\"replaces\":[],\"at\":\"2026-12-06T01:15:00.%03dZ\",\"device\":\"%s\"}"
           n n n device)))

(defun org-tasksync-store-test--ids (events)
  "Return the sorted IDs of EVENTS."
  (sort (mapcar #'org-tasksync-event-id events) #'string<))

(defmacro org-tasksync-store-test--with (bindings &rest body)
  "Run BODY with a bare repository and clones for devices a and b.
BINDINGS is (REMOTE A B STORE-A STORE-B), variables bound to the paths and
stores.  Git gets its identity from the environment."
  (declare (indent 1))
  (pcase-let ((`(,remote ,a ,b ,sa ,sb) bindings))
    `(let* ((root (make-temp-file "org-tasksync-test" t))
            (process-environment (append org-tasksync-store-test--env
                                         process-environment))
            (,remote (expand-file-name "remote.git" root))
            (,a (expand-file-name "a" root))
            (,b (expand-file-name "b" root)))
       (unwind-protect
           (progn
             (org-tasksync-store-test--git root "init" "--quiet" "--bare" "-b" "main" ,remote)
             (org-tasksync-store-test--git root "clone" "--quiet" ,remote ,a)
             (org-tasksync-store-test--git root "clone" "--quiet" ,remote ,b)
             (let ((,sa (org-tasksync-git-store-create :directory ,a :device "a"))
                   (,sb (org-tasksync-git-store-create :directory ,b :device "b")))
               ,@body))
         (delete-directory root t)))))

(ert-deftest org-tasksync-store-empty ()
  (org-tasksync-store-test--with (r a b sa sb)
    (should (null (org-tasksync-store-list sa)))))

(ert-deftest org-tasksync-store-shares-events ()
  (org-tasksync-store-test--with (r a b sa sb)
    (org-tasksync-store-add sa (list (org-tasksync-store-test--event 1 "a")))
    (should (equal (org-tasksync-store-test--ids (org-tasksync-store-list sb))
                   '("id-1")))))

(ert-deftest org-tasksync-store-add-twice ()
  (org-tasksync-store-test--with (r a b sa sb)
    (let ((events (list (org-tasksync-store-test--event 1 "a")
                        (org-tasksync-store-test--event 2 "a"))))
      (org-tasksync-store-add sa events)
      (org-tasksync-store-add sa events)
      (should (= 1 (org-tasksync-store-test--commits a)))
      (should (= 2 (length (split-string
                            (with-temp-buffer
                              (insert-file-contents (expand-file-name "a.jsonl" a))
                              (buffer-string))
                            "\n" t)))))))

(ert-deftest org-tasksync-store-add-retries-failed-push ()
  (org-tasksync-store-test--with (r a b sa sb)
    (let ((events (list (org-tasksync-store-test--event 1 "a"))))
      (cl-letf* ((orig (symbol-function 'org-tasksync-store--git))
                 ((symbol-function 'org-tasksync-store--git)
                  (lambda (store &rest args)
                    (if (equal (car args) "push")
                        (list 128 "" "fatal: unable to access remote")
                      (apply orig store args)))))
        (should-error (org-tasksync-store-add sa events)))
      (should (null (org-tasksync-store-list sb)))
      (org-tasksync-store-add sa events)
      (should (= 1 (org-tasksync-store-test--commits a)))
      (should (equal (org-tasksync-store-test--ids (org-tasksync-store-list sb))
                     '("id-1"))))))

(ert-deftest org-tasksync-store-add-nothing-new-does-nothing ()
  (org-tasksync-store-test--with (r a b sa sb)
    (let ((events (list (org-tasksync-store-test--event 1 "a")))
          (pushes 0))
      (org-tasksync-store-add sa events)
      (cl-letf* ((orig (symbol-function 'org-tasksync-store--git))
                 ((symbol-function 'org-tasksync-store--git)
                  (lambda (store &rest args)
                    (when (member (car args) '("push" "commit")) (cl-incf pushes))
                    (apply orig store args))))
        (org-tasksync-store-add sa events)
        (org-tasksync-store-add sa nil))
      (should (= 0 pushes)))))

(ert-deftest org-tasksync-store-concurrent-adds ()
  (org-tasksync-store-test--with (r a b sa sb)
    (org-tasksync-store-add sa (list (org-tasksync-store-test--event 0 "a")))
    (org-tasksync-store-list sb)
    (let ((org-tasksync-store--push-attempts 5))
      ;; B commits locally first, then A pushes, then B's push is rejected.
      (cl-letf* ((orig (symbol-function 'org-tasksync-store--push))
                 (raced nil)
                 ((symbol-function 'org-tasksync-store--push)
                  (lambda (store branch)
                    (unless raced
                      (setq raced t)
                      (org-tasksync-store-add
                       sa (list (org-tasksync-store-test--event 1 "a"))))
                    (funcall orig store branch))))
        (org-tasksync-store-add sb (list (org-tasksync-store-test--event 2 "b")))))
    (should (equal (org-tasksync-store-test--ids (org-tasksync-store-list sa))
                   '("id-0" "id-1" "id-2")))
    (should (equal (org-tasksync-store-test--ids (org-tasksync-store-list sb))
                   '("id-0" "id-1" "id-2")))))

(ert-deftest org-tasksync-store-rewritten-history ()
  (org-tasksync-store-test--with (r a b sa sb)
    (org-tasksync-store-add sa (list (org-tasksync-store-test--event 1 "a")))
    (org-tasksync-store-add sa (list (org-tasksync-store-test--event 2 "a")))
    (org-tasksync-store-list sb)
    (let ((head (org-tasksync-store-test--git b "rev-parse" "HEAD")))
      (org-tasksync-store-test--git a "reset" "--quiet" "--hard" "HEAD~1")
      (org-tasksync-store-test--git a "push" "--quiet" "--force" "origin" "main")
      (let ((err (should-error (org-tasksync-store-list sb)
                               :type 'org-tasksync-store-rewritten)))
        (should (string-match-p "a\\.jsonl" (cadr err))))
      (should (equal head (org-tasksync-store-test--git b "rev-parse" "HEAD")))
      (should (equal (org-tasksync-store-test--ids
                      (org-tasksync-store--read-events sb))
                     '("id-1" "id-2")))
      (should-error (org-tasksync-store-list sb)
                    :type 'org-tasksync-store-rewritten))))

(ert-deftest org-tasksync-store-skips-unreadable-lines ()
  (org-tasksync-store-test--with (r a b sa sb)
    (org-tasksync-store-add sa (list (org-tasksync-store-test--event 1 "a")))
    (with-temp-buffer
      (insert "not json\n{\"id\":\"x\",\"field\":\"from-the-future\"}\n")
      (append-to-file nil nil (expand-file-name "a.jsonl" a)))
    (org-tasksync-store-test--git a "commit" "--quiet" "-am" "bad lines")
    (org-tasksync-store-test--git a "push" "--quiet" "origin" "main")
    (let (messages)
      (cl-letf (((symbol-function 'message)
                 (lambda (fmt &rest args) (push (apply #'format fmt args) messages))))
        (should (equal (org-tasksync-store-test--ids (org-tasksync-store-list sb))
                       '("id-1"))))
      (should (string-match-p "skipped 2" (car messages))))))

(provide 'org-tasksync-store-test)
;;; org-tasksync-store-test.el ends here
