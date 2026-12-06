;;; org-tasksync-loop-test.el --- Randomized test of the loop rule  -*- lexical-binding: t -*-

;;; Commentary:

;; Random histories of creations and moves on several devices with partial
;; syncs, following model/tree/Tree.tla: a move replaces the candidates its
;; device shows and never puts a task under its own descendant in that
;; device's outline.  Every history is checked on every device, for several
;; orders of arrival of its events.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'org-tasksync-pick)

(defconst org-tasksync-loop-test--seeds (number-sequence 1 400)
  "One history for each seed, so a failure reproduces from its seed.")

(defconst org-tasksync-loop-test--top "file:inbox.org")

(defun org-tasksync-loop-test--rng (seed)
  "Return a function that, given N, returns the next number below N from SEED."
  (let ((state seed))
    (lambda (n)
      (setq state (mod (+ (* state 1103515245) 12345) 2147483648))
      (mod (ash state -8) n))))

(defun org-tasksync-loop-test--shuffle (list rng)
  "Return LIST in the order RNG gives."
  (let* ((v (vconcat list)))
    (cl-loop for i from (1- (length v)) downto 1
             do (cl-rotatef (aref v i) (aref v (funcall rng (1+ i)))))
    (append v nil)))

(defun org-tasksync-loop-test--event (n task parent replaces device)
  "Return the Nth event, which puts TASK under PARENT and replaces REPLACES.
Event N has the Nth time, so ids and times order alike, as in the model."
  (org-tasksync-event-create
   :id (format "e%04d" n) :task task :field 'parent :value parent
   :replaces replaces :device device
   :at (format "2026-12-06T%02d:%02d:00.000Z" (/ n 60) (mod n 60))))

(defun org-tasksync-loop-test--parents (events)
  "Return an alist of (TASK . PARENT) picked from EVENTS, sorted by task."
  (let (rows)
    (maphash (lambda (task fields) (push (cons task (cdr (assq 'parent fields))) rows))
             (car (org-tasksync-picked-view events)))
    (sort rows (lambda (a b) (string< (car a) (car b))))))

(defun org-tasksync-loop-test--reaches-top-p (parents task)
  "Non-nil when going up from TASK in PARENTS, an alist, ends at the top."
  (let ((n (length parents)))
    (while (and (> n 0) (assoc task parents))
      (setq task (cdr (assoc task parents)) n (1- n)))
    (equal task org-tasksync-loop-test--top)))

(defun org-tasksync-loop-test--descendant-p (parents task under)
  "Non-nil when UNDER is TASK or below it in PARENTS, an alist."
  (let ((n (1+ (length parents))))
    (while (and (> n 0) under (not (equal under task)))
      (setq under (cdr (assoc under parents)) n (1- n)))
    (equal under task)))

(defun org-tasksync-loop-test--history (seed)
  "Run the history of SEED.  Return (FINAL-KNOWN . ALL-KNOWN-STATES).
FINAL-KNOWN is a list of each device's events when the history ends, after
every device has pushed and pulled twice.  ALL-KNOWN-STATES lists every
\(DEVICE-EVENTS) a device held along the way."
  (let* ((rng (org-tasksync-loop-test--rng seed))
         (ntasks (+ 3 (funcall rng 3)))
         (ndev 3)
         (tasks (cl-loop for i below ntasks collect (format "t%d" i)))
         (n 0)
         (creations
          (cl-loop for task in tasks for i from 0
                   collect (org-tasksync-loop-test--event
                            (cl-incf n) task
                            (if (and (> i 0) (> (funcall rng 3) 0))
                                (nth (funcall rng i) tasks)
                              org-tasksync-loop-test--top)
                            nil "init")))
         (known (make-vector ndev creations))
         (store creations)
         (states nil))
    (dotimes (_ (+ 20 (funcall rng 30)))
      (let ((d (funcall rng ndev)))
        (pcase (funcall rng 5)
          (0 (setq store (cl-union store (aref known d) :key #'org-tasksync-event-id
                                   :test #'equal)))
          (1 (aset known d (cl-union (aref known d) store :key #'org-tasksync-event-id
                                     :test #'equal)))
          (_
           (let* ((events (aref known d))
                  (parents (org-tasksync-loop-test--parents events))
                  (task (nth (funcall rng ntasks) tasks))
                  (target (nth (funcall rng (1+ ntasks)) (append tasks '(top))))
                  (parent (if (eq target 'top) org-tasksync-loop-test--top target)))
             (unless (or (equal parent (cdr (assoc task parents)))
                         (org-tasksync-loop-test--descendant-p parents task parent))
               (push (aref known d) states)
               (aset known d
                     (cons (org-tasksync-loop-test--event
                            (cl-incf n) task parent
                            (mapcar #'org-tasksync-event-id
                                    (gethash (cons task 'parent)
                                             (org-tasksync-candidates events)))
                            (format "dev%d" d))
                           events))))))))
    (dotimes (_ 2)
      (dotimes (d ndev)
        (setq store (cl-union store (aref known d) :key #'org-tasksync-event-id :test #'equal))
        (aset known d (cl-union (aref known d) store :key #'org-tasksync-event-id
                                :test #'equal))))
    (cons (append known nil) states)))

(defun org-tasksync-loop-test--check (events rng seed)
  "Check the outline of EVENTS in several orders of arrival; return its parents.
SEED names the history in a failure."
  (let ((parents (org-tasksync-loop-test--parents events)))
    (dolist (task (mapcar #'car parents))
      (unless (org-tasksync-loop-test--reaches-top-p parents task)
        (ert-fail (list "loop in the outline" seed task parents))))
    (dolist (order (list (reverse events)
                         (org-tasksync-loop-test--shuffle events rng)
                         (org-tasksync-loop-test--shuffle events rng)))
      (unless (equal (org-tasksync-loop-test--parents order) parents)
        (ert-fail (list "outline depends on arrival order" seed))))
    parents))

(ert-deftest org-tasksync-loop-rule-keeps-every-outline-a-tree-in-every-order ()
  (let ((histories 0) (broken 0) (repeated 0))
    (dolist (seed org-tasksync-loop-test--seeds)
      (let* ((result (org-tasksync-loop-test--history seed))
             (rng (org-tasksync-loop-test--rng (* 7 seed)))
             (outlines (mapcar (lambda (events)
                                 (org-tasksync-loop-test--check events rng seed))
                               (append (car result) (cdr result))))
             (final (cl-subseq outlines 0 (length (car result)))))
        (cl-incf histories)
        (should (cl-every (lambda (o) (equal o (car final))) final))
        (let ((asides (mapcar #'org-tasksync-set-aside (append (car result) (cdr result)))))
          (when (cl-some #'identity asides) (cl-incf broken))
          (when (cl-some (lambda (aside)
                           (cl-some (lambda (e)
                                      (> (cl-count (org-tasksync-event-task e) aside
                                                   :key #'org-tasksync-event-task
                                                   :test #'equal)
                                         1))
                                    aside))
                         asides)
            (cl-incf repeated)))))
    (message "loop histories: %d, with a loop broken: %d, with the repeat step: %d"
             histories broken repeated)
    (should (> broken 0))
    (should (> repeated 0))))

(provide 'org-tasksync-loop-test)
;;; org-tasksync-loop-test.el ends here
