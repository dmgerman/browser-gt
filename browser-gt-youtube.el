;;; browser-gt-youtube.el --- YouTube backend for browser-gt  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Daniel M. German <dmg@turingmachine.org>

;; Author: Daniel M. German <dmg@turingmachine.org>
;; Assisted-by: Claude:claude-opus-4-7
;; Maintainer: Daniel M. German <dmg@turingmachine.org>
;; Keywords: comm, tools, browser, org, multimedia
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

;; YouTube backend for browser-gt.  Registers two request handlers:
;;
;;   YOUTUBE             — capture a video into a configurable org file
;;   YOUTUBE_TRANSCRIPT  — download subtitles and save as an org file
;;                         with clickable timestamp links
;;
;; Required configuration:
;;   (setq browser-gt-youtube-api-key       "YOUR-API-KEY")
;;   (setq browser-gt-youtube-videos-file   "~/org/videos.org")
;;   (setq browser-gt-youtube-transcript-dir "~/sync/youtube")
;;
;; Payload (YOUTUBE):
;;   { "url": "...", "title": "...", "text": "...", "raise": false }
;;
;; Payload (YOUTUBE_TRANSCRIPT):
;;   { "url": "...", "title": "...", "raise": false }

;;; Code:

(require 'browser-gt)
(require 'url-util)
(require 'json)
(require 'subr-x)
(require 'seq)

;; Forward declarations for dynamic vars and functions from org-capture/org.
;; `org-link-preview-region' was added in org 9.7 and is preferred when
;; available; `org-display-inline-images' is the older API kept for
;; older org versions.  The trailing `t' (FILEONLY) tells
;; `check-declare' to verify only that the file exists — not the
;; function signature — because the exact file that provides each
;; entry point shifts across org versions (ol.el, org.el, org-compat.el).
;; The runtime caller guards with `fboundp' regardless.
(defvar org-capture-templates)
(defvar url-http-response-status)       ; buffer-local in url-http.el
(declare-function org-link-preview-region    "ol"  (&optional arg interactive? beg end) t)
(declare-function org-display-inline-images  "org" (&optional include-linked refresh beg end) t)
(declare-function org-capture                "org-capture" (&optional goto keys))

;; ── Configuration ─────────────────────────────────────────────────────────────

(defvar browser-gt-youtube-api-key nil
  "YouTube Data API v3 key used to fetch video metadata.
Obtain one at https://console.cloud.google.com/ and set this variable.")

(defvar browser-gt-youtube-videos-file "~/org/videos.org"
  "Org file where YouTube video entries are captured.")

(defvar browser-gt-youtube-transcript-dir "~/sync/youtube"
  "Directory where YouTube transcript org files are saved.")

(defgroup browser-gt-youtube nil
  "Capture YouTube videos and transcripts from the browser."
  :group 'applications
  :prefix "browser-gt-youtube-")

(defcustom browser-gt-youtube-transcript-yt-dlp-executable "yt-dlp"
  "Path to the yt-dlp executable."
  :type 'string
  :group 'browser-gt-youtube)

;; The two templates below hold a complete yt-dlp command line each,
;; including where the URL sits.  Strings are passed through untouched;
;; the symbols `url', `lang' and `output' are replaced with the values
;; for the call at hand (see `browser-gt-youtube--yt-dlp-args').  Any
;; other symbol is an error.  Keeping the whole line in one place means
;; a future yt-dlp option rename is a change to a variable rather than
;; to the call sites, and it lets a user add options a local yt-dlp
;; needs, such as cookies or a proxy.

(defcustom browser-gt-youtube-transcript-info-args
  '("-J" "--no-playlist" url)
  "Command line passed to yt-dlp to fetch video metadata as JSON.
The output must be JSON on standard output; `-J' is what produces it.
Symbol `url' stands for the video URL.  See
`browser-gt-youtube--yt-dlp-args'."
  :type '(repeat (choice string (const url)))
  :group 'browser-gt-youtube)

(defcustom browser-gt-youtube-transcript-vtt-args
  '("--write-sub" "--write-auto-sub"
    "--sub-lang"   lang
    "--sub-format" "vtt"
    "--skip-download"
    "--no-playlist"
    "-o" output
    url)
  "Command line passed to yt-dlp to download subtitles as a VTT file.
Symbol `url' stands for the video URL, `lang' for the subtitle
language code, and `output' for the yt-dlp output template (a path
without extension).  See `browser-gt-youtube--yt-dlp-args'."
  :type '(repeat (choice string (const url) (const lang) (const output)))
  :group 'browser-gt-youtube)

;; ── URL helpers ───────────────────────────────────────────────────────────────

(defconst browser-gt-youtube--id-regexp "[A-Za-z0-9_-]\\{11\\}"
  "Strict YouTube video-ID shape: 11 chars from the base64url alphabet.
URL-derived IDs are used as path components, glob fragments, and the
yt-dlp output template, so anything outside this set has to be rejected
at the entry point to keep slashes, dots, and globs out of file I/O.")

(defun browser-gt-youtube--video-id (url)
  "Return the YouTube video ID from URL, or nil.
Returns nil unless the extracted value matches
`browser-gt-youtube--id-regexp' exactly — `v=../../etc' and similar
path-shaped strings are rejected rather than threaded into transcript
directory names or wildcard expansions."
  (let ((re (concat "\\`" browser-gt-youtube--id-regexp "\\'")))
    (cond
     ((and (string-match "[?&]v=\\([^&]+\\)" url)
           (string-match-p re (match-string 1 url)))
      (match-string 1 url))
     ((and (string-match "youtu\\.be/\\([^?&]+\\)" url)
           (string-match-p re (match-string 1 url)))
      (match-string 1 url))
     (t nil))))

(defun browser-gt-youtube--sanitize-title (title)
  "Sanitize TITLE for use as a filename component (max 40 chars)."
  (let* ((s (downcase title))
         (s (replace-regexp-in-string "[^a-z0-9]+" "-" s))
         (s (replace-regexp-in-string "^-+\\|-+$" "" s)))
    (truncate-string-to-width s 40)))

;; ── Metadata fetching ─────────────────────────────────────────────────────────

(defun browser-gt-youtube--http-error-detail (body)
  "Return a one-line explanation of a failed HTTP request from BODY.
Google APIs answer with JSON whose `error.message' says what went
wrong (quota, bad key, ...); other endpoints answer with plain text
such as \"Not Found\".  Falls back to the first line of BODY."
  (let* ((json (condition-case nil
                   (json-parse-string body :object-type 'hash-table
                                           :array-type  'list)
                 ;; Not JSON: a plain-text error body.
                 (json-error nil)))
         (err  (and (hash-table-p json) (gethash "error" json)))
         (msg  (and (hash-table-p err) (gethash "message" err))))
    (truncate-string-to-width
     (if (stringp msg) msg (browser-gt-youtube--first-line body))
     200)))

(defun browser-gt-youtube--retrieve-json (api-url what &optional timeout)
  "Fetch API-URL and return its body parsed as JSON.
Objects become hash-tables with string keys, arrays become lists.
WHAT names the service in error messages.  TIMEOUT is passed to
`url-retrieve-synchronously'.  Signals an error carrying the HTTP
status and the server's own explanation when the request does not
succeed, rather than handing an error page to the JSON parser."
  (let* ((coding-system-for-read 'binary)
         (buf (url-retrieve-synchronously api-url t t timeout)))
    (unless buf
      (error "%s request got no response" what))
    (unwind-protect
        (with-current-buffer buf
          (let ((status (bound-and-true-p url-http-response-status)))
            (goto-char (point-min))
            (re-search-forward "\n\n" nil 'move)
            (let ((body (decode-coding-string
                         (buffer-substring-no-properties (point) (point-max))
                         'utf-8)))
              (unless (and (integerp status) (<= 200 status 299))
                (error "%s request failed (HTTP %s): %s"
                       what (or status "?")
                       (browser-gt-youtube--http-error-detail body)))
              (condition-case err
                  (json-parse-string body :object-type 'hash-table
                                          :array-type  'list)
                (error
                 (error "%s returned invalid JSON (%s): %s"
                        what (error-message-string err)
                        (browser-gt-youtube--first-line body)))))))
      (kill-buffer buf))))

(defun browser-gt-youtube--fetch-oembed (url)
  "Fetch YouTube oEmbed metadata for URL.
Returns a hash-table, or signals an error."
  (browser-gt-youtube--retrieve-json
   (format "https://www.youtube.com/oembed?url=%s&format=json"
           (url-hexify-string url))
   "YouTube oEmbed" 5))

(defun browser-gt-youtube--fetch-api-info (url)
  "Fetch YouTube Data API v3 metadata for URL.
Returns the first item hash-table, or signals an error.  An empty
`items' list (private, deleted, or region-blocked video) is an error
too, not a silent nil."
  (let ((video-id (browser-gt-youtube--video-id url)))
    (unless video-id
      (error "Could not extract video ID from: %s" url))
    (unless browser-gt-youtube-api-key
      (error "Variable browser-gt-youtube-api-key is not set"))
    (let* ((api-url (format "https://www.googleapis.com/youtube/v3/videos?part=snippet,contentDetails,statistics&id=%s&key=%s"
                            video-id browser-gt-youtube-api-key))
           (json    (browser-gt-youtube--retrieve-json api-url "YouTube Data API"))
           (item    (car (gethash "items" json))))
      (unless item
        (error "YouTube Data API returned no video for id %s" video-id))
      item)))

;; ── Duration / chapter helpers ────────────────────────────────────────────────

(defun browser-gt-youtube--duration-to-minutes (duration)
  "Convert ISO 8601 DURATION (e.g. PT1H20M19S) to a minutes string.
Returns empty string if DURATION is nil or empty."
  (if (or (not duration) (string-empty-p duration))
      ""
    (let* ((hours   (if (string-match "\\([0-9]+\\)H" duration)
                        (string-to-number (match-string 1 duration)) 0))
           (minutes (if (string-match "\\([0-9]+\\)M" duration)
                        (string-to-number (match-string 1 duration)) 0))
           (seconds (if (string-match "\\([0-9]+\\)S" duration)
                        (string-to-number (match-string 1 duration)) 0)))
      (format "%.1f" (+ (* hours 60.0) minutes (/ seconds 60.0))))))

(defun browser-gt-youtube--timestamp-to-seconds (ts)
  "Convert a timestamp string TS (e.g. \"1:23:45\" or \"3:55\") to total seconds."
  (let* ((parts (mapcar #'string-to-number (split-string ts ":")))
         (len   (length parts)))
    (cond
     ((= len 1) (nth 0 parts))
     ((= len 2) (+ (* (nth 0 parts) 60) (nth 1 parts)))
     ((= len 3) (+ (* (nth 0 parts) 3600) (* (nth 1 parts) 60) (nth 2 parts)))
     (t 0))))

(defun browser-gt-youtube--convert-chapters (description url)
  "Convert chapter timestamps in DESCRIPTION into org links pointing to URL.
The chapter label and the surrounding description lines come from a
page-controlled string; the label is sanitized via
`browser-gt--escape-org-link-desc' so it cannot close the link's
description bracket, and any line in DESCRIPTION not matched as a
chapter is left to the caller's later body-sanitization pass."
  (let* ((video-id (browser-gt-youtube--video-id url))
         (base-url (format "https://www.youtube.com/watch?v=%s" video-id)))
    (string-join
     (mapcar (lambda (line)
               (if (string-match "^\\([0-9:]+\\)[ \t]+\\(.*\\)$" line)
                   (let* ((ts      (match-string 1 line))
                          (label   (browser-gt--escape-org-link-desc
                                    (match-string 2 line)))
                          (seconds (browser-gt-youtube--timestamp-to-seconds ts)))
                     (format "[[%s&t=%ss][%s %s]]" base-url seconds ts label))
                 line))
             (split-string description "\n"))
     "\n")))

;; ── Org entry builder ─────────────────────────────────────────────────────────

(defun browser-gt-youtube--escape-template (s)
  "Escape S so `org-capture-fill-template' treats every char as literal.
A `%' followed by certain letters (or by `(') is a template directive;
URL-encoded text from a YouTube description can hold such sequences
\(e.g. `%A6' = ellipsis), and `org-capture' would otherwise interpret
them — prompting for a Link description, splicing in `org-store-link'
output, evaluating sexps, etc.  `org-capture''s own escape syntax is
`\\\\' before `%', so double backslashes first, then prepend one
backslash to every `%'."
  (replace-regexp-in-string "%" "\\\\%"
   (replace-regexp-in-string "\\\\" "\\\\\\\\" s)))

(defun browser-gt-youtube--resolve-title (title oembed api-info)
  "Return the most authoritative title available for the video.
Priority: non-empty TITLE, OEMBED \"title\", API-INFO snippet \"title\",
and finally the empty string."
  (cond
   ((and (stringp title) (not (string-empty-p title))) title)
   ((and oembed (gethash "title" oembed))
    (gethash "title" oembed))
   ((and api-info (gethash "snippet" api-info)
         (gethash "title" (gethash "snippet" api-info)))
    (gethash "title" (gethash "snippet" api-info)))
   (t "")))

(defun browser-gt-youtube--build-entry (url title selection oembed api-info video-id)
  "Build and return an org capture entry string for a YouTube video.
URL, TITLE, SELECTION, and VIDEO-ID identify and seed the entry.
OEMBED and API-INFO may be nil if the respective fetch failed.
All page- or API-controlled strings are sanitized at the splice point:
single-line metadata (heading, property values) via
`browser-gt--sanitize-org-meta', multi-line body (description, selection)
via `browser-gt--sanitize-org-body'.  URL goes into `:URL:' raw — it is
already validated to a YouTube watch URL by `browser-gt-youtube--video-id'."
  (let* ((title       (browser-gt-youtube--resolve-title title oembed api-info))
         (title-clean (browser-gt--sanitize-org-meta
                       (replace-regexp-in-string "|" ":" title t t)))
         (ytline      (if video-id (format "[[yt:%s]]\n" video-id) ""))
         (snippet     (and api-info (gethash "snippet"        api-info)))
         (details     (and api-info (gethash "contentDetails" api-info)))
         (author      (and oembed   (gethash "author_name"    oembed)))
         (author-url  (and oembed   (gethash "author_url"     oembed)))
         (duration    (browser-gt-youtube--duration-to-minutes
                       (and details (gethash "duration" details))))
         (date        (and snippet (gethash "publishedAt"          snippet)))
         (description (browser-gt-youtube--sanitize-description
                       (browser-gt-youtube--convert-chapters
                        (or (and snippet (gethash "description" snippet)) "")
                        url)))
         (category    (and snippet (gethash "categoryId"           snippet)))
         (language    (and snippet (gethash "defaultAudioLanguage" snippet)))
         (sel-text    (if (and selection (not (string-empty-p selection)))
                          (concat "\n"
                                  (browser-gt--sanitize-org-body selection)
                                  "\n")
                        "")))
    (concat "* TODO " title-clean "\n"
            ":PROPERTIES:\n"
            ":URL: "      url "\n"
            ":LANG: "     (browser-gt--sanitize-org-meta (or language "")) "\n"
            ":CATEGORY: " (browser-gt--sanitize-org-meta (or category "")) "\n"
            ":LENGTH: "   (browser-gt--sanitize-org-meta duration) "\n"
            ":AUTHOR:  "  (browser-gt--sanitize-org-meta (or author "")) "\n"
            ":CHANNEL:  " (browser-gt--sanitize-org-meta (or author-url "")) "\n"
            ":PDATE: "    (browser-gt--sanitize-org-meta (or date "")) "\n"
            ":END:\n\n"
            ytline
            "\nThe *Description*:\n\n"
            description
            sel-text
            "\n")))

(defun browser-gt-youtube--sanitize-description (desc)
  "Sanitize the chapter-converted YouTube description DESC for body splicing.
`browser-gt-youtube--convert-chapters' has already produced safe `[[...]]'
chapter links; non-chapter lines remain page-controlled, so pass them
through `browser-gt--sanitize-org-body' to defuse heading/drawer/keyword
injection without touching the chapter links."
  (mapconcat #'browser-gt--sanitize-org-body
             (split-string desc "\n")
             "\n"))

;; ── YOUTUBE handler ───────────────────────────────────────────────────────────

(defun browser-gt-youtube--handle-youtube (payload)
  "Handle YOUTUBE request with PAYLOAD.
Schedules the capture and returns immediately (respond-fast-then-defer)."
  (browser-gt--require-payload payload)
  (browser-gt-defer #'browser-gt-youtube--capture payload)
  (browser-gt--ok "Video capture started"))

(defun browser-gt-youtube--capture (payload)
  "Capture a YouTube video from PAYLOAD into `browser-gt-youtube-videos-file'."
  (condition-case err
      (let ((url   (plist-get payload :url))
            (title (or (plist-get payload :title) ""))
            (text  (or (plist-get payload :text) "")))
        (unless url
          (error "Missing url in payload"))
        (browser-gt--maybe-raise payload)
        (browser-gt-youtube--video-for-later url title text))
    (error
     (browser-gt--warn "youtube capture failed: %s"
                          (error-message-string err)))))

(defun browser-gt-youtube--refresh-inline-images ()
  "Refresh inline images when visiting `browser-gt-youtube-videos-file'.
Uses `org-link-preview-region' (org 9.7+) when available and falls
back to `org-display-inline-images' on older org versions."
  (when (string-match (regexp-quote (expand-file-name browser-gt-youtube-videos-file))
                      (or (buffer-file-name) ""))
    (cond
     ((fboundp 'org-link-preview-region)
      (org-link-preview-region nil nil (point-min) (point-max)))
     ((fboundp 'org-display-inline-images)
      (org-display-inline-images nil nil (point-min) (point-max))))))

(defun browser-gt-youtube--video-for-later (url title selection)
  "Capture YouTube video URL into `browser-gt-youtube-videos-file'.
URL is the watch URL.  TITLE is the user-supplied title (falls back to
the oEmbed title if URL was sent in its place).  SELECTION is text
quoted from the page, if any.
Fetches metadata from oEmbed and the YouTube Data API, then runs
`org-capture'."
  (let* ((video-id   (browser-gt-youtube--video-id url))
         (api-info   (condition-case err
                         (browser-gt-youtube--fetch-api-info url)
                       (error
                        (browser-gt--warn "API fetch failed (continuing without): %s"
                                             (error-message-string err))
                        nil)))
         (oembed     (condition-case err
                         (browser-gt-youtube--fetch-oembed url)
                       (error
                        (browser-gt--warn "oEmbed fetch failed (continuing without): %s"
                                             (error-message-string err))
                        nil)))
         (entry-text (browser-gt-youtube--escape-template
                      (browser-gt-youtube--build-entry
                       url title selection oembed api-info video-id)))
         (org-capture-templates
          `(("v" "Video for later" entry
             (file ,browser-gt-youtube-videos-file)
             ,entry-text
             :empty-lines-after 1
             :empty-lines-before 1
             :immediate-finish t
             :after-finalize browser-gt-youtube--refresh-inline-images))))
    (org-capture nil "v")
    (let ((path (expand-file-name browser-gt-youtube-videos-file)))
      (kill-new path)
      (message "Video appended to %s (path copied to clipboard)" path))))

;; ── YOUTUBE_TRANSCRIPT handler ────────────────────────────────────────────────

(defun browser-gt-youtube--handle-transcript (payload)
  "Handle YOUTUBE_TRANSCRIPT request with PAYLOAD.
Schedules the transcript fetch and returns immediately
\(respond-fast-then-defer)."
  (browser-gt--require-payload payload)
  (unless (plist-get payload :url)
    (error "Missing url in payload"))
  (browser-gt-defer #'browser-gt-youtube--transcript-download-and-save payload)
  (browser-gt--ok "Transcript download started"))

;; ── yt-dlp helpers ───────────────────────────────────────────────────────────

(defun browser-gt-youtube--yt-dlp-args (template bindings)
  "Return the yt-dlp argument list for TEMPLATE under BINDINGS.
TEMPLATE is a list of strings and placeholder symbols, as held by
`browser-gt-youtube-transcript-info-args' and
`browser-gt-youtube-transcript-vtt-args'.  BINDINGS is an alist
mapping each placeholder symbol to its string value for this call.
Signals an error when TEMPLATE names a symbol BINDINGS does not
supply, so a typo in a customized template is reported rather than
passed to yt-dlp as nil."
  (mapcar (lambda (item)
            (cond
             ((stringp item) item)
             ((assq item bindings) (cdr (assq item bindings)))
             (t (error "Unknown yt-dlp argument placeholder: %S" item))))
          template))

(defun browser-gt-youtube--yt-dlp-message (stderr)
  "Return the line of yt-dlp STDERR that best explains a failure.
yt-dlp prints `WARNING:' lines for problems it recovers from and an
`ERROR:' line for the one that stopped it, often after the warnings,
so the first `ERROR:' line is preferred over the first line."
  (or (seq-find (lambda (line) (string-prefix-p "ERROR:" line))
                (split-string (or stderr "") "\n"))
      (browser-gt-youtube--first-line stderr)))

(defun browser-gt-youtube--call-yt-dlp (what template bindings)
  "Run yt-dlp with TEMPLATE under BINDINGS; return its standard error.
Standard output is inserted into the current buffer.  Standard error
goes to a file, not to that buffer: yt-dlp writes warnings there, and
`call-process' would otherwise merge them with the output (see issue
#5).  WHAT describes the call in error messages.  Signals an error
naming yt-dlp's own `ERROR:' line when it exits non-zero."
  (unless (executable-find browser-gt-youtube-transcript-yt-dlp-executable)
    (error "Yt-dlp not found (set browser-gt-youtube-transcript-yt-dlp-executable)"))
  (let ((stderr-file (make-temp-file "browser-gt-yt-dlp-stderr-")))
    (unwind-protect
        (let* ((exit-code (apply #'call-process
                                 browser-gt-youtube-transcript-yt-dlp-executable
                                 nil (list t stderr-file) nil
                                 (browser-gt-youtube--yt-dlp-args
                                  template bindings)))
               (stderr    (browser-gt-youtube--file-contents stderr-file)))
          (unless (eql exit-code 0)
            (error "Yt-dlp %s failed (exit %s): %s"
                   what exit-code
                   (browser-gt-youtube--yt-dlp-message stderr)))
          stderr)
      (delete-file stderr-file))))

(defun browser-gt-youtube--transcript-get-info (url)
  "Run yt-dlp on URL for metadata and return the parsed JSON hash-table.
The command line comes from `browser-gt-youtube-transcript-info-args'."
  (let ((default-directory (expand-file-name "~/")))
    (with-temp-buffer
      (let ((stderr (browser-gt-youtube--call-yt-dlp
                     "metadata call"
                     browser-gt-youtube-transcript-info-args
                     `((url . ,url)))))
        (goto-char (point-min))
        (let ((json-object-type 'hash-table)
              (json-array-type  'list)
              (json-key-type    'string))
          ;; yt-dlp can exit 0 having produced no JSON at all; report
          ;; its own message rather than the parse failure.
          (condition-case err
              (json-read)
            (error
             (error "Yt-dlp produced no JSON (%s); stderr: %s"
                    (error-message-string err)
                    (browser-gt-youtube--yt-dlp-message stderr)))))))))

(defun browser-gt-youtube--file-contents (path)
  "Return the contents of PATH as a string, or nil when it cannot be read."
  (condition-case nil
      (with-temp-buffer
        (insert-file-contents path)
        (buffer-string))
    (file-error nil)))

(defun browser-gt-youtube--first-line (text)
  "Return the first non-empty line of TEXT, or a placeholder when there is none."
  (or (seq-find (lambda (line) (not (string-empty-p (string-trim line))))
                (split-string (or text "") "\n"))
      "(no output)"))

(defun browser-gt-youtube--transcript-effective-lang (info lang)
  "Return the subtitle language code actually available in INFO for LANG.
Tries LANG, then its base language (e.g. \"en\" for \"en-US\"), in this
order of track kinds: manual subtitles, then the `<lang>-orig'
automatic captions, then plain `<lang>' automatic captions.  On videos
with dubbed audio tracks YouTube lists each spoken language as
`<lang>-orig', and plain `<lang>' is a machine translation of some
other track; YouTube rate-limits those translations (HTTP 429), so
the original track is preferred.  Returns nil if nothing is found."
  (let* ((manual     (gethash "subtitles"          info))
         (auto       (gethash "automatic_captions" info))
         (candidates (delete-dups (list lang (car (split-string lang "-"))))))
    (seq-some (lambda (track)
                (and (car track) (gethash (cdr track) (car track)) (cdr track)))
              (append (mapcar (lambda (l) (cons manual l)) candidates)
                      (mapcar (lambda (l) (cons auto (concat l "-orig"))) candidates)
                      (mapcar (lambda (l) (cons auto l)) candidates)))))

(defun browser-gt-youtube--transcript-download-vtt (url lang conv-dir video-id)
  "Download VTT subtitles for URL in LANG into CONV-DIR.
VIDEO-ID is used as the output filename stem.  The command line comes
from `browser-gt-youtube-transcript-vtt-args'.
Returns the path of the downloaded VTT file.  Signals an error with
yt-dlp's own explanation (e.g. HTTP 429 from YouTube) when it fails,
or when it exits cleanly without writing a VTT file."
  (let* ((default-directory conv-dir)
         (stderr (with-temp-buffer
                   (browser-gt-youtube--call-yt-dlp
                    "subtitle download"
                    browser-gt-youtube-transcript-vtt-args
                    `((url    . ,url)
                      (lang   . ,lang)
                      (output . ,(expand-file-name video-id conv-dir)))))))
    (or (car (file-expand-wildcards (format "%s/*.vtt" conv-dir)))
        (error "Yt-dlp wrote no %s subtitle file: %s"
               lang (browser-gt-youtube--yt-dlp-message stderr)))))

;; ── VTT → Org conversion ─────────────────────────────────────────────────────

(defun browser-gt-youtube--transcript-vtt-time-to-seconds (ts)
  "Convert VTT timestamp TS (form HH:MM:SS.mmm) to total seconds (integer)."
  (if (string-match "\\([0-9]+\\):\\([0-9]+\\):\\([0-9]+\\)" ts)
      (+ (* (string-to-number (match-string 1 ts)) 3600)
         (* (string-to-number (match-string 2 ts)) 60)
         (string-to-number (match-string 3 ts)))
    0))

(defun browser-gt-youtube--transcript-format-timestamp (ts)
  "Format VTT timestamp TS (form HH:MM:SS.mmm) as H:MM:SS for display."
  (if (string-match "\\([0-9]+\\):\\([0-9]+\\):\\([0-9]+\\)" ts)
      (let ((h (string-to-number (match-string 1 ts)))
            (m (match-string 2 ts))
            (s (match-string 3 ts)))
        (if (zerop h)
            (format "%s:%s" m s)
          (format "%d:%s:%s" h m s)))
    ts))

(defun browser-gt-youtube--transcript-strip-vtt-tags (text)
  "Strip VTT/HTML markup tags (including word-level timing) from TEXT."
  (string-trim (replace-regexp-in-string "<[^>]+>" "" text)))

(defun browser-gt-youtube--transcript-cue-text (lines)
  "Extract display text from VTT cue LINES (in document order).
YouTube auto-captions use a rolling 2-line window: line 1 repeats the
previous caption; line 2 carries new content with <c> word-level timing.
When a timing-annotated line is present, use only that line so we get
the new content without the repeated prefix.  For plain subtitles with no
timing tags, join all non-blank lines."
  (let ((timing-line (seq-find (lambda (l) (string-match-p "<c>" l)) lines)))
    (browser-gt-youtube--transcript-strip-vtt-tags
     (if timing-line
         timing-line
       (string-join (seq-filter (lambda (l) (not (string-empty-p (string-trim l)))) lines)
                    " ")))))

(defun browser-gt-youtube--transcript-vtt-to-org (vtt-content url)
  "Convert VTT-CONTENT to org lines with clickable timestamp links for URL."
  (let* ((video-id (browser-gt-youtube--video-id url))
         (base-url (format "https://www.youtube.com/watch?v=%s" video-id))
         (lines    (split-string vtt-content "\n"))
         (result   '())
         (prev-text   nil)
         (current-ts  nil)
         (current-txt '())
         (past-header nil))
    (dolist (line lines)
      (cond
       ((string-match "^WEBVTT" line)
        nil)
       ((and (not past-header) (string-match "^[A-Za-z-]+:" line))
        nil)
       ((string-empty-p line)
        (setq past-header t)
        (when (and current-ts current-txt)
          (let ((text (browser-gt-youtube--transcript-cue-text (reverse current-txt))))
            (unless (or (string-empty-p text)
                        (string= text prev-text))
              (push (cons current-ts text) result)
              (setq prev-text text)))
          (setq current-ts nil current-txt '())))
       ((string-match "^\\([0-9][0-9]:[0-9][0-9]:[0-9][0-9]\\.[0-9]+\\) --> " line)
        (setq past-header t)
        (setq current-ts (match-string 1 line)
              current-txt '()))
       ((string-match "^[0-9]+$" line)
        nil)
       (current-ts
        (push line current-txt))))
    (when (and current-ts current-txt)
      (let ((text (browser-gt-youtube--transcript-cue-text (reverse current-txt))))
        (unless (or (string-empty-p text)
                    (string= text prev-text))
          (push (cons current-ts text) result))))
    (mapconcat
     (lambda (cue)
       ;; The timestamp shown as the link description is constructed
       ;; here so it is trusted.  The trailing cue text is page-
       ;; controlled (a captioner could put `* foo' at column 0 to
       ;; create a heading); sanitize it through
       ;; `browser-gt--sanitize-org-body' before splicing.
       (let* ((ts      (car cue))
              (text    (cdr cue))
              (seconds (browser-gt-youtube--transcript-vtt-time-to-seconds ts))
              (display (browser-gt-youtube--transcript-format-timestamp ts)))
         (format "[[%s&t=%ss][%s]] %s"
                 base-url seconds display
                 (browser-gt--sanitize-org-body text))))
     (reverse result)
     "\n")))

;; ── Transcript file I/O ───────────────────────────────────────────────────────

(defun browser-gt-youtube--transcript-find-existing-dir (root video-id)
  "Return existing transcript directory for VIDEO-ID under ROOT.
Returns nil when no matching directory is found.  VIDEO-ID is already
validated by `browser-gt-youtube--video-id' before reaching this call,
so it is safe to embed in the wildcard pattern."
  (car (seq-filter #'file-directory-p
                   (file-expand-wildcards (format "%s/*-%s-*" root video-id)))))

(defun browser-gt-youtube--transcript-dir (payload info)
  "Return the per-transcript directory path for PAYLOAD and INFO.
Reuses an existing directory for the video when there is one.  Does
not create anything; see `browser-gt-youtube--transcript-call-in-dir'."
  (let* ((url      (plist-get payload :url))
         (title    (or (plist-get payload :title)
                       (and info (gethash "title" info))
                       "youtube-transcript"))
         (video-id (or (browser-gt-youtube--video-id url)
                       (error "Refusing transcript: %s is not a recognized YouTube watch URL"
                              url)))
         (root     (expand-file-name browser-gt-youtube-transcript-dir)))
    (or (browser-gt-youtube--transcript-find-existing-dir root video-id)
        (expand-file-name
         (format "%s-%s-%s"
                 (format-time-string "%Y%m%d-%H%M%S")
                 video-id
                 (browser-gt-youtube--sanitize-title title))
         root))))

(defun browser-gt-youtube--transcript-call-in-dir (payload info fn)
  "Call FN with the transcript directory for PAYLOAD and INFO; return its value.
The directory is created first when it does not exist.  If FN signals
an error, a directory created here is deleted together with whatever
FN left in it (a partial VTT, yt-dlp droppings) before the error is
re-signalled, so a failed attempt leaves no empty directory behind
for the next attempt to pick up.  A directory that already existed is
kept: it holds an earlier transcript."
  (let* ((conv-dir (browser-gt-youtube--transcript-dir payload info))
         (created  (not (file-directory-p conv-dir))))
    (make-directory conv-dir t)
    (condition-case err
        (funcall fn conv-dir)
      (error
       (when created
         (delete-directory conv-dir t))
       (signal (car err) (cdr err))))))

(defun browser-gt-youtube--transcript-write-stub (payload info lang)
  "Write a stub org file noting no transcript was available.
PAYLOAD supplies the URL and title; INFO is the parsed yt-dlp metadata
hash-table (or nil if the call failed); LANG is the requested language
code that turned out to have no captions."
  (condition-case err
      (let* ((url        (plist-get payload :url))
             (title      (or (plist-get payload :title)
                             (and info (gethash "title" info))
                             "YouTube transcript"))
             (manual     (and info (gethash "subtitles"          info)))
             (auto       (and info (gethash "automatic_captions" info)))
             (avail-man  (and manual (hash-table-keys manual)))
             (avail-auto (and auto   (hash-table-keys auto))))
        (message "No subs for lang=%s; manual=%S auto=%S"
                 lang avail-man avail-auto)
        (browser-gt-youtube--transcript-call-in-dir
         payload info
         (lambda (conv-dir)
           (with-temp-file (expand-file-name
                            (concat (file-name-nondirectory conv-dir) ".org")
                            conv-dir)
             (insert (format "#+title: %s\n" (browser-gt--sanitize-org-meta title)))
             (insert (format "#+youtube_url: %s\n" (browser-gt--sanitize-org-meta url)))
             (insert (format "#+created: %s\n\n" (format-time-string "%Y-%m-%d %H:%M:%S")))
             (insert (browser-gt--make-link url "Open in YouTube"))
             (insert "\n\n")
             (insert (format "No transcript available (language: %s).\n"
                             (browser-gt--sanitize-org-meta lang)))
             (when avail-man
               (insert (format "Manual subtitles available: %s\n"
                               (browser-gt--sanitize-org-meta
                                (string-join avail-man ", ")))))
             (when avail-auto
               (insert (format "Auto captions available: %s\n"
                               (browser-gt--sanitize-org-meta
                                (string-join avail-auto ", ")))))))))
    (error
     (browser-gt--warn "could not write stub: %s"
                          (error-message-string err)))))

(defun browser-gt-youtube--transcript-download-and-save (payload)
  "Fetch info, download transcript for PAYLOAD's URL and save to org.
If no transcript is available, writes a stub org file and logs to *Messages*."
  (condition-case err
      (let* ((url      (plist-get payload :url))
             (title    (or (plist-get payload :title) "YouTube transcript"))
             (info     (browser-gt-youtube--transcript-get-info url))
             (lang     (or (gethash "language" info) "en"))
             (eff-lang (browser-gt-youtube--transcript-effective-lang info lang)))
        (if (not eff-lang)
            (progn
              (browser-gt-youtube--transcript-write-stub payload info lang)
              (message "No transcript for %s (lang: %s)" url lang))
          (let* ((video-id (or (browser-gt-youtube--video-id url) "unknown"))
                 (title    (or (and info (gethash "title" info)) title))
                 (org-file
                  (browser-gt-youtube--transcript-call-in-dir
                   payload info
                   (lambda (conv-dir)
                     (let* ((basename    (file-name-nondirectory conv-dir))
                            (org-file    (expand-file-name (concat basename ".org") conv-dir))
                            (vtt-path    (browser-gt-youtube--transcript-download-vtt
                                          url eff-lang conv-dir video-id))
                            (vtt-dest    (expand-file-name (concat basename ".vtt") conv-dir))
                            (vtt-content (with-temp-buffer
                                           (insert-file-contents vtt-path)
                                           (buffer-string)))
                            (api-info    (condition-case e
                                             (browser-gt-youtube--fetch-api-info url)
                                           (error
                                            (browser-gt--warn "API fetch failed (continuing without): %s"
                                                              (error-message-string e))
                                            nil)))
                            (oembed      (condition-case e
                                             (browser-gt-youtube--fetch-oembed url)
                                           (error
                                            (browser-gt--warn "oEmbed fetch failed (continuing without): %s"
                                                              (error-message-string e))
                                            nil)))
                            (title       (browser-gt-youtube--resolve-title title oembed api-info))
                            (entry       (replace-regexp-in-string
                                          "^\\* TODO " "* "
                                          (browser-gt-youtube--build-entry
                                           url title "" oembed api-info video-id))))
                       (unless (string= vtt-path vtt-dest)
                         (rename-file vtt-path vtt-dest t))
                       (with-temp-file org-file
                         (insert (format "#+title: %s\n"
                                         (browser-gt--sanitize-org-meta title)))
                         (insert (format "#+youtube_url: %s\n"
                                         (browser-gt--sanitize-org-meta url)))
                         (insert (format "#+youtube_lang: %s\n"
                                         (browser-gt--sanitize-org-meta eff-lang)))
                         (insert (format "#+created: %s\n\n" (format-time-string "%Y-%m-%d %H:%M:%S")))
                         (insert entry)
                         (insert "\n** Transcript\n\n")
                         (insert (browser-gt-youtube--transcript-vtt-to-org vtt-content url))
                         (insert "\n"))
                       org-file)))))
            (browser-gt--maybe-raise payload)
            (kill-new org-file)
            (message "Transcript saved to %s (path copied to clipboard)" org-file))))
    (error
     (browser-gt--warn "transcript failed: %s" (error-message-string err)))))

;; ── Register handlers ────────────────────────────────────────────────────────

(browser-gt-register-handler "YOUTUBE"             #'browser-gt-youtube--handle-youtube)
(browser-gt-register-handler "YOUTUBE_TRANSCRIPT"  #'browser-gt-youtube--handle-transcript)

;; ── Emacs-side helpers ──────────────────────────────────────────────────────

(defun browser-gt-youtube--url-with-timestamp (url seconds)
  "Return URL with any existing `t=' query stripped and `&t=Ns' appended.
SECONDS is truncated to an integer.  The separator (`?' vs `&') is
chosen based on whether the stripped URL still carries a query
string, so the result is always a well-formed URL."
  (let* ((clean (replace-regexp-in-string "[?&]t=[^&]*" "" url))
         (sep   (if (string-match-p "\\?" clean) "&" "?")))
    (format "%s%st=%ds" clean sep (truncate seconds))))

;;;###autoload
(defun browser-gt-youtube-org-link (&optional client)
  "Insert (or return) an Org link to the active YouTube tab at its current time.
The URL carries a `&t=Ns' parameter so clicking the link resumes
playback at the captured time, and the description appends the
`H:MM:SS' / `M:SS' / `S' timestamp so a reader sees the time
without following the link.  Signals `user-error' when the active
tab is not on youtube.com / youtu.be, or when the page has no
video element.  When called interactively the link is inserted at
point and nil is returned; from Lisp the link string is returned.
CLIENT, when non-nil, names the connected browser-gt client;
interactively the command prompts when more than one client is
connected."
  (interactive (list (browser-gt--read-client-interactive)))
  (let* ((tab   (browser-gt--active-tab client))
         (url   (plist-get tab :url))
         (title (or (plist-get tab :title) url)))
    (unless (and url (string-match-p
                      "\\`https?://\\(www\\.\\)?\\(youtube\\.com\\|youtu\\.be\\)"
                      url))
      (user-error "Browser-gt: active tab is not on YouTube"))
    (let* ((code "(() => { const v = document.querySelector('video');
                            return v ? v.currentTime : null; })()")
           (seconds (browser-gt--eval-active code client)))
      (unless (numberp seconds)
        (user-error "Browser-gt: no video element on the active YouTube tab"))
      (let* ((ts-url  (browser-gt-youtube--url-with-timestamp url seconds))
             (ts-str  (browser-gt--format-time-hms seconds))
             (desc    (format "%s @ %s" title ts-str))
             (link    (browser-gt--make-link ts-url desc)))
        (if (called-interactively-p 'any)
            (progn (insert link) nil)
          link)))))

(provide 'browser-gt-youtube)


;; Local Variables:
;; package-lint-main-file: "browser-gt.el"
;; End:

;;; browser-gt-youtube.el ends here
