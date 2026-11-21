;;; browser-gt-test-helper.el --- Scaffolding for the browser-gt suite  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Shared helpers for the ERT suite.  No test talks to a browser or
;; starts the WebSocket server: the tab manager buffer is filled by
;; its own `browser-gt-tab-manager--refresh', with
;; `browser-gt-browser-tabs' stubbed to return literal tabs.

;;; Code:

;; Prefer .el over .elc when the source is newer.  Without this a stale
;; .elc left by an earlier `make compile' shadows the current source.
(setq load-prefer-newer t)

(require 'ert)
(require 'cl-lib)
(require 'seq)
(require 'browser-gt)
(require 'browser-gt-tab-manager)

;; Print the Emacs the run uses, so environment drift is visible in
;; local and CI logs alike.
(message "test-env: emacs %s" emacs-version)

(defconst browser-gt-test-tabs
  (list (list :id 1 :windowId 10 :index 0 :active t
              :title "Emacs" :url "https://www.gnu.org/software/emacs/"
              :lastAccessed 2000 :browser-gt-browser "chrome"
              :browser-gt-instance "c1")
        (list :id 2 :windowId 10 :index 1
              :title "A much longer tab title than the first"
              :url "https://github.com/dmgerman/browser-gt"
              :lastAccessed 1000 :browser-gt-browser "chrome"
              :browser-gt-instance "c1")
        (list :id 3 :windowId 20 :index 0 :audible t
              :title "x" :url "https://example.org/"
              :lastAccessed 3000 :browser-gt-browser "firefox"
              :browser-gt-instance "f1"))
  "Literal tabs, as `browser-gt-browser-tabs' returns them.
Two browsers, so the Client column shows.")

(defmacro browser-gt-test-with-manager (&rest body)
  "Run BODY in a temporary `browser-gt-tab-manager-mode' buffer.
The buffer is filled by `browser-gt-tab-manager--refresh' from
`browser-gt-test-tabs'; no browser is contacted, during BODY
either."
  (declare (indent 0) (debug t))
  `(with-temp-buffer
     (cl-letf (((symbol-function 'browser-gt-browser-tabs)
                (lambda (&rest _) browser-gt-test-tabs)))
       (browser-gt-tab-manager-mode)
       (browser-gt-tab-manager--refresh)
       ,@body)))

(defun browser-gt-test-stops (object)
  "Return the :align-to values of the display specs in OBJECT, in order.
OBJECT is a string, or nil for the current buffer."
  (let ((end (if object (length object) (point-max))))
    (cl-loop for pos = (if object 0 (point-min))
             then (next-single-property-change pos 'display object end)
             while (< pos end)
             for spec = (get-text-property pos 'display object)
             when (eq (car-safe spec) 'space)
             collect (plist-get (cdr spec) :align-to))))

(defun browser-gt-test-header-stops ()
  "Return the column stops of the current buffer's header line.
Nil when the header line is not the column header."
  (when (consp header-line-format)
    (browser-gt-test-stops (seq-find #'stringp (cdr header-line-format)))))

(defun browser-gt-test-spaced (&rest stops)
  "Return a string of cells separated by spaces aligned to STOPS."
  (mapconcat (lambda (stop)
               (concat "cell"
                       (propertize " " 'display `(space :align-to ,stop))))
             stops ""))

(defun browser-gt-test-scale (stops ratio)
  "Return the column STOPS, as read from a header, scaled by RATIO."
  (mapcar (lambda (stop)
            (if (numberp stop)
                (* stop ratio)
              `(+ ,(nth 1 stop) ,(* (nth 2 stop) ratio))))
          stops))

(provide 'browser-gt-test-helper)

;;; browser-gt-test-helper.el ends here
