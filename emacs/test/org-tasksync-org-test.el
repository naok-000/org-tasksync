;;; org-tasksync-org-test.el --- Tests for the Org adapter  -*- lexical-binding: t -*-

;;; Code:

(require 'ert)
(require 'org-tasksync-org)

(defconst org-tasksync-test--sample
  "* Projects :work:
:PROPERTIES:
:ID: p1
:END:
Intro text
** TODO [#A] Write report :urgent:draft:
SCHEDULED: <2026-12-07 Mon 09:00> DEADLINE: <2026-12-10 Thu>
:PROPERTIES:
:ID: r1
:END:
:LOGBOOK:
- State \"TODO\" from \"\" [2026-12-06 Sun 10:00]
:END:
Two pages
please
*** DONE Review
:PROPERTIES:
:ID: v1
:END:
* Plain
:PROPERTIES:
:ID: n1
:END:
"
  "A sample org file with every kind of field.")

(defmacro org-tasksync-test--with-files (bindings &rest body)
  "Run BODY with each (VAR CONTENT) in BINDINGS as a file in a temp directory.
`dir' is bound to the directory, which `org-directory' and `org-agenda-files' also name."
  (declare (indent 1))
  `(let* ((dir (file-name-as-directory (make-temp-file "tasksync" t)))
          (org-directory dir)
          (org-agenda-files (list dir))
          (org-tags-column 0)
          ,@(mapcar (lambda (b) `(,(car b) (expand-file-name ,(format "%s.org" (car b)) dir)))
                    bindings))
     (unwind-protect
         (progn
           ,@(mapcar (lambda (b) `(write-region ,(cadr b) nil ,(car b) nil 'silent)) bindings)
           ,@body)
       (dolist (b (buffer-list))
         (when (and (buffer-file-name b) (string-prefix-p dir (buffer-file-name b)))
           (with-current-buffer b (set-buffer-modified-p nil))
           (kill-buffer b)))
       (delete-directory dir t))))

(defun org-tasksync-test--slurp (file)
  "Return the contents of FILE."
  (with-temp-buffer (insert-file-contents file) (buffer-string)))

(defun org-tasksync-test--field (view id field)
  "Return FIELD of task ID in VIEW."
  (cdr (assq field (gethash id view))))

(ert-deftest org-tasksync-org-read-sample ()
  (org-tasksync-test--with-files ((a org-tasksync-test--sample))
    (let ((view (car (org-tasksync-org-read (list a)))))
      (should (= (hash-table-count view) 4))
      (should (equal (gethash "r1" view)
                     '((title . "Write report") (body . "Two pages\nplease\n")
                       (todo . "TODO") (priority . "A") (tags "draft" "urgent")
                       (scheduled . "<2026-12-07 Mon 09:00>")
                       (deadline . "<2026-12-10 Thu>")
                       (parent . "p1") (archived))))
      (should (equal (gethash "v1" view)
                     '((title . "Review") (body . "") (todo . "DONE") (priority)
                       (tags) (scheduled) (deadline) (parent . "r1") (archived))))
      (should (equal (org-tasksync-test--field view "p1" 'body) "Intro text\n"))
      (should (equal (org-tasksync-test--field view "p1" 'parent) "file:a.org"))
      (should (equal (org-tasksync-test--field view "p1" 'tags) '("work")))
      (should-not (org-tasksync-test--field view "n1" 'todo))
      (should (equal (org-tasksync-test--field view "n1" 'parent) "file:a.org")))))

(ert-deftest org-tasksync-org-read-gives-ids-and-saves ()
  (org-tasksync-test--with-files ((a "* One\n** Two\n"))
    (let ((view (car (org-tasksync-org-read (list a)))))
      (should (= (hash-table-count view) 2))
      (should (string-match-p "^\\* One\n:PROPERTIES:\n:ID: +[0-9a-f-]+\n:END:\n\\*\\* Two\n"
                              (org-tasksync-test--slurp a)))
      (should-not (buffer-modified-p (find-buffer-visiting a)))
      (let ((child (cl-find "Two" (hash-table-keys view)
                            :key (lambda (id) (org-tasksync-test--field view id 'title))
                            :test #'equal)))
        (should (equal (org-tasksync-test--field view child 'parent)
                       (cl-find "One" (hash-table-keys view)
                                :key (lambda (id) (org-tasksync-test--field view id 'title))
                                :test #'equal)))))))

(ert-deftest org-tasksync-org-read-leaves-modified-buffer-unsaved ()
  (org-tasksync-test--with-files ((a "* One\n"))
    (with-current-buffer (find-file-noselect a)
      (goto-char (point-max)) (insert "* Two\n"))
    (car (org-tasksync-org-read (list a)))
    (should (buffer-modified-p (find-buffer-visiting a)))
    (should (equal (org-tasksync-test--slurp a) "* One\n"))))

(ert-deftest org-tasksync-org-write-of-read-view-changes-nothing ()
  (org-tasksync-test--with-files ((a org-tasksync-test--sample))
    (org-tasksync-org-write (list a) (car (org-tasksync-org-read (list a))) nil)
    (should (equal (org-tasksync-test--slurp a) org-tasksync-test--sample))))

(defun org-tasksync-test--write-field (id field value)
  "Write VALUE to FIELD of task ID in the sample file and return the new text."
  (org-tasksync-test--with-files ((a org-tasksync-test--sample))
    (let ((view (car (org-tasksync-org-read (list a)))))
      (setf (alist-get field (gethash id view)) value)
      (org-tasksync-org-write (list a) view nil)
      (org-tasksync-test--slurp a))))

(ert-deftest org-tasksync-org-write-each-field ()
  (progn
    (should (string-match-p "^\\*\\* TODO \\[#A\\] New name :urgent:draft:$"
                            (org-tasksync-test--write-field "r1" 'title "New name")))
    (should (string-match-p "^\\*\\* DONE \\[#A\\] Write report"
                            (org-tasksync-test--write-field "r1" 'todo "DONE")))
    (should (string-match-p "^\\*\\* \\[#A\\] Write report"
                            (org-tasksync-test--write-field "r1" 'todo nil)))
    (should (string-match-p "^\\*\\* TODO \\[#C\\] Write report"
                            (org-tasksync-test--write-field "r1" 'priority "C")))
    (should (string-match-p "^\\*\\* TODO Write report :urgent:draft:$"
                            (org-tasksync-test--write-field "r1" 'priority nil)))
    (should (string-match-p "^\\*\\* TODO \\[#A\\] Write report$"
                            (org-tasksync-test--write-field "r1" 'tags nil)))
    (should (string-match-p "^\\*\\* TODO \\[#A\\] Write report :a:b:$"
                            (org-tasksync-test--write-field "r1" 'tags '("b" "a"))))
    (should (string-match-p "^SCHEDULED: <2026-12-08 Tue> DEADLINE: <2026-12-10 Thu>$"
                            (org-tasksync-test--write-field "r1" 'scheduled "<2026-12-08 Tue>")))
    (should (string-match-p "^SCHEDULED: <2026-12-07 Mon 09:00>$"
                            (org-tasksync-test--write-field "r1" 'deadline nil)))
    (should-not (string-match-p "SCHEDULED: <2026-12-07"
                                (org-tasksync-test--write-field "r1" 'scheduled nil)))
    (should (string-match-p "^\\*\\*\\* DONE Review\nSCHEDULED: <2026-12-09 Wed>\n:PROPERTIES:"
                            (org-tasksync-test--write-field "v1" 'scheduled "<2026-12-09 Wed>")))
    (should (string-match-p "^\\* Plain\n:PROPERTIES:\n:ID: n1\n:END:\nHello\n"
                            (org-tasksync-test--write-field "n1" 'body "Hello\n")))))

(ert-deftest org-tasksync-org-write-removing-only-planning-item-drops-the-line ()
  (org-tasksync-test--with-files ((a "* T\nSCHEDULED: <2026-12-07 Mon>\n:PROPERTIES:\n:ID: x\n:END:\n"))
    (let ((view (car (org-tasksync-org-read (list a)))))
      (setf (alist-get 'scheduled (gethash "x" view)) nil)
      (org-tasksync-org-write (list a) view nil)
      (should (equal (org-tasksync-test--slurp a) "* T\n:PROPERTIES:\n:ID: x\n:END:\n")))))

(ert-deftest org-tasksync-org-logbook-survives-body-write ()
  (let ((text (org-tasksync-test--write-field "r1" 'body "Changed\n")))
    (should (string-match-p ":LOGBOOK:\n- State \"TODO\" from" text))
    (should (string-match-p ":END:\nChanged\n\\*\\*\\* DONE" text))
    (should-not (string-match-p "Two pages" text)))
  (org-tasksync-test--with-files ((a org-tasksync-test--sample))
    (should-not (string-match-p "LOGBOOK"
                                (org-tasksync-test--field (car (org-tasksync-org-read (list a)))
                                                          "r1" 'body)))))

(ert-deftest org-tasksync-org-write-does-not-log-state-changes ()
  (let* ((org-log-done 'time) (org-log-into-drawer t) (ran nil)
         (hook (lambda () (setq ran t))))
    (add-hook 'org-after-todo-state-change-hook hook)
    (unwind-protect
        (let ((text (org-tasksync-test--write-field "r1" 'todo "DONE")))
          (should-not ran)
          (should-not (string-match-p "CLOSED" text))
          (should (= (length (split-string text "- State")) 2)))
      (remove-hook 'org-after-todo-state-change-hook hook))))

(ert-deftest org-tasksync-org-write-inserts-new-tasks ()
  (org-tasksync-test--with-files ((a org-tasksync-test--sample))
    (let ((view (car (org-tasksync-org-read (list a)))))
      (puthash "c2" '((title . "Child B") (todo . "TODO") (tags "x") (body . "Text\n")
                      (parent . "c1") (archived))
               view)
      (puthash "c1" '((title . "Child A") (parent . "p1") (priority . "B")) view)
      (puthash "top" '((title . "Last") (parent . "file:a.org") (scheduled . "<2026-12-11 Fri>"))
               view)
      (org-tasksync-org-write (list a) view nil)
      (should (equal (org-tasksync-test--slurp a)
                     (concat
                      (substring org-tasksync-test--sample 0
                                 (string-match "\\* Plain" org-tasksync-test--sample))
                      "** [#B] Child A\n:PROPERTIES:\n:ID:       c1\n:END:\n"
                      "*** TODO Child B :x:\n:PROPERTIES:\n:ID:       c2\n:END:\nText\n"
                      (substring org-tasksync-test--sample
                                 (string-match "\\* Plain" org-tasksync-test--sample))
                      "* Last\nSCHEDULED: <2026-12-11 Fri>\n:PROPERTIES:\n:ID:       top\n:END:\n"))))))

(ert-deftest org-tasksync-org-write-does-not-insert-archived-tasks ()
  (org-tasksync-test--with-files ((a "* One\n:PROPERTIES:\n:ID: o\n:END:\n"))
    (let ((view (car (org-tasksync-org-read (list a)))))
      (puthash "n" '((title . "Gone") (parent . "file:a.org") (archived . t)) view)
      (org-tasksync-org-write (list a) view nil)
      (should (equal (org-tasksync-test--slurp a) "* One\n:PROPERTIES:\n:ID: o\n:END:\n")))))

(ert-deftest org-tasksync-org-files-skips-agenda-files-outside-org-directory ()
  (org-tasksync-test--with-files ((a "* A\n"))
    (let* ((other (make-temp-file "tasksync-other" t))
           (c (expand-file-name "c.org" other))
           (org-agenda-files (list a c))
           messages)
      (unwind-protect
          (progn
            (write-region "* C\n" nil c nil 'silent)
            (cl-letf (((symbol-function 'message)
                       (lambda (fmt &rest args) (push (apply #'format fmt args) messages))))
              (should (equal (org-tasksync-org-files) (list a))))
            (should (= (length messages) 1))
            (should (string-match-p "c\\.org" (car messages))))
        (delete-directory other t)))))

(ert-deftest org-tasksync-org-write-nested-top-level-parent ()
  (org-tasksync-test--with-files ((a "* One\n:PROPERTIES:\n:ID: o\n:END:\n"))
    (let ((view (car (org-tasksync-org-read (list a)))))
      (puthash "n" '((title . "Deep") (parent . "file:work/projects.org")) view)
      (org-tasksync-org-write (list a (expand-file-name "work/projects.org" dir)) view nil)
      (should (equal (org-tasksync-test--slurp (expand-file-name "work/projects.org" dir))
                     "* Deep\n:PROPERTIES:\n:ID:       n\n:END:\n"))
      (should (equal (cdr (assq 'parent (gethash "n" (car (org-tasksync-org-read
                                                           (list (expand-file-name "work/projects.org" dir)))))))
                     "file:work/projects.org")))))

(ert-deftest org-tasksync-org-files-lists-org-files-of-the-directory ()
  (org-tasksync-test--with-files ((a "* A\n") (b "* B\n"))
    (make-directory (expand-file-name "sub" dir))
    (write-region "* C\n" nil (expand-file-name "sub/c.org" dir) nil 'silent)
    (write-region "x" nil (expand-file-name "notes.txt" dir) nil 'silent)
    (should (equal (sort (org-tasksync-org-files) #'string<) (list a b)))))

(ert-deftest org-tasksync-org-write-creates-missing-file-for-top-level-parent ()
  (org-tasksync-test--with-files ((a "* One\n:PROPERTIES:\n:ID: o\n:END:\n"))
    (let ((view (car (org-tasksync-org-read (list a)))))
      (puthash "n" '((title . "Fresh") (parent . "file:new.org")) view)
      (org-tasksync-org-write (list a (expand-file-name "new.org" dir)) view nil)
      (should (equal (org-tasksync-test--slurp (expand-file-name "new.org" dir))
                     "* Fresh\n:PROPERTIES:\n:ID:       n\n:END:\n")))))

(ert-deftest org-tasksync-org-write-inserts-only-into-given-files ()
  (org-tasksync-test--with-files ((a "* One\n:PROPERTIES:\n:ID: o\n:END:\n"))
    (let ((view (car (org-tasksync-org-read (list a)))))
      (puthash "n" '((title . "Elsewhere") (parent . "file:other.org")) view)
      (puthash "m" '((title . "Child") (parent . "n")) view)
      (org-tasksync-org-write (list a) view nil)
      (should-not (file-exists-p (expand-file-name "other.org" dir)))
      (should (equal (org-tasksync-test--slurp a) "* One\n:PROPERTIES:\n:ID: o\n:END:\n")))))

(defconst org-tasksync-test--moves
  "* A
:PROPERTIES:
:ID: a
:END:
* B :t:
SCHEDULED: <2026-12-07 Mon>
:PROPERTIES:
:ID: b
:END:
Body
:LOGBOOK:
- State \"TODO\" from \"\" [2026-12-06 Sun 10:00]
:END:
** Kid
:PROPERTIES:
:ID: k
:END:
*** Grandkid
:PROPERTIES:
:ID: g
:END:
* C
:PROPERTIES:
:ID: c
:END:
"
  "A file for the tests that move headings.")

(defconst org-tasksync-test--b-subtree
  "* B :t:
SCHEDULED: <2026-12-07 Mon>
:PROPERTIES:
:ID: b
:END:
Body
:LOGBOOK:
- State \"TODO\" from \"\" [2026-12-06 Sun 10:00]
:END:
** Kid
:PROPERTIES:
:ID: k
:END:
*** Grandkid
:PROPERTIES:
:ID: g
:END:
")

(defun org-tasksync-test--move (id parent &optional extra)
  "Move task ID under PARENT in a file of the moves sample; return the text.
EXTRA is a list of (ID . PARENT) pairs added to the view as tasks whose
fields are only a parent."
  (org-tasksync-test--with-files ((a org-tasksync-test--moves))
    (let* ((view (car (org-tasksync-org-read (list a)))))
      (setf (alist-get 'parent (gethash id view)) parent)
      (dolist (e extra) (puthash (car e) `((parent . ,(cdr e))) view))
      (org-tasksync-org-write (list a) view nil)
      (org-tasksync-test--slurp a))))

