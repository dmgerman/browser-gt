;;; test-browser-gt-navigate.el --- Tests for loading a URL in a tab  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; The Emacs side of NAVIGATE_TAB: what `browser-gt-navigate-tab'
;; sends, what it refuses before sending, and that the request waits
;; as long as an eval does (the browser may show its consent overlay).
;; `browser-gt-request' and `browser-gt-connected-clients' are stubbed;
;; no browser is involved.  The consent rules themselves live in the
;; extension (extension/src/consent.js).

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'browser-gt-test-helper)

(defmacro browser-gt-test-with-navigate (sent &rest body)
  "Run BODY with a connected \"chrome\" and `browser-gt-request' stubbed.
Each request is pushed onto the variable SENT as (NAME PAYLOAD CLIENT)."
  (declare (indent 1) (debug t))
  `(cl-letf (((symbol-function 'browser-gt-connected-clients)
              (lambda () '("chrome")))
             ((symbol-function 'browser-gt-request)
              (lambda (name &optional payload client)
                (push (list name payload client) ,sent)
                '(:id 7 :url "https://www.example.com/b"))))
     ,@body))

(ert-deftest browser-gt-test-navigate-sends-id-and-url ()
  "Navigating sends NAVIGATE_TAB with the tab id and URL to its browser."
  (let ((sent nil))
    (browser-gt-test-with-navigate sent
      (should (equal (browser-gt-navigate-tab
                      '(:id 7 :browser-gt-browser "chrome")
                      "https://www.example.com/b")
                     '(:id 7 :url "https://www.example.com/b")))
      (should (equal sent '(("NAVIGATE_TAB"
                             (:id 7 :url "https://www.example.com/b")
                             "chrome")))))))

(ert-deftest browser-gt-test-navigate-refuses-bad-arguments ()
  "A tab without id or browser, or a missing URL, sends nothing."
  (let ((sent nil))
    (browser-gt-test-with-navigate sent
      (should-error (browser-gt-navigate-tab '(:browser-gt-browser "chrome")
                                             "https://a.example/")
                    :type 'user-error)
      (should-error (browser-gt-navigate-tab '(:id 7) "https://a.example/")
                    :type 'user-error)
      (should-error (browser-gt-navigate-tab
                     '(:id 7 :browser-gt-browser "chrome") "")
                    :type 'user-error)
      (should-error (browser-gt-navigate-tab
                     '(:id 7 :browser-gt-browser "chrome") nil)
                    :type 'user-error)
      (should-error (browser-gt-navigate-tab
                     '(:id 7 :browser-gt-browser "firefox") "https://a.example/")
                    :type 'user-error)
      (should (null sent)))))

(ert-deftest browser-gt-test-navigate-waits-for-consent ()
  "NAVIGATE_TAB, like an eval, outlasts the 30 s consent overlay."
  (let ((browser-gt-request-timeout 10)
        (browser-gt-eval-request-timeout 30))
    (should (= (browser-gt--effective-timeout "NAVIGATE_TAB") 30))
    (should (= (browser-gt--effective-timeout "EVAL_IN_ACTIVE_TAB") 30))
    (should (= (browser-gt--effective-timeout "RELOAD_TAB") 10))))

(provide 'test-browser-gt-navigate)
;;; test-browser-gt-navigate.el ends here
