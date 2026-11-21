;;; browser-gt-tab-manager.el --- Jump to a browser tab via completion  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Daniel M. German <dmg@turingmachine.org>

;; Author: Daniel M. German <dmg@turingmachine.org>
;; Assisted-by: Claude:claude-opus-4-7
;; Maintainer: Daniel M. German <dmg@turingmachine.org>
;; Keywords: comm, tools, browser
;; URL: https://github.com/dmgerman/browser-gt

;; SPDX-License-Identifier: GPL-3.0-or-later
;;
;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.
;;
;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.
;;
;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Optional browser-gt module providing tab-management commands over
;; the browser-gt WebSocket bridge.  Two entry points:
;;
;;   `browser-gt-tab-jump'
;;     Completing-read jumper.  Reads a tab via the minibuffer and
;;     focuses it.  Each candidate renders as
;;     `[CLIENT ][asi] DOMAIN  TITLE' with separate faces per
;;     column.  In-prompt action keys:
;;       ?       help (legend + bindings)
;;       RET     focus the tab + window, exit
;;       M-RET   preview: show the tab in its window, stay in the prompt
;;       M-k     close the highlighted tab (see -confirm-close)
;;       C-c c   copy URL to the kill ring, stay in the prompt
;;       C-t     cycle sort: mru -> title -> domain -> window
;;     Both M-k and C-t preserve the typed filter on re-entry.
;;
;;   `browser-gt-tab-manager'
;;     Persistent buffer view backed by `tabulated-list-mode'.  Opens
;;     `*browser-gt-tab-manager*' with one line per tab across every
;;     connected browser.  Dired-style marking: `d' marks a tab for
;;     deletion, `x' executes marks, `D' closes the current tab
;;     immediately.  `RET' focuses the tab (does not close the
;;     buffer), `M-RET' previews without raising the browser window.
;;     `g' refreshes, `s' cycles sort, `w' copies the URL, `/'
;;     adds a filter on any tab attribute (registry:
;;     `browser-gt-tab-manager-filter-alist'), `\' removes one,
;;     `= d' marks duplicates.  See
;;     `describe-mode' inside the buffer for the full binding list.
;;
;;   `browser-gt-tab-manager-close-duplicates'
;;     One-shot duplicate sweep.  URLs match after the `#fragment' is
;;     stripped; pinned tabs are skipped; the most-recently-accessed
;;     tab in each group is kept.  Confirms with a count before
;;     closing.
;;
;; `browser-gt-default-client' is intentionally ignored by both entry
;; points — every connected browser is always represented.  Pass an
;; explicit CLIENTS argument (or use the prefix arg on `browser-gt-tab-jump')
;; to restrict to a subset.
;;
;; User-tunable variables: `browser-gt-tab-manager-sort',
;; `browser-gt-tab-manager-confirm-close',
;; `browser-gt-tab-manager-domain-column-width',
;; `browser-gt-tab-manager-client-column-width'.  Faces:
;; `browser-gt-tab-manager-flags-face', `-client-face', `-domain-face',
;; `-title-face'.

;;; Code:

(require 'browser-gt)
(require 'url-parse)
(require 'cl-lib)
(require 'subr-x)
(require 'seq)
;; `bookmark' is a built-in Emacs library; required by the manager's
;; `b'/`B'/`x' bookmark actions (bookmark-store, bookmark-get-bookmark,
;; bookmark-prop-get).
(require 'bookmark)

;; Soft-require: when consult is loaded we use `consult--read' so the
;; user's `consult-narrow-key' becomes the per-client filter shortcut.
;; When it isn't, we fall through to `completing-read' and the client
;; name in the display line is still typable as a filter.
(require 'consult nil t)
(declare-function consult--read "ext:consult" (table &rest options))
;; `consult--narrow' is bound buffer-locally by consult in the
;; minibuffer to the active narrow character (or nil when widened).
;; Our narrow predicate closes over it at read time; declaring it
;; special keeps the byte-compiler quiet when consult isn't loaded
;; at compile time.
(defvar consult--narrow)

;; Vertico is a SOFT dependency.  The anchor-restore path (M-k in
;; the jumper) reads `vertico--index' and `vertico--candidates'
;; directly to keep the highlight on the row above a just-closed
;; tab; without vertico, those reads short-circuit via the
;; `bound-and-true-p' / `fboundp' guards at the call sites, and the
;; highlight simply lands at the top of the list.  Every other
;; feature works with any completion frontend.  The stubs below
;; keep byte-compile quiet when vertico is not installed at compile
;; time.
(require 'vertico nil t)
(declare-function vertico--candidate "ext:vertico" ())
(declare-function vertico--goto      "ext:vertico" (index))
(defvar vertico--input)
(defvar vertico--index)
(defvar vertico--candidates)

;; ── Configuration ────────────────────────────────────────────────────────────

(defcustom browser-gt-tab-manager-domain-column-width 30
  "Width of the domain column in jump-to-tab completion candidates.
Domains longer than this are truncated with `…'; shorter ones get
padded with spaces so titles align across rows."
  :type 'integer
  :group 'browser-gt)

(defcustom browser-gt-tab-manager-client-column-width 10
  "Width of the client column in jump-to-tab completion candidates.
Only shown when two or more clients are connected; a single client
means the column is redundant noise and is suppressed.  Client names
longer than this width are truncated with `…' (e.g. a user label
`chrome-work-personal' → `chrome-wo…')."
  :type 'integer
  :group 'browser-gt)

(defcustom browser-gt-tab-manager-url-column-width 60
  "Width of the URL column in `browser-gt-tab-manager-mode' when URL view is on.
Toggled from the manager buffer with `v'; longer URLs are truncated
with `…'.  The narrower `browser-gt-tab-manager-domain-column-width' is
used when URL view is off (the default)."
  :type 'integer
  :group 'browser-gt)

(defcustom browser-gt-tab-manager-accessed-column-width 5
  "Width of the Age column in `browser-gt-tab-manager-mode' when it is on.
Toggled from the manager buffer with `a'.  The column renders the
relative time since each tab was last accessed as short tokens
\(`just', `3m', `23h', `5d', `2w', `12mo', `2y'), every one of
which fits in five characters.  The header renders as `Age' rather
than `Accessed' so the label matches the column's narrow width."
  :type 'integer
  :group 'browser-gt)

(defcustom browser-gt-tab-manager-bookmark-function
  #'browser-gt-tab-manager-bookmark-default
  "Function called to save a bookmark for a browser-gt tab.
Called with two arguments — NAME (string) and TAB (plist as
returned by `browser-gt-browser-tabs') — and expected to register a
bookmark under NAME pointing at (plist-get TAB :url).  Return
value is ignored.

The default, `browser-gt-tab-manager-bookmark-default', calls
`bookmark-store' with `browser-gt-tab-manager-bookmark-jump' as the
handler.  The built-in `bookmark.el' defines no URL-aware
handler, so browser-gt-tab-manager defines its own and uses it by
default.  Users of `bookmark+' can set this variable to a
function that stores `bmkp-jump-url-browse' as the handler; the
`*Bookmark List*' type column then reads `URL' instead of
`browser-gt-Tab-manager'.  Other backends replace this variable
with a function of their own."
  :type 'function
  :group 'browser-gt)

(defcustom browser-gt-tab-manager-sort 'mru
  "Default sort order for `browser-gt-tab-jump' and `browser-gt-tab-manager'.
Symbol values:
  mru     by `lastAccessed' descending (most-recently-used first)
  title   alphabetically by tab title
  domain  alphabetically by URL host
  window  by browser, then `windowId', then `index'; groups
          same-client tabs together and orders them by window
          number matching the `CLIENT:N' rendering in the manager
The in-prompt `C-t' key cycles through these without leaving the
minibuffer."
  :type '(choice (const :tag "Most recently used" mru)
                 (const :tag "Title"               title)
                 (const :tag "Domain"              domain)
                 (const :tag "Client / window"     window))
  :group 'browser-gt)

(defconst browser-gt-tab-manager--sort-cycle '(mru title domain window)
  "Order the `C-t' key steps through in jump-to-tab.")

(defcustom browser-gt-tab-manager-confirm-close t
  "Whether the in-prompt close key asks before closing a tab.
When non-nil, `M-k' inside `browser-gt-tab-jump' and `x' inside
`browser-gt-tab-manager' prompt with `yes-or-no-p' before issuing
CLOSE_TAB.  When nil, closures fire immediately.  The
buffer-view command `D' (immediate close of the current line)
bypasses this variable by design.  Has no effect on
`browser-gt-tab-manager-close-duplicates', which has its own
count-based confirmation."
  :type 'boolean
  :group 'browser-gt)

(defface browser-gt-tab-manager-flags-face
  '((t :inherit shadow))
  "Face for the `[asi]' flag prefix in jump-to-tab candidates."
  :group 'browser-gt)

(defface browser-gt-tab-manager-client-face
  '((t :inherit font-lock-type-face))
  "Face for the client column in jump-to-tab candidates.
Only rendered when two or more clients are connected."
  :group 'browser-gt)

(defface browser-gt-tab-manager-domain-face
  '((t :inherit font-lock-keyword-face))
  "Face for the domain column in jump-to-tab candidates."
  :group 'browser-gt)

(defface browser-gt-tab-manager-title-face
  '((t :inherit default))
  "Face for the title column in jump-to-tab candidates."
  :group 'browser-gt)

;; ── Candidate building ──────────────────────────────────────────────────────

(defun browser-gt-tab-manager--url-host (url)
  "Return the host of URL, or an empty string if it has none."
  (or (and (stringp url)
           (not (string-empty-p url))
           (url-host (url-generic-parse-url url)))
      ""))

(defun browser-gt-tab-manager--flags (tab)
  "Return the bracketed flag prefix for TAB.
Three columns, lowercase letter if the flag is set, space otherwise:
  a — active (the focused tab in its window)
  s — sound (audible)
  i — incognito"
  (format "[%c%c%c]"
          (if (plist-get tab :active)    ?a ?\s)
          (if (plist-get tab :audible)   ?s ?\s)
          (if (plist-get tab :incognito) ?i ?\s)))

(defun browser-gt-tab-manager--display-base (tab show-client)
  "Return the propertized display string for TAB.
Format is `[CLIENT ]?[asi] DOMAIN  TITLE' where each segment carries
its own face (`browser-gt-tab-manager-client-face',
`browser-gt-tab-manager-flags-face',
`browser-gt-tab-manager-domain-face',
`browser-gt-tab-manager-title-face') so they are visually distinct.
The domain is padded or truncated to
`browser-gt-tab-manager-domain-column-width' so titles line up across
rows.  Two spaces separate the columns — a single space inside the
domain padding would blend with truncated-but-fits values.
SHOW-CLIENT non-nil prepends the tab's `:browser-gt-browser' name,
padded to `browser-gt-tab-manager-client-column-width'; when only one
client is connected the caller passes nil and the column is
suppressed entirely."
  (let* ((flags  (propertize (browser-gt-tab-manager--flags tab)
                             'face 'browser-gt-tab-manager-flags-face))
         (host   (browser-gt-tab-manager--url-host (plist-get tab :url)))
         (domain (propertize
                  (truncate-string-to-width
                   host browser-gt-tab-manager-domain-column-width
                   0 ?\s "…")
                  'face 'browser-gt-tab-manager-domain-face))
         (title  (propertize (or (plist-get tab :title) "(no title)")
                             'face 'browser-gt-tab-manager-title-face))
         (base   (concat flags " " domain "  " title)))
    (if show-client
        (let ((client (propertize
                       (truncate-string-to-width
                        (or (plist-get tab :browser-gt-browser) "?")
                        browser-gt-tab-manager-client-column-width
                        0 ?\s "…")
                       'face 'browser-gt-tab-manager-client-face)))
          (concat client " " base))
      base)))

(defun browser-gt-tab-manager--candidates (tabs show-client)
  "Return an alist of (DISPLAY . TAB) pairs for TABS.
DISPLAY is the propertized string from
`browser-gt-tab-manager--display-base'; bases that would collide
\(`equal' compares the underlying text only) get a propertized
\" (#ID)\" suffix in the flags face so each completion key is
unique without distorting the column alignment.  SHOW-CLIENT is
forwarded to `browser-gt-tab-manager--display-base'."
  (let ((bases (mapcar (lambda (tab)
                         (browser-gt-tab-manager--display-base tab show-client))
                       tabs)))
    (cl-mapcar
     (lambda (tab base)
       (cons (if (> (cl-count base bases :test #'equal) 1)
                 (concat base
                         (propertize (format " (#%s)" (plist-get tab :id))
                                     'face 'browser-gt-tab-manager-flags-face))
               base)
             tab))
     tabs bases)))

(defun browser-gt-tab-manager--sort-tabs (tabs sort)
  "Return TABS sorted according to SORT.
SORT is one of the symbols in `browser-gt-tab-manager--sort-cycle' —
`mru', `title', `domain', or `window'.  Unknown values pass TABS
through unchanged."
  (pcase sort
    ('mru
     (seq-sort-by (lambda (tab) (or (plist-get tab :lastAccessed) 0))
                  #'> tabs))
    ('title
     (seq-sort-by (lambda (tab)
                    (downcase (or (plist-get tab :title) "")))
                  #'string< tabs))
    ('domain
     (seq-sort-by (lambda (tab)
                    (downcase (browser-gt-tab-manager--url-host
                               (plist-get tab :url))))
                  #'string< tabs))
    ('window
     ;; Primary key: browser (alphabetical, so all Chrome tabs come
     ;; before all Firefox tabs, etc.).  Secondary: windowId within
     ;; the browser (so `chrome:0' tabs precede `chrome:1' tabs).
     ;; Tertiary: :index (visual tab order within a window).  Ties
     ;; the display order to the client-column grouping the reader
     ;; already sees.
     (seq-sort (lambda (a b)
                 (let ((ca (or (plist-get a :browser-gt-browser) ""))
                       (cb (or (plist-get b :browser-gt-browser) ""))
                       (wa (or (plist-get a :windowId) 0))
                       (wb (or (plist-get b :windowId) 0))
                       (ia (or (plist-get a :index) 0))
                       (ib (or (plist-get b :index) 0)))
                   (cond
                    ((string< ca cb) t)
                    ((string< cb ca) nil)
                    ((< wa wb)       t)
                    ((< wb wa)       nil)
                    (t               (< ia ib)))))
               tabs))
    (_ tabs)))

(defun browser-gt-tab-manager--next-sort (current)
  "Return the sort key that follows CURRENT in `--sort-cycle'."
  (let ((tail (cdr (memq current browser-gt-tab-manager--sort-cycle))))
    (or (car tail) (car browser-gt-tab-manager--sort-cycle))))

(defun browser-gt-tab-manager--completion-table (alist)
  "Return a completion table backed by ALIST that preserves entry order.
`completing-read' otherwise sorts candidates alphabetically; the
`display-sort-function' metadata tells modern completion frontends
\(vertico, icomplete, the default minibuffer) to keep the MRU order
the caller produced.

Note: no `group-function' metadata is set on purpose.  Vertico's
`vertico--group-by' reorders candidates so each group is
contiguous whenever `group-function' metadata is present — and
that reordering happens even with `vertico-group-format' bound to
nil (which only suppresses the visual headers).  That would
collapse cross-client MRU back into per-client MRU.  Narrowing to
one client belongs in the consult-integrated path, where the
per-tab `:browser-gt-browser' is read directly by a narrow predicate
that does not need group-function metadata."
  (lambda (string pred action)
    (if (eq action 'metadata)
        '(metadata (display-sort-function . identity)
                   (cycle-sort-function   . identity))
      (complete-with-action action alist string pred))))

;; ── Duplicate detection ────────────────────────────────────────────────────

(defun browser-gt-tab-manager--strip-url-hash (url)
  "Return URL with any `#...' fragment removed.
Query parameters are kept, so `?id=1' and `?id=2' remain distinct.
Two tabs at the same page but different anchors thus collapse to one."
  (if (and (stringp url) (string-match "\\`\\([^#]*\\)" url))
      (match-string 1 url)
    (or url "")))

(defun browser-gt-tab-manager--duplicate-victims (tabs)
  "Return the subset of TABS that a duplicate-tab sweep would close.
Pinned tabs are skipped entirely.  In each remaining group (keyed on
URL minus `#fragment') the tab with the highest `lastAccessed' is the
keeper; the others end up in the returned list."
  (let* ((live   (seq-remove (lambda (tab) (eq (plist-get tab :pinned) t))
                             tabs))
         (groups (seq-group-by
                  (lambda (tab)
                    (browser-gt-tab-manager--strip-url-hash
                     (plist-get tab :url)))
                  live))
         (dup    (seq-filter (lambda (g) (> (length (cdr g)) 1)) groups)))
    (apply #'append
           (mapcar (lambda (g)
                     (cdr (seq-sort-by
                           (lambda (tab) (or (plist-get tab :lastAccessed) 0))
                           #'>
                           (cdr g))))
                   dup))))

;; ── Public commands ─────────────────────────────────────────────────────────

(defun browser-gt-tab-manager--close-duplicates-in (client)
  "Compute duplicate victims for CLIENT and return (CLIENT VICTIMS...) plist.
Fetches CLIENT's tabs, applies `browser-gt-tab-manager--duplicate-victims',
and returns a plist so the caller can render a total and confirm
once across every client rather than prompting per browser."
  (let ((tabs (condition-case err
                  (browser-gt-request "GET_ALL_TABS" nil client)
                (error
                 (message "Browser-gt-tab-manager: %s failed: %s"
                          client (error-message-string err))
                 nil))))
    (list :client client
          :victims (and tabs (browser-gt-tab-manager--duplicate-victims tabs)))))

;;;###autoload
(defun browser-gt-tab-manager-close-duplicates (&optional clients)
  "Close duplicate tabs in every connected browser, keeping the most recent.
Runs the duplicate sweep per client — two tabs at the same URL in
different browsers are not considered duplicates.  Two tabs are
duplicates when their URLs match after stripping any `#...' fragment;
query parameters (`?a=...') are preserved.  Pinned tabs are skipped —
never compared, never closed.  In each duplicate group the tab with
the highest `lastAccessed' is kept and the rest are closed.  Prompts
for confirmation once with a per-client breakdown of the counts
before closing anything.

CLIENTS narrows the sweep:
  - nil          — every connected browser.
  - name string  — that single browser only.
  - list of strings — every browser in the list.
Signals `user-error' when any requested name is not connected.

Interactively, a prefix argument prompts via `completing-read'
for a single browser; no prefix sweeps every connected browser.

Note: `chrome.tabs.remove' bypasses any in-page `beforeunload' prompt
\(those only fire from user-initiated UI closes\); pages with unsaved
form state close without a dialog.  Firefox behaves the same way."
  (interactive
   (list (browser-gt-tab-manager--maybe-prompt-client)))
  (let* ((clients (browser-gt--normalize-browsers clients))
         (plans   (mapcar #'browser-gt-tab-manager--close-duplicates-in clients))
         (total   (apply #'+ (mapcar
                              (lambda (p) (length (plist-get p :victims)))
                              plans)))
         (summary (mapconcat
                   (lambda (p)
                     (format "%s: %d"
                             (plist-get p :client)
                             (length (plist-get p :victims))))
                   plans ", ")))
    (cond
     ((zerop total)
      (message "Browser-gt-tab-manager: no duplicate tabs (%s)" summary))
     ((not (y-or-n-p (format "Close %d duplicate tab(s) [%s]? "
                             total summary)))
      (message "Browser-gt-tab-manager: aborted (would have closed %d)" total))
     (t
      (dolist (plan plans)
        (let* ((client   (plist-get plan :client))
               (victims  (plist-get plan :victims))
               (n        (length victims))
               (outcomes (mapcar
                          (lambda (tab)
                            (condition-case err
                                (progn
                                  (browser-gt-request "CLOSE_TAB"
                                                   (list :id (plist-get tab :id))
                                                   client)
                                  t)
                              (error
                               (message "Could not close tab %s (%s) in %s: %s"
                                        (plist-get tab :id)
                                        (plist-get tab :url)
                                        client
                                        (error-message-string err))
                               nil)))
                          victims)))
          (when (> n 0)
            (message "Browser-gt-tab-manager: closed %d/%d duplicate tab(s) in %s"
                     (seq-count #'identity outcomes) n client))))))))


;; ── In-prompt action keys for jump-to-tab ──────────────────────────────────
;;
;; While `browser-gt-tab-jump' is reading a candidate the
;; following keys operate on the highlighted candidate:
;;
;;   ?       show a one-shot help buffer with the legend + bindings
;;   C-c c   copy the candidate's URL to the kill ring (stay in prompt)
;;   M-k     close the candidate's tab and stay in the prompt
;;   RET     focus the tab and exit (default)
;;
;; Both action keys are side-effect-only and do not exit the
;; minibuffer.  The closed tab stays in the in-memory candidate list
;; for the lifetime of the prompt — picking it after closure will
;; simply fail when FOCUS_TAB cannot find it.

(defvar browser-gt-tab-manager--current-alist nil
  "Dynamic binding: alist of (DISPLAY . TAB) for the active prompt.
Bound by `browser-gt-tab-jump' for the duration of the
`completing-read' call so the in-prompt action commands can look up
the tab plist that backs the highlighted display string.")

(defvar browser-gt-tab-manager--current-sort nil
  "Dynamic binding: sort key the active prompt is showing.
Used by `browser-gt-tab-jump-cycle-sort' to compute the next
sort key without re-reading `browser-gt-tab-manager-sort' (which is the
default, not the current state).")

(defun browser-gt-tab-manager--current-display ()
  "Return the display string of the highlighted completion candidate.
Prefers `vertico--candidate' when Vertico is the active frontend in
this minibuffer (detected via `bound-and-true-p' on its buffer-local
marker, since the defvar is bound globally), then the first entry of
the variable `completion-all-sorted-completions' (Icomplete and default cycle),
and finally falls back to the typed minibuffer contents passed
through `try-completion'."
  (cond
   ((and (fboundp 'vertico--candidate)
         (bound-and-true-p vertico--input))
    (vertico--candidate))
   ((and (boundp 'completion-all-sorted-completions)
         completion-all-sorted-completions)
    (car completion-all-sorted-completions))
   (t (let* ((input (minibuffer-contents-no-properties))
             (m     (and minibuffer-completion-table
                         (try-completion input
                                         minibuffer-completion-table))))
        (cond ((stringp m) m)
              ((eq m t)    input)
              (t           input))))))

(defun browser-gt-tab-manager--current-tab ()
  "Return the tab plist for the highlighted candidate, or nil."
  (let ((display (browser-gt-tab-manager--current-display)))
    (and (stringp display)
         (cdr (assoc display browser-gt-tab-manager--current-alist)))))

(defun browser-gt-tab-jump-help ()
  "Show in-prompt help for `browser-gt-tab-jump'."
  (interactive)
  (with-help-window "*browser-gt-tab-jump help*"
    (princ "Browser-gt-tab-jump — jump-to-tab in-prompt actions\n")
    (princ "\n")
    (princ "  Flag prefix [asi]:\n")
    (princ "    a — active tab in its window\n")
    (princ "    s — sound (audible)\n")
    (princ "    i — incognito\n")
    (princ "  Trailing (#ID) appears only when two tabs would render to\n")
    (princ "  the same display; the numeric tab id disambiguates them.\n")
    (princ "\n")
    (princ "  Action keys (operate on the highlighted candidate):\n")
    (princ "    ?       this help\n")
    (princ "    C-c c   copy URL to the kill ring (stay in prompt)\n")
    (princ "    M-k     close the tab and stay in the prompt\n")
    (princ "    M-RET   show the tab in Chrome without raising the window\n")
    (princ "            (preview — stay in the prompt, Emacs keeps focus)\n")
    (princ "    C-t     cycle sort order (mru -> title -> domain -> window)\n")
    (princ "    RET     focus the tab + window, exit the prompt\n")))

(defun browser-gt-tab-jump-show-tab ()
  "Make the highlighted tab the active tab in its browser window.
Calls `FOCUS_TAB' without `:focusWindow' so the tab becomes visible
inside its browser but the OS-level window is not raised — Emacs
keeps focus.  The request is routed to the tab's own
`:browser-gt-browser', so this works uniformly whether the highlighted
row came from Chrome or Firefox.  After the FOCUS_TAB call the
prompt re-enters with fresh tabs so the `[a]' flag reflects the
new active tab; the highlight stays on the shown candidate and any
typed filter is preserved."
  (interactive)
  (let ((tab (browser-gt-tab-manager--current-tab)))
    (if (null tab)
        (message "No candidate selected")
      (condition-case err
          (progn
            (browser-gt-request "FOCUS_TAB"
                             `(:id ,(plist-get tab :id))
                             (plist-get tab :browser-gt-browser))
            (throw 'browser-gt-tab-manager--cycle
                   (list :sort   browser-gt-tab-manager--current-sort
                         :input  (minibuffer-contents-no-properties)
                         :anchor (plist-get tab :id))))
        (error
         (message "Could not show %s: %s"
                  (plist-get tab :title)
                  (error-message-string err)))))))

(defun browser-gt-tab-jump-copy-url ()
  "Copy the highlighted candidate's tab URL to the kill ring."
  (interactive)
  (let* ((tab (browser-gt-tab-manager--current-tab))
         (url (and tab (plist-get tab :url))))
    (if (and (stringp url) (not (string-empty-p url)))
        (progn (kill-new url)
               (message "Copied: %s" url))
      (message "No candidate selected"))))

(defun browser-gt-tab-jump-cycle-sort ()
  "Re-open the jump-to-tab prompt under the next sort key.
Signals the outer wrapper via `throw' so the prompt re-enters with
fresh tabs, the next sort from `browser-gt-tab-manager--sort-cycle',
and the typed-text preserved as the initial input — your filter
survives the cycle."
  (interactive)
  (throw 'browser-gt-tab-manager--cycle
         (list :sort   (browser-gt-tab-manager--next-sort
                        browser-gt-tab-manager--current-sort)
               :input  (minibuffer-contents-no-properties)
               :anchor nil)))

(defun browser-gt-tab-jump-close-tab ()
  "Close the highlighted candidate's tab.
Honours `browser-gt-tab-manager-confirm-close': when non-nil, asks
via `yes-or-no-p' first; when nil, closes immediately.  Either
way, after a successful close the prompt re-enters with a fresh
`GET_ALL_TABS' under the current sort so the closed tab is gone
from the list — chains of `M-k' without typed text land cleanly.

The re-entry signal is a `throw' to `browser-gt-tab-manager--cycle';
the catch in `browser-gt-tab-manager--run-prompt' receives the
current sort key and tail-recurses."
  (interactive)
  (let ((tab (browser-gt-tab-manager--current-tab)))
    (cond
     ((null tab)
      (message "No candidate selected"))
     ((and browser-gt-tab-manager-confirm-close
           (not (yes-or-no-p (format "Close tab: %s? "
                                     (plist-get tab :title)))))
      (message "Close aborted"))
     (t
      (condition-case err
          (progn
            (browser-gt-request "CLOSE_TAB"
                             `(:id ,(plist-get tab :id))
                             (plist-get tab :browser-gt-browser))
            ;; Refresh the candidate list so the closed tab disappears.
            ;; `browser-gt-tab-manager-confirm-close' still controls the
            ;; ask-first behaviour above; once a close has actually
            ;; happened, the prompt should reflect it.
            (throw 'browser-gt-tab-manager--cycle
                   (list :sort   browser-gt-tab-manager--current-sort
                         :input  (minibuffer-contents-no-properties)
                         :anchor (browser-gt-tab-manager--anchor-above-id))))
        (error
         (message "Could not close %s: %s"
                  (plist-get tab :title)
                  (error-message-string err))))))))

(defconst browser-gt-tab-manager--jump-bindings
  '(("?"     . browser-gt-tab-jump-help)
    ("C-c c" . browser-gt-tab-jump-copy-url)
    ("M-k"   . browser-gt-tab-jump-close-tab)
    ("M-RET" . browser-gt-tab-jump-show-tab)
    ("C-t"   . browser-gt-tab-jump-cycle-sort))
  "Single source of truth for jump-to-tab in-prompt keys.
Installed onto whatever local map the active completion frontend
\(vertico, icomplete, default) provides; see
`browser-gt-tab-manager--install-keys'.")

(defun browser-gt-tab-manager--install-keys ()
  "Add the in-prompt action keys to the current minibuffer's local map.
Earlier code composed `browser-gt-tab-jump-map' on top of the
frontend's map via `make-composed-keymap', but that diverted RET
lookups through the wrong fallback chain (the user's typed input
came back empty).  Copying the active local map and inserting our
bindings into the copy keeps the frontend's bindings intact and
co-located with ours."
  (let ((map (copy-keymap (current-local-map))))
    (dolist (binding browser-gt-tab-manager--jump-bindings)
      (define-key map (kbd (car binding)) (cdr binding)))
    (use-local-map map)))

(defun browser-gt-tab-manager--anchor-above-id ()
  "Return the `:id' of the tab one row above the highlighted one.
Reads vertico's index/candidates and resolves the row above to a tab
plist via `browser-gt-tab-manager--current-alist'.  The id is the stable
identity used by the re-entered prompt to relocate the highlight
even when the candidate's display string has changed (e.g. the
`[a]' flag flipped).  Returns nil outside vertico or when no row is
above."
  (when (and (bound-and-true-p vertico--input)
             (boundp 'vertico--index)
             (boundp 'vertico--candidates))
    (let ((idx vertico--index))
      (when (and (numberp idx) vertico--candidates (>= idx 1))
        (let ((display (nth (1- idx) vertico--candidates)))
          (plist-get (cdr (assoc display
                                 browser-gt-tab-manager--current-alist))
                     :id))))))

(defun browser-gt-tab-manager--jump-to-anchor (anchor-id)
  "Move vertico's highlight to the candidate whose tab has ANCHOR-ID.
ANCHOR-ID is a tab `:id'.  We look it up in the freshly-built
candidate alist to recover the (possibly changed) display string,
then locate that string in vertico's current candidates.  Runs as a
0-timer so it fires after vertico's first refresh.  No-ops outside
vertico, or when the tab is no longer present, or when the typed
filter has excluded it."
  (when anchor-id
    (run-at-time
     0 nil
     (lambda ()
       (when (and (bound-and-true-p vertico--input)
                  (fboundp 'vertico--goto)
                  (boundp 'vertico--candidates)
                  vertico--candidates)
         (let* ((entry (seq-find
                        (lambda (e)
                          (equal anchor-id
                                 (plist-get (cdr e) :id)))
                        browser-gt-tab-manager--current-alist))
                (display (and entry (car entry)))
                (idx (and display
                          (cl-position display
                                       vertico--candidates
                                       :test #'equal))))
           (when (and idx (>= idx 0))
             (vertico--goto idx))))))))

;; ── Consult narrowing (optional) ───────────────────────────────────────────
;;
;; When consult is loaded, the tab prompt goes through `consult--read'
;; with a `:narrow' config so the user's `consult-narrow-key' (e.g.
;; `C-=') filters candidates to one client with a single keystroke.
;; The narrow predicate reads `:browser-gt-browser' directly from each
;; tab plist, so no group-function metadata is exposed to the
;; completion machinery — vertico only reorders candidates
;; contiguously by group when it sees `group-function' metadata, and
;; that reordering would collapse cross-client MRU into per-client
;; MRU regardless of `vertico-group-format'.  The per-row client
;; column already tells the user which browser owns each tab.

(defun browser-gt-tab-manager--narrow-config (clients)
  "Build a narrow spec for CLIENTS as a plist.
Returns `(:config ((KEY . CLIENT) ...) :unreachable (CLIENT ...))'.
KEY is the first character of CLIENT.  When two clients share a
first character, the earlier one keeps the key and the later one
lands in `:unreachable' — the caller warns so the user can rename
their label or accept that narrowing is one-key coverage."
  (seq-reduce
   (lambda (acc client)
     (let ((key     (and (stringp client)
                         (> (length client) 0)
                         (aref client 0)))
           (config  (plist-get acc :config))
           (unreach (plist-get acc :unreachable)))
       (cond
        ((null key)         acc)
        ((assq key config)  (list :config config
                                  :unreachable (append unreach (list client))))
        (t                  (list :config (append config
                                                  (list (cons key client)))
                                  :unreachable unreach)))))
   clients
   (list :config nil :unreachable nil)))

(defun browser-gt-tab-manager--read-tab (prompt alist initial-input clients setup-fn)
  "Read a tab display string, using consult when available.
PROMPT and INITIAL-INPUT are passed through to the underlying
reader.  ALIST is the (DISPLAY . TAB) alist that also backs the
completion table.  CLIENTS is the list of client names represented
in ALIST; used to build the narrow spec.  SETUP-FN runs inside
`minibuffer-with-setup-hook'.  Returns the picked display string,
or nil on quit.

The consult path deliberately omits `:group' so vertico does not
reorder candidates by client — global MRU survives.  Narrowing
uses a predicate that reads `:browser-gt-browser' from each tab
plist, so it works without group-function metadata."
  (let ((table (browser-gt-tab-manager--completion-table alist)))
    (if (fboundp 'consult--read)
        (let* ((cfg      (browser-gt-tab-manager--narrow-config clients))
               (keys     (plist-get cfg :config))
               (unreach  (plist-get cfg :unreachable))
               ;; Consult calls this on each candidate while narrowing
               ;; is active.  `consult--narrow' holds the active char
               ;; (e.g. ?c); we look up its client name in KEYS and
               ;; keep candidates whose tab belongs to it.
               ;;
               ;; CAND's shape depends on how the completion machinery
               ;; enumerates the alist: `complete-with-action' passes
               ;; each entry as a (DISPLAY . TAB) cons, while some
               ;; frontends flatten to just the display string.
               ;; Handle both so the predicate is robust to either
               ;; path.  Consult disables the predicate when
               ;; narrowing is widened, so we never see nil narrow.
               ;;
               ;; The predicate reads `:browser-gt-browser' directly from
               ;; the tab plist — no dependency on group-function
               ;; metadata.  That is deliberate: setting `:group' on
               ;; the consult--read call would make vertico's
               ;; `vertico--group-by' re-order candidates so each
               ;; client is contiguous (see vertico.el:289), which
               ;; would break the global MRU sort.
               ;; `vertico-group-format' only hides the group
               ;; headers; it does not disable the reordering.  So
               ;; the fix is not to set `:group' at all.
               (narrow-pred
                (lambda (cand)
                  (let ((tab (cond ((consp cand)   (cdr cand))
                                   ((stringp cand) (cdr (assoc cand alist))))))
                    (and tab
                         (equal (plist-get tab :browser-gt-browser)
                                (alist-get consult--narrow keys)))))))
          (when unreach
            (message
             "Browser-gt-tab-manager: no narrow key for %s \
\(first-letter collision); rename the client label to distinguish"
             (mapconcat #'identity unreach ", ")))
          (minibuffer-with-setup-hook (:append setup-fn)
            (consult--read table
                           :prompt        prompt
                           :require-match t
                           :sort          nil
                           :initial       (and (stringp initial-input)
                                               (not (string-empty-p initial-input))
                                               initial-input)
                           :narrow        (list :keys keys
                                                :predicate narrow-pred)
                           :category      'browser-gt-tab)))
      (minibuffer-with-setup-hook (:append setup-fn)
        (completing-read prompt table nil t
                         (and (stringp initial-input)
                              (not (string-empty-p initial-input))
                              initial-input))))))

(defun browser-gt-tab-manager--run-prompt (sort &optional initial-input anchor clients)
  "Run one jump-to-tab prompt under SORT across the selected clients.
Each call fetches a fresh `GET_ALL_TABS' so closures and reorderings
between prompts (e.g. after `M-k') are reflected immediately.  Each
row's `:browser-gt-browser' names the browser it came from — actions
route back to it, so a mixed Chrome/Firefox prompt Just Works.  The
client column is rendered only when two or more clients are
represented in the current result.

INITIAL-INPUT, when a non-empty string, pre-fills the minibuffer.
ANCHOR, when a non-nil tab id, becomes the candidate the highlight
lands on after vertico has refreshed — used by `M-k' to keep the
user one row above where the closed tab was.  CLIENTS, when
non-nil, restricts the prompt: nil aggregates every connected
client; a string names one; a list of strings names several.
When `M-k' or `C-t' throw, the in-prompt command sends a plist
\(:sort :input :anchor) to `browser-gt-tab-manager--cycle' and this
function tail-recurses with it, carrying CLIENTS along so the
restriction persists across cycles; otherwise it focuses the
chosen tab and returns."
  (let* ((tabs (browser-gt-browser-tabs clients)))
    (unless tabs
      (user-error "Browser-gt-tab-manager: no tabs returned from any client"))
    (let* ((clients      (delete-dups
                          (mapcar (lambda (tab) (plist-get tab :browser-gt-browser))
                                  tabs)))
           (show-client  (> (length clients) 1))
           (sorted       (browser-gt-tab-manager--sort-tabs tabs sort))
           (alist        (browser-gt-tab-manager--candidates sorted show-client))
           (browser-gt-tab-manager--current-alist alist)
           (browser-gt-tab-manager--current-sort  sort)
           (setup-fn (lambda ()
                       (browser-gt-tab-manager--install-keys)
                       (browser-gt-tab-manager--jump-to-anchor anchor)))
           (prompt   (format "Tab [%s] (%s): "
                             sort
                             (mapconcat #'identity clients ", ")))
           (next
            ;; `catch' captures the non-local-exit signals from the
            ;; in-prompt action commands (M-k / M-RET / C-t); errors
            ;; raised inside the body go through the inner
            ;; `condition-case' and are reported explicitly so the
            ;; user always sees what went wrong rather than relying
            ;; on Emacs's top-level handler.
            (catch 'browser-gt-tab-manager--cycle
              (condition-case err
                  (let* ((pick (browser-gt-tab-manager--read-tab
                                prompt alist initial-input clients setup-fn))
                         ;; Some completion frontends strip text
                         ;; properties on exit (vertico) while others
                         ;; preserve them; look up under both.
                         (key  (and (stringp pick)
                                    (substring-no-properties pick)))
                         (tab  (or (cdr (assoc key  alist))
                                   (cdr (assoc pick alist))))
                         (client (and tab (plist-get tab :browser-gt-browser))))
                    (unless tab
                      (user-error "Browser-gt-tab-manager: no tab matches %S"
                                  pick))
                    (browser-gt-request "FOCUS_TAB"
                                     `(:id ,(plist-get tab :id) :focusWindow t)
                                     client)
                    (browser-gt-activate-client client)
                    nil)
                (error
                 (message "Browser-gt-tab-manager: %s"
                          (error-message-string err))
                 nil)))))
      (when (browser-gt-tab-manager--valid-next-p next)
        (browser-gt-tab-manager--run-prompt (plist-get next :sort)
                                         (plist-get next :input)
                                         (plist-get next :anchor)
                                         clients)))))

(defun browser-gt-tab-manager--valid-next-p (next)
  "Return non-nil when NEXT is a plist shaped like our throw protocol.
Belt-and-suspenders: ensures a stray `throw' to our tag with the
wrong payload cannot send the prompt loop recursing with junk.
Checks that NEXT is a non-empty list whose first element is a
keyword and that contains a `:sort' key our sort cycle recognizes."
  (and (listp next)
       next
       (keywordp (car next))
       (memq (plist-get next :sort) browser-gt-tab-manager--sort-cycle)))

;;;###autoload
(defun browser-gt-tab-jump (&optional clients)
  "Focus a tab in any connected browser, picked via completion.
By default, aggregates tabs from every entry in
`browser-gt-connected-clients' into one list —
`browser-gt-default-client' is intentionally ignored so the
interactive command always shows everything.  When two or more
clients are represented, each row starts with a client column so
the origin browser is visible at a glance; the consult path
offers `consult-narrow' so a single keystroke filters the prompt
to one browser.

CLIENTS narrows the tab list:
  - nil          — aggregate every connected client (interactive default).
  - name string  — that single browser only.
  - list of strings — every browser in the list.
Client names are session-unique — see `browser-gt-clients-file' for
the persistence that keeps them stable across Emacs restarts —
so passing one or several is a deterministic selector.  Signals
`user-error' when any requested name is not connected.

Interactively, a prefix argument prompts via `completing-read'
for a single browser from `browser-gt-connected-clients'; no prefix
aggregates all.

The initial sort order comes from `browser-gt-tab-manager-sort'
\(default `mru'); use `C-t' inside the prompt to cycle through
mru / title / domain / window orders.  RET focuses the chosen tab
and its parent window via the extension's FOCUS_TAB handler —
routed to whichever client that tab came from.

In-prompt keys (see also `?' inside the prompt):
  ?       legend + action-key help
  \\[browser-gt-tab-jump-copy-url]   copy the highlighted candidate's URL to the kill ring
  \\[browser-gt-tab-jump-close-tab]     close the highlighted candidate's tab and stay in the prompt
  \\[browser-gt-tab-jump-show-tab]   show the highlighted tab in its browser without raising the window
  \\[browser-gt-tab-jump-cycle-sort]     cycle the sort order"
  (interactive
   (list (browser-gt-tab-manager--maybe-prompt-client)))
  (browser-gt-tab-manager--run-prompt browser-gt-tab-manager-sort nil nil clients))

(defun browser-gt-tab-manager--maybe-prompt-client ()
  "Return a client name (via `completing-read') when a prefix arg is active.
No prefix returns nil so callers aggregate every connected client.
Signals `user-error' when no client is connected in the prefix
path.  Does not consult `browser-gt-default-client' — the tab
manager is aggregation-by-default and the prompt is an explicit
narrowing gesture."
  (when current-prefix-arg
    (let ((connected (browser-gt-connected-clients)))
      (unless connected
        (user-error "Browser-gt-tab-manager: no client connected"))
      (completing-read "Browser: " connected nil t nil nil
                       (car connected)))))

;; ── Buffer-view tab manager (tabulated-list-mode) ──────────────────────────
;;
;; `browser-gt-tab-manager' opens a persistent *browser-gt-tab-manager* buffer
;; with one line per open tab, dired-style marking, and the same sort
;; keys the jump command exposes.  The mark tag lives in the
;; `tabulated-list-padding' area (not a format column), so the layout
;; matches the jumper's per-row rendering plus a two-character mark
;; prefix.

(defvar-local browser-gt-tab-manager--tabs nil
  "Alist mapping `tabulated-list-id' → tab plist for the current buffer.
The id is a cons of the tab's browser-gt-instance UUID and its numeric
tab id; that pair is unique across every connected browser and stable
across refreshes.")

(defvar browser-gt-tab-manager-filter-alist nil
  "Filter registry for `browser-gt-tab-manager-mode'.
Each entry is (KEY :name STRING :reader FN :predicate FN :doc STRING
\[:describe FN]).

The :reader takes no arguments and returns a LIST of values, even
when it read only one; it runs in the manager buffer, so it can
offer the attributes of the tabs on display as completions.
:predicate is called as (TAB VALUE) with a single value and
returns non-nil when TAB matches it — combining the values, and
negating the result, is done once by
`browser-gt-tab-manager--filter-matches-p' rather than in every
predicate.  The optional :describe turns one value into the text
the header line shows for it; without it the value is printed
with `format'.

A tab is displayed when every active filter matches it, and a
filter matches when ANY of its values does: values within one
attribute widen the selection, separate filters narrow it.  The
entries provided with this file are registered next to the
keymap.")

(defvar-local browser-gt-tab-manager--filters nil
  "Active filters in this buffer, in the order they were added.
Each element is a plist (:key KEY :values LIST :negate BOOLEAN),
where KEY names an entry in `browser-gt-tab-manager-filter-alist'.
A key may appear more than once, so \"domain github.com\" and
\"title matches review\" can be refined by a second title regexp
rather than one replacing the other.  The list survives `g': a
refresh re-fetches the tabs and filters them again.")

(defvar-local browser-gt-tab-manager--buffer-sort nil
  "Current sort key for this buffer.
Falls back to `browser-gt-tab-manager-sort' when nil.  Advanced via
`s' or by cycling from the header row.")

(defvar-local browser-gt-tab-manager--show-url nil
  "When non-nil, the buffer shows each tab's full URL instead of just the domain.
Toggled by `v'.")

(defvar-local browser-gt-tab-manager--show-accessed t
  "When non-nil, the buffer shows an Age column of relative last-access times.

Defaults to t so the Age column is visible on first open; toggle
with `a' to hide.  Rendered values are the short tokens produced
by `browser-gt-tab-manager--format-relative-time' (`just', `3h', `2d',
`12mo', ...).  Sorting by this dimension is already available under
the `mru' sort key, cycled by `s'.")

(defvar-local browser-gt-tab-manager--client-column-mode 'auto
  "Visibility mode for the Client column.
One of the symbols:
  `auto'  — show the column when two or more browsers are represented
            in the current view (the default; matches the pre-toggle
            behavior).
  `on'    — always show, even when a single browser is connected.
  `off'   — never show, even when multiple browsers are connected.
Cycled by `r' in the manager buffer.")

(defvar-local browser-gt-tab-manager--marks nil
  "Buffer-local hash-table of row-id → mark tag symbol.

Keys are the row-ids used by `tabulated-list-get-id' (each key
is a cons of the browser's instance UUID and the tab id).
Values are `delete' for `D'-tagged rows, `bookmark' for
`B'-tagged rows, and `move' for `M'-tagged rows.  The hash is the
single source of truth for mark state; `tabulated-list-put-tag'
writes to the buffer padding only for visual feedback, and every
`--refresh' call reapplies from this hash after
`tabulated-list-print' wipes the padding.

Initialised by `browser-gt-tab-manager-mode' since
`define-derived-mode' calls `kill-all-local-variables' which
resets `defvar-local' defaults to nil.")

(defun browser-gt-tab-manager--marks-hash ()
  "Return the mark table, initialising it if the mode setup missed it.
Defensive fallback for cases where the mode function did not run
\(e.g. a caller manually poking mark commands into a buffer whose
major-mode is not `browser-gt-tab-manager-mode')."
  (or browser-gt-tab-manager--marks
      (setq browser-gt-tab-manager--marks (make-hash-table :test #'equal))))

(defvar-local browser-gt-tab-manager--window-numbers nil
  "Alist mapping (browser . windowId) → integer per-browser window index.
Recomputed by every `--refresh'.  A window's index is stable within a
single refresh but not across refreshes when windows are opened or
closed; the numbering re-derives from the current `windowId' set.")

(defun browser-gt-tab-manager--row-id (tab)
  "Return the tabulated-list-id key for TAB."
  (cons (or (plist-get tab :browser-gt-instance) "?") (plist-get tab :id)))

(defun browser-gt-tab-manager--filter-matches-p (tab filter)
  "Return non-nil when TAB satisfies FILTER.
FILTER matches when its predicate holds for ANY of its values, so
several values of one attribute widen the selection.  A filter
carrying a non-nil :negate matches exactly the tabs it would
otherwise reject.  A key with no registry entry matches
everything, so a filter left over from a removed registration
narrows nothing instead of emptying the buffer."
  (let* ((entry (alist-get (plist-get filter :key)
                           browser-gt-tab-manager-filter-alist))
         (predicate (plist-get entry :predicate))
         (matched (or (null predicate)
                      (and (seq-some (lambda (value)
                                       (funcall predicate tab value))
                                     (plist-get filter :values))
                           t))))
    (if (plist-get filter :negate) (not matched) matched)))

(defun browser-gt-tab-manager--apply-filters (tabs filters)
  "Return TABS narrowed by every filter in FILTERS.
A tab is kept only when every filter matches it, so separate
filters narrow the selection while the values within one filter
widen it."
  (seq-filter
   (lambda (tab)
     (seq-every-p (lambda (filter)
                    (browser-gt-tab-manager--filter-matches-p tab filter))
                  filters))
   tabs))

(defun browser-gt-tab-manager--filter-description (filter)
  "Return a compact display string for FILTER.
The `by-' prefix is dropped from the key and the values are
joined with commas, giving forms like \"domain=github.com,gitlab.com\"
and \"!flag=pinned\"."
  (let* ((key      (plist-get filter :key))
         (name     (symbol-name key))
         (describe (or (plist-get (alist-get key browser-gt-tab-manager-filter-alist)
                                  :describe)
                       (lambda (value) (format "%s" value)))))
    (format "%s%s=%s"
            (if (plist-get filter :negate) "!" "")
            (if (string-prefix-p "by-" name) (substring name 3) name)
            (mapconcat describe (plist-get filter :values) ","))))

(defun browser-gt-tab-manager--format-relative-time (ms-timestamp)
  "Return a short human-readable string for MS-TIMESTAMP relative to now.
MS-TIMESTAMP is milliseconds since the Unix epoch, as reported by
the browser extension's `lastAccessed'.  Returns strings like
`just', `3m', `23h', `5d', `2w', `12mo', `2y' — every possible
return value fits in five characters, matching
`browser-gt-tab-manager-accessed-column-width'.  Returns an empty
string when MS-TIMESTAMP is nil, zero, or otherwise falsy."
  (if (or (null ms-timestamp) (not (numberp ms-timestamp)) (zerop ms-timestamp))
      ""
    (let ((seconds (- (float-time) (/ ms-timestamp 1000.0))))
      (cond
       ((< seconds 60)            "just")
       ((< seconds 3600)          (format "%dm"  (floor (/ seconds 60))))
       ((< seconds 86400)         (format "%dh"  (floor (/ seconds 3600))))
       ((< seconds (* 7 86400))   (format "%dd"  (floor (/ seconds 86400))))
       ((< seconds (* 30 86400))  (format "%dw"  (floor (/ seconds (* 7 86400)))))
       ((< seconds (* 365 86400)) (format "%dmo" (floor (/ seconds (* 30 86400)))))
       (t                         (format "%dy"  (floor (/ seconds (* 365 86400)))))))))

(defun browser-gt-tab-manager--format-columns (show-client show-url show-accessed)
  "Return the `tabulated-list-format' vector.
Includes a Client column iff SHOW-CLIENT (two or more connected
browsers represented in the current view).  When SHOW-URL is
non-nil, the Domain column becomes a URL column widened to
`browser-gt-tab-manager-url-column-width'.  When SHOW-ACCESSED is
non-nil, an Age column is inserted between Flags and the location,
rendering the relative time since each tab was last accessed."
  (let* ((location-col
          (if show-url
              (list "URL" browser-gt-tab-manager-url-column-width t)
            (list "Domain" browser-gt-tab-manager-domain-column-width t)))
         (accessed-col
          (and show-accessed
               (list "Age" browser-gt-tab-manager-accessed-column-width nil)))
         (middle
          (append (list '("Flags" 5 nil))
                  (when accessed-col (list accessed-col))
                  (list location-col
                        '("Title" 0 t)))))
    (apply #'vector
           (if show-client
               (cons (list "Client" browser-gt-tab-manager-client-column-width t)
                     middle)
             middle))))

(defun browser-gt-tab-manager--compute-window-numbers (tabs)
  "Return an alist mapping (BROWSER . WINDOWID) → integer index for TABS.
For each browser, its distinct `:windowId' values across TABS are
sorted ascending and numbered from 0, so `chrome:0' is the Chrome
window with the smallest windowId currently seen, `chrome:1' the
next, etc.  Numbering is per-browser and re-derived on every
refresh."
  (let ((per-browser (make-hash-table :test #'equal))
        (result '()))
    (dolist (tab tabs)
      (let* ((b (plist-get tab :browser-gt-browser))
             (w (plist-get tab :windowId))
             (seen (gethash b per-browser)))
        (when (and b (numberp w) (not (member w seen)))
          (puthash b (cons w seen) per-browser))))
    (maphash
     (lambda (browser wins)
       (let ((sorted (sort (copy-sequence wins) #'<))
             (i 0))
         (dolist (w sorted)
           (push (cons (cons browser w) i) result)
           (setq i (1+ i)))))
     per-browser)
    result))

(defun browser-gt-tab-manager--multi-window-browsers (tabs)
  "Return the set of browser names in TABS with 2+ distinct windows.
The client label of tabs from these browsers gets a `:N' suffix so
you can tell same-browser different-window tabs apart at a glance.
Single-window browsers stay as plain `chrome' / `firefox'."
  (let ((per-browser (make-hash-table :test #'equal))
        (multi '()))
    (dolist (tab tabs)
      (let* ((b (plist-get tab :browser-gt-browser))
             (w (plist-get tab :windowId))
             (seen (gethash b per-browser)))
        (when (and b (numberp w) (not (member w seen)))
          (puthash b (cons w seen) per-browser))))
    (maphash (lambda (b wins)
               (when (> (length wins) 1) (push b multi)))
             per-browser)
    multi))

(defun browser-gt-tab-manager--build-entries (tabs show-client show-url show-accessed multi-win)
  "Return `tabulated-list-entries' rows for TABS.
SHOW-CLIENT prepends the browser column; SHOW-URL renders the full
URL (truncated to `browser-gt-tab-manager-url-column-width') instead of
just the hostname; SHOW-ACCESSED inserts an Age cell between Flags
and the location, rendering the relative time since the tab was
last accessed; MULTI-WIN is the list of browser names that
currently have 2+ distinct windows in the view — their client
labels get a `:N' per-browser window index appended."
  (mapcar
   (lambda (tab)
     (let* ((flags    (propertize (browser-gt-tab-manager--flags tab)
                                  'face 'browser-gt-tab-manager-flags-face))
            (url      (or (plist-get tab :url) ""))
            (location (propertize
                       (if show-url
                           (truncate-string-to-width
                            url browser-gt-tab-manager-url-column-width
                            0 ?\s "…")
                         (or (browser-gt-tab-manager--url-host url) ""))
                       'face 'browser-gt-tab-manager-domain-face))
            (title    (propertize (or (plist-get tab :title) "(no title)")
                                  'face 'browser-gt-tab-manager-title-face))
            (browser  (or (plist-get tab :browser-gt-browser) "?"))
            (client-label
             (if (member browser multi-win)
                 (let ((n (cdr (assoc (cons browser (plist-get tab :windowId))
                                      browser-gt-tab-manager--window-numbers))))
                   (if n (format "%s:%d" browser n) browser))
               browser))
            (client   (propertize client-label
                                  'face 'browser-gt-tab-manager-client-face))
            (accessed (and show-accessed
                           (propertize
                            (browser-gt-tab-manager--format-relative-time
                             (plist-get tab :lastAccessed))
                            'face 'browser-gt-tab-manager-domain-face)))
            (cells    (append (when show-client (list client))
                              (list flags)
                              (when accessed  (list accessed))
                              (list location title))))
       (list (browser-gt-tab-manager--row-id tab)
             (apply #'vector cells))))
   tabs))

(defun browser-gt-tab-manager--refresh (&rest _)
  "Fetch tabs, apply the buffer filter and sort, and repopulate the buffer.
Preserves point on the same row-id when the tab still exists after
refresh.  Called from `revert-buffer' (bound to `g' by
`tabulated-list-mode') and from every action that changes tab
state (execute, immediate close, filter change, sort cycle, URL
toggle)."
  (let* ((raw       (browser-gt-browser-tabs))
         (filters   browser-gt-tab-manager--filters)
         (show-url  browser-gt-tab-manager--show-url)
         (show-acc  browser-gt-tab-manager--show-accessed)
         (kept      (browser-gt-tab-manager--apply-filters raw filters))
         (sort-key  (or browser-gt-tab-manager--buffer-sort
                        browser-gt-tab-manager-sort))
         (sorted    (browser-gt-tab-manager--sort-tabs kept sort-key))
         (clients   (delete-dups
                     (mapcar (lambda (tab) (plist-get tab :browser-gt-browser))
                             sorted)))
         (show-c    (pcase browser-gt-tab-manager--client-column-mode
                      ('on  t)
                      ('off nil)
                      (_    (> (length clients) 1))))
         ;; Automatic per-browser window numbering: for each browser
         ;; that has 2+ distinct windows in the current view, append
         ;; `:N' to its client labels.  Single-window browsers stay
         ;; as plain `chrome' since `chrome:0' would just be noise.
         ;; This replaces the earlier `W' toggle: the numbers appear
         ;; exactly when they disambiguate.
         (multi-window-browsers
          (browser-gt-tab-manager--multi-window-browsers sorted))
         (target    (tabulated-list-get-id)))
    ;; Numbered over every tab, not just the ones the filters keep, so
    ;; a window's `:N' does not shift when a filter hides another
    ;; window — and a `window=chrome:1' filter keeps naming the window
    ;; it was created on.
    (setq browser-gt-tab-manager--window-numbers
          (browser-gt-tab-manager--compute-window-numbers raw))
    (setq browser-gt-tab-manager--tabs
          (mapcar (lambda (tab)
                    (cons (browser-gt-tab-manager--row-id tab) tab))
                  sorted))
    ;; Marks live in the buffer-local `browser-gt-tab-manager--marks'
    ;; hash and are re-rendered from there after every
    ;; `tabulated-list-print' (which wipes the padding).  That
    ;; covers sort / filter / URL toggles AND any other caller of
    ;; `tabulated-list-print' — the built-in `S' key, column-header
    ;; click, any advice, etc. — because the hash outlives the row
    ;; text.  The reapply also GCs the hash: entries whose row-id is
    ;; no longer in the view (tab closed, filtered out) get dropped.
    (setq tabulated-list-format
          (browser-gt-tab-manager--format-columns show-c show-url show-acc))
    (setq tabulated-list-sort-key nil)  ; we sort ourselves
    (setq tabulated-list-entries
          (browser-gt-tab-manager--build-entries sorted show-c show-url show-acc
                                              multi-window-browsers))
    (tabulated-list-init-header)
    (tabulated-list-print t)
    (browser-gt-tab-manager--reapply-marks-from-hash)
    (when target
      (goto-char (point-min))
      (while (and (not (eobp))
                  (not (equal (tabulated-list-get-id) target)))
        (forward-line 1))
      (when (eobp) (goto-char (point-min))))
    ;; Header line: always-visible glanceable status.  Sort key is
    ;; the primary signal; filter and URL-view are called out only
    ;; when active so the header stays terse in the common case.
    (setq header-line-format
          (concat
           (propertize " Sort: " 'face 'shadow)
           (propertize (symbol-name sort-key) 'face 'bold)
           (when show-url
             (concat (propertize "  |  " 'face 'shadow)
                     (propertize "URL view" 'face 'font-lock-keyword-face)))
           (unless (eq browser-gt-tab-manager--client-column-mode 'auto)
             (concat (propertize "  |  Client:" 'face 'shadow)
                     (propertize
                      (symbol-name browser-gt-tab-manager--client-column-mode)
                      'face 'font-lock-keyword-face)))
           (when filters
             (concat (propertize "  |  Filter: " 'face 'shadow)
                     (propertize
                      (format "[%s]"
                              (mapconcat #'browser-gt-tab-manager--filter-description
                                         filters " "))
                      'face 'font-lock-warning-face)))
           (when (and clients (not show-c))
             (concat (propertize "  |  " 'face 'shadow)
                     (propertize (car clients)
                                 'face 'browser-gt-tab-manager-client-face)))
           (propertize
            (if filters
                (format "  |  %d/%d tab%s"
                        (length sorted) (length raw)
                        (if (= (length raw) 1) "" "s"))
              (format "  |  %d tab%s"
                      (length sorted)
                      (if (= (length sorted) 1) "" "s")))
            'face 'shadow)))
    ;; Keep mode-name short — the header-line carries the detail.
    (setq mode-name (format "Tabs[%s]" sort-key))
    (force-mode-line-update)))

(defun browser-gt-tab-manager--tab-at-point ()
  "Return the tab plist for the row point is on, or nil."
  (cdr (assoc (tabulated-list-get-id) browser-gt-tab-manager--tabs)))

;; ── Marks: single source of truth in `browser-gt-tab-manager--marks'  ────────
;;
;; Every mark-mutating command updates the hash-table and also writes
;; the visual tag via `tabulated-list-put-tag'.  Every refresh reapplies
;; the tag from the hash after `tabulated-list-print' has wiped the
;; padding area — so a sort cycle (`s'), URL toggle (`v'), filter change
;; (`/'), or ANY other caller of `tabulated-list-print' (built-in `S',
;; column-header click, external code) leaves marks intact.  The hash
;; is GC'd on every refresh: keys not present in the new entries are
;; dropped, so a marked tab that was closed externally is forgotten.
;;
;; Tag characters in the hash are the symbols `delete' / `bookmark';
;; string tags "D" / "B" only live in the buffer padding.

(defun browser-gt-tab-manager--tag-char (tag)
  "Return the one-character string used to display TAG in the padding."
  (pcase tag ('delete "D") ('bookmark "B") ('move "M") (_ " ")))

(defun browser-gt-tab-manager--set-mark-at-point (tag)
  "Set the mark on the current line to TAG (or nil to clear), advance.
Updates the hash and writes the padding character in one step."
  (let ((id (tabulated-list-get-id)))
    (when id
      (if tag
          (puthash id tag (browser-gt-tab-manager--marks-hash))
        (remhash id (browser-gt-tab-manager--marks-hash)))
      (tabulated-list-put-tag (browser-gt-tab-manager--tag-char tag) t))))

(defun browser-gt-tab-manager-mark-delete (&optional _arg)
  "Mark the tab on the current line for deletion and advance one line."
  (interactive "p")
  (browser-gt-tab-manager--set-mark-at-point 'delete))

(defun browser-gt-tab-manager-mark-bookmark (&optional _arg)
  "Mark the tab on the current line for bookmarking and advance one line.
Executed by `x' using the tab's title as the bookmark name; use
`B' to bookmark immediately with a prompt.  A prior `D' mark on
this row is overwritten (dired: one mark per row)."
  (interactive "p")
  (browser-gt-tab-manager--set-mark-at-point 'bookmark))

(defun browser-gt-tab-manager-mark-move (&optional _arg)
  "Mark the tab on the current line for moving and advance one line.
Executed by `x', which asks once for the window every `M'-marked
tab goes to; use `M' to move the current tab immediately.  A prior
mark on this row is overwritten (dired: one mark per row)."
  (interactive "p")
  (browser-gt-tab-manager--set-mark-at-point 'move))

(defun browser-gt-tab-manager-unmark (&optional _arg)
  "Clear the mark on the tab on the current line and advance one line."
  (interactive "p")
  (browser-gt-tab-manager--set-mark-at-point nil))

(defun browser-gt-tab-manager-unmark-all ()
  "Unmark every tab in the buffer."
  (interactive)
  (clrhash (browser-gt-tab-manager--marks-hash))
  (save-excursion
    (goto-char (point-min))
    (while (not (eobp))
      (tabulated-list-put-tag " " t))))

(defun browser-gt-tab-manager-toggle-all-marks ()
  "Invert every tab's mark: marked rows become unmarked and vice versa."
  (interactive)
  (let ((hash (browser-gt-tab-manager--marks-hash)))
    (save-excursion
      (goto-char (point-min))
      (while (not (eobp))
        (let* ((id  (tabulated-list-get-id))
               (was (gethash id hash))
               (new (if was nil 'delete)))
          (if new
              (puthash id new hash)
            (remhash id hash))
          (tabulated-list-put-tag (browser-gt-tab-manager--tag-char new) t))))))

(defun browser-gt-tab-manager--marked-actions ()
  "Return an alist of (row-id . tag) for every currently-marked row.
Reads from the hash, filtering to ids still present in
`tabulated-list-entries' (so a mark whose tab was dropped from
the view — closed, filtered out — is silently skipped).  Rows in
the buffer order for stable top-to-bottom `x' execution."
  (let ((hash browser-gt-tab-manager--marks)
        marked)
    (when hash
      (save-excursion
        (goto-char (point-min))
        (while (not (eobp))
          (let* ((id  (tabulated-list-get-id))
                 (tag (and id (gethash id hash))))
            (when tag (push (cons id tag) marked)))
          (forward-line 1))))
    (nreverse marked)))

(defun browser-gt-tab-manager--reapply-marks-from-hash ()
  "Re-render the padding tag on every row from the mark table.
Also GCs the hash: any id in the hash whose row is no longer in
the current entries is dropped.  Called by `--refresh' after
`tabulated-list-print' clears the padding."
  (let ((hash browser-gt-tab-manager--marks))
    (unless hash
      (setq browser-gt-tab-manager--marks (make-hash-table :test #'equal)
            hash browser-gt-tab-manager--marks))
    (let (seen)
      (save-excursion
        (goto-char (point-min))
        (while (not (eobp))
          (let* ((id  (tabulated-list-get-id))
                 (tag (and id (gethash id hash))))
            (when id (push id seen))
            (when tag
              (tabulated-list-put-tag (browser-gt-tab-manager--tag-char tag)
                                      nil)))
          (forward-line 1)))
      ;; Drop stale hash entries.  Iterating with a snapshot of keys
      ;; keeps `remhash' from disturbing the traversal.
      (let (stale)
        (maphash (lambda (k _v) (unless (member k seen) (push k stale))) hash)
        (dolist (k stale) (remhash k hash))))))

(defun browser-gt-tab-manager--response-ok-p (response)
  "Return non-nil when RESPONSE (from `browser-gt-request') indicates success.
A missing or nil `:status' also counts as success — some handlers
still return an empty payload on success."
  (let ((status (and (listp response) (plist-get response :status))))
    (or (null status) (equal status "ok"))))

(defun browser-gt-tab-manager--response-message (response)
  "Extract the :message field from RESPONSE, or a placeholder."
  (or (and (listp response) (plist-get response :message))
      "unknown reason"))

(defun browser-gt-tab-manager-execute ()
  "Execute every mark: bookmark `B's, move `M's, close `D's.
When any tab is `M'-marked, first asks for the one window all of
them go to (see `browser-gt-tab-manager-move-to-window' for how a
move into another browser is done).  Then bookmarks fire, then
moves, then closes: a bookmark-then-close pair still records the
URL before it becomes unreachable.  Bookmark names are the tab's
title; collisions get a `<N>' suffix so no existing bookmark is
silently overwritten.  Honours `browser-gt-tab-manager-confirm-close'
for the count prompt when any `D' marks are present, and for the
reopen prompt when a moved tab has to be reopened.

A close request whose target tab was already gone (closed
externally between the last refresh and now) is reported as a
`gone' count rather than a hard failure — the row will simply
disappear on the follow-up refresh."
  (interactive)
  (let* ((marked    (browser-gt-tab-manager--marked-actions))
         (tabs-of   (lambda (tag)
                      (delq nil
                            (mapcar (lambda (m)
                                      (and (eq (cdr m) tag)
                                           (cdr (assoc (car m)
                                                       browser-gt-tab-manager--tabs))))
                                    marked))))
         (deletes   (funcall tabs-of 'delete))
         (bookmarks (funcall tabs-of 'bookmark))
         (moves     (funcall tabs-of 'move))
         (nd (length deletes))
         (nb (length bookmarks))
         (nm (length moves)))
    (if (zerop (+ nd nb nm))
        (message "No tabs marked")
      ;; Every question is asked before anything is done, so answering
      ;; no to the last one leaves every tab as it was.
      (let ((window (and moves
                         (browser-gt-tab-manager--read-destination moves))))
        (when window
          (browser-gt-tab-manager--confirm-reopen moves window))
        (when (and (> nd 0)
                   browser-gt-tab-manager-confirm-close
                   (not (yes-or-no-p
                         (if (> (+ nb nm) 0)
                             (format "Execute: bookmark %d, move %d, close %d? "
                                     nb nm nd)
                           (format "Close %d marked tab%s? "
                                   nd (if (= nd 1) "" "s"))))))
          (user-error "Browser-gt-tab-manager: cancelled"))
        (let ((booked 0) (closed 0) (gone 0) (counts nil))
          (dolist (tab bookmarks)
            (condition-case err
                (let* ((raw  (or (plist-get tab :title) "(untitled)"))
                       (name (browser-gt-tab-manager--unique-bookmark-name raw)))
                  (funcall browser-gt-tab-manager-bookmark-function name tab)
                  (setq booked (1+ booked)))
              (error
               (message "Bookmark failed for %s: %s"
                        (plist-get tab :title)
                        (error-message-string err)))))
          (when window
            (setq counts (browser-gt-tab-manager--move-tabs moves window -1)))
          (dolist (tab deletes)
            (condition-case err
                (let ((response (browser-gt-close-tab tab)))
                  (if (browser-gt-tab-manager--response-ok-p response)
                      (setq closed (1+ closed))
                    (setq gone (1+ gone))))
              (error
               (message "Could not close %s: %s"
                        (plist-get tab :title)
                        (error-message-string err)))))
          (browser-gt-tab-manager--refresh)
          (message "Browser-gt-tab-manager: %s"
                   (mapconcat
                    #'identity
                    (delq nil
                          (list (and (> nb 0)
                                     (format "bookmarked %d/%d" booked nb))
                                (and counts
                                     (browser-gt-tab-manager--move-summary
                                      counts window))
                                (and (> nd 0)
                                     (if (zerop gone)
                                         (format "closed %d/%d" closed nd)
                                       (format "closed %d/%d (%d already gone)"
                                               closed nd gone)))))
                    ", ")))))))

(defun browser-gt-tab-manager-delete-immediate ()
  "Close the tab on the current line immediately, no mark, no confirmation.
When the browser reports the tab no longer exists (closed
externally between refresh and now), messages `already gone' and
refreshes the buffer so the stale row disappears — no error."
  (interactive)
  (let ((tab (browser-gt-tab-manager--tab-at-point)))
    (cond
     ((null tab)
      (message "No tab on this line"))
     (t
      (condition-case err
          (let ((response (browser-gt-close-tab tab)))
            (browser-gt-tab-manager--refresh)
            (if (browser-gt-tab-manager--response-ok-p response)
                (message "Closed %s" (plist-get tab :title))
              (message "Tab %S already gone (%s)"
                       (plist-get tab :title)
                       (browser-gt-tab-manager--response-message response))))
        (error
         (message "Could not close %s: %s"
                  (plist-get tab :title)
                  (error-message-string err))))))))

(defun browser-gt-tab-manager--window-choices (tabs)
  "Return an alist of (LABEL . WINDOW) for the windows TABS can go to.
WINDOW is a plist (:browser NAME :id WINDOWID :incognito BOOL).
Every window of every connected browser is offered, fetched
afresh so windows a filter hides — or opened since the last
refresh — are included.  When all of TABS share one window, that
window is left out.  LABEL reads `CLIENT:N  (K tabs)  TITLE', N
numbered as in the Client column, TITLE that window's active tab,
and `private' added for a private window."
  (let* ((all     (browser-gt-browser-tabs))
         (numbers (browser-gt-tab-manager--compute-window-numbers all))
         (sources (delete-dups
                   (mapcar (lambda (tab)
                             (cons (plist-get tab :browser-gt-browser)
                                   (plist-get tab :windowId)))
                           tabs)))
         (windows (seq-remove
                   (lambda (w) (and (= (length sources) 1)
                                    (equal w (car sources))))
                   (sort (delete-dups
                          (mapcar (lambda (tab)
                                    (cons (plist-get tab :browser-gt-browser)
                                          (plist-get tab :windowId)))
                                  all))
                         (lambda (a b)
                           (or (string< (car a) (car b))
                               (and (equal (car a) (car b))
                                    (< (cdr a) (cdr b)))))))))
    (mapcar
     (lambda (w)
       (let* ((members (seq-filter
                        (lambda (tab)
                          (equal w (cons (plist-get tab :browser-gt-browser)
                                         (plist-get tab :windowId))))
                        all))
              (active  (seq-find (lambda (tab) (plist-get tab :active))
                                 members))
              (private (seq-some (lambda (tab) (plist-get tab :incognito))
                                 members)))
         (cons (format "%s:%s  (%d tab%s%s)  %s"
                       (car w)
                       (or (cdr (assoc w numbers)) "?")
                       (length members)
                       (if (= (length members) 1) "" "s")
                       (if private ", private" "")
                       (or (and active (plist-get active :title)) ""))
               (list :browser (car w) :id (cdr w)
                     :incognito (and private t)))))
     windows)))

(defun browser-gt-tab-manager--movable-in-place-p (tab window)
  "Return non-nil when TAB can be moved into WINDOW with `MOVE_TAB'.
That needs the same browser and the same privacy: a browser moves
tabs only between its own windows, and never between a private
and a normal one.  Any other destination means reopening TAB."
  (and (equal (plist-get tab :browser-gt-browser) (plist-get window :browser))
       (eq (and (plist-get tab :incognito) t) (plist-get window :incognito))))

(defun browser-gt-tab-manager--relocate-tab (tab window index)
  "Put TAB in WINDOW at INDEX; return `moved', `reopened', or `skipped'.
WINDOW is a plist from `browser-gt-tab-manager--window-choices'.
When `--movable-in-place-p' allows it TAB is moved, which keeps
its history and page state.  Otherwise TAB's URL is opened in
WINDOW and, only once that succeeded, TAB is closed — so a failed
open leaves the original where it was.  A reopened tab starts
fresh: history, form contents and pinning do not travel.  A tab
already in WINDOW is `skipped' unless INDEX asks to reposition it.
Signals an error carrying the browser's message on failure."
  (let ((browser (plist-get window :browser))
        (wid     (plist-get window :id)))
    (cond
     ((and (equal browser (plist-get tab :browser-gt-browser))
           (equal wid (plist-get tab :windowId))
           (= index -1))
      'skipped)
     ((browser-gt-tab-manager--movable-in-place-p tab window)
      (let ((response (browser-gt-move-tab tab index wid)))
        ;; A moved tab comes back as the tab plist, whose own `:status'
        ;; is "complete" or "loading", so only "error" means failure.
        (when (equal (plist-get response :status) "error")
          (error "%s" (browser-gt-tab-manager--response-message response)))
        'moved))
     (t
      (let* ((url (plist-get tab :url))
             (opened
              (progn
                (unless (and (stringp url) (not (string-empty-p url)))
                  (error "Tab has no URL to reopen"))
                (browser-gt-request "OPEN_TAB"
                                    (append `(:url ,url :windowId ,wid
                                              :active :json-false)
                                            (unless (= index -1)
                                              `(:index ,index)))
                                    browser))))
        (when (equal (plist-get opened :status) "error")
          (error "Opening in %s failed: %s" browser
                 (browser-gt-tab-manager--response-message opened)))
        (browser-gt-close-tab tab)
        'reopened)))))

(defun browser-gt-tab-manager--read-destination (tabs)
  "Ask which window TABS go to; return its plist from `--window-choices'.
Signals a `user-error' when there is no window to offer."
  (let ((choices (or (browser-gt-tab-manager--window-choices tabs)
                     (user-error "No other browser window to move %s to"
                                 (if (cdr tabs) "these tabs" "this tab")))))
    (cdr (assoc (completing-read
                 (if (cdr tabs)
                     (format "Move %d tabs to window: " (length tabs))
                   (format "Move %s to window: "
                           (truncate-string-to-width
                            (or (plist-get (car tabs) :title) "tab")
                            40 nil nil "…")))
                 choices nil t)
                choices))))

(defun browser-gt-tab-manager--confirm-reopen (tabs window)
  "Ask before reopening those of TABS that cannot be moved into WINDOW.
Reopening closes the original, so this asks when
`browser-gt-tab-manager-confirm-close' is non-nil and signals a
`user-error' when the answer is no.  Asks nothing when every tab
can be moved in place."
  (let ((reopen (seq-count
                 (lambda (tab)
                   (not (browser-gt-tab-manager--movable-in-place-p tab window)))
                 tabs)))
    (when (and (> reopen 0)
               browser-gt-tab-manager-confirm-close
               (not (yes-or-no-p
                     (format "%d tab%s cannot be moved to %s; reopen there \
and close the original%s? "
                             reopen (if (= reopen 1) "" "s")
                             (plist-get window :browser)
                             (if (= reopen 1) "" "s")))))
      (user-error "Cancelled"))))

(defun browser-gt-tab-manager--move-tabs (tabs window start)
  "Put TABS, in order, in WINDOW from position START; return the counts.
START is the position of the first tab, the rest following it, or
-1 to put them all after the window's last tab.  The returned
alist maps `moved', `reopened', `skipped' and `failed' to counts.
A tab that went has its mark cleared; a failure is reported and
keeps its mark.  Does not refresh the buffer."
  (let ((counts (list (cons 'moved 0) (cons 'reopened 0)
                      (cons 'skipped 0) (cons 'failed 0)))
        (hash   (browser-gt-tab-manager--marks-hash)))
    (seq-do-indexed
     (lambda (tab k)
       (condition-case err
           (let ((outcome (browser-gt-tab-manager--relocate-tab
                           tab window (if (= start -1) -1 (+ start k)))))
             (cl-incf (alist-get outcome counts))
             (remhash (browser-gt-tab-manager--row-id tab) hash))
         (error
          (cl-incf (alist-get 'failed counts))
          (message "Could not move %s: %s"
                   (plist-get tab :title) (error-message-string err))
          (sit-for 1))))
     tabs)
    counts))

(defun browser-gt-tab-manager--move-summary (counts window)
  "Return a short report of COUNTS from a move into WINDOW."
  (format "moved %d, reopened %d to %s%s%s"
          (alist-get 'moved counts)
          (alist-get 'reopened counts)
          (browser-gt-tab-manager--window-label
           (cons (plist-get window :browser) (plist-get window :id)))
          (if (zerop (alist-get 'skipped counts)) ""
            (format ", %d already there" (alist-get 'skipped counts)))
          (if (zerop (alist-get 'failed counts)) ""
            (format ", %d FAILED" (alist-get 'failed counts)))))

(defun browser-gt-tab-manager-move-to-window (&optional ask-position)
  "Move the tab on the current line to a window, now.
Prompts for the destination among every window of every connected
browser and puts the tab after that window's last tab.  With a
prefix argument, ASK-POSITION non-nil, also prompts for the
zero-based position.  To move several tabs at once, mark them with
\\<browser-gt-tab-manager-mode-map>\\[browser-gt-tab-manager-mark-move] and execute with \\[browser-gt-tab-manager-execute].

A tab going to another window of its own browser is moved and
keeps its state.  One going to a different browser — or between a
private and a normal window — cannot be moved, so it is reopened:
its URL is opened in the destination and the original closed once
that worked.  History, form contents and pinning do not survive
reopening, and as it closes the tab it asks first when
`browser-gt-tab-manager-confirm-close' is non-nil."
  (interactive "P")
  (let* ((tab    (or (browser-gt-tab-manager--tab-at-point)
                     (user-error "No tab on this line")))
         (window (browser-gt-tab-manager--read-destination (list tab)))
         (start  (if ask-position
                     (read-number "Position (0 = first, -1 = last): " -1)
                   -1)))
    (browser-gt-tab-manager--confirm-reopen (list tab) window)
    (let ((counts (browser-gt-tab-manager--move-tabs (list tab) window start)))
      (browser-gt-tab-manager--refresh)
      (message "Browser-gt-tab-manager: %s"
               (browser-gt-tab-manager--move-summary counts window)))))

(defun browser-gt-tab-manager-visit-tab ()
  "Focus the tab on the current line, raising its browser window.
Stays in the manager buffer.  Compare `browser-gt-tab-manager-preview-tab',
which does not raise the browser window.  When the browser
reports the tab no longer exists (closed externally between
refresh and now), messages `already gone' and refreshes so the
stale row disappears."
  (interactive)
  (browser-gt-tab-manager--visit-or-preview t))

(defun browser-gt-tab-manager-preview-tab ()
  "Show the tab on the current line in its browser without raising the window.
Stays in the manager buffer with Emacs still focused.  Same
stale-tab handling as `browser-gt-tab-manager-visit-tab'."
  (interactive)
  (browser-gt-tab-manager--visit-or-preview nil))

(defun browser-gt-tab-manager--visit-or-preview (focus-window)
  "Focus the current row's tab; raise its window when FOCUS-WINDOW is non-nil.
Shared implementation for `browser-gt-tab-manager-visit-tab' (t) and
`browser-gt-tab-manager-preview-tab' (nil).  Detects a stale tab id
via the response `:status', messages `already gone', and refreshes
so the stale row is dropped."
  (let ((tab (browser-gt-tab-manager--tab-at-point)))
    (cond
     ((null tab)
      (message "No tab on this line"))
     (t
      (condition-case err
          (let ((response (browser-gt-focus-tab tab focus-window)))
            (unless (browser-gt-tab-manager--response-ok-p response)
              (message "Tab %S already gone (%s)"
                       (plist-get tab :title)
                       (browser-gt-tab-manager--response-message response))
              (browser-gt-tab-manager--refresh)))
        (error
         (message "Could not %s %s: %s"
                  (if focus-window "focus" "preview")
                  (plist-get tab :title)
                  (error-message-string err))))))))

(defun browser-gt-tab-manager-cycle-sort ()
  "Cycle the sort key through mru → title → domain → window → mru."
  (interactive)
  (setq browser-gt-tab-manager--buffer-sort
        (browser-gt-tab-manager--next-sort
         (or browser-gt-tab-manager--buffer-sort browser-gt-tab-manager-sort)))
  (browser-gt-tab-manager--refresh))

(defun browser-gt-tab-manager-toggle-url ()
  "Toggle the location column between hostname (default) and full URL.
When URL view is on the column becomes `URL' with a wider width
\(`browser-gt-tab-manager-url-column-width') and each row shows the
tab's full URL, truncated with `…' if longer.  The header line
displays `URL view' while active."
  (interactive)
  (setq browser-gt-tab-manager--show-url (not browser-gt-tab-manager--show-url))
  (browser-gt-tab-manager--refresh))

(defun browser-gt-tab-manager-toggle-accessed ()
  "Toggle the Age column showing each tab's relative last-access time.
When on, an `Age' column between Flags and the location renders short
tokens like `just', `3h', `2d', `12mo' derived from the browser-
reported `lastAccessed' timestamp.  Sorting by this dimension is
already available under the `mru' sort key (cycled by `s'); this
command only controls whether the value is displayed."
  (interactive)
  (setq browser-gt-tab-manager--show-accessed
        (not browser-gt-tab-manager--show-accessed))
  (browser-gt-tab-manager--refresh))

(defun browser-gt-tab-manager-cycle-client-column ()
  "Cycle the Client column visibility through auto → on → off → auto.
`auto' shows the column when two or more browsers are represented
in the current view.  `on' forces it visible even for a single
browser; `off' forces it hidden even when several are connected.
The header line shows `Client:on' or `Client:off' while overridden."
  (interactive)
  (setq browser-gt-tab-manager--client-column-mode
        (pcase browser-gt-tab-manager--client-column-mode
          ('auto 'on)
          ('on   'off)
          ('off  'auto)
          (_     'auto)))
  (browser-gt-tab-manager--refresh)
  (message "Client column: %s"
           browser-gt-tab-manager--client-column-mode))

(defun browser-gt-tab-manager-copy-url ()
  "Copy the URL of the tab on the current line to the kill ring."
  (interactive)
  (let* ((tab (browser-gt-tab-manager--tab-at-point))
         (url (and tab (plist-get tab :url))))
    (if (and (stringp url) (not (string-empty-p url)))
        (progn (kill-new url)
               (message "Copied: %s" url))
      (message "No URL on this line"))))

(defun browser-gt-tab-manager--filter-choices ()
  "Return the choices to offer in `browser-gt-tab-manager-filter-by'.
Every entry of `browser-gt-tab-manager-filter-alist', preceded —
while any filter is active — by the two ways of removing them, so
`/' is the one place to go to change what is shown."
  (append (when browser-gt-tab-manager--filters
            '((remove-filter
               :name "Remove filter"
               :doc "Remove one active filter.")
              (unfilter
               :name "Unfilter"
               :doc "Remove every active filter.")))
          browser-gt-tab-manager-filter-alist))

(defun browser-gt-tab-manager--read-filter-key (prompt)
  "Read a key from `browser-gt-tab-manager--filter-choices' with PROMPT.
Each candidate is annotated with its :doc, so the prompt says what
every filter does without a trip to the docstring."
  (let* ((choices (browser-gt-tab-manager--filter-choices))
         (completion-extra-properties
          (list :annotation-function
                (lambda (candidate)
                  (let ((doc (plist-get (alist-get (intern candidate) choices)
                                        :doc)))
                    (when doc
                      (concat (propertize " " 'display '(space :align-to 24))
                              (propertize doc 'face 'completions-annotations))))))))
    (intern (completing-read prompt
                             (mapcar (lambda (e) (symbol-name (car e))) choices)
                             nil t))))

(defun browser-gt-tab-manager-filter-by (key &optional negate)
  "Add the filter KEY to the current buffer, or remove filters.
KEY is read from `browser-gt-tab-manager-filter-alist'.  Its reader
may return several values, and a tab matches the filter when any
one of them matches, so several domains widen the selection.

The filter is ADDED, not substituted: applying the same key again
narrows further rather than replacing what is already in force.
Remove one with `browser-gt-tab-manager-filter-remove'.

With a prefix argument, NEGATE is non-nil and the filter selects
exactly the tabs it would otherwise reject.

While any filter is active two special KEYs are offered as well:
`remove-filter' asks which one filter to remove, and `unfilter'
clears every one."
  (interactive
   (list (browser-gt-tab-manager--read-filter-key
          (if current-prefix-arg "Filter out by: " "Filter by: "))
         current-prefix-arg)
   browser-gt-tab-manager-mode)
  (pcase key
    ('remove-filter
     (call-interactively #'browser-gt-tab-manager-filter-remove))
    ('unfilter
     (setq browser-gt-tab-manager--filters nil)
     (browser-gt-tab-manager--refresh)
     (message "Removed every filter"))
    (_ (browser-gt-tab-manager--add-filter key negate))))

(defun browser-gt-tab-manager--add-filter (key negate)
  "Read values for the filter KEY and add it, negated when NEGATE is non-nil."
  (let* ((entry (or (alist-get key browser-gt-tab-manager-filter-alist)
                    (user-error "Unknown filter: %s" key)))
         (values (funcall (plist-get entry :reader)))
         (filter (list :key key
                       :values values
                       :negate (and negate t))))
    (unless values
      (user-error "No value given; filter not added"))
    ;; An identical filter would narrow nothing and clutter the
    ;; header, so adding one again is a no-op rather than a
    ;; duplicate entry.
    (unless (member filter browser-gt-tab-manager--filters)
      (setq browser-gt-tab-manager--filters
            (append browser-gt-tab-manager--filters (list filter))))
    (browser-gt-tab-manager--refresh)))

(defun browser-gt-tab-manager-filter-remove (description)
  "Remove the single active filter named DESCRIPTION.
Completion offers the filters currently in force, in the form the
header line shows them.  Use the `unfilter' choice of
`browser-gt-tab-manager-filter-by' to clear all of them at once."
  (interactive
   (progn
     (unless browser-gt-tab-manager--filters
       (user-error "No active filters"))
     (list (completing-read
            "Remove filter: "
            (mapcar #'browser-gt-tab-manager--filter-description
                    browser-gt-tab-manager--filters)
            nil t)))
   browser-gt-tab-manager-mode)
  (setq browser-gt-tab-manager--filters
        (seq-remove (lambda (filter)
                      (equal description
                             (browser-gt-tab-manager--filter-description filter)))
                    browser-gt-tab-manager--filters))
  (browser-gt-tab-manager--refresh)
  (message "Removed filter: %s" description))

(defun browser-gt-tab-manager-mark-duplicates ()
  "Mark duplicate tabs (older copies) for deletion.
Uses the same rule as `browser-gt-tab-manager-close-duplicates': URLs
match after `#fragment' strip, pinned tabs are skipped, and the
most-recently-accessed tab in each group is kept.  Duplicates are
computed within each browser separately."
  (interactive)
  (let* ((tabs       (mapcar #'cdr browser-gt-tab-manager--tabs))
         (victims    (browser-gt-tab-manager--duplicate-victims tabs))
         (victim-ids (mapcar #'browser-gt-tab-manager--row-id victims))
         (hash       (browser-gt-tab-manager--marks-hash)))
    (dolist (id victim-ids) (puthash id 'delete hash))
    (save-excursion
      (goto-char (point-min))
      (while (not (eobp))
        (when (member (tabulated-list-get-id) victim-ids)
          (tabulated-list-put-tag "D" nil))
        (forward-line 1)))
    (message "Marked %d duplicate tab%s"
             (length victim-ids)
             (if (= (length victim-ids) 1) "" "s"))))

;; ── Bookmark support ──────────────────────────────────────────────────────
;;
;; `b' marks the current row with a `B' tag; `x' bookmarks every
;; B-marked tab using the tab's title as the bookmark name.  `B'
;; bookmarks the current tab immediately, prompting for the name
;; (default = tab title).  The backend is
;; `browser-gt-tab-manager-bookmark-function' — plug in bookmark+ or
;; another store by overriding the defcustom.

(defun browser-gt-tab-manager-bookmark-jump (bookmark)
  "Handler for URL bookmarks created by `browser-gt-tab-manager-bookmark-default'.
Reads the URL from BOOKMARK's `filename' entry and passes it to
`browse-url'.  The built-in `bookmark.el' defines no URL-aware
handler, and `bmkp-jump-url-browse' is defined only by
`bookmark+'; this function is defined in browser-gt-tab-manager so
the default backend works without either."
  (let ((url (bookmark-prop-get bookmark 'filename)))
    (unless (and (stringp url) (not (string-empty-p url)))
      (error "Browser-gt-tab-manager-bookmark-jump: no URL in bookmark"))
    (browse-url url)))

(defun browser-gt-tab-manager-bookmark-default (name tab)
  "Default bookmark backend using `browser-gt-tab-manager-bookmark-jump'.
Stores a `bookmark-store' record named NAME whose `filename' is
TAB's URL and whose `handler' is our own jumper.  Users with
bookmark+ can override `browser-gt-tab-manager-bookmark-function' to
plug in `bmkp-jump-url-browse' for a nicer `*Bookmark List*'
display — but the default works everywhere, no autoload required."
  (let ((url (or (plist-get tab :url) "")))
    (bookmark-store name
                    `((filename . ,url)
                      (handler  . browser-gt-tab-manager-bookmark-jump))
                    nil)))

(defun browser-gt-tab-manager--unique-bookmark-name (name)
  "Return NAME, or NAME<N> for the smallest N that avoids a collision.
Used by the batch (`x') bookmark path so a name-collision does not
overwrite a prior bookmark silently.  The immediate path (`B') asks
the user directly and does not go through this helper."
  (if (not (bookmark-get-bookmark name t))
      name
    (cl-loop for n from 2
             for candidate = (format "%s<%d>" name n)
             unless (bookmark-get-bookmark candidate t)
             return candidate)))

(defun browser-gt-tab-manager-bookmark-immediate ()
  "Bookmark the tab on the current line immediately, prompting for the name.
Default at the prompt is the tab's title.  If a bookmark under
that name already exists the user is asked whether to overwrite;
answering `n' aborts the operation."
  (interactive)
  (let ((tab (browser-gt-tab-manager--tab-at-point)))
    (cond
     ((null tab)
      (message "No tab on this line"))
     (t
      (let* ((default-name (or (plist-get tab :title) "(untitled)"))
             (name (read-string
                    (format "Bookmark name (default %s): " default-name)
                    nil nil default-name)))
        (cond
         ((or (null name) (string-empty-p name))
          (message "Bookmark aborted (empty name)"))
         ((and (bookmark-get-bookmark name t)
               (not (yes-or-no-p
                     (format "Bookmark %S exists — overwrite? " name))))
          (message "Bookmark aborted"))
         (t
          (condition-case err
              (progn
                (funcall browser-gt-tab-manager-bookmark-function name tab)
                (message "Bookmarked %s" name))
            (error
             (message "Bookmark failed: %s" (error-message-string err))))))))))
  nil)

;; ── Bookmarking a view ─────────────────────────────────────────────────────
;;
;; A bookmark on the manager buffer records the view rather than a
;; position: the active filters, the sort key, and the three column
;; toggles.  A position would be meaningless, since the tab under point
;; changes with every refresh.  These are distinct from the tab
;; bookmarks `b' / `B' make, which point at one tab's URL.
;;
;; This uses `bookmark.el' directly: `bookmark-make-record-function'
;; to record and a `handler' property to restore, so any bookmark front
;; end built on `bookmark.el' stores and jumps to these without knowing
;; anything about browser-gt.

(defcustom browser-gt-tab-manager-view-bookmark-prefix "Browser tabs"
  "Prefix of the default name offered when bookmarking a tab manager view.
The active filters are appended to it, so several saved views are
distinguishable in the bookmark list."
  :type 'string
  :group 'browser-gt)

(defun browser-gt-tab-manager--view-bookmark-name ()
  "Return the default bookmark name for the current view.
Appends the active filters to
`browser-gt-tab-manager-view-bookmark-prefix'."
  (if browser-gt-tab-manager--filters
      (format "%s: %s"
              browser-gt-tab-manager-view-bookmark-prefix
              (mapconcat #'browser-gt-tab-manager--filter-description
                         browser-gt-tab-manager--filters
                         " "))
    browser-gt-tab-manager-view-bookmark-prefix))

(defun browser-gt-tab-manager--make-view-record ()
  "Return a bookmark record describing the current tab manager view.
Installed as `bookmark-make-record-function' by
`browser-gt-tab-manager-mode', so \\[bookmark-set] in the manager
stores the active filters, the sort key, and the URL, Age and
Client column settings.  Jumping to the bookmark restores them."
  (let ((name (browser-gt-tab-manager--view-bookmark-name)))
    `(,name
      (defaults      . (,name))
      (handler       . browser-gt-tab-manager-view-bookmark-jump)
      (filters       . ,browser-gt-tab-manager--filters)
      (sort          . ,browser-gt-tab-manager--buffer-sort)
      (show-url      . ,browser-gt-tab-manager--show-url)
      (show-accessed . ,browser-gt-tab-manager--show-accessed)
      (client-column . ,browser-gt-tab-manager--client-column-mode))))

(defun browser-gt-tab-manager--open-buffer (setup)
  "Return the manager buffer in a fresh mode, after calling SETUP in it.
SETUP runs after `browser-gt-tab-manager-mode' has reset the
buffer-local view and before the one refresh that fetches the
tabs, so a restored view costs a single round trip to the
browsers.  The buffer is not displayed."
  (unless (browser-gt-connected-clients)
    (user-error "Browser-gt: no browser connected"))
  (let ((buf (get-buffer-create "*browser-gt-tab-manager*")))
    (with-current-buffer buf
      (browser-gt-tab-manager-mode)
      (funcall setup)
      (browser-gt-tab-manager--refresh))
    buf))

(defun browser-gt-tab-manager--view-buffer (filters sort show-url show-accessed
                                                    client-column)
  "Return the manager buffer showing FILTERS, sorted by SORT.
SHOW-URL, SHOW-ACCESSED and CLIENT-COLUMN set the URL, Age and
Client columns; see `browser-gt-tab-manager-open-view' for what
each argument takes.  A SORT
or CLIENT-COLUMN value this version does not know falls back to
the default rather than failing, so an old bookmark still opens."
  (browser-gt-tab-manager--open-buffer
   (lambda ()
     (setq browser-gt-tab-manager--filters       filters)
     (setq browser-gt-tab-manager--buffer-sort
           (and (memq sort browser-gt-tab-manager--sort-cycle) sort))
     (setq browser-gt-tab-manager--show-url      show-url)
     (setq browser-gt-tab-manager--show-accessed show-accessed)
     (setq browser-gt-tab-manager--client-column-mode
           (if (memq client-column '(auto on off)) client-column 'auto)))))

;;;###autoload
(defun browser-gt-tab-manager-open-view (filters &optional sort show-url
                                                  show-accessed client-column)
  "Open the tab manager showing FILTERS, SORT and the column settings.
FILTERS is a list of filters in the shape
`browser-gt-tab-manager--filters' holds them.  SORT is a key of
`browser-gt-tab-manager--sort-cycle', or nil for
`browser-gt-tab-manager-sort'.  SHOW-URL non-nil shows full URLs,
SHOW-ACCESSED non-nil the Age column, and CLIENT-COLUMN is `auto',
`on', or `off'.  This is the view a bookmark restores, given
directly, so a command can open a fixed view without a bookmark."
  (pop-to-buffer
   (browser-gt-tab-manager--view-buffer filters sort show-url show-accessed
                                        (or client-column 'auto))))

;;;###autoload
(defun browser-gt-tab-manager-view-bookmark-jump (bookmark)
  "Restore the tab manager view saved in BOOKMARK.
Reads the filters, sort key and column settings from the record,
applies them to a freshly fetched tab list, and leaves the
manager buffer current for `bookmark-jump' to display.  The tabs
are those open now, not those open when the bookmark was stored.

A `by-window' filter names a window by its browser-assigned id,
which does not survive a browser restart; after one such a filter
matches nothing, and the header shows it as `CLIENT:?'."
  (set-buffer
   (browser-gt-tab-manager--view-buffer
    (bookmark-prop-get bookmark 'filters)
    (bookmark-prop-get bookmark 'sort)
    (bookmark-prop-get bookmark 'show-url)
    (bookmark-prop-get bookmark 'show-accessed)
    (bookmark-prop-get bookmark 'client-column))))

;; ── Built-in filter entries ────────────────────────────────────────────────
;;
;; Readers offer the attributes of the tabs currently on display, so a
;; second filter completes over what the first one left.

(defun browser-gt-tab-manager--shown-tabs ()
  "Return the tab plists currently displayed in this buffer."
  (mapcar #'cdr browser-gt-tab-manager--tabs))

(defun browser-gt-tab-manager--distinct (fn)
  "Return the distinct non-empty values of FN over the shown tabs, sorted."
  (sort (delete-dups
         (seq-remove (lambda (v) (or (null v) (equal v "")))
                     (mapcar fn (browser-gt-tab-manager--shown-tabs))))
        #'string-lessp))

(defconst browser-gt-tab-manager--flag-names
  '("active" "audible" "muted" "pinned" "incognito" "discarded")
  "Flag names accepted by the `by-flag' filter.")

(defun browser-gt-tab-manager--tab-flag-p (tab flag)
  "Return non-nil when TAB has FLAG, a name from `--flag-names'."
  (pcase flag
    ("active"    (plist-get tab :active))
    ("audible"   (plist-get tab :audible))
    ("muted"     (plist-get (plist-get tab :mutedInfo) :muted))
    ("pinned"    (plist-get tab :pinned))
    ("incognito" (plist-get tab :incognito))
    ("discarded" (plist-get tab :discarded))))

(defun browser-gt-tab-manager--window-label (window)
  "Return the `CLIENT:N' label for WINDOW, a (BROWSER . WINDOWID) cons.
N is the index the window carries in the Client column; a window
that has since closed reads `CLIENT:?'."
  (let ((n (cdr (assoc window browser-gt-tab-manager--window-numbers))))
    (format "%s:%s" (car window) (if n n "?"))))

(defun browser-gt-tab-manager--read-windows ()
  "Read one or more windows among those shown; return (BROWSER . WINDOWID) conses."
  (let* ((windows (delete-dups
                   (mapcar (lambda (tab)
                             (cons (plist-get tab :browser-gt-browser)
                                   (plist-get tab :windowId)))
                           (browser-gt-tab-manager--shown-tabs))))
         (table   (mapcar (lambda (w)
                            (cons (browser-gt-tab-manager--window-label w) w))
                          windows)))
    (mapcar (lambda (label) (cdr (assoc label table)))
            (completing-read-multiple
             "Windows (comma-separated): "
             (sort (mapcar #'car table) #'string-lessp)
             nil t))))

(defun browser-gt-tab-manager--duration-seconds (spec)
  "Return SPEC, a duration like \"30m\", \"3h\", \"2d\", \"1w\", in seconds.
Signals a `user-error' on anything else, so a typo is reported
when the filter is added rather than silently matching nothing."
  (let ((text (string-trim (or spec ""))))
    (unless (string-match "\\`\\([0-9]+\\)\\([mhdw]\\)\\'" text)
      (user-error "Cannot read `%s' as a duration; use 30m, 3h, 2d, or 1w" text))
    (* (string-to-number (match-string 1 text))
       (pcase (match-string 2 text)
         ("m" 60) ("h" 3600) ("d" 86400) ("w" 604800)))))

(add-to-list 'browser-gt-tab-manager-filter-alist
             (cons 'by-regexp
                   (list :name "Regexp"
                         ;; One regexp per filter: a comma is an
                         ;; ordinary character inside a regexp, so
                         ;; splitting on it would corrupt the pattern.
                         ;; Apply the filter twice to narrow further.
                         :reader (lambda ()
                                   (list (read-regexp "Title, URL, or domain matches")))
                         :predicate
                         (lambda (tab regexp)
                           (let ((url (or (plist-get tab :url) "")))
                             (or (string-match-p regexp (or (plist-get tab :title) ""))
                                 (string-match-p regexp url)
                                 (string-match-p regexp
                                                 (browser-gt-tab-manager--url-host url)))))
                         :doc "Show only tabs whose title, URL, or domain \
matches a regexp.")))

(add-to-list 'browser-gt-tab-manager-filter-alist
             (cons 'by-title-regexp
                   (list :name "Title regexp"
                         :reader (lambda () (list (read-regexp "Title matches")))
                         :predicate
                         (lambda (tab regexp)
                           (string-match-p regexp (or (plist-get tab :title) "")))
                         :doc "Show only tabs whose title matches a regexp.")))

(add-to-list 'browser-gt-tab-manager-filter-alist
             (cons 'by-url-regexp
                   (list :name "URL regexp"
                         :reader (lambda () (list (read-regexp "URL matches")))
                         :predicate
                         (lambda (tab regexp)
                           (string-match-p regexp (or (plist-get tab :url) "")))
                         :doc "Show only tabs whose full URL matches a regexp.")))

(add-to-list 'browser-gt-tab-manager-filter-alist
             (cons 'by-domain
                   (list :name "Domain"
                         :reader (lambda ()
                                   (completing-read-multiple
                                    "Domains (comma-separated): "
                                    (browser-gt-tab-manager--distinct
                                     (lambda (tab)
                                       (browser-gt-tab-manager--url-host
                                        (plist-get tab :url))))
                                    nil t))
                         :predicate
                         (lambda (tab domain)
                           (equal domain (browser-gt-tab-manager--url-host
                                          (plist-get tab :url))))
                         :doc "Show only tabs on one of the chosen hosts.")))

(add-to-list 'browser-gt-tab-manager-filter-alist
             (cons 'by-client
                   (list :name "Client"
                         :reader (lambda ()
                                   (completing-read-multiple
                                    "Browsers (comma-separated): "
                                    (browser-gt-tab-manager--distinct
                                     (lambda (tab)
                                       (plist-get tab :browser-gt-browser)))
                                    nil t))
                         :predicate
                         (lambda (tab client)
                           (equal client (plist-get tab :browser-gt-browser)))
                         :doc "Show only tabs owned by one of the chosen \
browsers.")))

(add-to-list 'browser-gt-tab-manager-filter-alist
             (cons 'by-window
                   (list :name "Window"
                         :reader #'browser-gt-tab-manager--read-windows
                         :predicate
                         (lambda (tab window)
                           (and (equal (car window) (plist-get tab :browser-gt-browser))
                                (equal (cdr window) (plist-get tab :windowId))))
                         :describe #'browser-gt-tab-manager--window-label
                         :doc "Show only tabs in one of the chosen browser \
windows.")))

(add-to-list 'browser-gt-tab-manager-filter-alist
             (cons 'by-flag
                   (list :name "Flag"
                         :reader (lambda ()
                                   (completing-read-multiple
                                    "Flags (comma-separated): "
                                    browser-gt-tab-manager--flag-names
                                    nil t))
                         :predicate #'browser-gt-tab-manager--tab-flag-p
                         :doc "Show only tabs that are active, audible, \
muted, pinned, incognito, or discarded.")))

(add-to-list 'browser-gt-tab-manager-filter-alist
             (cons 'by-accessed-within
                   (list :name "Accessed within"
                         ;; The duration is stored as typed and measured
                         ;; from now on every refresh, so "2d" keeps
                         ;; meaning the last two days after `g'.
                         :reader (lambda ()
                                   (let ((spec (string-trim
                                                (read-string
                                                 "Accessed within (30m, 3h, 2d, 1w): "))))
                                     (unless (string-empty-p spec)
                                       (browser-gt-tab-manager--duration-seconds spec)
                                       (list spec))))
                         :predicate
                         (lambda (tab spec)
                           (let ((ms (plist-get tab :lastAccessed)))
                             (and (numberp ms)
                                  (>= (/ ms 1000.0)
                                      (- (float-time)
                                         (browser-gt-tab-manager--duration-seconds
                                          spec))))))
                         :doc "Show only tabs accessed within a duration; \
negate it for tabs left untouched that long.")))

;; ── Text scaling ───────────────────────────────────────────────────────────
;;
;; `tabulated-list' lines its columns up with `(space :align-to N)'
;; display specs, in every row and in the column header.  N counts the
;; frame's canonical character width, which `text-scale-mode' does not
;; change: the text grows but the column stops stay where they were.
;; A cell that then runs past the next stop pushes the rest of its row
;; to the right, and since cells differ in length every row ends up
;; shifted by a different amount.  A face-relative unit such as
;; `(N . default)' does not help, as it is not measured in characters
;; of the scaled font.  So each stop is multiplied by the ratio of the
;; buffer's character width to the frame's, keeping the unscaled stop
;; in a text property of its own so that rescaling always starts from
;; the original.
;;
;; The column header normally never shows: `--refresh' replaces the
;; header line `tabulated-list-init-header' builds with its status
;; line, which has no stops.  The column header does show after a
;; direct call to `tabulated-list-sort' (the built-in `S', a click on a
;; column), which rebuilds it; it is then scaled like the rows.

(defun browser-gt-tab-manager--scale-ratio ()
  "Return the current buffer's character width over the frame's."
  (/ (float (default-font-width)) (frame-char-width)))

(defun browser-gt-tab-manager--align-stop (spec)
  "Return the unscaled column stop of the display SPEC, or nil.
Rows carry `(space :align-to N)'; the header line carries
`(space :align-to (+ OFFSET N))', OFFSET being the line-number
indent, which needs no scaling."
  (when (eq (car-safe spec) 'space)
    (let ((stop (plist-get (cdr spec) :align-to)))
      (cond ((numberp stop) stop)
            ((and (eq (car-safe stop) '+) (numberp (nth 2 stop)))
             (nth 2 stop))))))

(defun browser-gt-tab-manager--scaled-spec (spec base ratio)
  "Return the display SPEC with its column stop set to BASE times RATIO."
  (let ((stop (plist-get (cdr spec) :align-to)))
    `(space :align-to ,(if (numberp stop)
                           (* base ratio)
                         `(+ ,(nth 1 stop) ,(* base ratio))))))

(defun browser-gt-tab-manager--scale-stops (object ratio)
  "Scale every column stop in OBJECT by RATIO.
OBJECT is a string, or nil for the current buffer."
  (let ((end (if object (length object) (point-max))))
    (cl-loop
     for pos = (if object 0 (point-min))
     then (next-single-property-change pos 'display object end)
     while (< pos end)
     do (let* ((spec (get-text-property pos 'display object))
               (base (or (get-text-property pos 'browser-gt-tab-manager-stop
                                            object)
                         (browser-gt-tab-manager--align-stop spec))))
          (when (and base (browser-gt-tab-manager--align-stop spec))
            (add-text-properties
             pos (next-single-property-change pos 'display object end)
             (list 'display (browser-gt-tab-manager--scaled-spec
                             spec base ratio)
                   'browser-gt-tab-manager-stop base)
             object))))))

(defun browser-gt-tab-manager--rescale (&rest _)
  "Scale the column stops of the rows and the header to the text scale.
Run from `text-scale-mode-hook', and after `tabulated-list-print'
and `tabulated-list-init-header', which lay the stops out afresh.
A no-op in buffers not derived from `browser-gt-tab-manager-mode'."
  (when (derived-mode-p 'browser-gt-tab-manager-mode)
    (let ((ratio (browser-gt-tab-manager--scale-ratio))
          (inhibit-read-only t))
      (with-silent-modifications
        (browser-gt-tab-manager--scale-stops nil ratio))
      (when (consp header-line-format)
        (seq-each (lambda (part)
                    (when (stringp part)
                      (browser-gt-tab-manager--scale-stops part ratio)))
                  header-line-format)
        (force-mode-line-update)))))

(defun browser-gt-tab-manager-unload-function ()
  "Remove the mode's advice, for `unload-feature'.
Return nil so the rest of the unloading proceeds as usual."
  (advice-remove 'tabulated-list-print #'browser-gt-tab-manager--rescale)
  (advice-remove 'tabulated-list-init-header
                 #'browser-gt-tab-manager--rescale)
  nil)

;; ── Keymap and mode ────────────────────────────────────────────────────────

(defvar browser-gt-tab-manager-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET")        #'browser-gt-tab-manager-visit-tab)
    (define-key map (kbd "<return>")   #'browser-gt-tab-manager-visit-tab)
    (define-key map (kbd "M-RET")      #'browser-gt-tab-manager-preview-tab)
    (define-key map (kbd "M-<return>") #'browser-gt-tab-manager-preview-tab)
    (define-key map (kbd "d")          #'browser-gt-tab-manager-mark-delete)
    (define-key map (kbd "b")          #'browser-gt-tab-manager-mark-bookmark)
    (define-key map (kbd "m")          #'browser-gt-tab-manager-mark-move)
    (define-key map (kbd "B")          #'browser-gt-tab-manager-bookmark-immediate)
    (define-key map (kbd "u")          #'browser-gt-tab-manager-unmark)
    (define-key map (kbd "U")          #'browser-gt-tab-manager-unmark-all)
    (define-key map (kbd "t")          #'browser-gt-tab-manager-toggle-all-marks)
    (define-key map (kbd "x")          #'browser-gt-tab-manager-execute)
    (define-key map (kbd "D")          #'browser-gt-tab-manager-delete-immediate)
    (define-key map (kbd "M")          #'browser-gt-tab-manager-move-to-window)
    (define-key map (kbd "s")          #'browser-gt-tab-manager-cycle-sort)
    (define-key map (kbd "w")          #'browser-gt-tab-manager-copy-url)
    (define-key map (kbd "/")          #'browser-gt-tab-manager-filter-by)
    (define-key map (kbd "\\")         #'browser-gt-tab-manager-filter-remove)
    (define-key map (kbd "v")          #'browser-gt-tab-manager-toggle-url)
    (define-key map (kbd "r")          #'browser-gt-tab-manager-cycle-client-column)
    (define-key map (kbd "a")          #'browser-gt-tab-manager-toggle-accessed)
    (define-key map (kbd "= d")        #'browser-gt-tab-manager-mark-duplicates)
    map)
  "Keymap for `browser-gt-tab-manager-mode'.
`g' (refresh), `n' / `p' (line navigation), and `q' (quit-window)
are inherited from `tabulated-list-mode' / `special-mode'.")

(define-derived-mode browser-gt-tab-manager-mode tabulated-list-mode "Tabs"
  "Major mode for the *browser-gt-tab-manager* buffer.
Lists open tabs across every connected browser and offers
dired-style marking for bookmark and close actions.

Columns:
  Client     the browser that owns the tab (chrome, firefox,
             or a user-set label like `chrome-work').  Visibility
             follows `r' — auto by default (shown when two or more
             browsers are represented), forced on or off by
             cycling.  When a browser has two or more windows in
             the current view, each of its rows renders as
             `CLIENT:N' where N is the per-browser window index —
             0 for that browser's smallest `windowId', 1 for the
             next, etc.  Single-window browsers stay as plain
             `CLIENT' (no `:0' noise).
  Flags      three characters describing tab state; a lowercase
             letter means the flag is set, a space means it is
             not:
               a   active — the focused tab in its window
               s   sound — audible (playing audio)
               i   incognito
  Domain     the URL's host, truncated to
             `browser-gt-tab-manager-domain-column-width'.  When
             URL view is toggled on (`v'), the column becomes
             `URL' and shows the full URL truncated to
             `browser-gt-tab-manager-url-column-width'.
  Age        the relative time since the tab was last accessed,
             rendered as a short token: `just', `3m', `23h', `5d',
             `2w', `12mo', `2y'.  Shown by default; toggle with
             `a'.  Sorting by this dimension is available under
             the `mru' sort key.
  Title      the tab's title as reported by the browser.

The header line above the table shows the current sort key, the
active filters (when any), `URL view' (when the URL toggle is
on), and the number of tabs shown — as SHOWN/TOTAL while a filter
hides some.

The one-character prefix left of the Client column is the
mark tag: `D' means the tab is marked for closing by `x', `B'
that it is marked for bookmarking by `x' (using the tab's title as
the bookmark name), and `M' that it is marked for moving by `x',
which asks once for the window they all go to.  One mark per
row — pressing `d' on a `B'-marked row replaces the tag,
dired-style.

\\<browser-gt-tab-manager-mode-map>
Marking (dired-style — one mark per row):
  \\[browser-gt-tab-manager-mark-delete]     mark the current tab for deletion   (`D' tag)
  \\[browser-gt-tab-manager-mark-bookmark]     mark the current tab for bookmarking (`B' tag)
  \\[browser-gt-tab-manager-mark-move]     mark the current tab for moving      (`M' tag)
  \\[browser-gt-tab-manager-unmark]     clear the mark on the current tab
  \\[browser-gt-tab-manager-unmark-all]     clear every mark
  \\[browser-gt-tab-manager-toggle-all-marks]     toggle every mark (delete-marks only)
  \\[browser-gt-tab-manager-mark-duplicates]   mark duplicate tabs for deletion

Acting on tabs:
  \\[browser-gt-tab-manager-execute]     execute marks: bookmark `B's, move `M's, close `D's
  \\[browser-gt-tab-manager-delete-immediate]     close the current tab immediately, no confirmation
  \\[browser-gt-tab-manager-move-to-window]     move the current tab to a window of any browser, now
  \\[browser-gt-tab-manager-bookmark-immediate]     bookmark the current tab immediately, prompting for the name
  \\[browser-gt-tab-manager-visit-tab]   focus the current tab and raise its browser window; stay in manager
  \\[browser-gt-tab-manager-preview-tab]   preview the current tab in its browser without raising the window

Buffer state:
  \\[revert-buffer]     refresh (re-fetch every browser's tabs)
  \\[browser-gt-tab-manager-cycle-sort]     cycle sort key (mru → title → domain → window)
  \\[browser-gt-tab-manager-filter-by]     add or remove filters (see below)
  \\[universal-argument] \\[browser-gt-tab-manager-filter-by]   add a negated filter (filter out)
  \\[browser-gt-tab-manager-filter-remove]     remove one filter
  \\[browser-gt-tab-manager-toggle-url]     toggle the location column between hostname and full URL
  \\[browser-gt-tab-manager-cycle-client-column]     cycle Client column visibility (auto → on → off)
  \\[browser-gt-tab-manager-toggle-accessed]     toggle the Age column (relative time since last access)
  \\[browser-gt-tab-manager-copy-url]     copy the current tab's URL to the kill ring
  q     `quit-window'

Filters are by-regexp (title, URL, or domain), by-title-regexp,
by-url-regexp, by-domain, by-client, by-window, by-flag (active,
audible, muted, pinned, incognito, discarded), and
by-accessed-within (a duration such as 30m, 3h, 2d, 1w).  While a
filter is active the same prompt also offers remove-filter, which
removes one, and unfilter, which clears them all.  The values
offered for completion are drawn from the tabs on display, so a
second filter completes over what the first left.

Selecting on more than one attribute is a matter of applying more
than one filter.  Values within a single filter WIDEN the
selection and separate filters NARROW it, so reading
\"github.com,gitlab.com\" at the domain prompt and then filtering
by client selects the tabs on either host that one browser owns.
With a prefix argument the filter is negated, so
\\[universal-argument] \\[browser-gt-tab-manager-filter-by] by-accessed-within 1w lists the tabs nobody
has looked at for a week.  Filters survive \\[revert-buffer]; the header
line lists them, as \"[domain=github.com !flag=pinned]\".

\\[bookmark-set] stores the current view — the active filters, the
sort key, and the URL, Age and Client column settings — as a
bookmark.  Jumping to it opens the manager with that view over
the tabs open at the time.  This is not the same as \\[browser-gt-tab-manager-mark-bookmark] and
\\[browser-gt-tab-manager-bookmark-immediate], which bookmark one tab's URL.

Row id is (INSTANCE . TAB-ID); the same tab keeps its point
position across refreshes even when the surrounding list has
changed."
  (setq tabulated-list-padding 2)
  (setq revert-buffer-function #'browser-gt-tab-manager--refresh)
  (setq-local bookmark-make-record-function
              #'browser-gt-tab-manager--make-view-record)
  ;; `define-derived-mode' kills all buffer-locals; initialise the
  ;; marks hash here so it exists before any mark command runs.
  (setq-local browser-gt-tab-manager--marks
              (make-hash-table :test #'equal))
  ;; Keep the columns aligned under `text-scale-mode'; see "Text
  ;; scaling".  Installed here rather than at load time, so that
  ;; loading the package changes nothing outside it.  Adding the same
  ;; advice again is a no-op, and `--rescale' acts only in buffers of
  ;; this mode.
  (advice-add 'tabulated-list-print :after #'browser-gt-tab-manager--rescale)
  (advice-add 'tabulated-list-init-header :after
              #'browser-gt-tab-manager--rescale)
  (add-hook 'text-scale-mode-hook #'browser-gt-tab-manager--rescale nil t))

;;;###autoload
(defun browser-gt-tab-manager ()
  "Open the *browser-gt-tab-manager* buffer listing every browser's tabs.
See `browser-gt-tab-manager-mode' for the keymap and behaviour.
Unlike `browser-gt-tab-jump' (the `completing-read' entry point), this
command opens a persistent buffer you can leave open and refresh
with `g'.  `browser-gt-default-client' is ignored — every connected
browser is represented; use the buffer-local filters (`/') or the
consult-style narrow-by-typing to focus on a subset."
  (interactive)
  (pop-to-buffer (browser-gt-tab-manager--open-buffer #'ignore)))

(provide 'browser-gt-tab-manager)


;; Local Variables:
;; package-lint-main-file: "browser-gt.el"
;; End:

;;; browser-gt-tab-manager.el ends here
