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

(defun org-tasksync-test--bad-message (line)
  "Return the message of the bad-event error LINE signals."
  (let ((err (should-error (org-tasksync-event-read line)
                           :type 'org-tasksync-bad-event)))
    (cadr err)))

(ert-deftest org-tasksync-event-round-trip-sample ()
  (let ((e (org-tasksync-event-read org-tasksync-test--line)))
    (should (equal (org-tasksync-event-value e) "DONE"))
    (should (equal (org-tasksync-event-replaces e) '("9b31")))
    (should (eq (org-tasksync-event-field e) 'todo))
    (should (equal (org-tasksync-event-write e) org-tasksync-test--line))))

(ert-deftest org-tasksync-event-round-trip-every-empty-form ()
  (dolist (case '(("todo" . "null") ("archived" . "false") ("tags" . "[]")
                  ("tags" . "[\"a\",\"b\"]") ("archived" . "true")))
    (let ((line (format "{\"id\":\"i\",\"task\":\"t\",\"field\":\"%s\",\"value\":%s,\"replaces\":[],\"at\":\"2026-02-28T23:59:59.999Z\",\"device\":\"d\"}"
                        (car case) (cdr case))))
      (should (equal (org-tasksync-event-write (org-tasksync-event-read line)) line)))))

(ert-deftest org-tasksync-event-empty-values-read-as-nil ()
  (dolist (case '(("todo" . "null") ("archived" . "false") ("tags" . "[]")))
    (let ((e (org-tasksync-event-read
              (format "{\"id\":\"i\",\"task\":\"t\",\"field\":\"%s\",\"value\":%s,\"replaces\":[],\"at\":\"2026-12-06T01:15:00.123Z\",\"device\":\"d\"}"
                      (car case) (cdr case)))))
      (should (null (org-tasksync-event-value e))))))

(ert-deftest org-tasksync-event-bad-missing-key ()
  (dolist (key '("id" "task" "field" "value" "replaces" "at" "device"))
    (let ((line (let ((table (json-parse-string org-tasksync-test--line)))
                  (remhash key table)
                  (json-serialize table))))
      (should (string-match-p (format "missing key `%s'" key)
                              (org-tasksync-test--bad-message line))))))

(ert-deftest org-tasksync-event-bad-unknown-field ()
  (should (string-match-p "unknown field `nope'"
                          (org-tasksync-test--bad-message
                           (org-tasksync-test--line-with "field" "\"nope\"")))))

(ert-deftest org-tasksync-event-bad-value-type ()
  (should (string-match-p "wrong type"
                          (org-tasksync-test--bad-message
                           (org-tasksync-test--line-with "value" "42"))))
  (should (string-match-p "wrong type"
                          (org-tasksync-test--bad-message
                           (replace-regexp-in-string
                            "\"todo\"" "\"tags\""
                            (org-tasksync-test--line-with "value" "[1]")))))
  (should (string-match-p "wrong type"
                          (org-tasksync-test--bad-message
                           (replace-regexp-in-string
                            "\"todo\"" "\"archived\""
                            (org-tasksync-test--line-with "value" "\"yes\""))))))

(ert-deftest org-tasksync-event-bad-at ()
  (dolist (at '("\"2026-12-06 01:15:00\"" "\"2026-12-06T01:15:00Z\""
                "\"2026-13-06T01:15:00.123Z\"" "\"2026-02-30T01:15:00.123Z\""
                "\"2026-12-06T25:15:00.123Z\"" "5"))
    (should (string-match-p "`at'" (org-tasksync-test--bad-message
                                    (org-tasksync-test--line-with "at" at))))))

(ert-deftest org-tasksync-event-bad-replaces ()
  (dolist (r '("\"9b31\"" "5" "[1]" "{}"))
    (should (string-match-p "`replaces'"
                            (org-tasksync-test--bad-message
                             (org-tasksync-test--line-with "replaces" r))))))

(ert-deftest org-tasksync-event-bad-json ()
  (should (string-match-p "not valid JSON" (org-tasksync-test--bad-message "{oops")))
  (should (string-match-p "not a JSON object" (org-tasksync-test--bad-message "[]"))))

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