(ert-deftest org-tasksync-org-write-moves-a-subtree-under-another-heading ()
  (let ((moved (org-tasksync-test--move "b" "a")))
    (should (equal moved
                   (concat (substring org-tasksync-test--moves 0
                                      (string-match "\\* B" org-tasksync-test--moves))
                           (replace-regexp-in-string
                            "^\\*" "**" org-tasksync-test--b-subtree)
                           (substring org-tasksync-test--moves
                                      (string-match "\\* C" org-tasksync-test--moves)))))))

(ert-deftest org-tasksync-org-write-moves-a-child-to-top-level-at-the-end ()
  (let ((moved (org-tasksync-test--move "k" "file:a.org")))
    (should (equal moved
                   (concat (replace-regexp-in-string
                            "\\*\\* Kid\n:PROPERTIES:\n:ID: k\n:END:\n\\*\\*\\* Grandkid\n:PROPERTIES:\n:ID: g\n:END:\n" ""
                            org-tasksync-test--moves)
                           "* Kid\n:PROPERTIES:\n:ID: k\n:END:\n** Grandkid\n:PROPERTIES:\n:ID: g\n:END:\n")))))

(ert-deftest org-tasksync-org-write-moves-a-subtree-to-another-file ()
  (org-tasksync-test--with-files ((a org-tasksync-test--moves) (b "* Other\n:PROPERTIES:\n:ID: o\n:END:\n"))
    (let ((view (car (org-tasksync-org-read (list a b)))))
      (setf (alist-get 'parent (gethash "b" view)) "file:b.org")
      (org-tasksync-org-write (list a b) view nil)
      (should (equal (org-tasksync-test--slurp b) (concat "* Other\n:PROPERTIES:\n:ID: o\n:END:\n"
                                                           org-tasksync-test--b-subtree)))
      (should-not (string-match-p "Body" (org-tasksync-test--slurp a)))
      (should (string-match-p "^\\* C" (org-tasksync-test--slurp a))))))

(ert-deftest org-tasksync-org-write-removes-a-subtree-whose-parent-is-in-no-synced-file ()
  (let ((moved (org-tasksync-test--move "b" "x" '(("x" . "file:elsewhere.org")))))
    (should (equal moved (concat (substring org-tasksync-test--moves 0
                                            (string-match "\\* B" org-tasksync-test--moves))
                                 (substring org-tasksync-test--moves
                                            (string-match "\\* C" org-tasksync-test--moves)))))
    (should (equal (org-tasksync-test--move "b" "file:elsewhere.org")
                   moved))))

;; The heading may hold LOGBOOK and CLOSED text that never syncs, so it must
;; not be removed on a guess.
(ert-deftest org-tasksync-org-write-leaves-a-heading-whose-parent-is-unknown ()
  (should (equal (org-tasksync-test--move "b" "no-such-task") org-tasksync-test--moves))
  (should (equal (org-tasksync-test--move "b" "x" '(("x" . "no-such-task")))
                 org-tasksync-test--moves)))

(ert-deftest org-tasksync-org-write-leaves-a-heading-whose-parent-would-be-its-own-descendant ()
  (should (equal (org-tasksync-test--move "b" "g") org-tasksync-test--moves))
  (should (equal (org-tasksync-test--move "b" "b") org-tasksync-test--moves)))

(ert-deftest org-tasksync-org-files-skips-backup-folders ()
  (org-tasksync-test--with-files ((a "* A\n"))
    (make-directory (expand-file-name "org-tasksync-backup-20261206T000000/sub" dir) t)
    (write-region "* Old\n" nil (expand-file-name "org-tasksync-backup-20261206T000000/sub/old.org" dir) nil 'silent)
    (let ((org-agenda-files (list dir (expand-file-name "org-tasksync-backup-20261206T000000/sub/old.org" dir))))
      (should (equal (org-tasksync-org-files) (list a))))))

(ert-deftest org-tasksync-org-read-gives-places ()
  (org-tasksync-test--with-files ((a "* A\n:PROPERTIES:\n:ID: x\n:END:\n")
                                  (b "* B\n:PROPERTIES:\n:ID: y\n:END:\n** C\n"))
    (let ((places (cadr (org-tasksync-org-read (list a b)))))
      (should (equal (gethash "x" places) "file:a.org"))
      (should (equal (gethash "y" places) "file:b.org"))
      (should (= (hash-table-count places) 3)))))

(ert-deftest org-tasksync-org-write-sets-the-version-line-at-the-top ()
  (org-tasksync-test--with-files ((a "* One\n:PROPERTIES:\n:ID: o\n:END:\nbody\n")
                                  (b "#+TITLE: B\n#+tasksync: old\n* Two\n"))
    (org-tasksync-org-write (list a b) (make-hash-table :test #'equal) "abc123")
    (should (equal (org-tasksync-test--slurp a)
                   "#+TASKSYNC: abc123\n* One\n:PROPERTIES:\n:ID: o\n:END:\nbody\n"))
    (should (equal (org-tasksync-test--slurp b) "#+TITLE: B\n#+TASKSYNC: abc123\n* Two\n"))
    (should (equal (org-tasksync-org-versions (list a b))
                   '(("file:a.org" . "abc123") ("file:b.org" . "abc123"))))
    (org-tasksync-org-write (list a b) (make-hash-table :test #'equal) "abc123")
    (should-not (buffer-modified-p (find-buffer-visiting a)))))

(ert-deftest org-tasksync-org-version-line-is-not-part-of-any-task ()
  (org-tasksync-test--with-files ((a "#+TASKSYNC: v1\n* One\n:PROPERTIES:\n:ID: o\n:END:\nbody\n#+TASKSYNC: not-a-version\n"))
    (let ((view (car (org-tasksync-org-read (list a)))))
      (should (= (hash-table-count view) 1))
      (should (equal (org-tasksync-test--field view "o" 'body)
                     "body\n#+TASKSYNC: not-a-version\n"))
      (should (equal (org-tasksync-test--field view "o" 'title) "One")))
    (should (equal (org-tasksync-org-versions (list a)) '(("file:a.org" . "v1"))))))

(ert-deftest org-tasksync-org-versions-skips-files-without-a-line ()
  (org-tasksync-test--with-files ((a "* One\n") (b "#+TASKSYNC:\n* Two\n"))
    (should-not (org-tasksync-org-versions (list a b (expand-file-name "none.org" dir))))))

(ert-deftest org-tasksync-org-snapshot-sees-disk-buffer-and-unsaved-changes ()
  (org-tasksync-test--with-files ((a "* One\n") (b "* Two\n"))
    (org-tasksync-org-read (list a b))
    (let ((snap (org-tasksync-org-snapshot (list a b))))
      (should (equal snap (org-tasksync-org-snapshot (list a b))))
      (write-region "* Other\n" nil b nil 'silent)
      (should-not (equal snap (org-tasksync-org-snapshot (list a b))))
      (should-not (equal snap (org-tasksync-org-snapshot (list a b))))))
  (org-tasksync-test--with-files ((a "* One\n"))
    (org-tasksync-org-read (list a))
    (let ((snap (org-tasksync-org-snapshot (list a))))
      (with-current-buffer (find-buffer-visiting a)
        (goto-char (point-max)) (insert "x"))
      (should-not (equal snap (org-tasksync-org-snapshot (list a)))))))


(ert-deftest org-tasksync-org-files-skips-archive-files-even-in-the-folder ()
  (org-tasksync-test--with-files ((a "* A\n") (archive "* Old\n"))
    (let ((org-archive-location "archive.org::"))
      (should (equal (org-tasksync-org-files) (list a))))
    (let ((org-archive-location "%s_old.org::"))
      (should (equal (sort (org-tasksync-org-files) #'string<) (list a archive))))))

(ert-deftest org-tasksync-org-files-honours-an-archive-line-of-the-file ()
  (org-tasksync-test--with-files ((a "#+ARCHIVE: done.org::\n* A\n") (done "* Old\n"))
    (should (equal (org-tasksync-org-files) (list a)))))

(ert-deftest org-tasksync-org-write-archives-a-present-heading-with-its-subtree ()
  (org-tasksync-test--with-files ((a "* P\n:PROPERTIES:\n:ID: p\n:END:\n** C\n:PROPERTIES:\n:ID: c\n:END:\n* Q\n:PROPERTIES:\n:ID: q\n:END:\n"))
    (let ((view (car (org-tasksync-org-read (list a))))
          (kill-ring nil))
      (dolist (id '("p" "c"))
        (puthash id (cons '(archived . t) (assq-delete-all 'archived (gethash id view))) view))
      (org-tasksync-org-write (list a) view "v1")
      (should (equal (org-tasksync-test--slurp a)
                     "#+TASKSYNC: v1\n* Q\n:PROPERTIES:\n:ID: q\n:END:\n"))
      (let ((archive (org-tasksync-test--slurp (concat a "_archive"))))
        (should (string-match-p "^\\* P$" archive))
        (should (string-match-p "^\\*\\* C$" archive)))
      (should-not kill-ring))))

(ert-deftest org-tasksync-org-write-archives-where-org-archive-location-says ()
  (org-tasksync-test--with-files ((a "* P\n:PROPERTIES:\n:ID: p\n:END:\n"))
    (let ((view (car (org-tasksync-org-read (list a))))
          (org-archive-location "done.org::* Done"))
      (puthash "p" (cons '(archived . t) (assq-delete-all 'archived (gethash "p" view))) view)
      (org-tasksync-org-write (list a) view nil)
      (should (string-match-p "^\\* Done\n\n\\*\\* P$"
                              (org-tasksync-test--slurp (expand-file-name "done.org" dir)))))))

(ert-deftest org-tasksync-org-archive-copies-rebuilds-deleted-tasks-once ()
  (org-tasksync-test--with-files ((a "* Here\n"))
    (let ((view (make-hash-table :test #'equal))
          (file-key (org-tasksync-org--key a)))
      (puthash "p" `((title . "Parent") (todo . "TODO") (priority . "A") (tags "x")
                     (body . "Text\n") (scheduled . "<2026-12-07 Mon>") (parent . ,file-key))
               view)
      (puthash "c" `((title . "Child") (parent . "p")) view)
      (puthash "d" `((title . "Has copy") (parent . ,file-key)) view)
      (write-region "* Has copy\n:PROPERTIES:\n:ID: d\n:END:\n" nil (concat a "_archive") nil 'silent)
      (org-tasksync-org-archive-copies `(("p" . ,file-key) ("c" . ,file-key) ("d" . ,file-key)) view)
      (let ((archive (org-tasksync-test--slurp (concat a "_archive"))))
        (should (string-match-p "^\\* TODO \\[#A\\] Parent +:x:$" archive))
        (should (string-match-p "SCHEDULED: <2026-12-07 Mon>" archive))
        (should (string-match-p "^Text$" archive))
        (should (string-match-p "^\\*\\* Child$" archive))
        (should (= 2 (length (split-string archive ":ID: +d")))))
      (should (equal (org-tasksync-test--slurp a) "* Here\n")))))

(require 'org-tasksync-pick)

(defconst org-tasksync-test--conflict-sample
  "* Buy soy milk
:PROPERTIES:
:ID: m1
:END:
:CONFLICT:
- title (iphone, 2026-12-06 10:00) :: Buy oat milk
:END:
Body text
"
  "A heading with a CONFLICT drawer.")

(defun org-tasksync-test--cev (field value &optional device)
  "Return an event for FIELD of task m1 with VALUE, made on DEVICE at 10:00 UTC."
  (org-tasksync-event-create :id (format "%s-%S" field value) :task "m1" :field field
                             :value value :replaces nil :device (or device "iphone")
                             :at "2026-12-06T10:00:00.000Z"))

(defun org-tasksync-test--ctable (&rest items)
  "Return a conflicts table of task m1 with ITEMS, each (FIELD . EVENTS)."
  (let ((table (make-hash-table :test #'equal)))
    (puthash "m1" items table)
    table))

(defmacro org-tasksync-test--utc (&rest body)
  "Run BODY with local time set to UTC."
  `(unwind-protect (progn (set-time-zone-rule "UTC") ,@body)
     (set-time-zone-rule nil)))

(ert-deftest org-tasksync-org-write-renders-the-conflict-drawer-after-the-property-drawer ()
  (org-tasksync-test--utc
   (org-tasksync-test--with-files ((a "* Buy soy milk\n:PROPERTIES:\n:ID: m1\n:END:\nBody text\n"))
     (let ((view (car (org-tasksync-org-read (list a)))))
       (org-tasksync-org-write
        (list a) view nil
        (org-tasksync-test--ctable
         `(title ,(org-tasksync-test--cev 'title "Buy oat milk")))))
     (should (equal (org-tasksync-test--slurp a) org-tasksync-test--conflict-sample)))))

(ert-deftest org-tasksync-org-write-conflict-drawer-names-the-parent-by-title ()
  (org-tasksync-test--utc
   (org-tasksync-test--with-files ((a "* Buy soy milk\n:PROPERTIES:\n:ID: m1\n:END:\n* Shop\n:PROPERTIES:\n:ID: s1\n:END:\n"))
     (let ((view (car (org-tasksync-org-read (list a)))))
       (org-tasksync-org-write
        (list a) view nil
        (org-tasksync-test--ctable
         `(parent ,(org-tasksync-test--cev 'parent "s1")
                  ,(org-tasksync-test--cev 'parent "file:todo.org")
                  ,(org-tasksync-test--cev 'parent "gone")))))
     (let ((text (org-tasksync-test--slurp a)))
       (should (string-match-p ":: under: Shop$" text))
       (should (string-match-p ":: top level of todo.org$" text))
       (should (string-match-p ":: gone$" text))))))

(ert-deftest org-tasksync-org-write-conflict-drawer-reads-back-and-rewrites-identically ()
  (org-tasksync-test--utc
   (org-tasksync-test--with-files ((a org-tasksync-test--conflict-sample))
     (pcase-let ((`(,view ,_ ,drawers) (org-tasksync-org-read (list a))))
       (should (equal (gethash "m1" drawers) '(title)))
       (should (equal (cdr (assq 'body (gethash "m1" view))) "Body text\n"))
       (org-tasksync-org-write (list a) view nil)
       (should (equal (org-tasksync-test--slurp a) org-tasksync-test--conflict-sample))
       (org-tasksync-org-write
        (list a) view nil
        (org-tasksync-test--ctable
         `(title ,(org-tasksync-test--cev 'title "Buy oat milk"))))
       (should (equal (org-tasksync-test--slurp a) org-tasksync-test--conflict-sample))))))

(ert-deftest org-tasksync-org-write-removes-the-drawer-when-nothing-conflicts ()
  (org-tasksync-test--with-files ((a org-tasksync-test--conflict-sample))
    (org-tasksync-org-write (list a) (car (org-tasksync-org-read (list a))) nil
                            (make-hash-table :test #'equal))
    (should (equal (org-tasksync-test--slurp a)
                   "* Buy soy milk\n:PROPERTIES:\n:ID: m1\n:END:\nBody text\n"))))

(ert-deftest org-tasksync-org-write-body-keeps-the-conflict-drawer-out-and-in-place ()
  (org-tasksync-test--with-files ((a org-tasksync-test--conflict-sample))
    (let ((view (car (org-tasksync-org-read (list a)))))
      (setf (alist-get 'body (gethash "m1" view)) "New body\n")
      (org-tasksync-org-write (list a) view nil)
      (should (equal (org-tasksync-test--slurp a)
                     (replace-regexp-in-string "Body text" "New body"
                                               org-tasksync-test--conflict-sample))))))

(ert-deftest org-tasksync-org-write-conflict-drawer-writes-multi-line-and-empty-values ()
  (org-tasksync-test--utc
   (org-tasksync-test--with-files ((a "* T\n:PROPERTIES:\n:ID: m1\n:END:\nmine\n"))
     (org-tasksync-org-write
      (list a) (car (org-tasksync-org-read (list a))) nil
      (org-tasksync-test--ctable
       `(body ,(org-tasksync-test--cev 'body "line one\n\nline three\n" "mac"))
       `(todo ,(org-tasksync-test--cev 'todo nil))
       `(tags ,(org-tasksync-test--cev 'tags '("a" "b")))
       `(title ,(org-tasksync-test--cev 'title ""))))
     ;; Each line of a multi-line value starts with `  |', empty lines too.
     (should (string-match-p "line one\n  |\n  | line three\n" (org-tasksync-test--slurp a)))
     (pcase-let ((`(,view ,_ ,drawers) (org-tasksync-org-read (list a))))
       (should (equal (gethash "m1" drawers) '(body todo tags title)))
       (should (equal (cdr (assq 'body (gethash "m1" view))) "mine\n"))))))

(ert-deftest org-tasksync-org-write-conflict-drawer-is-safe-for-any-value ()
  (org-tasksync-test--utc
   (let* ((value "first\n:END:\n* not a heading\n:LOGBOOK:\n\nlast\n")
          (text (concat "* T\n:PROPERTIES:\n:ID: m1\n:END:\n:CONFLICT:\n"
                        "- body (iphone, 2026-12-06 10:00) :: first\n"
                        "  | :END:\n  | * not a heading\n  | :LOGBOOK:\n  |\n  | last\n"
                        ":END:\nmine\n")))
     (org-tasksync-test--with-files ((a "* T\n:PROPERTIES:\n:ID: m1\n:END:\nmine\n"))
       (let ((table (org-tasksync-test--ctable
                     `(body ,(org-tasksync-test--cev 'body value)))))
         (org-tasksync-org-write (list a) (car (org-tasksync-org-read (list a))) nil table)
         (should (equal (org-tasksync-test--slurp a) text))
         (pcase-let ((`(,view ,_ ,drawers) (org-tasksync-org-read (list a))))
           (should (equal (gethash "m1" drawers) '(body)))
           (should (equal (cdr (assq 'body (gethash "m1" view))) "mine\n"))
           (org-tasksync-org-write (list a) view nil)
           (should (equal (org-tasksync-test--slurp a) text))
           (org-tasksync-org-write (list a) view nil table)
           (should (equal (org-tasksync-test--slurp a) text))
           (org-tasksync-org-write (list a) view nil (make-hash-table :test #'equal))
           (should (equal (org-tasksync-test--slurp a)
                          "* T\n:PROPERTIES:\n:ID: m1\n:END:\nmine\n"))))))))

(provide 'org-tasksync-org-test)
;;; org-tasksync-org-test.el ends here
