;;; org-tasksync-fuzz.el --- Random multi-device runs that must converge  -*- lexical-binding: t; -*-

;; Two Emacs devices and a simulated iPhone make random edits and sync in
;; random order.  After everyone has synced, the devices must agree with the
;; merged state and with each other, and syncing again must record nothing.
;;
;;   emacs --batch -Q -L emacs -L emacs/test -l emacs/test/org-tasksync-fuzz.el \
;;     --eval '(org-tasksync-fuzz-run 50 40)'      ; 50 seeds, 40 steps each
;;
;; A failing seed is printed; rerun it alone with (org-tasksync-fuzz-run-seed SEED 40).
;;
;; Only headings with a TODO keyword and their ancestors are synced.  Emacs
;; also adds plain note headings; those must never get an ID, and the
;; devices need not agree on them.

;;; Code:

(require 'org-tasksync-test)

(defconst org-tasksync-fuzz--files '("inbox.org" "a.org" "b.org"))
(defconst org-tasksync-fuzz--words '("買い物" "電話" "資料" "掃除" "予約" "返信" "整理" "準備"))
(defvar org-tasksync-fuzz--log nil "Steps of the current run, newest first.")
(defvar org-tasksync-fuzz--touched nil
  "Alist device -> ids edited there and not yet recorded by a sync.")
(defvar org-tasksync-fuzz--spontaneous nil
  "Operations an Emacs recorded for headings nobody edited there.")

(defvar org-tasksync-fuzz--next-id 0)
(defvar org-tasksync-fuzz--clock 0 "Fake milliseconds since 1970; one second per step.")

(defun org-tasksync-fuzz--new-id (&rest _)
  "Deterministic IDs, so that a seed always replays the same run."
  (format "id-%04d" (cl-incf org-tasksync-fuzz--next-id)))

(defun org-tasksync-fuzz--touch (id)
  (push id (alist-get org-tasksync-device org-tasksync-fuzz--touched nil nil #'equal)))

(defun org-tasksync-fuzz--check-recorded (ops)
  "Advice: every op an Emacs records must come from an edit made there."
  (let ((touched (alist-get org-tasksync-device org-tasksync-fuzz--touched nil nil #'equal)))
    (dolist (op ops)
      (unless (or (member (org-tasksync-op-id op) touched)
                  (equal (org-tasksync-op-op op) "create")
                  (org-tasksync--internal-id-p (org-tasksync-op-id op)))
        (push (format "%s recorded %s %s %s=%S for a heading not edited there"
                      org-tasksync-device (org-tasksync-op-op op) (org-tasksync-op-id op)
                      (org-tasksync-op-field op) (org-tasksync-op-value op))
              org-tasksync-fuzz--spontaneous)))))

(defun org-tasksync-fuzz--after-sync (&rest _)
  "Forget the edits a sync has seen (all of them when no buffer was skipped).
Edits of a heading without a TODO keyword are not all synced: they are
sent once it gets one, so they are kept."
  (unless (plist-get org-tasksync--last-report :deferred)
    (let ((state (org-tasksync-test--state)))
      (setf (alist-get org-tasksync-device org-tasksync-fuzz--touched nil nil #'equal)
            (cl-remove-if (lambda (id)
                            (let ((n (org-tasksync--node state id)))
                              (and n (org-tasksync-node-get n "todo"))))
                          (alist-get org-tasksync-device org-tasksync-fuzz--touched nil nil #'equal))))))

(defun org-tasksync-fuzz--note (fmt &rest args)
  (push (apply #'format fmt args) org-tasksync-fuzz--log))

(defun org-tasksync-fuzz--pick (list) (and list (nth (random (length list)) list)))

(defun org-tasksync-fuzz--text ()
  (format "%s%d" (org-tasksync-fuzz--pick org-tasksync-fuzz--words) (random 1000)))

(defun org-tasksync-fuzz--buffer (file)
  (find-file-noselect (org-tasksync-test--file file)))

(defun org-tasksync-fuzz--heading-ids (file)
  "IDs of the headings of FILE of the current device."
  (when (file-exists-p (org-tasksync-test--file file))
    (with-current-buffer (org-tasksync-fuzz--buffer file)
      (let (ids)
        (org-tasksync--do-headings
          (when-let* ((id (org-entry-get nil "ID"))) (push id ids)))
        ids))))

(defun org-tasksync-fuzz--random-heading ()
  "(FILE . ID) of a random heading of the current device, or nil."
  (org-tasksync-fuzz--pick
   (cl-loop for f in org-tasksync-fuzz--files
            append (mapcar (lambda (id) (cons f id)) (org-tasksync-fuzz--heading-ids f)))))

(defmacro org-tasksync-fuzz--at-heading (place &rest body)
  "Run BODY at the heading PLACE (FILE . ID) of the current device."
  (declare (indent 1))
  `(with-current-buffer (org-tasksync-fuzz--buffer (car ,place))
     (when (org-tasksync--goto-id (cdr ,place))
       ,@body)))

(defun org-tasksync-fuzz--maybe-save (file)
  "Save FILE, except now and then, to leave unsaved changes behind."
  (with-current-buffer (org-tasksync-fuzz--buffer file)
    (if (< (random 10) 8) (save-buffer) (org-tasksync-fuzz--note "  (left unsaved)"))))

;;;; Emacs actions

(defun org-tasksync-fuzz--emacs-step ()
  (let ((h (org-tasksync-fuzz--random-heading))
        (action (random 11)))
    (pcase (if h action 0)
      ((or 0 1)
       (let ((file (org-tasksync-fuzz--pick org-tasksync-fuzz--files))
             (parent (and h (= action 1) h))
             (title (concat (if (= 0 (random 3)) "" "TODO ") (org-tasksync-fuzz--text))))
         (org-tasksync-fuzz--note "add %s under %s in %s" title (cdr parent) file)
         (if parent
             (org-tasksync-fuzz--at-heading parent
               (let ((level (org-current-level)))
                 (org-end-of-subtree t t)
                 (unless (bolp) (insert "\n"))
                 (insert (make-string (1+ level) ?*) " " title "\n"))
               (org-tasksync-fuzz--maybe-save (car parent)))
           (with-current-buffer (org-tasksync-fuzz--buffer file)
             (goto-char (point-max))
             (unless (bolp) (insert "\n"))
             (insert "* " title "\n")
             (org-tasksync-fuzz--maybe-save file)))))
      (2 (let ((title (org-tasksync-fuzz--text)))
           (org-tasksync-fuzz--note "retitle %s -> %s" (cdr h) title)
           (org-tasksync-fuzz--touch (cdr h))
           (org-tasksync-fuzz--at-heading h (org-edit-headline title))
           (org-tasksync-fuzz--maybe-save (car h))))
      (3 (let ((kw (org-tasksync-fuzz--pick '("TODO" "NEXT" "DONE" "CANCELLED" nil))))
           (org-tasksync-fuzz--note "todo %s -> %s" (cdr h) kw)
           (org-tasksync-fuzz--touch (cdr h))
           (org-tasksync-fuzz--at-heading h (org-todo (or kw 'none)))
           (org-tasksync-fuzz--maybe-save (car h))))
      (4 (let ((line (org-tasksync-fuzz--text)))
           (org-tasksync-fuzz--note "body %s += %s" (cdr h) line)
           (org-tasksync-fuzz--touch (cdr h))
           (org-tasksync-fuzz--at-heading h
             (org-end-of-meta-data t)
             (insert line "\n"))
           (org-tasksync-fuzz--maybe-save (car h))))
      (5 (let ((date (format "2026-12-%02d" (1+ (random 28)))))
           (org-tasksync-fuzz--note "deadline %s %s" (cdr h) date)
           (org-tasksync-fuzz--touch (cdr h))
           (org-tasksync-fuzz--at-heading h (org-deadline nil date))
           (org-tasksync-fuzz--maybe-save (car h))))
      ((or 6 7)
       ;; Refile: cut the subtree and paste it under another heading or at the
       ;; top level of a file.
       (let (text)
         (mapc #'org-tasksync-fuzz--touch (org-tasksync-fuzz--subtree-ids h))
         (org-tasksync-fuzz--at-heading h
           (org-cut-subtree)
           (setq text (current-kill 0)))
         (when text
           (let ((target (org-tasksync-fuzz--random-heading))
                 (file (org-tasksync-fuzz--pick org-tasksync-fuzz--files)))
             (org-tasksync-fuzz--note "refile %s under %s / %s" (cdr h) (cdr target) file)
             (if (and target (= action 6))
                 (org-tasksync-fuzz--at-heading target
                   (let ((level (org-current-level)))
                     (org-end-of-subtree t t)
                     (unless (bolp) (insert "\n"))
                     (org-paste-subtree (1+ level) text)))
               (with-current-buffer (org-tasksync-fuzz--buffer file)
                 (goto-char (point-max))
                 (unless (bolp) (insert "\n"))
                 (org-paste-subtree 1 text)))
             ;; Save both files, in random order.
             (dolist (f (if (= 0 (random 2))
                            (list (car h) (if target (car target) file))
                          (list (if target (car target) file) (car h))))
               (org-tasksync-fuzz--maybe-save f))))))
      (8 (org-tasksync-fuzz--note "delete %s" (cdr h))
         (mapc #'org-tasksync-fuzz--touch (org-tasksync-fuzz--subtree-ids h))
         (org-tasksync-fuzz--at-heading h (org-cut-subtree))
         (org-tasksync-fuzz--maybe-save (car h)))
      (9 (org-tasksync-fuzz--note "archive tag %s" (cdr h))
         (org-tasksync-fuzz--touch (cdr h))
         (org-tasksync-fuzz--at-heading h (org-toggle-archive-tag))
         (org-tasksync-fuzz--maybe-save (car h)))
      (10 (org-tasksync-fuzz--note "sync %s" org-tasksync-device)
          (org-tasksync-sync-local)))))

;;;; iPhone actions (written to its log as the app would, from the merged state)

(defun org-tasksync-fuzz--iphone-step ()
  (let* ((state (org-tasksync-test--state))
         (nodes (cl-remove-if-not
                 (lambda (n) (and (org-tasksync-node-created n)
                                  (not (org-tasksync--internal-id-p (org-tasksync-node-id n)))))
                 (hash-table-values (org-tasksync-state-nodes state))))
         ;; What the app shows: headings in scope, not archived.
         (visible (cl-remove-if-not (lambda (n) (and (org-tasksync--in-state-scope-p
                                                      state (org-tasksync-node-id n))
                                                     (not (org-tasksync-effectively-archived-p
                                                           state (org-tasksync-node-id n)))))
                                    nodes))
         (n (org-tasksync-fuzz--pick visible))
         (id (and n (org-tasksync-node-id n))))
    (pcase (if n (random 7) 0)
      (0 (let ((new (org-tasksync-fuzz--new-id))
               (parent (and n (= 0 (random 2)) id)))
           (org-tasksync-fuzz--note "iphone create %s under %s" new parent)
           (org-tasksync-test--iphone
            `((op . "create") (id . ,new) (parent . ,(or parent :null))
              (file . ,(if parent (org-tasksync-effective-file state parent) "inbox.org"))
              (fields . ((title . ,(org-tasksync-fuzz--text)) (todo . "TODO")))))))
      (1 (org-tasksync-fuzz--note "iphone title %s" id)
         (org-tasksync-test--iphone `((op . "set") (id . ,id) (field . "title")
                                      (value . ,(org-tasksync-fuzz--text)))))
      (2 (org-tasksync-fuzz--note "iphone todo %s" id)
         (org-tasksync-test--iphone `((op . "set") (id . ,id) (field . "todo")
                                      (value . ,(org-tasksync-fuzz--pick '("TODO" "DONE" "CANCELLED"))))))
      (3 (org-tasksync-fuzz--note "iphone body %s" id)
         ;; The app edits the body of tasks only.
         (when (org-tasksync-node-get n "todo")
           (org-tasksync-test--iphone `((op . "set") (id . ,id) (field . "body")
                                       (value . ,(org-tasksync-fuzz--text))
                                       (base . ,(or (org-tasksync--body-key n) :null))))))
      (4 (let ((parent (org-tasksync-fuzz--pick
                        (cl-remove-if (lambda (p) (member (org-tasksync-node-id p)
                                                          (cons id (org-tasksync-fuzz--descendants state id))))
                                      visible))))
           (org-tasksync-fuzz--note "iphone move %s under %s" id (and parent (org-tasksync-node-id parent)))
           (org-tasksync-test--iphone
            `((op . "move") (id . ,id) (parent . ,(if parent (org-tasksync-node-id parent) :null))
              (file . ,(if parent (org-tasksync-effective-file state (org-tasksync-node-id parent))
                         "inbox.org"))))))
      (5 (org-tasksync-fuzz--note "iphone archive %s" id)
         (org-tasksync-test--iphone `((op . "set") (id . ,id) (field . "archived") (value . t))))
      (6 (let ((a (org-tasksync-fuzz--pick (cl-remove-if-not (lambda (n) (org-tasksync-node-get n "archived"))
                                                             nodes))))
           (when a
             (org-tasksync-fuzz--note "iphone unarchive %s" (org-tasksync-node-id a))
             (org-tasksync-test--iphone `((op . "set") (id . ,(org-tasksync-node-id a))
                                          (field . "archived") (value . :false)))))))))

(defun org-tasksync-fuzz--subtree-ids (place)
  "IDs of the heading PLACE and the headings below it."
  (let (ids)
    (org-tasksync-fuzz--at-heading place
      (org-with-wide-buffer
       (org-narrow-to-subtree)
       (org-tasksync--do-headings
         (when-let* ((id (org-entry-get nil "ID"))) (push id ids)))))
    ids))

(defun org-tasksync-fuzz--descendants (state id)
  (cl-loop for other being the hash-keys of (org-tasksync-state-nodes state)
           when (member id (org-tasksync--ancestors state other))
           collect other))

;;;; Checks

(defun org-tasksync-fuzz--save-all ()
  (dolist (f org-tasksync-fuzz--files)
    (when (find-buffer-visiting (org-tasksync-test--file f))
      (with-current-buffer (org-tasksync-fuzz--buffer f)
        (when (buffer-modified-p) (save-buffer))))))

(defconst org-tasksync-fuzz--compared '("title" "todo" "tags" "deadline" "body" "archived"))

(defun org-tasksync-fuzz--values (get fields)
  "Values GET returns for the compared fields; `unsynced' for those not in FIELDS."
  (mapcar (lambda (fld) (if (member fld fields)
                            (org-tasksync--org-form fld (funcall get fld))
                          'unsynced))
          org-tasksync-fuzz--compared))

(defun org-tasksync-fuzz--snapshot (state)
  "Headings of the current device in scope: id -> (parent file fields...).
Return (TABLE DUPLICATES PROBLEMS).  A note with an ID is a problem, and
so is a heading out of scope that the cache still records with a TODO
keyword: adding the keyword back would not look like an edit."
  (let ((table (make-hash-table :test 'equal)) dups notes)
    (unless org-tasksync--bases (org-tasksync--load-bases))
    (dolist (f org-tasksync-fuzz--files)
      (when (file-exists-p (org-tasksync-test--file f))
        (with-current-buffer (org-tasksync-fuzz--buffer f)
          (revert-buffer t t t)
          (dolist (e (org-tasksync--parse-buffer f))
            (let ((id (org-tasksync-entry-id e))
                  (node (org-tasksync--node state (org-tasksync-entry-id e))))
              (cond
               ((org-tasksync--entry-in-scope-p state e)
                (when (gethash id table) (push id dups))
                (puthash id (append (list (org-tasksync-entry-parent e) f)
                                    (org-tasksync-fuzz--values
                                     (lambda (fld) (org-tasksync-entry-get e fld))
                                     (org-tasksync--synced-fields e node)))
                         table))
               ;; A heading that left the scope keeps its ID; a note never gets one.
               ((not (and node (org-tasksync-node-created node)))
                (push (format "note got id %s" id) notes))
               ((let ((base (gethash id org-tasksync--bases)))
                  (and base (org-tasksync-base-get base "todo")))
                (push (format "cache keeps a keyword for %s, out of scope" id) notes))))))))
    (list table dups notes)))

(defun org-tasksync-fuzz--expected (state)
  "What a device must show: id -> (parent file fields...) for visible nodes in scope."
  (let ((table (make-hash-table :test 'equal)))
    (maphash (lambda (id n)
               (when (and (org-tasksync--in-state-scope-p state id)
                          (not (org-tasksync-effectively-archived-p state id)))
                 (puthash id (append (list (org-tasksync-effective-parent state id)
                                           (org-tasksync-effective-file state id))
                                     (org-tasksync-fuzz--values
                                      (lambda (fld) (org-tasksync-node-get n fld))
                                      (org-tasksync--synced-fields nil n)))
                          table)))
             (org-tasksync-state-nodes state))
    table))

(defun org-tasksync-fuzz--check (devices)
  "Sync DEVICES until quiet and check that they agree.  Return problems."
  (let (problems)
    (dolist (dev devices) (org-tasksync-test--as dev (org-tasksync-fuzz--save-all)))
    ;; Two rounds to deliver everything, then one that must record nothing.
    (dotimes (_ 2) (dolist (dev devices) (org-tasksync-test--as dev (org-tasksync-sync-local))))
    (dolist (dev devices)
      (org-tasksync-test--as dev
        (let ((n (org-tasksync-sync-local)))
          (unless (= n 0)
            (push (format "%s recorded %d op(s) after everything had synced" dev n) problems)))))
    (let* ((state (org-tasksync-test--state))
           (expected (org-tasksync-fuzz--expected state)))
      (dolist (dev devices)
        (org-tasksync-test--as dev
          (pcase-let ((`(,shown ,dups ,notes) (org-tasksync-fuzz--snapshot state)))
            (when dups (push (format "%s: duplicate ids %S" dev dups) problems))
            (dolist (n notes) (push (format "%s: %s" dev n) problems))
            (maphash (lambda (id want)
                       (let ((got (gethash id shown)))
                         (unless (equal got want)
                           (push (format "%s: %s\n    want %S\n    got  %S" dev id want got) problems))))
                     expected)
            (maphash (lambda (id got)
                       ;; Archived headings may stay (ARCHIVE tag); others must be expected.
                       ;; A heading without a keyword may be here only for an archived task
                       ;; below it that waits for its archived parent.
                       (unless (or (gethash id expected) (eq (nth 7 got) t)
                                   (org-tasksync-effectively-archived-p state id)
                                   (and (null (nth 3 got))
                                        (not (org-tasksync--in-state-scope-p state id))))
                         (push (format "%s: unexpected heading %s %S" dev id got) problems)))
                     shown)))))
    (nreverse problems)))

;;;; Runner

(defun org-tasksync-fuzz-run-seed (seed steps)
  "Run SEED for STEPS steps.  Return a list of problems (nil when fine)."
  (random (format "org-tasksync-fuzz-%d" seed))
  (setq org-tasksync-fuzz--log nil
        org-tasksync-fuzz--touched nil
        org-tasksync-fuzz--spontaneous nil
        org-tasksync-fuzz--next-id 0)
  (advice-add 'org-tasksync--new-id :override #'org-tasksync-fuzz--new-id)
  (setq org-tasksync-fuzz--clock (* 1796000000 1000))
  (advice-add 'org-tasksync--now-ms :override (lambda () org-tasksync-fuzz--clock))
  (advice-add 'org-tasksync--new-writer :override
              (lambda () (concat (org-tasksync--device-name) "@fuzz0001")))
  (advice-add 'org-tasksync--append-ops :before #'org-tasksync-fuzz--check-recorded)
  (advice-add 'org-tasksync-sync-local :after #'org-tasksync-fuzz--after-sync)
  (let ((devices '("mac" "linux"))
        (inhibit-message t))
    (condition-case-unless-debug err
        (org-tasksync-test--with-sandbox
          (org-tasksync-test--as "mac"
            (org-tasksync-test--write-org "inbox.org" "* TODO 最初のタスク\n本文\n")
            (org-tasksync-test--write-org "a.org" "* プロジェクト\n** TODO 子タスク\n")
            (org-tasksync-sync-local))
          ;; Setting up may use `random' a varying number of times.
          (random (format "org-tasksync-fuzz-%d" seed))
          (dotimes (_ steps)
            (cl-incf org-tasksync-fuzz--clock 1000)
            (let ((who (random 3)))
              (if (= who 2)
                  (org-tasksync-fuzz--iphone-step)
                (org-tasksync-test--as (nth who devices)
                  (org-tasksync-fuzz--note "[%s]" (nth who devices))
                  ;; Org itself can fail on an editing command (folded text at
                  ;; the start of a buffer); a user would see that and go on.
                  ;; Errors inside a sync still fail the run.
                  (condition-case err
                      (org-tasksync-fuzz--emacs-step)
                    (error
                     (if (string-prefix-p "sync " (car org-tasksync-fuzz--log))
                         (signal (car err) (cdr err))
                       (org-tasksync-fuzz--note "  (org failed: %S)" err))))))))
          (append (org-tasksync-fuzz--check devices) (reverse org-tasksync-fuzz--spontaneous)))
      (error (list (format "error: %S" err))))))

(defun org-tasksync-fuzz-run (seeds steps)
  "Run SEEDS seeds of STEPS steps; print failing seeds and their steps."
  (let ((failed 0))
    (dotimes (seed seeds)
      (let ((problems (org-tasksync-fuzz-run-seed seed steps)))
        (when problems
          (cl-incf failed)
          (message "=== seed %d failed:\n%s\n--- steps:\n%s" seed
                   (string-join problems "\n")
                   (string-join (reverse org-tasksync-fuzz--log) "\n")))))
    (message "fuzz: %d of %d seeds failed" failed seeds)
    (kill-emacs (if (> failed 0) 1 0))))

(provide 'org-tasksync-fuzz)
;;; org-tasksync-fuzz.el ends here
