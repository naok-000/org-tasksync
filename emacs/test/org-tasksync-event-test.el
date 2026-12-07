;;; org-tasksync-event-test.el --- Tests for events  -*- lexical-binding: t -*-

;;; Code:

(require 'ert)
(require 'org-tasksync-event)

(defconst org-tasksync-test--line
  "{\"id\":\"0f8e2c4a-0000-4000-8000-000000000001\",\"task\":\"6c1e\",\"field\":\"todo\",\"value\":\"DONE\",\"replaces\":[\"9b31\"],\"at\":\"2026-12-06T01:15:00.123Z\",\"device\":\"mac\"}")

(defun org-tasksync-test--line-with (key json)
  "Return the sample line with KEY's value replaced by the JSON text JSON."
  (replace-regexp-in-string
   (format "\"%s\":\\(\"[^\"]*\"\\|\\[[^]]*\\]\\)" key)
   (format "\"%s\":%s" key json) org-tasksync-test--line t t))

(defun org-tasksync-test--rejected (line)
  "Fail the test unless reading LINE signals a bad-event error."
  (should-error (org-tasksync-event-read line) :type 'org-tasksync-bad-event))

(ert-deftest org-tasksync-event-round-trip-sample ()
  (let ((e (org-tasksync-event-read org-tasksync-test--line)))
    (should (equal (org-tasksync-event-value e) "DONE"))
    (should (equal (org-tasksync-event-replaces e) '("9b31")))
    (should (eq (org-tasksync-event-field e) 'todo))
    (should (equal (org-tasksync-event-write e) org-tasksync-test--line))))

(ert-deftest org-tasksync-event-bad-missing-key ()
  (dolist (key '("id" "task" "field" "value" "replaces" "at" "device"))
    (org-tasksync-test--rejected
     (let ((table (json-parse-string org-tasksync-test--line)))
       (remhash key table)
       (json-serialize table)))))

(ert-deftest org-tasksync-event-bad-unknown-field ()
  (org-tasksync-test--rejected (org-tasksync-test--line-with "field" "\"nope\"")))

(ert-deftest org-tasksync-event-bad-value-type ()
  (org-tasksync-test--rejected (org-tasksync-test--line-with "value" "42"))
  (org-tasksync-test--rejected
   (replace-regexp-in-string "\"todo\"" "\"tags\""
                             (org-tasksync-test--line-with "value" "[1]")))
  (org-tasksync-test--rejected
   (replace-regexp-in-string "\"todo\"" "\"archived\""
                             (org-tasksync-test--line-with "value" "\"yes\""))))

(ert-deftest org-tasksync-event-bad-at ()
  (dolist (at '("\"2026-12-06 01:15:00\"" "\"2026-12-06T01:15:00Z\""
                "\"2026-13-06T01:15:00.123Z\"" "\"2026-02-30T01:15:00.123Z\""
                "\"2026-12-06T25:15:00.123Z\"" "5"))
    (org-tasksync-test--rejected (org-tasksync-test--line-with "at" at))))

(ert-deftest org-tasksync-event-bad-replaces ()
  (dolist (r '("\"9b31\"" "5" "[1]" "{}"))
    (org-tasksync-test--rejected (org-tasksync-test--line-with "replaces" r))))

(ert-deftest org-tasksync-event-bad-json ()
  (org-tasksync-test--rejected "{oops")
  (org-tasksync-test--rejected "[]"))

(ert-deftest org-tasksync-event-new-makes-fresh-valid-events ()
  (let* ((org-tasksync-device-name "test-dev")
         (a (org-tasksync-event-new "t1" 'tags '("x") '("r1")))
         (b (org-tasksync-event-new "t1" 'tags '("x") '("r1"))))
    (should-not (equal (org-tasksync-event-id a) (org-tasksync-event-id b)))
    (should (string-match-p "\\`[0-9a-f]\\{8\\}-[0-9a-f]\\{4\\}-4[0-9a-f]\\{3\\}-[89ab][0-9a-f]\\{3\\}-[0-9a-f]\\{12\\}\\'"
                            (org-tasksync-event-id a)))
    (should (equal (org-tasksync-event-device a) "test-dev"))
    (let ((back (org-tasksync-event-read (org-tasksync-event-write a))))
      (should (equal back a)))))

(defconst org-tasksync-test--lines-file
  (expand-file-name "../../spec/lines/events.jsonl"
                    (file-name-directory (or load-file-name buffer-file-name))))

(ert-deftest org-tasksync-canonical-lines-round-trip-byte-for-byte ()
  "Every line of spec/lines/events.jsonl is what the writer makes of it.
The writer returns UTF-8 bytes, so the file is read as bytes too."
  (let ((bytes (with-temp-buffer
                 (set-buffer-multibyte nil)
                 (insert-file-contents-literally org-tasksync-test--lines-file)
                 (buffer-string)))
        (written nil))
    (dolist (line (split-string bytes "\n" t))
      (push (org-tasksync-event-write (org-tasksync-event-read line)) written)
      (should (equal (car written) line)))
    (should (equal (mapconcat (lambda (l) (concat l "\n")) (nreverse written) "")
                   bytes))))

(provide 'org-tasksync-event-test)
;;; org-tasksync-event-test.el ends here
