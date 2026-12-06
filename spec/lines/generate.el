;;; generate.el --- Write spec/lines/events.jsonl  -*- lexical-binding: t -*-

;; Run from the repository root:
;;   emacs -Q --batch -L emacs -l spec/lines/generate.el
;; The lines are the output of `org-tasksync-event-write', so that is the
;; canonical form.  Do not edit events.jsonl by hand.

(require 'cl-lib)
(require 'org-tasksync-event)

(defconst generate--control
  (apply #'string (number-sequence 0 31))
  "Every ASCII control character, NUL to US.")

(defun generate--ev (n field value &optional replaces text)
  "Return the Nth event, for FIELD with VALUE, replacing REPLACES.
TEXT is the device name."
  (org-tasksync-event-create
   :id (format "00000000-0000-4000-8000-%012d" n)
   :task "6c1e0000-0000-4000-8000-000000000001"
   :field field :value value :replaces replaces
   :at (format "2026-12-06T01:15:%02d.%03dZ" (mod n 60) (* n 7))
   :device (or text "mac")))

(defconst generate--events
  (let ((n 0))
    (cl-flet ((e (field value &optional replaces device)
                (generate--ev (cl-incf n) field value replaces device)))
      (list
       (e 'title "Buy milk")
       (e 'title "" '("a"))
       (e 'body "Two bottles\n")
       (e 'todo "TODO")
       (e 'todo nil '("a" "b"))
       (e 'priority "A")
       (e 'priority nil)
       (e 'tags '("errand" "home") '("a" "b" "c"))
       (e 'tags nil)
       (e 'scheduled "<2026-12-07 Mon 09:00>")
       (e 'deadline nil)
       (e 'parent "file:inbox.org")
       (e 'parent "9b31d7e0-0000-4000-8000-000000000002" '("a" "b" "c" "d"))
       (e 'archived nil)
       (e 'archived t)
       (e 'title "牛乳を買う 日本語")
       (e 'title "emoji \N{U+1F600} and \N{U+1F468}\N{U+200D}\N{U+1F469}")
       (e 'title "say \"hi\" and \\ back / slash")
       (e 'body "a\ttab\nsecond line\r\nthird\n\n")
       (e 'body generate--control)
       (e 'body "del\x7f nbsp\N{U+00A0} ls\N{U+2028} ps\N{U+2029} bom\N{U+FEFF}")
       (e 'body "e\N{U+0301} \N{U+00E9}")
       (e 'tags '("日本語" "a\"b" "tab\t" "") '("x"))
       (e 'title "task" nil "ホスト \N{U+1F4BB} \"q\"")))))

(let ((coding-system-for-write 'utf-8-unix))
  (with-temp-file "spec/lines/events.jsonl"
    (dolist (ev generate--events)
      (insert (org-tasksync-event-write ev) "\n"))))
