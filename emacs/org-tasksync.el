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

(defun org-tasksync--store ()
  "Return the store named by `org-tasksync-store' for this device."
  (unless org-tasksync-store
    (user-error "Set `org-tasksync-store' to (git URL) first"))
  (org-tasksync-store-open org-tasksync-store org-tasksync-device-name))

(defun org-tasksync--unsaved-p (file)
  "Return non-nil when a buffer visits FILE with unsaved changes."
  (when-let* ((buffer (find-buffer-visiting file)))
    (buffer-modified-p buffer)))

(defun org-tasksync--events-at (store versions)
  "Return an alist of (VERSION . EVENTS) of STORE for the versions in VERSIONS."
  (mapcar (lambda (version) (cons version (org-tasksync-store-at store version)))
          (delete-dups (mapcar #'cdr versions))))

(defun org-tasksync--import (store files)
  "Return (EVENTS SNAPSHOT HOMES) for the edits in FILES, read against STORE.
EVENTS are the new events.  SNAPSHOT is taken after reading, which may add
IDs to FILES, and is what export compares.  HOMES is from `org-tasksync-base'."
  (pcase-let* ((`(,view ,places ,drawers) (org-tasksync-org-read files))
               (snapshot (org-tasksync-org-snapshot files))
               (versions (org-tasksync-org-versions files))
               (`(,base . ,homes)
                (org-tasksync-base places versions
                                   (org-tasksync--events-at store versions))))
    (list (org-tasksync-import-events view base homes drawers) snapshot homes)))

(defun org-tasksync--deleted (events homes)
  "Return (TASK . FILE-KEY) for each task that EVENTS archive, from HOMES.
These are the tasks whose headings the user deleted since the last sync."
  (cl-loop for e in events
           when (and (eq (org-tasksync-event-field e) 'archived)
                     (eq (org-tasksync-event-value e) t))
           collect (cons (org-tasksync-event-task e)
                         (gethash (org-tasksync-event-task e) homes))))

;;;###autoload
(defun org-tasksync-sync ()
  "Sync the org files with the store: import, push, pull, export.
If the store fails, report it and write nothing; the edits stay in the org
files for the next sync.  Files with unsaved changes are left out."
  (interactive)
  (let* ((synced (org-tasksync-org-files))
         (_ (org-tasksync-org-check-archive-locations synced))
         (files (cl-remove-if #'org-tasksync--unsaved-p synced)))
    (when (< (length files) (length synced))
      (message "org-tasksync: files with unsaved changes are left out"))
    (cl-block nil
      (cl-flet ((store-call (fn &rest args)
                  (condition-case err (apply fn args)
                    (error (message "org-tasksync: sync stopped: %s"
                                    (error-message-string err))
                           (cl-return)))))
        (let* ((store (store-call #'org-tasksync--store))
               (imported (store-call #'org-tasksync--import store files))
               (listed (progn
                         (when (car imported)
                           (store-call #'org-tasksync-store-add store (car imported)))
                         (store-call #'org-tasksync-store-list store)))
               (view (car (org-tasksync-picked-view (car listed)))))
          ;; Archive files are not synced files, so the copies do not wait for export.
          (store-call #'org-tasksync-org-archive-copies
                      (org-tasksync--deleted (car imported) (nth 2 imported))
                      view)
          (run-hooks 'org-tasksync-before-export-hook)
          (if (equal (cadr imported) (org-tasksync-org-snapshot files))
              (org-tasksync-org-write files view (cdr listed)
                                      (org-tasksync-conflicts (car listed)))
            (message "org-tasksync: a file changed during the sync; nothing written")))))))

(defun org-tasksync--top-files (view)
  "Return the files under `org-directory' that hold non-archived top-level tasks of VIEW."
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
  (org-tasksync-org-check-archive-locations (org-tasksync-org-files))
  (let* ((store (org-tasksync--store))
         (listed (org-tasksync-store-list store))
         (events (car listed)))
    (when (cl-find org-tasksync-device-name events
                   :key #'org-tasksync-event-device :test #'equal)
      (user-error "The store already has events from a device named `%s'"
                  org-tasksync-device-name))
    (if (null events)
        (org-tasksync-sync)
      (let* ((backup (org-tasksync--move-to-backup (org-tasksync-org-files)))
             (view (car (org-tasksync-picked-view events)))
             (files (org-tasksync--top-files view)))
        (org-tasksync-org-write files view (cdr listed)
                                (org-tasksync-conflicts events))
        (org-tasksync--report-unlisted files)
        (message "org-tasksync: old org files moved to %s" backup)))))

(provide 'org-tasksync)
;;; org-tasksync.el ends here
