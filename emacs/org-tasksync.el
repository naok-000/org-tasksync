;;; org-tasksync.el --- Keep org TODOs in step through a git repository  -*- lexical-binding: t -*-

;; Package-Requires: ((emacs "29.1"))

;;; Commentary:

;; The commands that tie the units together (DESIGN sections 6 and 7):
;; `org-tasksync-sync' runs a sync, and `org-tasksync-setup' adds a device.

;;; Code:

(require 'cl-lib)
(require 'org-tasksync-event)
(require 'org-tasksync-pick)
(require 'org-tasksync-diff)
(require 'org-tasksync-org)
(require 'org-tasksync-store)

(defvar org-tasksync-before-export-hook nil
  "Normal hook run in `org-tasksync-sync' just before export checks the files.
It exists so that tests can change a file between import and export.")

;; A sync has three steps (docs/EMACS.md, unit 9).  Read and write run in the
;; main thread and touch only the local clone; send runs in a child Emacs and
;; is the only step on the network.

(defvar org-tasksync--saving nil
  "Non-nil while the sync itself saves buffers, so those saves start no sync.")

(defvar org-tasksync--job nil
  "The running sync, an `org-tasksync--job', or nil when none runs.")

(defvar org-tasksync--again nil
  "Non-nil when a sync was asked for while one ran: one more starts after it.")

(defvar org-tasksync-status nil
  "The last outcome, one of four lists, or nil before the first sync.
`(syncing)', `(synced TIME CONFLICTS)', `(unsent TIME COUNT MESSAGE)' when the
send failed, and `(stopped MESSAGE)' when the read or write step failed or the
store lost content.  TIME is the last successful sync, CONFLICTS the number
of conflicting fields, COUNT the edits waiting to be sent.")

(cl-defstruct (org-tasksync--job (:constructor org-tasksync--job-create))
  "One running sync.
FILES were read and SNAPSHOT is what they looked like.  EVENTS were imported,
HOMES is from `org-tasksync-base'.  PROCESS is the child Emacs that sends,
reading EVENTS-FILE.  COMMAND-P is non-nil when the user ran the command.
CLONING is non-nil when the clone was missing, so nothing was read.  TIME is
the last successful sync when this one began."
  files snapshot events homes process command-p events-file cloning time)

(defun org-tasksync--store (&optional local)
  "Return the store named by `org-tasksync-store' for this device.
With LOCAL non-nil, never reach the remote; nil when the clone is missing."
  (unless org-tasksync-store
    (user-error "Set `org-tasksync-store' to (git URL) first"))
  (org-tasksync-store-open org-tasksync-store org-tasksync-device-name local))

(defun org-tasksync--unsaved-p (file)
  "Return non-nil when a buffer visits FILE with unsaved changes."
  (when-let* ((buffer (find-buffer-visiting file)))
    (buffer-modified-p buffer)))

(defun org-tasksync--events-at (store versions)
  "Return an alist of (VERSION . EVENTS) of STORE for the versions in VERSIONS."
  (mapcar (lambda (version) (cons version (org-tasksync-store-at store version)))
          (delete-dups (mapcar #'cdr versions))))

(defun org-tasksync--own-events (store)
  "Return the events of this device that STORE knows."
  (cl-remove-if-not (lambda (e) (equal (org-tasksync-event-device e)
                                       org-tasksync-device-name))
                    (car (org-tasksync-store-known store))))

(defun org-tasksync--import (store files)
  "Return (EVENTS SNAPSHOT HOMES) for the edits in FILES, read against STORE.
EVENTS are the new events.  SNAPSHOT is taken after reading, which may add
IDs to FILES, and is what export compares.  HOMES is from `org-tasksync-base'."
  (pcase-let* ((`(,view ,places ,drawers) (org-tasksync-org-read files))
               (snapshot (org-tasksync-org-snapshot files))
               (versions (org-tasksync-org-versions files))
               (`(,base . ,homes)
                (org-tasksync-base places versions
                                   (org-tasksync--events-at store versions)
                                   (org-tasksync--own-events store))))
    (list (org-tasksync-import-events view base homes drawers) snapshot homes)))

(defun org-tasksync--deleted (events homes)
  "Return (TASK . FILE-KEY) for each task that EVENTS archive, from HOMES.
These are the tasks whose headings the user deleted since the last sync."
  (cl-loop for e in events
           when (and (eq (org-tasksync-event-field e) 'archived)
                     (eq (org-tasksync-event-value e) t))
           collect (cons (org-tasksync-event-task e)
                         (gethash (org-tasksync-event-task e) homes))))

(defun org-tasksync--set-status (status)
  "Make STATUS the value of `org-tasksync-status' and refresh the mode line."
  (setq org-tasksync-status status)
  (force-mode-line-update t))

(defun org-tasksync--last-time ()
  "Return the time of the last successful sync that the status holds, or nil."
  (pcase org-tasksync-status
    (`(synced ,time . ,_) time)
    (`(unsent ,time . ,_) time)))

(defun org-tasksync-status-string ()
  "Return the mode-line string for `org-tasksync-status'."
  (pcase-let ((`(,text ,help)
               (pcase org-tasksync-status
                 ('nil '("" ""))
                 (`(syncing) '("TS↻" "org-tasksync: syncing"))
                 (`(synced ,time ,conflicts)
                  (list (if (> conflicts 0) (format "TS⚠%d" conflicts) "TS✓")
                        (format "org-tasksync: synced at %s%s" (org-tasksync--format-time time)
                                (if (> conflicts 0)
                                    (format ", %d conflicting field(s)" conflicts) ""))))
                 (`(unsent ,time ,count ,message)
                  (list (if (> count 0) (format "TS↑%d" count) "TS↑")
                        (format "org-tasksync: could not reach the store: %s\nLast sync: %s"
                                message (org-tasksync--format-time time))))
                 (`(stopped ,message) (list "TS!" (format "org-tasksync: stopped: %s" message))))))
    (if (string-empty-p text)
        ""
      (propertize text 'help-echo help 'mouse-face 'mode-line-highlight
                  'local-map (define-keymap "<mode-line> <mouse-1>" #'org-tasksync-sync)))))

(defun org-tasksync--format-time (time)
  "Return TIME, or \"never\" when it is nil, as local time."
  (if time (format-time-string "%F %T" time) "never"))

(defun org-tasksync--report (job text)
  "Say TEXT in the echo area when the user ran the command that started JOB."
  (when (org-tasksync--job-command-p job)
    (message "org-tasksync: %s" text)))

(defun org-tasksync--begin (command-p)
  "Read the files and start the child Emacs.  COMMAND-P: the user ran the command."
  (let* ((synced (org-tasksync-org-files))
         (_ (org-tasksync-org-check-archive-locations synced))
         (files (cl-remove-if #'org-tasksync--unsaved-p synced))
         (store (org-tasksync--store t))
         (job (org-tasksync--job-create :command-p command-p :cloning (null store)
                                        :time (org-tasksync--last-time))))
    (when (and command-p (< (length files) (length synced)))
      (message "org-tasksync: files with unsaved changes are left out"))
    (org-tasksync--set-status '(syncing))
    (when store
      (pcase-let ((`(,events ,snapshot ,homes)
                   (let ((org-tasksync--saving t)) (org-tasksync--import store files))))
        (setf (org-tasksync--job-files job) files
              (org-tasksync--job-events job) events
              (org-tasksync--job-snapshot job) snapshot
              (org-tasksync--job-homes job) homes)))
    (setq org-tasksync--job job)
    (org-tasksync--launch job)))

(defun org-tasksync--start (command-p)
  "Start a sync, or ask for one more when one runs.  COMMAND-P: the user ran it."
  (if org-tasksync--job
      (progn (setq org-tasksync--again t)
             (when command-p
               (setf (org-tasksync--job-command-p org-tasksync--job) t)))
    (condition-case err (org-tasksync--begin command-p)
      (user-error (setq org-tasksync--job nil)
                  (org-tasksync--set-status `(stopped ,(error-message-string err)))
                  (when command-p (signal (car err) (cdr err))))
      (error (setq org-tasksync--job nil)
             (org-tasksync--set-status `(stopped ,(error-message-string err)))
             (when command-p
               (message "org-tasksync: sync stopped: %s" (error-message-string err)))))))

(defun org-tasksync--launch (job)
  "Start the child Emacs of JOB, which sends the events of JOB to the store."
  (let ((file (make-temp-file "org-tasksync-events"))
        (library (or (locate-library "org-tasksync-store")
                     (error "Cannot find org-tasksync-store on `load-path'"))))
    (let ((coding-system-for-write 'utf-8-unix))
      (with-temp-file file
        (dolist (e (org-tasksync--job-events job))
          (insert (org-tasksync-event-write e) "\n"))))
    (setf (org-tasksync--job-events-file job) file
          (org-tasksync--job-process job)
          (make-process
           :name "org-tasksync"
           :buffer (generate-new-buffer " *org-tasksync-child*")
           :connection-type 'pipe
           :command (list (expand-file-name invocation-name invocation-directory)
                          "--batch" "-Q" "-L" (file-name-directory library)
                          "-l" "org-tasksync-store" "-f" "org-tasksync-store-batch-send"
                          (prin1-to-string org-tasksync-store) org-tasksync-device-name
                          (expand-file-name org-tasksync-cache-directory) file)
           :sentinel #'org-tasksync--sentinel))))

(defun org-tasksync--sentinel (process _event)
  "End the sync of PROCESS when the child has exited: write, or report."
  (when (and (memq (process-status process) '(exit signal))
             org-tasksync--job
             (eq process (org-tasksync--job-process org-tasksync--job)))
    (let* ((job (prog1 org-tasksync--job (setq org-tasksync--job nil)))
           (code (process-exit-status process))
           (output (with-current-buffer (process-buffer process)
                     (string-trim (buffer-string)))))
      (kill-buffer (process-buffer process))
      (ignore-errors (delete-file (org-tasksync--job-events-file job)))
      (condition-case err (org-tasksync--finish job code output)
        (error (org-tasksync--set-status `(stopped ,(error-message-string err)))
               (org-tasksync--report job (format "sync stopped: %s" (error-message-string err)))))
      (when org-tasksync--again
        (setq org-tasksync--again nil)
        (org-tasksync--start nil)))))

(defun org-tasksync--finish (job code output)
  "Finish JOB after its child exited with CODE and printed OUTPUT."
  (let ((time (org-tasksync--job-time job)))
    (pcase code
      (0 (if (org-tasksync--job-cloning job)
             (setq org-tasksync--again t)
           (org-tasksync--write job)))
      (3 (org-tasksync--set-status `(stopped ,output))
         (org-tasksync--report job (format "sync stopped: %s" output)))
      (_ (org-tasksync--set-status
          `(unsent ,time ,(length (org-tasksync--job-events job)) ,output))
         (org-tasksync--report job (format "sync stopped: %s" output))))))

(defun org-tasksync--write (job)
  "Write what the clone knows into the files of JOB, if they are as JOB read them."
  (let* ((files (org-tasksync--job-files job))
         (listed (org-tasksync-store-known (org-tasksync--store t)))
         (view (car (org-tasksync-picked-view (car listed))))
         (conflicts (org-tasksync-conflicts (car listed)))
         (count 0))
    ;; Archive files are not synced files, so the copies do not wait for export.
    (let ((org-tasksync--saving t))
      (org-tasksync-org-archive-copies
       (org-tasksync--deleted (org-tasksync--job-events job) (org-tasksync--job-homes job))
       view))
    (run-hooks 'org-tasksync-before-export-hook)
    (if (equal (org-tasksync--job-snapshot job) (org-tasksync-org-snapshot files))
        (let ((org-tasksync--saving t))
          (org-tasksync-org-write files view (cdr listed) conflicts))
      (org-tasksync--report job "a file changed during the sync; nothing written"))
    (maphash (lambda (_ fields) (cl-incf count (length fields))) conflicts)
    (org-tasksync--set-status `(synced ,(current-time) ,count))
    (org-tasksync--report job "synced")))

;;;###autoload
(defun org-tasksync-sync ()
  "Sync the org files with the store in the background and return at once.
The send runs in a child Emacs.  The outcome is shown in the echo area, and in
`org-tasksync-status'.  If the store fails, nothing is written and the edits
stay in the org files for the next sync.  Files with unsaved changes are left
out.  If a sync is running, one more starts after it."
  (interactive)
  (org-tasksync--start t))

(defun org-tasksync-wait (&optional timeout)
  "Wait until no sync runs, at most TIMEOUT seconds (default 120)."
  (let ((deadline (+ (float-time) (or timeout 120))))
    (while org-tasksync--job
      (when (> (float-time) deadline) (error "A sync is still running"))
      (accept-process-output nil 0.05))))

(defun org-tasksync--top-files (view)
  "Return the files under `org-directory' that hold top-level tasks of VIEW.
Archived tasks do not count."
  (let (files)
    (maphash (lambda (_ fields)
               (let ((parent (cdr (assq 'parent fields))))
                 (when (and (stringp parent) (string-prefix-p "file:" parent)
                            (not (eq (cdr (assq 'archived fields)) t)))
                   (let ((file (expand-file-name (substring parent 5) org-directory)))
                     (when (file-in-directory-p file org-directory)
                       (cl-pushnew file files :test #'equal))))))
             view)
    (sort files #'string<)))

(defun org-tasksync--report-unlisted (files)
  "Report with `message' the FILES that `org-agenda-files' lacks."
  (let ((unlisted (cl-remove-if (lambda (f) (cl-member f (org-agenda-files) :test #'file-equal-p))
                                files)))
    (when unlisted
      (message "org-tasksync: written files not in `org-agenda-files': %s"
               (string-join unlisted ", ")))))

(defun org-tasksync--move-to-backup (files)
  "Move FILES into a new folder `org-tasksync-backup-TIMESTAMP' of `org-directory'.
Each file keeps its path relative to `org-directory'.  Buffers visiting them
are saved first and then killed.  Return the folder."
  (let ((backup (expand-file-name
                 (format-time-string "org-tasksync-backup-%Y%m%dT%H%M%S/")
                 org-directory)))
    (make-directory backup t)
    (dolist (file files)
      (when-let* ((buffer (find-buffer-visiting file)))
        (with-current-buffer buffer
          (when (buffer-modified-p) (let ((inhibit-message t)) (save-buffer))))
        (kill-buffer buffer))
      (let ((target (expand-file-name (file-relative-name file org-directory) backup)))
        (make-directory (file-name-directory target) t)
        (rename-file file target)))
    backup))

;;;###autoload
(defun org-tasksync-setup ()
  "Add this device.
With an empty store, adopt the org files and sync.  Otherwise move the org
files to a backup folder, pull every event, and write fresh org files.
Refuse if the store already has an event from this device name."
  (interactive)
  (when org-tasksync--job (user-error "A sync is running; try again when it ends"))
  (org-tasksync-org-check-archive-locations (org-tasksync-org-files))
  (let* ((store (org-tasksync--store))
         (listed (org-tasksync-store-list store))
         (events (car listed)))
    (when (cl-find org-tasksync-device-name events
                   :key #'org-tasksync-event-device :test #'equal)
      (user-error "The store already has events from a device named `%s'"
                  org-tasksync-device-name))
    (if (null events)
        (progn (org-tasksync-sync) (org-tasksync-wait))
      (let* ((org-tasksync--saving t)
             (backup (org-tasksync--move-to-backup (org-tasksync-org-files)))
             (view (car (org-tasksync-picked-view events)))
             (files (org-tasksync--top-files view)))
        (org-tasksync-org-write files view (cdr listed)
                                (org-tasksync-conflicts events))
        (org-tasksync--report-unlisted files)
        (message "org-tasksync: old org files moved to %s" backup)))))

(provide 'org-tasksync)
;;; org-tasksync.el ends here
