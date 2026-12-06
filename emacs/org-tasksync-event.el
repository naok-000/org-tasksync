;;; org-tasksync-event.el --- Events for org-tasksync  -*- lexical-binding: t -*-

;;; Commentary:

;; An event records one edit to one field of one task (DESIGN section 2).
;; `org-tasksync-event-read' is the only place that parses and validates;
;; every other function trusts an `org-tasksync-event'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'org-tasksync-field)

(define-error 'org-tasksync-bad-event "Bad org-tasksync event")

(defcustom org-tasksync-device-name (system-name)
  "Name of this device, recorded in the events it makes.
It must differ between devices that share a store."
  :type 'string
  :group 'org-tasksync)

(cl-defstruct (org-tasksync-event (:constructor org-tasksync-event-create))
  "One edit.  VALUE is a string, nil, a list of strings, or t.
REPLACES is a list of event IDs."
  id task field value replaces at device)

(defun org-tasksync--bad (fmt &rest args)
  "Signal `org-tasksync-bad-event' with a message built from FMT and ARGS."
  (signal 'org-tasksync-bad-event (list (apply #'format fmt args))))

(defun org-tasksync--valid-at-p (at)
  "Non-nil when AT is a UTC time as YYYY-MM-DDTHH:MM:SS.sssZ."
  (and (stringp at)
       (string-match
        "\\`\\([0-9]\\{4\\}\\)-\\([0-9][0-9]\\)-\\([0-9][0-9]\\)T\\([0-9][0-9]\\):\\([0-9][0-9]\\):\\([0-9][0-9]\\)\\.[0-9]\\{3\\}Z\\'"
        at)
       (let ((year (string-to-number (match-string 1 at)))
             (month (string-to-number (match-string 2 at)))
             (day (string-to-number (match-string 3 at))))
         (and (<= 1 month 12)
              (<= 1 day (org-tasksync--days-in-month month year))
              (< (string-to-number (match-string 4 at)) 24)
              (< (string-to-number (match-string 5 at)) 60)
              (< (string-to-number (match-string 6 at)) 60)))))

(defun org-tasksync--days-in-month (month year)
  "Number of days in MONTH of YEAR."
  (if (and (= month 2) (date-leap-year-p year))
      29
    (aref [31 28 31 30 31 30 31 31 30 31 30 31] (1- month))))

(defun org-tasksync--string-key (table key)
  "Return the string at KEY in TABLE, or signal a bad event."
  (let ((v (gethash key table 'missing)))
    (cond ((eq v 'missing) (org-tasksync--bad "missing key `%s'" key))
          ((not (stringp v)) (org-tasksync--bad "key `%s' is not a string" key))
          (t v))))

(defun org-tasksync--decode-value (field v)
  "Return V, a parsed JSON value of FIELD, as an Elisp value."
  (cond ((equal v (org-tasksync-field-empty field)) nil)
        ((vectorp v) (append v nil))
        (t v)))

(defun org-tasksync-event-read (line)
  "Parse and check LINE, one line of JSON, and return an event.
Signal `org-tasksync-bad-event' with a message naming the problem."
  (let ((table (condition-case err
                   (json-parse-string line :object-type 'hash-table
                                      :null-object :null :false-object :false)
                 (error (org-tasksync--bad "not valid JSON: %s"
                                           (error-message-string err))))))
    (unless (hash-table-p table)
      (org-tasksync--bad "not a JSON object"))
    (let* ((id (org-tasksync--string-key table "id"))
           (task (org-tasksync--string-key table "task"))
           (field-name (org-tasksync--string-key table "field"))
           (field (or (cl-find field-name org-tasksync-fields
                               :key (lambda (f) (symbol-name (org-tasksync-field-symbol f)))
                               :test #'equal)
                      (org-tasksync--bad "unknown field `%s'" field-name)))
           (at (org-tasksync--string-key table "at"))
           (device (org-tasksync--string-key table "device"))
           (raw (gethash "value" table 'missing))
           (replaces (gethash "replaces" table 'missing)))
      (when (eq raw 'missing) (org-tasksync--bad "missing key `value'"))
      (when (eq replaces 'missing) (org-tasksync--bad "missing key `replaces'"))
      (let ((value (org-tasksync--decode-value field raw)))
        (unless (funcall (org-tasksync-field-valid-p field) value)
          (org-tasksync--bad "value of `%s' has the wrong type: %S" field-name raw))
        (unless (org-tasksync--valid-at-p at)
          (org-tasksync--bad "malformed `at': %S" at))
        (unless (and (vectorp replaces) (cl-every #'stringp replaces))
          (org-tasksync--bad "`replaces' is not a list of event IDs"))
        (org-tasksync-event-create :id id :task task
                                   :field (org-tasksync-field-symbol field)
                                   :value value :replaces (append replaces nil)
                                   :at at :device device)))))

(defun org-tasksync-event-write (event)
  "Return EVENT as one line of JSON, keys in the order of DESIGN section 2."
  (let* ((field (org-tasksync-field-get (org-tasksync-event-field event)))
         (value (org-tasksync-event-value event)))
    (json-serialize
     `((id . ,(org-tasksync-event-id event))
       (task . ,(org-tasksync-event-task event))
       (field . ,(symbol-name (org-tasksync-event-field event)))
       (value . ,(cond ((null value) (org-tasksync-field-empty field))
                       ((consp value) (vconcat value))
                       (t value)))
       (replaces . ,(vconcat (org-tasksync-event-replaces event)))
       (at . ,(org-tasksync-event-at event))
       (device . ,(org-tasksync-event-device event))))))

(defun org-tasksync--uuid ()
  "Return a random version 4 UUID string."
  (let ((r (lambda (n) (random (ash 1 n)))))
    (format "%08x-%04x-4%03x-%04x-%04x%08x"
            (funcall r 32) (funcall r 16) (funcall r 12)
            (logior #x8000 (funcall r 14)) (funcall r 16) (funcall r 32))))

(defun org-tasksync-event-new (task field value replaces)
  "Return a new event: VALUE for FIELD of TASK, replacing the IDs in REPLACES.
It has a fresh ID, the current UTC time, and `org-tasksync-device-name'."
  (org-tasksync-event-create
   :id (org-tasksync--uuid) :task task :field field :value value
   :replaces replaces
   :at (format-time-string "%Y-%m-%dT%H:%M:%S.%3NZ" nil t)
   :device org-tasksync-device-name))

(provide 'org-tasksync-event)
;;; org-tasksync-event.el ends here
