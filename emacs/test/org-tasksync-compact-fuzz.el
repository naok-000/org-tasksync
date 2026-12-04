;;; org-tasksync-compact-fuzz.el --- Compaction must not change the merged state  -*- lexical-binding: t; -*-

;; Four writers make random operations with hybrid clocks and skewed wall
;; clocks, pull each other's logs at random times, and now and then compact
;; their own log with what they know.  Each writer's view (its own log and
;; the copies it pulled) is compared with the same view built from the logs
;; as they would be without any compaction.
;;
;;   emacs --batch -Q -L emacs -L emacs/test -l emacs/test/org-tasksync-compact-fuzz.el \
;;     --eval '(org-tasksync-compact-fuzz-run 200 300)'   ; 200 seeds, 300 steps each
;;
;; Delivery is either causal (a pull fetches every log at once, as git does)
;; or per file (as Syncthing may deliver).  The checks, protocol §9.3:
;;
;; - Compacting never changes the compacting writer's own merged state.
;; - With causal delivery, every view at every step, and with any delivery
;;   after everyone pulled everything, matches the uncompacted view.  The
;;   only differences allowed are in body conflicts: a stubbed edit is not
;;   kept as a conflict when a late edit displaces it, and a late edit with
;;   the same text as a stubbed edit is kept as a conflict.
;; - All writers end with the same state.

;;; Code:

