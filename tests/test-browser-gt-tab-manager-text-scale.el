;;; test-browser-gt-tab-manager-text-scale.el --- Tests for tab manager text scaling  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; The column stops of `browser-gt-tab-manager-mode' follow
;; `text-scale-mode'.  Batch Emacs has no fonts to measure, so the
;; ratio is 1 there; specs that need another ratio stub
;; `browser-gt-tab-manager--scale-ratio'.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'browser-gt-test-helper)

(defmacro browser-gt-test-with-ratio (ratio &rest body)
  "Run BODY with the text-scale ratio stubbed to RATIO."
  (declare (indent 1) (debug t))
  `(cl-letf (((symbol-function 'browser-gt-tab-manager--scale-ratio)
              (lambda () ,ratio)))
     ,@body))

;;; Scaling primitives

(ert-deftest browser-gt-test-scale-row-stops ()
  "A row's column stops are multiplied by the ratio."
  (let ((s (browser-gt-test-spaced 10 20)))
    (browser-gt-tab-manager--scale-stops s 1.5)
    (should (equal (browser-gt-test-stops s) '(15.0 30.0)))))

(ert-deftest browser-gt-test-scale-header-stop ()
  "A header stop is scaled but its line-number offset is not."
  (let ((s (propertize " " 'display
                       '(space :align-to (+ header-line-indent-width 10)))))
    (browser-gt-tab-manager--scale-stops s 2.0)
    (should (equal (browser-gt-test-stops s)
                   '((+ header-line-indent-width 20.0))))))

(ert-deftest browser-gt-test-scale-does-not-compound ()
  "Rescaling starts from the original stops."
  (let ((s (browser-gt-test-spaced 10 20)))
    (browser-gt-tab-manager--scale-stops s 2.0)
    (browser-gt-tab-manager--scale-stops s 3.0)
    (should (equal (browser-gt-test-stops s) '(30.0 60.0)))
    (browser-gt-tab-manager--scale-stops s 1.0)
    (should (equal (browser-gt-test-stops s) '(10.0 20.0)))))

(ert-deftest browser-gt-test-scale-ignores-other-display ()
  "Display properties that are not column stops are left alone."
  (let ((s (concat (propertize "x" 'display "y")
                   (propertize " " 'display '(space :width 3)))))
    (browser-gt-tab-manager--scale-stops s 2.0)
    (should (equal (get-text-property 0 'display s) "y"))
    (should (equal (get-text-property 1 'display s) '(space :width 3)))))

(ert-deftest browser-gt-test-scale-buffer ()
  "With a nil object the current buffer's stops are scaled."
  (with-temp-buffer
    (insert (browser-gt-test-spaced 4 8))
    (browser-gt-tab-manager--scale-stops nil 2.0)
    (should (equal (browser-gt-test-stops nil) '(8.0 16.0)))))

(ert-deftest browser-gt-test-rescale-elsewhere-is-noop ()
  "`browser-gt-tab-manager--rescale' changes nothing outside the mode."
  (with-temp-buffer
    (insert (browser-gt-test-spaced 4))
    (browser-gt-test-with-ratio 2.0
      (browser-gt-tab-manager--rescale))
    (should (equal (browser-gt-test-stops nil) '(4)))))

;;; The tab manager buffer

(ert-deftest browser-gt-test-manager-rescale-rows ()
  "The manager's rows follow the text scale, and the status line stays."
  (browser-gt-test-with-manager
    (let ((rows (browser-gt-test-stops nil))
          (status header-line-format))
      (should rows)
      (should (stringp status))
      (browser-gt-test-with-ratio 2.0
        (browser-gt-tab-manager--rescale))
      (should (equal (browser-gt-test-stops nil)
                     (mapcar (lambda (n) (* n 2.0)) rows)))
      (should (equal header-line-format status)))))

(ert-deftest browser-gt-test-manager-rescale-header ()
  "The column header, when it shows, follows the text scale.
`tabulated-list-sort' rebuilds it in place of the status line."
  (browser-gt-test-with-manager
    (tabulated-list-init-header)
    (let ((header (browser-gt-test-header-stops)))
      (should header)
      (browser-gt-test-with-ratio 2.0
        (browser-gt-tab-manager--rescale))
      (should (equal (browser-gt-test-header-stops)
                     (browser-gt-test-scale header 2.0))))))

(ert-deftest browser-gt-test-manager-refresh-rescales ()
  "A refresh applies the text scale through the mode's advice."
  (browser-gt-test-with-manager
    (let ((rows (browser-gt-test-stops nil)))
      (browser-gt-test-with-ratio 2.0
        (browser-gt-tab-manager--refresh))
      (should (equal (browser-gt-test-stops nil)
                     (mapcar (lambda (n) (* n 2.0)) rows))))))

(ert-deftest browser-gt-test-manager-print-rescales ()
  "Printing and re-heading the manager apply the text scale.
This goes through the advice rather than calling
`browser-gt-tab-manager--rescale' directly."
  (browser-gt-test-with-manager
    (tabulated-list-init-header)
    (let ((rows (browser-gt-test-stops nil))
          (header (browser-gt-test-header-stops)))
      (browser-gt-test-with-ratio 2.0
        (tabulated-list-init-header)
        (tabulated-list-print t))
      (should (equal (browser-gt-test-stops nil)
                     (mapcar (lambda (n) (* n 2.0)) rows)))
      (should (equal (browser-gt-test-header-stops)
                     (browser-gt-test-scale header 2.0))))))

(ert-deftest browser-gt-test-manager-marks-survive-rescale ()
  "A mark tag in the padding survives a rescale."
  (browser-gt-test-with-manager
    (goto-char (point-min))
    (browser-gt-tab-manager-mark-delete)
    (browser-gt-test-with-ratio 2.0
      (browser-gt-tab-manager--refresh))
    (goto-char (point-min))
    (should (eq (char-after) ?D))))

(ert-deftest browser-gt-test-manager-installs-scaling ()
  "`browser-gt-tab-manager-mode' installs the text-scaling hook and advice."
  (with-temp-buffer
    (browser-gt-tab-manager-mode)
    (should (memq #'browser-gt-tab-manager--rescale text-scale-mode-hook))
    (should (advice-member-p #'browser-gt-tab-manager--rescale
                             'tabulated-list-print))
    (should (advice-member-p #'browser-gt-tab-manager--rescale
                             'tabulated-list-init-header))))

(ert-deftest browser-gt-test-unload-removes-advice ()
  "`browser-gt-tab-manager-unload-function' removes the advice, returns nil."
  (advice-add 'tabulated-list-print :after #'browser-gt-tab-manager--rescale)
  (advice-add 'tabulated-list-init-header :after
              #'browser-gt-tab-manager--rescale)
  (unwind-protect
      (progn
        (should-not (browser-gt-tab-manager-unload-function))
        (should-not (advice-member-p #'browser-gt-tab-manager--rescale
                                     'tabulated-list-print))
        (should-not (advice-member-p #'browser-gt-tab-manager--rescale
                                     'tabulated-list-init-header)))
    (advice-add 'tabulated-list-print :after
                #'browser-gt-tab-manager--rescale)
    (advice-add 'tabulated-list-init-header :after
                #'browser-gt-tab-manager--rescale)))

(provide 'test-browser-gt-tab-manager-text-scale)

;;; test-browser-gt-tab-manager-text-scale.el ends here
