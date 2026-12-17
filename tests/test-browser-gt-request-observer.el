;;; test-browser-gt-request-observer.el --- Tests for request observers  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; The Emacs side of request observers: what OBSERVE_REQUESTS and
;; UNOBSERVE_REQUESTS send, and how REQUEST_OBSERVED reaches the
;; observer's callback.  `browser-gt-request' is stubbed; no browser
;; is involved.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'json)
(require 'browser-gt-test-helper)

(defmacro browser-gt-test-with-requests (sent reply &rest body)
  "Run BODY with `browser-gt-request' stubbed.
Each request is pushed onto the variable SENT as (NAME PAYLOAD);
REPLY is the response returned."
  (declare (indent 2) (debug t))
  `(let ((browser-gt--request-observers nil))
     (cl-letf (((symbol-function 'browser-gt-request)
                (lambda (name &optional payload _client)
                  (push (list name payload) ,sent)
                  ,reply)))
       ,@body)))

(ert-deftest browser-gt-test-observe-sends-filter ()
  "Observing sends the filter with an id; lists go out as JSON arrays."
  (let ((sent nil))
    (browser-gt-test-with-requests sent '(:status "ok")
      (let* ((id (browser-gt-observe-requests
                  '(:urls ("https://*.example.com/*") :contentType "xml" :tabId 7)
                  #'ignore))
             (payload (cadr (car sent))))
        (should (equal (car (car sent)) "OBSERVE_REQUESTS"))
        (should (string-prefix-p "observer-" id))
        (should (equal (plist-get payload :id) id))
        (should (equal (plist-get payload :urls) ["https://*.example.com/*"]))
        (should (equal (plist-get payload :tabId) 7))
        (should (equal (json-encode payload)
                       (format "{\"id\":\"%s\",\"urls\":[\"https://*.example.com/*\"],\
\"contentType\":\"xml\",\"tabId\":7}" id)))
        (should (assoc id browser-gt--request-observers))))))

(ert-deftest browser-gt-test-observe-refused ()
  "An observer the browser refuses signals an error and is not kept."
  (let ((sent nil))
    (browser-gt-test-with-requests sent '(:status "error" :message "bad pattern")
      (should-error (browser-gt-observe-requests '(:urls ("x")) #'ignore))
      (should-not browser-gt--request-observers))))

(ert-deftest browser-gt-test-request-observed-callback ()
  "REQUEST_OBSERVED calls the observer's callback with the event."
  (let ((sent nil) (seen nil))
    (browser-gt-test-with-requests sent '(:status "ok")
      (let* ((id (browser-gt-observe-requests '(:urls ("https://*/*"))
                                              (lambda (event) (push event seen))))
             (event (list :observer id :url "https://a.example/s.xml"
                          :contentType "text/xml")))
        (should (equal (browser-gt--handle-request-observed event) '(:status "ok")))
        (should (equal seen (list event)))))))

(ert-deftest browser-gt-test-request-observed-unknown ()
  "An event for an observer Emacs does not know is answered unknown-observer."
  (let ((browser-gt--request-observers nil))
    (should (equal (browser-gt--handle-request-observed '(:observer "observer-x"))
                   '(:status "unknown-observer")))))

(ert-deftest browser-gt-test-request-observed-callback-error ()
  "A callback that signals is reported, and the event still answered ok."
  (let ((sent nil) (warned nil))
    (browser-gt-test-with-requests sent '(:status "ok")
      (cl-letf (((symbol-function 'browser-gt--warn)
                 (lambda (&rest args) (push args warned))))
        (let ((id (browser-gt-observe-requests '(:urls ("https://*/*"))
                                               (lambda (_) (error "Boom")))))
          (should (equal (browser-gt--handle-request-observed (list :observer id))
                         '(:status "ok")))
          (should warned))))))

(ert-deftest browser-gt-test-unobserve ()
  "Unobserving forgets the callback and tells the browser."
  (let ((sent nil))
    (browser-gt-test-with-requests sent '(:status "ok")
      (let ((id (browser-gt-observe-requests '(:urls ("https://*/*")) #'ignore)))
        (browser-gt-unobserve-requests id)
        (should (equal (car sent) (list "UNOBSERVE_REQUESTS" (list :id id))))
        (should-not browser-gt--request-observers)
        (should (equal (browser-gt--handle-request-observed (list :observer id))
                       '(:status "unknown-observer")))))))

(ert-deftest browser-gt-test-request-observed-registered ()
  "REQUEST_OBSERVED is a registered handler."
  (should (eq (cdr (assoc "REQUEST_OBSERVED" browser-gt--handlers))
              #'browser-gt--handle-request-observed)))

(provide 'test-browser-gt-request-observer)

;;; test-browser-gt-request-observer.el ends here
