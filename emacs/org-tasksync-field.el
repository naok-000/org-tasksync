;;; org-tasksync-field.el --- Field registry for org-tasksync  -*- lexical-binding: t -*-

;;; Commentary:

;; One entry per synced field (DESIGN section 3).  Code that needs
;; per-field behaviour looks it up here instead of branching on names.

;;; Code:

(require 'cl-lib)

(cl-defstruct (org-tasksync-field (:constructor org-tasksync-field-create))
  "A synced field.
SYMBOL names it.  EMPTY is how an empty value is written to JSON:
`:null', `:false' or [].  VALID-P checks a decoded value's type.
READER and WRITER are for the Org adapter and are nil until it exists."
  symbol empty valid-p reader writer)

(defun org-tasksync--string-or-nil-p (v)
  "Non-nil when V is a string or nil."
  (or (null v) (stringp v)))

(defconst org-tasksync-fields
  (list
   (org-tasksync-field-create :symbol 'title :empty :null :valid-p #'stringp)
   (org-tasksync-field-create :symbol 'body :empty :null :valid-p #'stringp)
   (org-tasksync-field-create :symbol 'todo :empty :null
                              :valid-p #'org-tasksync--string-or-nil-p)
   (org-tasksync-field-create :symbol 'priority :empty :null
                              :valid-p (lambda (v) (member v '(nil "A" "B" "C"))))
   (org-tasksync-field-create :symbol 'tags :empty []
                              :valid-p (lambda (v)
                                         (and (listp v) (cl-every #'stringp v))))
   (org-tasksync-field-create :symbol 'scheduled :empty :null
                              :valid-p #'org-tasksync--string-or-nil-p)
   (org-tasksync-field-create :symbol 'deadline :empty :null
                              :valid-p #'org-tasksync--string-or-nil-p)
   (org-tasksync-field-create :symbol 'parent :empty :null :valid-p #'stringp)
   (org-tasksync-field-create :symbol 'archived :empty :false
                              :valid-p (lambda (v) (memq v '(nil t)))))
  "The registry: a list of `org-tasksync-field' structs.")

(defun org-tasksync-field-get (field)
  "Return the registry entry for FIELD, a symbol, or nil if there is none."
  (cl-find field org-tasksync-fields :key #'org-tasksync-field-symbol))

(provide 'org-tasksync-field)
;;; org-tasksync-field.el ends here
