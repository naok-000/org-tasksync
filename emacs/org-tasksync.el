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
(require 'org-tasksync-local)
(require 'org-tasksync-org)
(require 'org-tasksync-store)

(defcustom org-tasksync-store-directory (expand-file-name "~/org-tasksync-store/")
  "Directory of the git clone that shares events between devices."
  :type 'directory
  :group 'org-tasksync)

(defun org-tasksync--store ()
  "Return the git store over `org-tasksync-store-directory'."
  (org-tasksync-git-store-create :directory org-tasksync-store-directory
                                 :device org-tasksync-device-name))

(defun org-tasksync--import ()
  "Make events for the edits in the org files and record the values."
  (let* ((files (org-tasksync-org-files))
         (res (org-tasksync-import-events
               (org-tasksync-org-read files)
               (org-tasksync-local-recorded)
               (mapcar (lambda (f) (concat "file:" (file-relative-name f org-directory)))
                       files))))
    (org-tasksync-local-add (car res))
    (org-tasksync-local-set-recorded (cdr res))))

(defun org-tasksync--export (&optional files)
  "Write the picked values into FILES and record what the org files show.
FILES defaults to the synced files; it names where new tasks may be inserted."
  (let ((picked (org-tasksync-picked-view (org-tasksync-local-events))))
    (org-tasksync-org-write (or files (org-tasksync-org-files)) (car picked))
    (org-tasksync-local-set-recorded
     (org-tasksync-recorded-after-export
      (org-tasksync-org-read (org-tasksync-org-files))
      (car picked) (cdr picked) (org-tasksync-local-recorded)))))

(defun org-tasksync--exchange ()
  "Push the local events the store lacks and pull the ones this device lacks."
  (let* ((store (org-tasksync--store))
         (remote (org-tasksync-store-list store))
         (have (make-hash-table :test #'equal)))
    (dolist (e remote) (puthash (org-tasksync-event-id e) t have))
    (org-tasksync-local-add remote)
    (org-tasksync-store-add
     store (cl-remove-if (lambda (e) (gethash (org-tasksync-event-id e) have))
                         (org-tasksync-local-events)))))

;;;###autoload
(defun org-tasksync-sync ()
  "Sync the org files with the store: import, push, pull, import, export.
If the store fails, report the error and still import and export locally."
  (interactive)
  (org-tasksync--import)
  (condition-case err
      (org-tasksync--exchange)
    (error (message "org-tasksync: store failed: %s" (error-message-string err))))
  (org-tasksync--import)
  (org-tasksync--export))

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
  "Move FILES into a new backup folder in `org-tasksync-state-directory'.
Buffers visiting them are saved first and then killed.  Return the folder."
  (let ((backup (expand-file-name
                 (format-time-string "backup-%Y%m%dT%H%M%S/")
                 org-tasksync-state-directory)))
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
Refuse if the store already has a file for this device name."
  (interactive)
  (let ((events (org-tasksync-store-list (org-tasksync--store))))
    (when (file-exists-p (expand-file-name (concat org-tasksync-device-name ".jsonl")
                                           org-tasksync-store-directory))
      (user-error "The store already has events from a device named `%s'"
                  org-tasksync-device-name))
    (if (null events)
        (org-tasksync-sync)
      (let ((backup (org-tasksync--move-to-backup (org-tasksync-org-files))))
        (when (file-exists-p (org-tasksync--state-file "events.jsonl"))
          (delete-file (org-tasksync--state-file "events.jsonl")))
        (org-tasksync-local-set-recorded (make-hash-table :test #'equal))
        (org-tasksync-local-add events)
        (let ((view (car (org-tasksync-picked-view (org-tasksync-local-events)))))
          (org-tasksync--export (org-tasksync--top-files view))
          (org-tasksync--report-unlisted (org-tasksync--top-files view)))
        (message "org-tasksync: old org files moved to %s" backup)))))

(provide 'org-tasksync)
;;; org-tasksync.el ends here
