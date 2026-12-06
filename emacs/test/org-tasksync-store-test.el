;;; org-tasksync-store-test.el --- Tests for the git store  -*- lexical-binding: t -*-

;;; Code:

(require 'ert)
(require 'org-tasksync-store)

(defvar org-tasksync-store-test--global-config "/dev/null"
  "The git config file the tests use as the global one; empty by default.")

(defun org-tasksync-store-test--env ()
  "Return the environment that isolates git from the machine's config."
  (list (concat "GIT_CONFIG_GLOBAL=" org-tasksync-store-test--global-config)
        "GIT_CONFIG_NOSYSTEM=1"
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
  "Run BODY with a bare repository and managed clones for devices a and b.
BINDINGS is (REMOTE A B STORE-A STORE-B), variables bound to the remote's
path, the clones' directories and the stores.  Git gets its identity from the
environment."
  (declare (indent 1))
  (pcase-let ((`(,remote ,a ,b ,sa ,sb) bindings))
    `(let* ((root (make-temp-file "org-tasksync-test" t))
            (process-environment (append (org-tasksync-store-test--env)
                                         process-environment))
            (org-tasksync-cache-directory (expand-file-name "cache/" root))
            (,remote (expand-file-name "remote.git" root)))
       (unwind-protect
           (progn
             (org-tasksync-store-test--git root "init" "--quiet" "--bare" "-b" "main" ,remote)
             (let* ((,sa (org-tasksync-store-open (list 'git ,remote) "a"))
                    (,sb (org-tasksync-store-open (list 'git ,remote) "b"))
                    (,a (org-tasksync-git-store-directory ,sa))
                    (,b (org-tasksync-git-store-directory ,sb)))
               ,@body))
         (delete-directory root t)))))

(ert-deftest org-tasksync-store-empty ()
  (org-tasksync-store-test--with (r a b sa sb)
    (should (null (car (org-tasksync-store-list sa))))))

(ert-deftest org-tasksync-store-shares-events ()
  (org-tasksync-store-test--with (r a b sa sb)
    (org-tasksync-store-add sa (list (org-tasksync-store-test--event 1 "a")))
    (should (equal (org-tasksync-store-test--ids (car (org-tasksync-store-list sb)))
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
      (should (null (car (org-tasksync-store-list sb))))
      (org-tasksync-store-add sa events)
      (should (= 1 (org-tasksync-store-test--commits a)))
      (should (equal (org-tasksync-store-test--ids (car (org-tasksync-store-list sb)))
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
    (car (org-tasksync-store-list sb))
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
    (should (equal (org-tasksync-store-test--ids (car (org-tasksync-store-list sa)))
                   '("id-0" "id-1" "id-2")))
    (should (equal (org-tasksync-store-test--ids (car (org-tasksync-store-list sb)))
                   '("id-0" "id-1" "id-2")))))

(ert-deftest org-tasksync-store-rewritten-history ()
  (org-tasksync-store-test--with (r a b sa sb)
    (org-tasksync-store-add sa (list (org-tasksync-store-test--event 1 "a")))
    (org-tasksync-store-add sa (list (org-tasksync-store-test--event 2 "a")))
    (car (org-tasksync-store-list sb))
    (let ((head (org-tasksync-store-test--git b "rev-parse" "HEAD")))
      (org-tasksync-store-test--git a "reset" "--quiet" "--hard" "HEAD~1")
      (org-tasksync-store-test--git a "push" "--quiet" "--force" "origin" "main")
      (let ((err (should-error (car (org-tasksync-store-list sb))
                               :type 'org-tasksync-store-rewritten)))
        (should (string-match-p "a\\.jsonl" (cadr err))))
      (should (equal head (org-tasksync-store-test--git b "rev-parse" "HEAD")))
      (should (equal (org-tasksync-store-test--ids
                      (org-tasksync-store--events-at sb (org-tasksync-store--version sb)))
                     '("id-1" "id-2")))
      (should-error (car (org-tasksync-store-list sb))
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
        (should (equal (org-tasksync-store-test--ids (car (org-tasksync-store-list sb)))
                       '("id-1"))))
      (should (string-match-p "skipped 2" (car messages))))))

(ert-deftest org-tasksync-store-versions-name-store-states ()
  (org-tasksync-store-test--with (r a b sa sb)
    (should (null (cdr (org-tasksync-store-list sa))))
    (should (null (org-tasksync-store-at sa nil)))
    (let* ((v1 (org-tasksync-store-add sa (list (org-tasksync-store-test--event 1 "a"))))
           (v2 (org-tasksync-store-add sb (list (org-tasksync-store-test--event 2 "b")))))
      (should (stringp v1))
      (should-not (equal v1 v2))
      (should (equal (org-tasksync-store-test--ids (org-tasksync-store-at sb v1)) '("id-1")))
      (should (equal (org-tasksync-store-test--ids (org-tasksync-store-at sb v2))
                     '("id-1" "id-2")))
      (should (equal (org-tasksync-store-list sa) (cons (org-tasksync-store-at sa v2) v2)))
      (should (null (org-tasksync-store-at sa "0123456789abcdef")))
      (should (null (org-tasksync-store-at sa "--version"))))))

(ert-deftest org-tasksync-store-failed-push-leaves-no-local-commit ()
  (org-tasksync-store-test--with (r a b sa sb)
    (org-tasksync-store-add sa (list (org-tasksync-store-test--event 1 "a")))
    (cl-letf* ((orig (symbol-function 'org-tasksync-store--git))
               ((symbol-function 'org-tasksync-store--git)
                (lambda (store &rest args)
                  (if (equal (car args) "push")
                      (list 128 "" "fatal: unable to access remote")
                    (apply orig store args)))))
      (should-error (org-tasksync-store-add sa (list (org-tasksync-store-test--event 2 "a")))))
    (should (equal (org-tasksync-store-test--git a "rev-parse" "HEAD")
                   (org-tasksync-store-test--git a "rev-parse" "origin/main")))
    (should-not (string-match-p "id-2" (with-temp-buffer
                                         (insert-file-contents (expand-file-name "a.jsonl" a))
                                         (buffer-string))))))

(ert-deftest org-tasksync-store-failed-first-push-leaves-an-empty-clone ()
  (org-tasksync-store-test--with (r a b sa sb)
    (cl-letf* ((orig (symbol-function 'org-tasksync-store--git))
               ((symbol-function 'org-tasksync-store--git)
                (lambda (store &rest args)
                  (if (equal (car args) "push")
                      (list 128 "" "fatal: unable to access remote")
                    (apply orig store args)))))
      (should-error (org-tasksync-store-add sa (list (org-tasksync-store-test--event 1 "a")))))
    (should-not (file-exists-p (expand-file-name "a.jsonl" a)))
    (org-tasksync-store-add sa (list (org-tasksync-store-test--event 1 "a")))
    (should (equal (org-tasksync-store-test--ids (car (org-tasksync-store-list sb))) '("id-1")))))

(ert-deftest org-tasksync-store-open-clones-again-after-deletion ()
  (org-tasksync-store-test--with (r a b sa sb)
    (org-tasksync-store-add sa (list (org-tasksync-store-test--event 1 "a")))
    (delete-directory a t)
    (let ((again (org-tasksync-store-open (list 'git r) "a")))
      (should (equal (org-tasksync-git-store-directory again) a))
      (should (equal (org-tasksync-store-test--ids (car (org-tasksync-store-list again)))
                     '("id-1"))))))

(ert-deftest org-tasksync-store-clones-of-devices-do-not-collide ()
  (org-tasksync-store-test--with (r a b sa sb)
    (should-not (equal a b))
    (should (equal (file-name-directory (directory-file-name a))
                   (file-name-directory (directory-file-name b))))))

(defmacro org-tasksync-store-test--with-default-branch (branch &rest body)
  "Run BODY with a global git config that sets `init.defaultBranch' to BRANCH."
  (declare (indent 1))
  `(let* ((config (make-temp-file "org-tasksync-gitconfig"))
          (org-tasksync-store-test--global-config config))
     (unwind-protect
         (progn
           (with-temp-file config
             (insert (format "[init]\n\tdefaultBranch = %s\n" ,branch)))
           ,@body)
       (delete-file config))))

(ert-deftest org-tasksync-store-empty-remote-gets-main-whatever-the-global-config-says ()
  (org-tasksync-store-test--with-default-branch "master"
    (org-tasksync-store-test--with (r a b sa sb)
      (org-tasksync-store-add sa (list (org-tasksync-store-test--event 1 "a")))
      (should (equal (string-trim (org-tasksync-store-test--git r "rev-list" "--count" "main")) "1"))
      (should-not (string-match-p "master" (org-tasksync-store-test--git r "branch" "--list")))
      (should (equal (org-tasksync-store-test--ids (car (org-tasksync-store-list sb))) '("id-1")))
      (org-tasksync-store-add sb (list (org-tasksync-store-test--event 2 "b")))
      (should (equal (org-tasksync-store-test--ids (car (org-tasksync-store-list sa)))
                     '("id-1" "id-2"))))))

(ert-deftest org-tasksync-store-empty-remote-with-master-head-gets-main ()
  (org-tasksync-store-test--with (r a b sa sb)
    (let ((empty (expand-file-name "empty.git" root)))
      (org-tasksync-store-test--git root "init" "--quiet" "--bare" "-b" "main" empty)
      (org-tasksync-store-test--git empty "symbolic-ref" "HEAD" "refs/heads/master")
      (let ((one (org-tasksync-store-open (list 'git empty) "c"))
            (two (org-tasksync-store-open (list 'git empty) "d")))
        (org-tasksync-store-add one (list (org-tasksync-store-test--event 1 "c")))
        (should (equal (string-trim (org-tasksync-store-test--git empty "rev-list" "--count" "main")) "1"))
        (should-not (string-match-p "master" (org-tasksync-store-test--git empty "branch" "--list")))
        (should (equal (org-tasksync-store-test--ids (car (org-tasksync-store-list two))) '("id-1")))))))

(ert-deftest org-tasksync-store-uses-the-remotes-default-branch ()
  (org-tasksync-store-test--with-default-branch "master"
    (org-tasksync-store-test--with (r a b sa sb)
      (let ((other (expand-file-name "trunk.git" root))
            (work (expand-file-name "work" root)))
        (org-tasksync-store-test--git root "init" "--quiet" "--bare" "-b" "trunk" other)
        (org-tasksync-store-test--git root "clone" "--quiet" other work)
        (org-tasksync-store-test--git work "commit" "--quiet" "--allow-empty" "-m" "first")
        (org-tasksync-store-test--git work "push" "--quiet" "origin" "trunk")
        (let ((store (org-tasksync-store-open (list 'git other) "c")))
          (org-tasksync-store-add store (list (org-tasksync-store-test--event 1 "c")))
          (should (equal (string-trim (org-tasksync-store-test--git other "rev-list" "--count" "trunk")) "2"))
          (should-not (string-match-p "main\\|master" (org-tasksync-store-test--git other "branch" "--list"))))))))

(provide 'org-tasksync-store-test)
;;; org-tasksync-store-test.el ends here