(require 'org-tasksync)

(cl-defstruct (org-tasksync-cfz-writer (:constructor org-tasksync-cfz-writer--make) (:copier nil))
  name skew (pull-rate 3)
  (log nil :documentation "own ops, possibly compacted, newest first")
  (full nil :documentation "own ops as written, newest first")
  (pulled nil :documentation "alist other writer -> (LOG . FULL) as last pulled"))

(defvar org-tasksync-cfz--writers nil)
(defvar org-tasksync-cfz--clock 0 "Real time in ms.")
(defvar org-tasksync-cfz--ids nil "Every heading id any writer created.")
(defvar org-tasksync-cfz--stubbed nil "Key -> the op a stub replaced.")
(defvar org-tasksync-cfz--log nil "Steps of the current run, newest first.")
(defvar org-tasksync-cfz--stats nil "Plist of counts over all runs.")

(defconst org-tasksync-cfz--texts '("" "a" "b" "c" "a\nb"))

(defun org-tasksync-cfz--pick (list) (and list (nth (random (length list)) list)))

(defun org-tasksync-cfz--count (key &optional n)
  (setq org-tasksync-cfz--stats
        (plist-put org-tasksync-cfz--stats key (+ (or n 1) (or (plist-get org-tasksync-cfz--stats key) 0)))))

(defun org-tasksync-cfz--roundtrip (op)
  "OP as a reader gets it from its line."
  (org-tasksync--json-to-op (org-tasksync--parse-json (org-tasksync--op-to-json op))))

;;;; Views

(defun org-tasksync-cfz--view (w &optional full)
  "Ops writer W knows, as compacted or (with FULL) as written."
  (append (if full (org-tasksync-cfz-writer-full w) (org-tasksync-cfz-writer-log w))
          (cl-loop for (_ . (log . all)) in (org-tasksync-cfz-writer-pulled w)
                   append (if full all log))))

(defun org-tasksync-cfz--state (w &optional full)
  (org-tasksync-reduce (org-tasksync-cfz--view w full)))

;;;; Actions

(defun org-tasksync-cfz--hlc (w)
  (let ((view-max (cl-loop for op in (org-tasksync-cfz--view w)
                           maximize (org-tasksync--ts-to-ms (org-tasksync-op-ts op)))))
    (max (+ org-tasksync-cfz--clock (org-tasksync-cfz-writer-skew w))
         (1+ (or view-max 0)))))

(defun org-tasksync-cfz--random-fields ()
  (let (fields)
    (when (< (random 10) 8) (push (cons "title" (format "t%d" (random 5))) fields))
    (when (< (random 10) 5) (push (cons "todo" (org-tasksync-cfz--pick '("TODO" "DONE"))) fields))
    (when (< (random 10) 5) (push (cons "body" (org-tasksync-cfz--pick org-tasksync-cfz--texts)) fields))
    fields))

(defun org-tasksync-cfz--new-op (w state)
  "A random op for writer W, whose merged state is STATE (without stamp)."
  (let* ((created (cl-loop for id being the hash-keys of (org-tasksync-state-nodes state)
                           when (org-tasksync--created-p state id) collect id))
         (id (if (and created (< (random 10) 9))
                 (org-tasksync-cfz--pick created)
               ;; An id this writer may not know yet: an op before its create.
               (org-tasksync-cfz--pick org-tasksync-cfz--ids)))
         (node (and id (org-tasksync--node state id)))
         (kind (if id (random 13) 0)))
    (pcase kind
      (0 (let ((new (format "n%03d" (length org-tasksync-cfz--ids))))
           (push new org-tasksync-cfz--ids)
           (org-tasksync-op--make :op "create" :id new
                                  :parent (and created (< (random 2) 1) (org-tasksync-cfz--pick created))
                                  :file (org-tasksync-cfz--pick '("inbox.org" "a.org" "b.org"))
                                  :fields (org-tasksync-cfz--random-fields))))
      (1 (org-tasksync-op--make :op "create" :id id :parent nil :file "inbox.org"
                                :fields (org-tasksync-cfz--random-fields)))
      ((or 2 3) (org-tasksync-op--make :op "set" :id id :field "title" :value (format "t%d" (random 5))))
      (4 (org-tasksync-op--make :op "set" :id id :field "todo"
                                :value (org-tasksync-cfz--pick '("TODO" "DONE" nil))))
      (5 (org-tasksync-op--make :op "set" :id id :field "archived" :value (= 0 (random 2))))
      (6 (org-tasksync-op--make :op "set" :id id :field "tags"
                                :value (org-tasksync-cfz--pick '(nil ("x") ("x" "y")))))
      ((or 7 8 9)
       (org-tasksync-op--make :op "set" :id id :field "body"
                              :value (org-tasksync-cfz--pick org-tasksync-cfz--texts)
                              :base (and node (org-tasksync--body-key node))))
      (10 (org-tasksync-op--make :op "move" :id id
                                 :parent (and (< (random 3) 2) (org-tasksync-cfz--pick created))
                                 :file (org-tasksync-cfz--pick '("inbox.org" "a.org" "b.org"))))
      (11 (let ((c (and node (org-tasksync-cfz--pick (org-tasksync--open-conflicts node)))))
            (if c
                (org-tasksync-op--make :op "set" :id id
                                       :field (org-tasksync--conflict-field (plist-get c :key))
                                       :value "resolved")
              (org-tasksync-op--make :op "set" :id id :field "priority"
                                     :value (org-tasksync-cfz--pick '("A" "B" nil))))))
      (12 (org-tasksync-op--make :op "set" :id (concat "#config/" (org-tasksync-cfz-writer-name w))
                                 :field "keywords"
                                 :value (org-tasksync-cfz--pick '((:active ("TODO") :done ("DONE"))
                                                                  (:active ("TODO" "NEXT") :done ("DONE")))))))))

(defun org-tasksync-cfz--write (w)
  (let* ((op (org-tasksync-cfz--new-op w (org-tasksync-cfz--state w)))
         (seq (1+ (length (org-tasksync-cfz-writer-full w)))))
    (setf (org-tasksync-op-dev op) (org-tasksync-cfz-writer-name w)
          (org-tasksync-op-seq op) seq
          (org-tasksync-op-ts op) (org-tasksync--ms-to-ts (org-tasksync-cfz--hlc w)))
    (setq op (org-tasksync-cfz--roundtrip op))
    (org-tasksync-cfz--count :ops)
    (push (format "%s writes %s" (org-tasksync-cfz-writer-name w) (org-tasksync--op-to-json op))
          org-tasksync-cfz--log)
    (push op (org-tasksync-cfz-writer-log w))
    (push op (org-tasksync-cfz-writer-full w))))

(defun org-tasksync-cfz--pull (w from)
  (push (format "%s pulls %s" (org-tasksync-cfz-writer-name w) (org-tasksync-cfz-writer-name from))
        org-tasksync-cfz--log)
  (setf (alist-get (org-tasksync-cfz-writer-name from) (org-tasksync-cfz-writer-pulled w) nil nil #'equal)
        (cons (org-tasksync-cfz-writer-log from) (org-tasksync-cfz-writer-full from))))

(defun org-tasksync-cfz--compact (w)
  "Compact W's log.  Return problems: compaction must not change W's state."
  (let* ((before (org-tasksync-cfz--state w))
         (plan (org-tasksync--compaction-plan (org-tasksync-cfz--view w) (org-tasksync-cfz-writer-name w))))
    (push (format "%s compacts: %d ops" (org-tasksync-cfz-writer-name w) (hash-table-count plan))
          org-tasksync-cfz--log)
    (setf (org-tasksync-cfz-writer-log w)
          (cl-loop for op in (org-tasksync-cfz-writer-log w)
                   for action = (gethash (org-tasksync--op-key op) plan)
                   if (eq action 'stub)
                   collect (progn (org-tasksync-cfz--count :stubbed)
                                  (puthash (org-tasksync--op-key op) op org-tasksync-cfz--stubbed)
                                  (org-tasksync-cfz--roundtrip (org-tasksync--stub-of op)))
                   else if (eq action 'drop) do (org-tasksync-cfz--count :dropped)
                   else collect op))
    (org-tasksync-cfz--compare before (org-tasksync-cfz--state w) t
                               (format "%s's own state changed by compacting" (org-tasksync-cfz-writer-name w)))))

;;;; Comparing states

(defun org-tasksync-cfz--sorted (table fn)
  (sort (cl-loop for k being the hash-keys of table using (hash-values v) collect (cons k (funcall fn v)))
        (lambda (a b) (string< (car a) (car b)))))

(defun org-tasksync-cfz--node-form (state id)
  "Everything about ID in STATE except its conflicts."
  (let ((n (org-tasksync--node state id)))
    (list (and (org-tasksync-node-created n) t) (org-tasksync-node-parent n) (org-tasksync-node-file n)
          (org-tasksync-cfz--sorted (org-tasksync-node-values n) #'identity)
          (org-tasksync-cfz--sorted (org-tasksync-node-stamps n) #'org-tasksync--op-key)
          (org-tasksync-effective-parent state id) (org-tasksync-effective-file state id)
          (and (org-tasksync-effectively-archived-p state id) t))))

(defun org-tasksync-cfz--conflicts (state id)
  (mapcar (lambda (c) (cons (plist-get c :key) (plist-get c :value)))
          (org-tasksync-node-conflicts (org-tasksync--node state id))))

(defun org-tasksync-cfz--stub-texts (id)
  "Texts of the stubbed edits of ID."
  (cl-loop for op being the hash-values of org-tasksync-cfz--stubbed
           when (equal (org-tasksync-op-id op) id) collect (org-tasksync-op-value op)))

(defvar org-tasksync-cfz--counting nil
  "Non-nil when the allowed differences found are to be counted.")

(defun org-tasksync-cfz--compare (want got exact label)
  "Problems where GOT differs from WANT.  Unless EXACT, allow the conflict
differences protocol §9.3 describes."
  (let ((ids (delete-dups (append (hash-table-keys (org-tasksync-state-nodes want))
                                  (hash-table-keys (org-tasksync-state-nodes got)))))
        problems)
    (unless (equal (org-tasksync-state-max-ts want) (org-tasksync-state-max-ts got))
      (push (format "%s: max ts %s / %s" label (org-tasksync-state-max-ts want)
                    (org-tasksync-state-max-ts got))
            problems))
    (dolist (id ids)
      (if (not (and (org-tasksync--node want id) (org-tasksync--node got id)))
          (push (format "%s: node %s only on one side" label id) problems)
        (let ((a (org-tasksync-cfz--node-form want id))
              (b (org-tasksync-cfz--node-form got id)))
          (unless (equal a b)
            (push (format "%s: %s\n    want %S\n    got  %S" label id a b) problems)))
        (let* ((ca (org-tasksync-cfz--conflicts want id))
               (cb (org-tasksync-cfz--conflicts got id))
               (missing (cl-set-difference ca cb :test #'equal))
               (extra (cl-set-difference cb ca :test #'equal)))
          (if exact
              (when (or missing extra)
                (push (format "%s: conflicts of %s\n    want %S\n    got  %S" label id ca cb) problems))
            (dolist (c missing)
              (if (gethash (car c) org-tasksync-cfz--stubbed)
                  (when org-tasksync-cfz--counting (org-tasksync-cfz--count :final-missing-conflict))
                (push (format "%s: conflict %S of %s lost" label c id) problems)))
            (dolist (c extra)
              (if (member (cdr c) (org-tasksync-cfz--stub-texts id))
                  (when org-tasksync-cfz--counting (org-tasksync-cfz--count :final-extra-conflict))
                (push (format "%s: conflict %S of %s added" label c id) problems)))))))
    (nreverse problems)))

(defun org-tasksync-cfz--check-views (label)
  (cl-loop for w in org-tasksync-cfz--writers
           append (org-tasksync-cfz--compare
                   (org-tasksync-cfz--state w t) (org-tasksync-cfz--state w) nil
                   (format "%s, view of %s" label (org-tasksync-cfz-writer-name w)))))

;;;; Runner

(defun org-tasksync-compact-fuzz-run-seed (seed steps)
  "Run SEED for STEPS steps.  Return a list of problems (nil when fine)."
  (random (format "org-tasksync-compact-fuzz-%d" seed))
  (let* ((causal (= 0 (% seed 2)))
         (names '("a@w00001" "b@w00002" "c@w00003" "d@w00004"))
         (problems nil))
    (setq org-tasksync-cfz--writers
          (cl-loop for name in names
                   collect (org-tasksync-cfz-writer--make
                            :name name
                            :skew (- (random 20000) 10000)
                            ;; d is mostly offline.
                            :pull-rate (if (equal name "d@w00004") 1 4)))
          org-tasksync-cfz--clock (* 1796000000 1000)
          org-tasksync-cfz--ids nil
          org-tasksync-cfz--stubbed (make-hash-table :test 'equal)
          org-tasksync-cfz--log nil)
    (dotimes (_ steps)
      (unless problems
        (cl-incf org-tasksync-cfz--clock (1+ (random 3000)))
        (let* ((w (org-tasksync-cfz--pick org-tasksync-cfz--writers))
               (r (random 20)))
          (cond ((< r (org-tasksync-cfz-writer-pull-rate w))
                 (if causal
                     (dolist (o org-tasksync-cfz--writers)
                       (unless (eq o w) (org-tasksync-cfz--pull w o)))
                   (org-tasksync-cfz--pull
                    w (org-tasksync-cfz--pick (remq w org-tasksync-cfz--writers)))))
                ((< r 6)
                 (setq problems (org-tasksync-cfz--compact w)))
                (t (org-tasksync-cfz--write w))))
        (when (and causal (not problems))
          (setq problems (org-tasksync-cfz--check-views "during the run")))))
    (unless problems
      (dotimes (_ 2)
        (dolist (w org-tasksync-cfz--writers)
          (dolist (o org-tasksync-cfz--writers)
            (unless (eq o w) (org-tasksync-cfz--pull w o)))))
      (let ((org-tasksync-cfz--counting t))
        ;; All views are the same now: count the differences once.
        (setq problems (org-tasksync-cfz--compare
                        (org-tasksync-cfz--state (car org-tasksync-cfz--writers) t)
                        (org-tasksync-cfz--state (car org-tasksync-cfz--writers)) nil
                        "after everyone pulled")))
      (dolist (n (hash-table-values (org-tasksync-state-nodes
                                     (org-tasksync-cfz--state (car org-tasksync-cfz--writers) t))))
        (org-tasksync-cfz--count :final-conflicts (length (org-tasksync-node-conflicts n))))
      (let ((first (org-tasksync-cfz--state (car org-tasksync-cfz--writers))))
        (dolist (w (cdr org-tasksync-cfz--writers))
          (setq problems (append problems
                                 (org-tasksync-cfz--compare
                                  first (org-tasksync-cfz--state w) t
                                  (format "%s differs from %s" (org-tasksync-cfz-writer-name w)
                                          (org-tasksync-cfz-writer-name (car org-tasksync-cfz--writers)))))))))
    problems))

(defun org-tasksync-compact-fuzz-run (seeds steps)
  "Run SEEDS seeds of STEPS steps; print failing seeds and exit."
  (let ((failed 0))
    (setq org-tasksync-cfz--stats nil)
    (dotimes (seed seeds)
      (let ((problems (org-tasksync-compact-fuzz-run-seed seed steps)))
        (when problems
          (cl-incf failed)
          (message "=== seed %d failed:\n%s\n--- steps:\n%s" seed
                   (string-join (seq-take problems 5) "\n")
                   (string-join (reverse org-tasksync-cfz--log) "\n")))))
    (message "compact-fuzz: %d of %d seeds failed; %S" failed seeds org-tasksync-cfz--stats)
    (kill-emacs (if (> failed 0) 1 0))))

(provide 'org-tasksync-compact-fuzz)
;;; org-tasksync-compact-fuzz.el ends here
