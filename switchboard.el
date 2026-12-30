;;; switchboard.el --- A vertical list of Claude Code, Codex and Pi sessions -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Arturo Puente

;; Author: Arturo Puente
;; URL: https://github.com/arturopuente/switchboard
;; Version: 0.1.0
;; Package-Requires: ((emacs "30.1") (ghostel "0.50.0") (transient "0.7"))
;; Keywords: tools, processes

;; SPDX-License-Identifier: Apache-2.0

;; Licensed under the Apache License, Version 2.0 (the "License");
;; you may not use this file except in compliance with the License.
;; You may obtain a copy of the License at
;;
;;     http://www.apache.org/licenses/LICENSE-2.0
;;
;; Unless required by applicable law or agreed to in writing, software
;; distributed under the License is distributed on an "AS IS" BASIS,
;; WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
;; See the License for the specific language governing permissions and
;; limitations under the License.

;;; Commentary:

;; Each agent runs in its own ghostel terminal, usually in its own git
;; worktree. A side window lists them with their state:
;;
;;   WORKING    the agent is mid-turn
;;   WAITING ON AGENTS  its turn ended, but subagents it started in the
;;              background still run; when they finish it picks up again,
;;              or under Codex, which keeps their results for your next
;;              prompt, it is READY
;;   NEEDS YOU  it is waiting on a permission prompt
;;   ERROR      the turn died on an API error
;;   STOPPED    you interrupted it (ESC)
;;   READY      it finished its turn and waits for the next prompt
;;   EXITED     the process is gone; r resumes it
;;
;; Most of that comes from the harness itself. Claude Code sessions get
;; hooks through `--settings' (so only Switchboard sessions report), Codex
;; gets them through `-c', Pi loads switchboard-pi.ts with `-e', and all
;; of them call switchboard-hook.sh, which calls `switchboard-hook'
;; through emacsclient. Codex and Pi's extension send Claude Code's event
;; names.
;;
;; Codex skips hooks until you trust them with /hooks, so its sessions also
;; get a `notify' program, which needs no trust. Until a session's hooks
;; report, notify ends its turns and RET in it means WORKING. A Codex turn
;; that fails sends neither Stop nor notify, only a record in its rollout,
;; which is watched while the turn runs.
;;
;; ESC has no event in every harness: it is inferred from the keys you send,
;; and means STOPPED.
;;
;; Subagents a Claude or Codex session starts, or a Pi session through
;; pi-subagents, are listed under it, with the tool each is running, for the session on screen and any with an agent that
;; needs you; other rows show them as a bar, one segment per agent.
;;
;; Agents can start each other through bin/sb.  Those helpers are sessions
;; listed under the one that started them; see "Helpers" below.
;;
;; Entry point: M-x switchboard.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'server)
(require 'text-property-search)
(require 'svg)
(require 'transient)

(declare-function ghostel-exec "ghostel")
(declare-function ghostel--copy-all-text "ghostel-module")
(declare-function ghostel-paste-string "ghostel")
(declare-function ghostel-send-key "ghostel")
(declare-function ghostel--adjust-size "ghostel")
(declare-function ghostel--anchor-window "ghostel")
(declare-function magit-status-setup-buffer "magit-status")
(declare-function magit-diff-range "magit-diff")
(declare-function evil-set-initial-state "evil-core")
(declare-function evil-define-key* "evil-core")
(declare-function ghostel-send-C-c "ghostel")
(declare-function ghostel-send-string "ghostel")
(declare-function ghostel--send-event "ghostel")
(defvar ghostel-kill-buffer-on-exit)
(defvar ghostel-notification-function)
(defvar ghostel-query-before-killing)
(defvar ghostel-shell)
(defvar ghostel--term)
(defvar savehist-additional-variables)
(declare-function project-root "project")
;; Used before their definitions below.
(defvar switchboard--recent)
(defvar switchboard--cleaning)
(defvar switchboard--sb-directory)

(defgroup switchboard nil
  "A vertical list of agent sessions in ghostel terminals."
  :group 'tools
  :prefix "switchboard-")

(defcustom switchboard-worktree-directory "~/.worktrees/"
  "Where new worktrees go, as <this>/<repo>/<session-name>."
  :type 'directory)

(defcustom switchboard-sidebar-width 40
  "Width of the session list window, in columns."
  :type 'natnum)

;;;###autoload
(defcustom switchboard-open-at-startup nil
  "Non-nil means open the session list when Emacs starts with nothing to open.
That is, when no file or directory was given on the command line, such as
when you start it from the Dock.  Saved sessions show as EXITED until you
resume them."
  :type 'boolean)

(defcustom switchboard-names
  '("heron" "otter" "lynx" "wren" "moth" "ibex" "newt" "kite" "vole" "puffin"
    "stoat" "finch" "marten" "plover" "tern" "gecko" "egret" "shrike")
  "Default session names, used in order while free."
  :type '(repeat string))

(defcustom switchboard-compact nil
  "Non-nil shows one line per session instead of two."
  :type 'boolean)

(defcustom switchboard-notify
  '(waiting ready error exited review failing changes conflicts approved merged)
  "Statuses that raise a macOS notification, unless you're watching the session.
`exited' only counts a crash or an error exit, not quitting it yourself.
The rest are where its pull request moved to."
  :type '(set (const :tag "Needs you" waiting)
              (const :tag "Finished its turn" ready)
              (const :tag "Errored" error)
              (const :tag "Exited unexpectedly" exited)
              (const :tag "Someone commented on it" review)
              (const :tag "Its checks failed" failing)
              (const :tag "A reviewer asked for changes" changes)
              (const :tag "It conflicts with its base" conflicts)
              (const :tag "It was approved" approved)
              (const :tag "It was merged" merged)))

(defcustom switchboard-auto-fix nil
  "Whether an idle session's agent is asked to fix its pull request itself.
That's when its checks fail, a reviewer asks for changes, or it conflicts
with its base.  t for every session, or a list of project names.  Each
session's can be turned on or off from the . menu.  Its agent gets
`switchboard-auto-fix-tries' tries per pull request."
  :type '(choice (const :tag "Off" nil) (const :tag "Every session" t)
                 (repeat :tag "Sessions in these projects" string)))

(defcustom switchboard-auto-fix-tries 3
  "How many times a pull request's fix is asked for before you're left to it."
  :type 'natnum)

(defcustom switchboard-remind-after 600
  "Seconds a session can need you before it notifies again, and again.
nil notifies once."
  :type '(choice (const :tag "Only once" nil) integer))

(defconst switchboard--hook-script
  (expand-file-name "switchboard-hook.sh"
                    (file-name-directory (or load-file-name buffer-file-name)))
  "The script Claude Code and Codex hooks, Codex notify and Pi's extension call.")

(defconst switchboard--pi-extension
  (expand-file-name "switchboard-pi.ts" (file-name-directory switchboard--hook-script))
  "The extension Pi sessions load to report their events.")

(defconst switchboard--buffer-name "*switchboard*")


;;; Faces

(defface switchboard-working
  '((((background light)) :foreground "#0031a9") (t :foreground "#2fafff"))
  "Sessions that are mid-turn.")
(defface switchboard-waiting
  '((((background light)) :foreground "#721045" :weight bold)
    (t :foreground "#feacd0" :weight bold))
  "Sessions waiting on a permission prompt.")
(defface switchboard-error
  '((((background light)) :foreground "#a60000") (t :foreground "#ff5f59"))
  "Sessions whose turn failed on an API error.")
(defface switchboard-stopped
  '((((background light)) :foreground "#6f5500") (t :foreground "#d0bc00"))
  "Sessions you interrupted.")
(defface switchboard-ready
  '((((background light)) :foreground "#006800") (t :foreground "#44bc44"))
  "Sessions waiting for their next prompt.")
(defface switchboard-agents '((t :inherit switchboard-working))
  "Sessions whose turn ended while their background subagents still run.")
(defface switchboard-exited '((t :inherit shadow))
  "Sessions whose process has exited.")
(defface switchboard-paused '((t :inherit shadow))
  "Sessions you paused: their process stopped, their conversation kept.")
(defface switchboard-row-waiting
  '((((background light)) :background "#f7e0f3" :extend t) (t :background "#3a1d36" :extend t))
  "Row background for sessions that need you.")
(defface switchboard-row-error
  '((((background light)) :background "#ffe0e0" :extend t) (t :background "#3d1010" :extend t))
  "Row background for errored sessions.")
(defface switchboard-row-working
  '((((background light)) :background "#e6ecfb" :extend t) (t :background "#15203a" :extend t))
  "Row background for sessions that are mid-turn.")
(defface switchboard-row-agents '((t :inherit switchboard-row-working))
  "Row background for sessions waiting on their background subagents.")
(defface switchboard-row-ready
  '((((background light)) :background "#e3f3e3" :extend t) (t :background "#13281a" :extend t))
  "Row background for sessions waiting for their next prompt.")
(defface switchboard-row-stopped
  '((((background light)) :background "#f5ecc8" :extend t) (t :background "#2e2a10" :extend t))
  "Row background for stopped sessions.")
(defface switchboard-merged
  '((((background light)) :foreground "#7340c4") (t :foreground "#b69cf7"))
  "Sessions whose branch's pull request was merged, and the merge icon.")
(defface switchboard-failing '((t :inherit switchboard-error))
  "Work whose pull request's checks failed.")
(defface switchboard-changes '((t :inherit switchboard-waiting))
  "Work a reviewer asked changes for.")
(defface switchboard-conflicts '((t :inherit switchboard-error))
  "Work whose pull request conflicts with its base.")
(defface switchboard-pending
  '((((background light)) :foreground "#42617f") (t :foreground "#9fbbd6"))
  "Work waiting on someone else: checks running, a review to come.")
(defface switchboard-approved '((t :inherit switchboard-ready))
  "Work whose pull request was approved.")
(defface switchboard-committed
  '((((background light)) :foreground "#a14800") (t :foreground "#f0a35e"))
  "Work committed ahead of its base, with no pull request yet.")
(defface switchboard-review '((t :inherit switchboard-committed))
  "Work with changes you haven't reviewed yet.")
(defface switchboard-row-review '((t :inherit switchboard-row-committed))
  "Row background for work with changes you haven't reviewed.")
(defface switchboard-open '((t :inherit switchboard-pending))
  "Work whose pull request is open, with nothing running or asked of it.")
(defface switchboard-draft '((t :inherit shadow))
  "Work whose pull request is a draft.")
(defface switchboard-closed '((t :inherit shadow))
  "Work whose pull request was closed without merging.")
(defface switchboard-row-failing '((t :inherit switchboard-row-error))
  "Row background for work whose checks failed.")
(defface switchboard-row-changes '((t :inherit switchboard-row-waiting))
  "Row background for work a reviewer asked changes for.")
(defface switchboard-row-conflicts '((t :inherit switchboard-row-error))
  "Row background for work that conflicts with its base.")
(defface switchboard-row-pending
  '((((background light)) :background "#e8edf2" :extend t) (t :background "#1a2633" :extend t))
  "Row background for work waiting on checks or a review.")
(defface switchboard-row-open '((t :inherit switchboard-row-pending))
  "Row background for work whose pull request is open.")
(defface switchboard-row-approved '((t :inherit switchboard-row-ready))
  "Row background for work whose pull request was approved.")
(defface switchboard-row-committed
  '((((background light)) :background "#fdebd6" :extend t) (t :background "#33240f" :extend t))
  "Row background for work committed with no pull request.")
(defface switchboard-row-merged
  '((((background light)) :background "#eee6fa" :extend t) (t :background "#251c38" :extend t))
  "Row background for sessions whose pull request was merged.")
;; The agent bar's colors differ in lightness, not only hue: Modus's
;; status colors are all dark on a light background and blur together.
(defface switchboard-bar-running
  '((((background light)) :foreground "#2563eb") (t :foreground "#2fafff"))
  "Agent bar segments for subagents that are running.")
(defface switchboard-bar-done
  '((((background light)) :foreground "#a9d8a9") (t :foreground "#2d5a36"))
  "Agent bar segments for subagents that finished.")
(defface switchboard-bar-waiting
  '((((background light)) :foreground "#e0157f") (t :foreground "#ff66c4"))
  "Agent bar segments for subagents that need you; they're drawn taller too.")
(defface switchboard-header-focused
  '((((background light)) :background "#ffe58a") (t :background "#4d3f00"))
  "Background of the focused window's header, and of the selected row in the list.")
(defface switchboard-sidebar
  '((((background light)) :background "#f2f2f2" :extend t) (t :background "#1e1e1e" :extend t))
  "Background of the session list.")



;;; Sessions

(cl-defstruct (switchboard-session (:constructor switchboard--session-create)
                                   (:copier nil))
  id name title named harness root dir branch buffer
  (status 'ready) unread marked task detail tokens resume-id transcript changes pr
  ahead seen auto-fix fix cwd reported worktree head agents
  ;; A helper: who started it, and where it is in reporting back.
  parent keep report pending told held last-input heard stalled
  (changed (float-time)) (turn-start (float-time)))

;; A session's subagents.  They're replaced, never changed in place: the
;; list's image cache keys on copies of sessions, which share them.
(defvar switchboard--layout nil
  "The session record's slots as of the last load of this file, tag first:
the layout running sessions were made in.  `switchboard-reload' reads the
old layout here, not from `cl-struct-slot-info': compiling the file
changes that, before any session is rebuilt for it.")
(setq switchboard--layout (mapcar #'car (cl-struct-slot-info 'switchboard-session)))

(cl-defstruct (switchboard-agent (:constructor switchboard--agent-create))
  id type description tool (status 'running) background
  (start (float-time)) end resume)

(defvar switchboard--sessions nil
  "Live sessions, oldest first.")

(defvar-local switchboard--session nil
  "The session a terminal buffer belongs to.")
(put 'switchboard--session 'permanent-local t)

(defun switchboard--title (s)
  "What to call S: Claude's title for it, or your name, or its handle."
  (or (switchboard-session-title s) (switchboard-session-name s)))

(defun switchboard--find (id)
  (cl-find id switchboard--sessions :key #'switchboard-session-id :test #'equal))

(defun switchboard--find-conversation (session-id)
  "The session running Claude conversation SESSION-ID, if any."
  (and session-id
       (cl-find session-id switchboard--sessions
                :key #'switchboard-session-resume-id :test #'equal)))

(defvar switchboard--fork-parents (make-hash-table :test 'equal)
  "Claude conversation id to the one it was forked from, or `none'.")

(defun switchboard--fork-parent (session-id)
  "The conversation SESSION-ID was forked from, if a process runs it as one.
Claude Code's daemon runs a session sent to the background as
`--session-id NEW --fork-session --resume OLD'; OLD may be a path."
  (let ((parent (or (gethash session-id switchboard--fork-parents)
                    (puthash session-id
                             (or (with-temp-buffer
                                   (call-process "ps" nil t nil "-axww" "-o" "command=")
                                   (goto-char (point-min))
                                   (and (search-forward (concat "--session-id " session-id " ")
                                                        nil t)
                                        (re-search-forward
                                         "--resume \\([^ \n]+\\)" (line-end-position) t)
                                        (file-name-base (match-string 1))))
                                 'none)
                             switchboard--fork-parents))))
    (and (stringp parent) parent)))

(defun switchboard--adopt-fork (session-id)
  "The session whose conversation SESSION-ID was forked from, now on it."
  (when-let* ((session-id)
              (parent (switchboard--fork-parent session-id))
              (s (switchboard--find-conversation parent)))
    (setf (switchboard-session-resume-id s) session-id)
    (switchboard--save-soon)
    s))

(defun switchboard--work-dir (s)
  "Where S's agent works: the folder its hooks last reported, or the
worktree its edits went to, if it still exists, else the one it started
in.  The agent can move to a worktree of its own; git and pull requests
are read from there, while resuming and worktree cleanup stay with
`switchboard-session-dir'."
  (let ((cwd (switchboard-session-cwd s)))
    (if (and cwd (file-directory-p cwd)) cwd (switchboard-session-dir s))))

(defun switchboard--move-to (s dir)
  "Make DIR S's working folder, and re-read git, unless it is already."
  (unless (equal (file-name-as-directory (expand-file-name dir))
                 (file-name-as-directory (expand-file-name (switchboard--work-dir s))))
    (setf (switchboard-session-cwd s) dir)
    (switchboard--save-soon)
    (switchboard--update-git s)
    (switchboard--schedule-render)))

(defun switchboard--note-cwd (s cwd)
  "Record CWD, the folder S's agent reported, and re-read git if it moved.
Only a change in what the hooks report moves S: between changes, its
edits may have taken it to another worktree, which the hooks don't see."
  (when (and (stringp cwd) (file-directory-p cwd)
             (not (equal cwd (switchboard-session-reported s))))
    (setf (switchboard-session-reported s) cwd)
    (switchboard--move-to s cwd)))

(defun switchboard--checkout (dir)
  "The top of the git checkout DIR is in, and its repository's git dir,
as (TOP . COMMON); nil if DIR isn't in one.  Reads files only, not git:
it runs on every edit."
  (when-let* ((dir (let ((d (expand-file-name dir)))
                     ;; A new file's folder can be new too.
                     (while (and d (not (file-directory-p d)))
                       (setq d (let ((up (file-name-directory (directory-file-name d))))
                                 (and (not (equal up d)) up))))
                     d))
              (top (locate-dominating-file dir ".git")))
    (let* ((dotgit (expand-file-name ".git" top))
           (gitdir (if (file-directory-p dotgit)
                       dotgit
                     (with-temp-buffer
                       (ignore-errors (insert-file-contents dotgit))
                       (and (looking-at "gitdir: \\(.*\\)")
                            (expand-file-name (match-string 1) top)))))
           (common (and gitdir
                        (let ((file (expand-file-name "commondir" gitdir)))
                          (if (file-readable-p file)
                              (with-temp-buffer
                                (insert-file-contents file)
                                (expand-file-name (string-trim (buffer-string)) gitdir))
                            gitdir)))))
      (and common
           (cons (file-name-as-directory (expand-file-name top))
                 (file-name-as-directory (file-truename common)))))))

(defconst switchboard--cd-re
  (concat "\\(?:^\\|&&\\|;\\|(\\)[ \t]*"
          "\\(?:cd\\|pushd\\|git[ \t]+-C\\)[ \t]+"
          "\\(\"[^\"]+\"\\|'[^']+'\\|[^ \t\n;&|)]+\\)")
  "A shell command's move to another folder: cd, pushd or git -C, and
where to, perhaps quoted.")

(defun switchboard--tool-dirs (input base)
  "Folders the tool call INPUT wrote in or moved to, relative to BASE."
  (let ((dirs nil))
    (dolist (key '(file_path notebook_path))
      (when-let* ((file (alist-get key input))
                  ((stringp file)))
        (push (file-name-directory (expand-file-name file base)) dirs)))
    (when-let* ((command (alist-get 'command input))
                ((stringp command))
                (start 0))
      (while (string-match switchboard--cd-re command start)
        (setq start (match-end 0))
        (let ((to (match-string 1 command)))
          (when (memq (aref to 0) '(?\" ?'))
            (setq to (substring to 1 -1)))
          (unless (string-match-p "\\$" to)  ; a variable we can't read
            (push (expand-file-name (substitute-in-file-name to) base) dirs)))))
    (nreverse dirs)))

(defun switchboard--follow-tool (s input)
  "Move S to the worktree its tool call INPUT wrote in or moved to.
The agent can work in another worktree of its repository without its
shell moving there: editing by path, or with `cd' in each command,
which Claude Code undoes.  Its hooks then still report the old folder.
Only another checkout of the repository S started in counts: an edit
to a file elsewhere, your dotfiles say, isn't where S works."
  (when-let* ((dirs (switchboard--tool-dirs input (switchboard--work-dir s)))
              (home (switchboard--checkout (switchboard-session-dir s))))
    (when-let* ((here (cl-find-if
                       (lambda (c) (and c (equal (cdr c) (cdr home))))
                       (mapcar #'switchboard--checkout (reverse dirs)))))
      (unless (equal (car here) (car (switchboard--checkout (switchboard--work-dir s))))
        (switchboard--move-to s (car here))))))

(defun switchboard--project (s)
  (file-name-nondirectory (directory-file-name (switchboard-session-root s))))

(defun switchboard--set (s status)
  "Move S to STATUS, stamping when it changed."
  (unless (eq status (switchboard-session-status s))
    (when (eq status 'working)
      (setf (switchboard-session-turn-start s) (float-time)
            (switchboard-session-unread s) nil)
      ;; Back at work: "Needs you" or "Finished" is out of date.
      (switchboard--clear-notification s))
    (setf (switchboard-session-status s) status
          (switchboard-session-changed s) (float-time))
    (when (and (memq status '(waiting error)) (not (switchboard--watching-p s)))
      (message "Switchboard: %s %s" (switchboard--title s)
               (if (eq status 'waiting) "needs you" "hit an error")))
    (switchboard--notify s status)
    (switchboard--schedule-reminder s)
    (switchboard--helpers-status-changed s)
    (when (eq status 'ready) (switchboard--auto-fix-try s)))
  (switchboard--schedule-render))

(defvar switchboard--reminders (make-hash-table :test 'equal)
  "Session id to the timer that will remind you it still needs you.")

(defun switchboard--schedule-reminder (s)
  "While S needs you, notify again every `switchboard-remind-after' seconds."
  (let ((id (switchboard-session-id s)))
    (when-let* ((timer (gethash id switchboard--reminders)))
      (cancel-timer timer)
      (remhash id switchboard--reminders))
    (when (and switchboard-remind-after (eq (switchboard-session-status s) 'waiting))
      (puthash id (run-at-time switchboard-remind-after nil #'switchboard--remind s)
               switchboard--reminders))))

(defun switchboard--remind (s)
  (remhash (switchboard-session-id s) switchboard--reminders)
  (when (and (memq s switchboard--sessions) (eq (switchboard-session-status s) 'waiting))
    (switchboard--notify s 'waiting t)
    (switchboard--schedule-reminder s)))

(defun switchboard--watching-p (s)
  "Non-nil if S is in the selected window."
  (eq (window-buffer (selected-window)) (switchboard-session-buffer s)))

(defvar switchboard--notified nil
  "Ids of sessions with a terminal-notifier notification that may still be up.")

(defun switchboard--notify (s status &optional again)
  "Raise a macOS notification that S moved to STATUS, if you aren't watching it.
AGAIN says it has been in STATUS a while: a reminder.
With terminal-notifier, clicking it brings Emacs back on S; osascript
can only post it."
  ;; A helper finishing is its parent's news, not yours.
  (when (and (memq status switchboard-notify)
             (not (and (switchboard--nested-p s) (memq status '(ready exited)))))
    (unless (and (switchboard--watching-p s) (eq (frame-focus-state) t))
      (let ((title (switchboard--title s))
            (subtitle (pcase status
                        ('waiting (if again
                                      (format "Still needs you, for %s" (switchboard--age s))
                                    "Needs you")) ('ready "Finished") ('error "Errored")
                        ('exited "Exited") ('failing "Checks failed") ('review "New comments")
                        ('changes "Changes requested") ('conflicts "Conflicts with its base")
                        ('approved "Approved") ('merged "Merged")))
            (body (let ((pr (switchboard-session-pr s)))
                    (if (memq status '(review failing changes conflicts approved merged))
                        (format "#%d%s" (plist-get pr :number)
                                (if (and (eq status 'failing) (plist-get pr :failed))
                                    (concat ": " (string-join (plist-get pr :failed) ", "))
                                  (concat " in " (switchboard--project s))))
                      (or (switchboard-session-detail s) (switchboard--project s))))))
        (cond
         ((executable-find "terminal-notifier")
          (push (switchboard-session-id s) switchboard--notified)
          ;; A leading [ or - would be read as an option, so escape it.
          (start-process "switchboard-notify" nil "terminal-notifier"
                         "-title" title "-subtitle" subtitle
                         "-message" (replace-regexp-in-string "\\`[[-]" "\\\\\\&" body)
                         ;; One per session: a newer one replaces the last.
                         "-group" (switchboard--notification-group s)
                         "-activate" "org.gnu.Emacs"
                         "-execute" (mapconcat #'shell-quote-argument
                                               (list (or (executable-find "emacsclient") "emacsclient")
                                                     "-s" (expand-file-name server-name server-socket-dir)
                                                     "-n" "--eval"
                                                     (format "(switchboard--notification-clicked %S)"
                                                             (switchboard-session-id s)))
                                               " ")))
         ((executable-find "osascript")
          ;; Text goes in as arguments, so quotes in it need no escaping.
          (start-process "switchboard-notify" nil "osascript"
                         "-e" "on run argv"
                         "-e" "display notification (item 3 of argv) with title (item 1 of argv) subtitle (item 2 of argv)"
                         "-e" "end run"
                         title subtitle body)))))))

(defun switchboard--notification-group (s)
  (concat "switchboard-" (switchboard-session-id s)))

(defun switchboard--clear-notification (s)
  "Take S's notification out of Notification Center: you've seen it now."
  (when (member (switchboard-session-id s) switchboard--notified)
    (setq switchboard--notified (delete (switchboard-session-id s) switchboard--notified))
    (when (executable-find "terminal-notifier")
      (start-process "switchboard-notify" nil "terminal-notifier"
                     "-remove" (switchboard--notification-group s)))))

;;;###autoload
(defun switchboard-clear-notifications ()
  "Take every Switchboard notification out of Notification Center.
Covers listed and recently closed sessions, including notifications
from before Emacs last started."
  (interactive)
  (when-let* ((notifier (executable-find "terminal-notifier")))
    (dolist (id (delete-dups
                 (append (mapcar #'switchboard-session-id switchboard--sessions)
                         (mapcar (lambda (e) (plist-get e :id)) switchboard--recent))))
      (start-process "switchboard-notify" nil notifier
                     "-remove" (concat "switchboard-" id))))
  (setq switchboard--notified nil))

(defun switchboard--notification-clicked (id)
  "Open session ID, with the sidebar on its row: a notification was clicked.
If it has exited since, offer to resume it."
  (when-let* ((s (switchboard--find id)))
    (select-frame-set-input-focus (window-frame (switchboard--main-window)))
    (switchboard--display-sidebar)
    (if (buffer-live-p (switchboard-session-buffer s))
        (switchboard--show s t)
      (switchboard--select-row s))
    (when (eq (switchboard-session-status s) 'exited)
      ;; Ask once emacsclient's request is done, not from inside it.
      (run-at-time 0 nil (lambda ()
                           (when (y-or-n-p (format "%s has exited.  Resume it? "
                                                   (switchboard--title s)))
                             (switchboard-resume s))))))
  nil)


;;; Starting sessions

(defun switchboard--free-name ()
  (or (cl-find-if-not (lambda (n) (cl-find n switchboard--sessions
                                           :key #'switchboard-session-name :test #'equal))
                      switchboard-names)
      (format "agent-%d" (1+ (length switchboard--sessions)))))

(defun switchboard--current-project ()
  "The current project's root, or nil."
  (require 'project)
  (if (fboundp 'doom-project-root)
      (doom-project-root)
    (when-let* ((project (project-current)))
      (project-root project))))

(defun switchboard--read-project ()
  (require 'project)
  (let* ((here (switchboard--current-project))
         (roots (delete-dups
                 (mapcar (lambda (d) (abbreviate-file-name (file-name-as-directory d)))
                         (append (and here (list here))
                                 (and (fboundp 'projectile-relevant-known-projects)
                                      (projectile-relevant-known-projects))
                                 (project-known-project-roots))))))
    ;; A directory prompt, so typing completes paths.  It starts in the
    ;; current project's parent, where its siblings are; RET as is takes the
    ;; current project, and M-n steps through the other known ones.
    (file-name-as-directory
     (expand-file-name
      (read-directory-name (format-prompt "Project" (car roots))
                           (and here (file-name-directory (directory-file-name here)))
                           roots t)))))

(defun switchboard--git (dir &rest args)
  "Run git with ARGS in DIR; return trimmed stdout, or nil on failure."
  (let ((default-directory dir))
    (with-temp-buffer
      (when (zerop (apply #'call-process "git" nil t nil args))
        (string-trim (buffer-string))))))

(defun switchboard--add-worktree (root name &optional start)
  "Create (or reuse) a worktree for NAME off ROOT.  Return (DIR . BRANCH).
Its branch is NAME too; a new one starts from START, or ROOT's
checked-out commit."
  (let* ((repo (file-name-nondirectory (directory-file-name root)))
         (dir (file-name-as-directory
               (expand-file-name (concat repo "/" name) switchboard-worktree-directory)))
         (branch name))
    (unless (file-directory-p dir)
      (make-directory (file-name-directory (directory-file-name dir)) t)
      (let ((args (if (switchboard--git root "rev-parse" "--verify" "--quiet"
                                        (concat "refs/heads/" branch))
                      (list "worktree" "add" dir branch)
                    (append (list "worktree" "add" "-b" branch dir)
                            (and start (list start))))))
        (unless (apply #'switchboard--git root args)
          (user-error "git %s failed" (string-join args " ")))))
    (cons dir branch)))

(defun switchboard--claude-settings ()
  "Write the hooks file passed to Claude Code with --settings; return its path."
  (let* ((file (expand-file-name (locate-user-emacs-file "switchboard/claude-settings.json")))
         (hook (lambda (event &optional matcher)
                 `[(,@(and matcher `(:matcher ,matcher))
                    :hooks [(:type "command" :timeout 5
                             :command ,(format "/bin/sh %s claude %s"
                                               (shell-quote-argument switchboard--hook-script)
                                               event))])]))
         (hooks (list :SessionStart (funcall hook "SessionStart")
                      :UserPromptSubmit (funcall hook "UserPromptSubmit")
                      :PreToolUse (funcall hook "PreToolUse")
                      :PostToolUse (funcall hook "PostToolUse")
                      :PostToolUseFailure (funcall hook "PostToolUseFailure")
                      :PermissionRequest (funcall hook "PermissionRequest")
                      :SubagentStart (funcall hook "SubagentStart")
                      :SubagentStop (funcall hook "SubagentStop")
                      :Stop (funcall hook "Stop")
                      :StopFailure (funcall hook "StopFailure"))))
    (make-directory (file-name-directory file) t)
    (with-temp-file file
      ;; sb has its own limits, and asking about each call would defeat it.
      (insert (json-serialize (list :hooks hooks
                                    :permissions '(:allow ["Bash(sb:*)" "Bash(sb)"])))))
    file))

(defconst switchboard--codex-events
  '("SessionStart" "UserPromptSubmit" "PreToolUse" "PostToolUse" "PermissionRequest"
    "SubagentStart" "SubagentStop" "Stop" "Interrupt")
  "The Codex hook events Switchboard listens to.")

(defun switchboard--codex-config-args ()
  "The `-c' arguments that make a Codex session report to Switchboard.
Codex keeps its trust in a hook by the hook's contents, so changing a
hook here means trusting it again with /hooks."
  (cons "-c"
        (cons (format "notify=[\"/bin/sh\", %S, \"codex\"]" switchboard--hook-script)
              (mapcan
               (lambda (event)
                 (list "-c"
                       (format "hooks.%s=[{hooks=[{type=\"command\",timeout=%d,command=%S}]}]"
                               event
                               ;; Codex caps Interrupt hooks at 3 seconds.
                               (if (equal event "Interrupt") 3 5)
                               (format "/bin/sh %s codex-hook %s"
                                       (shell-quote-argument switchboard--hook-script)
                                       event))))
               (copy-sequence switchboard--codex-events)))))

(defun switchboard--claude-background-id (s)
  "Return the `claude attach' id of S if it runs in the background.
A session sent to the background (Ctrl-B) outlives the process in its
terminal, and `claude --resume' refuses it while it runs.  Its session
id can differ from S's resume id, so it is also known by the
SWITCHBOARD_ID it took with it from S's terminal."
  (when-let* ((agents (ignore-errors
                        (with-temp-buffer
                          (call-process "claude" nil '(t nil) nil "agents" "--json")
                          (json-parse-string (buffer-string) :object-type 'alist
                                             :array-type 'list))))
              (mark (format "SWITCHBOARD_ID=%s\\_>" (regexp-quote (switchboard-session-id s))))
              (agent (cl-find-if
                      (lambda (a)
                        (and (equal (alist-get 'kind a) "background")
                             (or (equal (alist-get 'sessionId a)
                                        (switchboard-session-resume-id s))
                                 (when-let* ((pid (alist-get 'pid a)))
                                   (string-match-p
                                    mark (shell-command-to-string
                                          (format "ps eww -o command= -p %d" pid)))))))
                      agents)))
    (or (alist-get 'id agent) (alist-get 'sessionId agent))))

(defun switchboard--command (s &optional prompt resume)
  "Return the argv that starts S, or resumes it when RESUME is non-nil."
  (pcase (switchboard-session-harness s)
    ('claude
     (if-let* ((bg (and resume (switchboard--claude-background-id s))))
         (list "claude" "attach" bg)
       ;; No -n: Claude then titles the session itself (see `switchboard--ai-title').
       (append (list "claude" "--settings" (switchboard--claude-settings)
                     "--append-system-prompt" (switchboard--sb-instructions s))
               (cond ((and resume (switchboard-session-resume-id s))
                      (list "--resume" (switchboard-session-resume-id s)))
                     (resume (list "--continue")))
               (and prompt (list prompt)))))
    ('codex
     ;; --no-daemon: the session stays in its terminal's process, whose
     ;; environment has SWITCHBOARD_ID, whatever a shared server is doing.
     (append (list "codex")
             (cond ((and resume (switchboard-session-resume-id s))
                    (list "resume" (switchboard-session-resume-id s)))
                   (resume (list "resume" "--last")))
             (list "--no-daemon")
             (switchboard--codex-config-args)
             (list "-c" (format "developer_instructions=%S" (switchboard--sb-instructions s))
                   ;; Its sandbox can't reach Emacs's socket; sb writes here instead.
                   "--add-dir" (switchboard--sb-spool))
             (and prompt (list prompt))))
    ('pi
     ;; Pi reports its session's id on SessionStart.  `--' keeps a prompt
     ;; that starts with - a prompt.
     (append (list "pi" "-e" switchboard--pi-extension
                   "--append-system-prompt" (switchboard--sb-instructions s))
             (cond ((and resume (switchboard-session-resume-id s))
                    (list "--session-id" (switchboard-session-resume-id s)))
                   (resume (list "--continue")))
             (and prompt (list "--" prompt))))))

(defconst switchboard--inherited-env
  (rx bos (or "CLAUDECODE" "CLAUDE_PID" "CLAUDE_EFFORT" "AI_AGENT"
              (seq "CLAUDE_CODE_" (or "ENTRYPOINT" "SESSION_ID" "CHILD_SESSION"
                                      "SESSION_ATTENDED" "MESSAGING_TOKEN" "EXECPATH")))
      "=")
  "Variables a Claude Code session sets for its children.
If Emacs was started from inside one, a new session must not inherit
them: claude would think it is nested, and turns off transcripts.")

(defvar-keymap switchboard-agent-mode-map
  :doc "Keys for an agent's terminal; see `switchboard-agent-mode'.")

(define-minor-mode switchboard-agent-mode
  "Keys for an agent's terminal: in insert state C-c sends Ctrl-C at once,
as in Ghostty, instead of starting an Emacs key sequence.  In normal
state C-c is the usual prefix (C-g gets there from insert state)."
  :keymap switchboard-agent-mode-map)

(with-eval-after-load 'evil
  (evil-define-key* 'insert switchboard-agent-mode-map (kbd "C-c") #'ghostel-send-C-c))

;;;; Keys the terminal's program gets instead of Emacs

(defvar-keymap switchboard-terminal-mode-map
  :doc "Keys from `switchboard-terminal-keys'; see `switchboard-terminal-mode'.")

(define-minor-mode switchboard-terminal-mode
  "Send `switchboard-terminal-keys' to the program in this terminal.
On in agent terminals and in their drawers (shell and the like)."
  :keymap switchboard-terminal-mode-map
  ;; Evil only sees a minor mode's state keys once it rebuilds its maps.
  (when (fboundp 'evil-normalize-keymaps) (evil-normalize-keymaps)))

(defvar switchboard-terminal-keys)     ; a defcustom below, whose :set binds them

(defvar switchboard--terminal-bound nil
  "Keys `switchboard--bind-terminal-keys' bound, as (KEY . EVIL-P), to undo.")

(defun switchboard--clipboard ()
  "The system clipboard's text, or the newest kill."
  ;; The default type, STRING: on macOS, asking for UTF8_STRING gets "".
  (let ((text (ignore-errors (gui-get-selection 'CLIPBOARD))))
    (if (and (stringp text) (not (string-empty-p text)))
        text
      (current-kill 0 t))))

(defun switchboard--terminal-command (action)
  "The command that does ACTION, from a `switchboard-terminal-keys' entry."
  (pcase action
    ('send #'ghostel--send-event)
    ('paste (lambda () (interactive) (ghostel-paste-string (switchboard--clipboard))))
    ((pred stringp) (lambda () (interactive) (ghostel-send-string action)))
    ((pred commandp) action)
    (_ (user-error "switchboard-terminal-keys: can't send %S" action))))

(defun switchboard--bind-terminal-keys (&optional keys)
  "Bind KEYS (default `switchboard-terminal-keys') in the terminal map.
With evil, they go in insert state only, so normal state keeps Emacs's
keys. Rebinding first unbinds what the last call bound."
  (pcase-dolist (`(,key . ,evil) switchboard--terminal-bound)
    (if evil
        (evil-define-key* 'insert switchboard-terminal-mode-map key nil)
      (keymap-unset switchboard-terminal-mode-map key t)))
  (setq switchboard--terminal-bound nil)
  (let ((evil (featurep 'evil)) seen)
    (pcase-dolist (`(,key . ,action) (or keys switchboard-terminal-keys))
      ;; The first entry for a key wins, so a prepended entry overrides
      ;; a default, and (KEY . nil) leaves KEY to Emacs.
      (unless (member key seen)
        (push key seen)
        (when action
          (let ((cmd (switchboard--terminal-command action)))
            (if evil
                (evil-define-key* 'insert switchboard-terminal-mode-map (kbd key) cmd)
              (keymap-set switchboard-terminal-mode-map key cmd))
            (push (cons (if evil (kbd key) key) evil) switchboard--terminal-bound))))))
  (when (fboundp 'evil-normalize-keymaps)
    (dolist (b (buffer-list))
      (when (buffer-local-value 'switchboard-terminal-mode b)
        (with-current-buffer b (evil-normalize-keymaps))))))

(defcustom switchboard-terminal-keys
  '(;; Doom/evil bind these in insert state, which outranks ghostel's own
    ;; keymap, so they edited the read-only buffer or moved Emacs's
    ;; cursor instead of reaching the program.  Like Ghostty:
    ("S-<return>"    . send)           ; newline in Claude Code's prompt
    ("M-<backspace>" . send)           ; delete a word back
    ("M-DEL"         . send)
    ("M-<delete>"    . "\ed")          ; delete a word forward
    ("s-<backspace>" . "\C-u")         ; delete to line start
    ("M-<left>"      . "\eb")          ; word back
    ("M-<right>"     . "\ef")          ; word forward
    ("s-<left>"      . "\C-a")         ; line start
    ("s-<right>"     . "\C-e")         ; line end
    ("S-<left>"      . send)
    ("S-<right>"     . send)
    ("C-_"           . "\C-_")         ; undo in Claude Code's prompt
    ("s-z"           . "\C-_")
    ("s-v"           . paste))
  "Keys a Switchboard terminal sends to its program instead of Emacs.
Each entry is (KEY . ACTION). KEY is a `kbd' string. ACTION is:

  send     the key itself, as ghostel encodes it (S-<return> is CSI 13;2u)
  paste    the system clipboard, as a bracketed paste
  STRING   these characters, e.g. \"\\eb\" for M-b
  COMMAND  a command to run
  nil      nothing: KEY stays Emacs's

The first entry for a key wins, so to change or drop a default, put
your entry first:

  (setopt switchboard-terminal-keys
          (append \\='((\"C-g\" . send) (\"s-v\" . nil))
                  switchboard-terminal-keys))

With evil the keys apply in insert state only. Setting this with
`setopt' or Customize rebinds them at once."
  :type '(alist :key-type (string :tag "Key")
                :value-type (choice (const :tag "Send the key" send)
                                    (const :tag "Paste the clipboard" paste)
                                    (string :tag "Send characters")
                                    (function :tag "Run a command")
                                    (const :tag "Leave to Emacs" nil)))
  :set (lambda (sym val)
         (set-default-toplevel-value sym val)
         (switchboard--bind-terminal-keys val)))

;; Evil loaded after Switchboard: move the keys into insert state.
(with-eval-after-load 'evil (switchboard--bind-terminal-keys))

(defun switchboard--spawn (s &optional prompt resume)
  "Run S's harness in its buffer, creating the buffer if needed."
  (require 'ghostel)
  (unless (server-running-p) (server-start))
  (let* ((buf (or (and (buffer-live-p (switchboard-session-buffer s))
                       (switchboard-session-buffer s))
                  (generate-new-buffer (format "*sb:%s*" (switchboard--title s)))))
         (argv (switchboard--command s prompt resume))
         (program (or (executable-find (car argv))
                      (user-error "%s is not on exec-path" (car argv))))
         (default-directory (switchboard-session-dir s))
         (process-environment
          (append (list (concat "PATH=" switchboard--sb-directory path-separator (getenv "PATH"))
                        (concat "SWITCHBOARD_ID=" (switchboard-session-id s))
                        (concat "SWITCHBOARD_SB_DIR=" (switchboard--sb-spool))
                        (concat "SWITCHBOARD_SOCKET="
                                (expand-file-name server-name server-socket-dir))
                        (concat "SWITCHBOARD_EMACSCLIENT="
                                (or (executable-find "emacsclient") "emacsclient")))
                  (cl-remove-if (lambda (v) (string-match-p switchboard--inherited-env v))
                                process-environment))))
    (with-current-buffer buf
      (setq default-directory (switchboard-session-dir s)))
    (setf (switchboard-session-buffer s) buf)
    ;; Show it first so ghostel sizes the terminal to the real window.  A
    ;; helper stays out of your way; it's sized when you first open it.
    (unless (switchboard--helper-p s)
      (switchboard--show s t))
    (ghostel-exec buf program (cdr argv))
    (with-current-buffer buf
      (setq-local switchboard--session s
                  ;; Claude Code pads its result lines with no-break spaces,
                  ;; which Emacs would underline.
                  nobreak-char-display nil
                  ghostel-kill-buffer-on-exit nil
                  ;; The agent's own terminal notifications would echo its
                  ;; question again below; switchboard notifies already.
                  ghostel-notification-function nil
                  header-line-format '(:eval switchboard--terminal-header-image)
                  ;; ESC interrupts the agent.  evil-ghostel's `auto' only sends
                  ;; it to full-screen apps, and Claude Code isn't one, so ESC
                  ;; switched evil to normal state instead.  C-c C-r toggles back.
                  evil-ghostel--escape-mode 'terminal)
      (switchboard-agent-mode)
      (switchboard-terminal-mode))
    (switchboard--schedule-render)
    (switchboard--sb-listen)
    (when prompt
      (setf (switchboard-session-task s) prompt)
      (switchboard--set s 'working))
    buf))

(defun switchboard--start (harness root prompt worktree &optional title dir quiet name)
  "Start a HARNESS session in project ROOT, sending PROMPT first.
With WORKTREE non-nil it gets its own worktree, on a branch named NAME,
or after a free handle from `switchboard-names', starting from the branch
WORKTREE names if it's a string; otherwise it runs in DIR, or ROOT.
Claude titles the session once its first turn ends; TITLE pins a name
of your own instead.  QUIET leaves the list where it is: an agent
started this one, not you."
  (setq title (and title (not (string-blank-p title)) title))
  (pcase-let* ((name (or name (switchboard--free-name)))
               (`(,dir . ,branch)
                (if worktree
                    (switchboard--add-worktree root name (and (stringp worktree) worktree))
                  (let ((dir (or dir root)))
                    (cons dir (switchboard--git dir "branch" "--show-current")))))
               (s (switchboard--session-create
                   :id (format "%s-%04x" name (random #xffff))
                   :name name :title title :named (and title t)
                   :harness harness :root root :dir dir :branch branch)))
    (setq switchboard--sessions (append switchboard--sessions (list s)))
    (switchboard--save-soon)
    (unless quiet (switchboard--display-sidebar))
    (switchboard--spawn s (and prompt (not (string-empty-p prompt)) prompt))
    s))

;; A menu like magit's, so a session starts with one key: pick the
;; options first if you want any, then press the harness.

(defun switchboard--main-checkout (dir)
  "The main checkout of the repository DIR is a linked worktree of, or
DIR itself if it isn't in one."
  (let* ((dir (file-name-as-directory (expand-file-name dir)))
         (checkout (and (file-directory-p dir) (switchboard--checkout dir)))
         (common (cdr checkout)))
    (if (and common
             ;; The main checkout has a .git folder; a worktree, a file.
             (file-regular-p (expand-file-name ".git" (car checkout)))
             ;; Not a submodule's or a bare repository's.
             (equal (file-name-nondirectory (directory-file-name common)) ".git"))
        (file-name-directory (directory-file-name common))
      dir)))

(defun switchboard--new-scope ()
  "(ROOT BRANCH) for a new session: those of the row at point, or of the
session whose terminal this is, or else this project's root.  ROOT is the
main checkout, never a session's worktree, which can be gone by now."
  (if-let* ((here (if (eq (current-buffer) (get-buffer switchboard--buffer-name))
                      (get-text-property (point) 'switchboard-session)
                    switchboard--session)))
      (list (switchboard--main-checkout (switchboard-session-root here))
            (switchboard-session-branch here))
    (when-let* ((project (switchboard--current-project)))
      (list (switchboard--main-checkout project)))))

(defun switchboard--new-description ()
  (let ((scope (transient-scope)))
    (format "New session in %s"
            (propertize (if scope (abbreviate-file-name (car scope))
                          "a project you pick")
                        'face 'transient-value))))

(defun switchboard--read-project-option (&rest _)
  (abbreviate-file-name (switchboard--read-project)))

(defun switchboard--harness-missing-p (program)
  "Non-nil if PROGRAM, a harness's executable, can't be started."
  (not (executable-find program)))

(defun switchboard--harness-label (name program)
  "NAME for the menu, saying so if PROGRAM isn't installed."
  (if (switchboard--harness-missing-p program)
      (format "%s (needs installation)" name)
    name))

(defun switchboard--new-with (harness)
  (let* ((args (transient-args 'switchboard-new))
         (scope (transient-scope 'switchboard-new))
         (other (transient-arg-value "--project=" args))
         (root (if other
                   (file-name-as-directory (expand-file-name other))
                 (or (car scope) (switchboard--read-project))))
         (from (and (not other) (transient-arg-value "--from-branch" args) (nth 1 scope)))
         (worktree (or from (transient-arg-value "--worktree" args))))
    (when (and worktree (not (switchboard--git root "rev-parse" "--git-dir")))
      (user-error "%s is not a git repository" (abbreviate-file-name root)))
    (switchboard--start harness root (transient-arg-value "--prompt=" args) worktree
                        (transient-arg-value "--name=" args))))

(transient-define-suffix switchboard-new-claude ()
  "Start a Claude Code session."
  (interactive)
  (switchboard--new-with 'claude))

(transient-define-suffix switchboard-new-codex ()
  "Start a Codex session."
  (interactive)
  (switchboard--new-with 'codex))

(transient-define-suffix switchboard-new-pi ()
  "Start a Pi session."
  (interactive)
  (switchboard--new-with 'pi))

;;;###autoload (autoload 'switchboard-new "switchboard" nil t)
(transient-define-prefix switchboard-new ()
  "Start a new session in the main checkout of the project at point."
  [:description switchboard--new-description
   ("-w" "New worktree" "--worktree")
   ("-b" "New worktree from its branch" "--from-branch"
    :if (lambda () (nth 1 (transient-scope))))
   ("-n" "Name" "--name=")
   ("-p" "First prompt" "--prompt=")
   ("-P" "Other project" "--project=" :reader switchboard--read-project-option)]
  ["Start"
   ;; Inapt, not just labelled: starting one makes its worktree first.
   ("c" switchboard-new-claude
    :description (lambda () (switchboard--harness-label "Claude" "claude"))
    :inapt-if (lambda () (switchboard--harness-missing-p "claude")))
   ("x" switchboard-new-codex
    :description (lambda () (switchboard--harness-label "Codex" "codex"))
    :inapt-if (lambda () (switchboard--harness-missing-p "codex")))
   ("p" switchboard-new-pi
    :description (lambda () (switchboard--harness-label "Pi" "pi"))
    :inapt-if (lambda () (switchboard--harness-missing-p "pi")))]
  (interactive)
  (transient-setup 'switchboard-new nil nil :scope (switchboard--new-scope)))


;;; Events from the harness

(defun switchboard--read-payload (file)
  "Parse and delete the JSON payload FILE, if any."
  (when (and file (not (string-empty-p file)))
    (unwind-protect
        (ignore-errors
          (with-temp-buffer
            (insert-file-contents file)
            (json-parse-buffer :object-type 'alist :null-object nil :false-object nil)))
      (ignore-errors (delete-file file)))))

(defmacro switchboard--with-file-tail (file &rest body)
  "Run BODY in a temp buffer at the end of the last 256 KB of FILE, if readable."
  (declare (indent 1))
  `(when (and ,file (file-readable-p ,file))
     (with-temp-buffer
       (let ((size (file-attribute-size (file-attributes ,file))))
         (insert-file-contents ,file nil (max 0 (- size 262144)) size))
       (goto-char (point-max))
       ,@body)))

(defun switchboard--line-json ()
  "The current line, parsed as JSON; nil if it isn't (a cut-off first line)."
  (ignore-errors
    (json-parse-string (buffer-substring (line-beginning-position) (line-end-position))
                       :object-type 'alist :null-object nil)))

(defun switchboard--context-tokens (transcript)
  "Tokens in context as of the last assistant message in TRANSCRIPT."
  (switchboard--with-file-tail transcript
    (catch 'found
      (while (search-backward "\"usage\"" nil t)
        (when-let* ((usage (alist-get 'usage (alist-get 'message (switchboard--line-json)))))
          (throw 'found (+ (or (alist-get 'input_tokens usage) 0)
                           (or (alist-get 'cache_read_input_tokens usage) 0)
                           (or (alist-get 'cache_creation_input_tokens usage) 0))))
        (beginning-of-line))
      nil)))

(defun switchboard--codex-context-tokens (rollout)
  "Tokens in context as of the last model call in Codex's ROLLOUT.
Its input_tokens already count the cached ones."
  (switchboard--with-file-tail rollout
    (catch 'found
      (while (search-backward "\"type\":\"token_count\"" nil t)
        ;; `info' is null on the records that only update rate limits.
        (when-let* ((info (alist-get 'info (alist-get 'payload (switchboard--line-json))))
                    (tokens (alist-get 'input_tokens (alist-get 'last_token_usage info))))
          (throw 'found tokens))
        (beginning-of-line))
      nil)))

(defun switchboard--ai-title (transcript)
  "The latest title Claude Code gave the session in TRANSCRIPT, if any."
  (switchboard--with-file-tail transcript
    (when (search-backward "\"type\":\"ai-title\"" nil t)
      (alist-get 'aiTitle (switchboard--line-json)))))

(defun switchboard--codex-file (name)
  "NAME under Codex's home folder."
  (expand-file-name name (or (getenv "CODEX_HOME") "~/.codex")))

(defun switchboard--codex-main-rollout (thread)
  "The rollout of THREAD, if THREAD is a conversation you are having.
Codex also runs notify for the threads it starts itself: the one that
writes a title has no rollout, and a subagent's names its parent at the
top of its own."
  (when-let* ((rollout (car (file-expand-wildcards
                             (switchboard--codex-file
                              (format "sessions/*/*/*/rollout-*-%s.jsonl" thread))))))
    (with-temp-buffer
      (insert-file-contents rollout nil 0 4096)
      (unless (search-forward "\"parent_thread_id\":\"" nil t)
        rollout))))

(defun switchboard--codex-title (id)
  "The latest name Codex gave its thread ID, if any.
Codex keeps these in an index of its own, not in the rollout."
  (let ((index (switchboard--codex-file "session_index.jsonl")))
    (when id
      (switchboard--with-file-tail index
        (when (search-backward (format "\"id\":%S" id) nil t)
          (alist-get 'thread_name (switchboard--line-json)))))))

(defun switchboard--harness-title (s)
  "The title S's harness gave it, if any."
  (if (eq (switchboard-session-harness s) 'codex)
      (switchboard--codex-title (switchboard-session-resume-id s))
    (switchboard--ai-title (switchboard-session-transcript s))))

(defun switchboard--update-tokens (s payload)
  "Refresh S's token count and, unless you named it, its title."
  (when-let* ((path (alist-get 'transcript_path payload)))
    (setf (switchboard-session-transcript s) path))
  ;; Pi's extension sends both; the others' are in their transcripts.
  (when-let* ((tokens (or (alist-get 'tokens payload)
                          (funcall (if (eq (switchboard-session-harness s) 'codex)
                                       #'switchboard--codex-context-tokens
                                     #'switchboard--context-tokens)
                                   (switchboard-session-transcript s)))))
    (setf (switchboard-session-tokens s) tokens))
  (unless (switchboard-session-named s)
    (let ((title (or (alist-get 'title payload) (switchboard--harness-title s))))
      (when (and title (not (equal title (switchboard-session-title s))))
        (setf (switchboard-session-title s) title)
        (switchboard--rename-buffer s)
        (switchboard--save-soon)))))

(defun switchboard--rename-buffer (s)
  (when (buffer-live-p (switchboard-session-buffer s))
    (with-current-buffer (switchboard-session-buffer s)
      (rename-buffer (format "*sb:%s*" (switchboard--title s)) t))))

(defvar switchboard--git-procs (make-hash-table :test 'equal)
  "Session id to the git process reading its branch and changes.")

(defconst switchboard--git-script
  (concat "b=$(git branch --show-current 2>/dev/null);"
          ;; Detached: the commit, marked by a space no branch name has.
          " if [ -n \"$b\" ]; then echo \"$b\";"
          " else git rev-parse --short HEAD 2>/dev/null | sed 's/^/@ /'; fi; echo @@;"
          "git diff HEAD --numstat 2>/dev/null; echo @@;"
          "git ls-files --others --exclude-standard 2>/dev/null; echo @@;"
          ;; A linked worktree's git dir isn't the repository's common one.
          "[ \"$(git rev-parse --path-format=absolute --git-dir 2>/dev/null)\" !="
          " \"$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)\" ]"
          " && echo worktree;"
          ;; The base is $1, else the remote's default branch, else main or master.
          " base=$1; [ -n \"$base\" ] || base=$(git symbolic-ref -q --short refs/remotes/origin/HEAD);"
          " for b in main master; do [ -n \"$base\" ] && break;"
          " git rev-parse -q --verify \"refs/heads/$b\" >/dev/null && base=$b; done;"
          " [ -n \"$base\" ] && echo \"ahead $(git rev-list --count \"$base..HEAD\" 2>/dev/null)\"")
  "One shell run that prints the branch (or \"@ COMMIT\" when detached),
the diff, new files and whether it's a linked worktree, split by @@;
then \"ahead N\": the commits HEAD has that its base, the script's
argument, lacks.")

(defun switchboard--base (s)
  "The branch S's work goes into, or nil for the repository's default.
A helper in a worktree of its own branches off its parent's branch."
  (when-let* (((switchboard-session-worktree s))
              (parent (switchboard--parent s)))
    (switchboard-session-branch parent)))

(defun switchboard--pr-label (s)
  "S's pull request as \"#12\", or \"draft #12\" while it's a draft; nil if none."
  (when-let* ((pr (switchboard-session-pr s)))
    (format "%s#%d" (if (eq (switchboard--pr-state s) 'draft) "draft " "")
            (plist-get pr :number))))

(defun switchboard--row-branch-label (s)
  "What S's row shows for its branch: its pull request, if it has one,
which says more in the room a row has; else the branch."
  (or (switchboard--pr-label s) (switchboard--branch-label s)))

(defun switchboard--parse-ahead (output)
  "The \"ahead N\" count in `switchboard--git-script' OUTPUT, or nil."
  (and (string-match "^ahead \\([0-9]+\\)$" output)
       (string-to-number (match-string 1 output))))

(defun switchboard--branch-label (s)
  "What to show for S's branch: its name, or the commit it's detached at."
  (or (switchboard-session-branch s)
      (and (switchboard-session-head s) (concat "@ " (switchboard-session-head s)))))

(defun switchboard--update-git (s)
  "Re-read S's branch, in case the agent checked out another one, and
its uncommitted changes.  Git runs in the background, so a big repo
doesn't stall Emacs; asked again while it runs, it runs once more."
  (let* ((id (switchboard-session-id s))
         (running (gethash id switchboard--git-procs))
         (dir (switchboard--work-dir s)))
    (cond
     ((process-live-p running) (process-put running 'again t))
     ((file-directory-p dir)
      (let ((default-directory dir))
        (puthash id
                 (make-process
                  :name "switchboard-git" :noquery t :connection-type 'pipe
                  :buffer (generate-new-buffer " *switchboard-git*")
                  :command (list "sh" "-c" switchboard--git-script "sh"
                                 (or (switchboard--base s) ""))
                  :sentinel (lambda (proc _event)
                              (unless (process-live-p proc)
                                (switchboard--git-done s proc))))
                 switchboard--git-procs))))))

(defvar switchboard--git-timers (make-hash-table :test 'equal)
  "Session id to the timer that will refresh its git state.")

(defun switchboard--update-git-soon (s)
  "Refresh S's git state once its tool calls pause for a couple of seconds.
A turn can make dozens of edits; this reads git once per burst."
  (let ((id (switchboard-session-id s)))
    (when-let* ((timer (gethash id switchboard--git-timers)))
      (cancel-timer timer))
    (puthash id (run-at-time 2 nil (lambda ()
                                     (remhash id switchboard--git-timers)
                                     (when (memq s switchboard--sessions)
                                       (switchboard--update-git s))))
             switchboard--git-timers)))

(defun switchboard--git-done (s proc)
  (let ((output (with-current-buffer (process-buffer proc) (buffer-string))))
    (kill-buffer (process-buffer proc))
    (remhash (switchboard-session-id s) switchboard--git-procs)
    (when (memq s switchboard--sessions)
      (pcase-let ((`(,branch . ,changes) (switchboard--parse-git output)))
        ;; Detached, the old branch's name would stay: show the commit.
        (let ((head (and branch (string-prefix-p "@ " branch) (substring branch 2))))
          (when head (setq branch nil))
          (unless (equal head (switchboard-session-head s))
            (setf (switchboard-session-head s) head)
            (switchboard--schedule-render))
          (unless (or (equal branch (switchboard-session-branch s))
                      ;; Not a repository (any more): keep what was known.
                      (not (or branch head)))
            ;; The old branch's pull request isn't this one's; the lookup
            ;; below finds this one's, if any.
            (setf (switchboard-session-branch s) branch
                  (switchboard-session-pr s) nil)
            (switchboard--save-soon)
            (switchboard--schedule-render)))
        (unless (equal changes (switchboard-session-changes s))
          (setf (switchboard-session-changes s) changes)
          (switchboard--schedule-render))
        (let ((worktree (and (string-match-p "^worktree$" output) t)))
          (unless (eq worktree (switchboard-session-worktree s))
            (setf (switchboard-session-worktree s) worktree)
            (switchboard--save-soon)
            (switchboard--schedule-render)))
        (let ((ahead (switchboard--parse-ahead output)))
          (unless (eql ahead (switchboard-session-ahead s))
            (setf (switchboard-session-ahead s) ahead)
            (switchboard--schedule-render))))
      (switchboard--update-pr s)
      (when (process-get proc 'again)
        (switchboard--update-git s)))))

(defcustom switchboard-pr-interval 60
  "Seconds between checks of each session's branch and pull request.
The pull request can be merged or closed on GitHub, and the branch
switched in a shell, while no hook event comes.  nil never checks."
  :type '(choice (const :tag "Never" nil) natnum))

(defvar switchboard--pr-procs (make-hash-table :test 'equal)
  "Repository root to the gh process reading its pull requests.")

(defvar switchboard--pr-checked (make-hash-table :test 'equal)
  "Repository root to when its pull requests were last read.")

(defvar switchboard--prs (make-hash-table :test 'equal)
  "Repository root to its pull requests as last read: a hash table from
head branch to the plist `switchboard--parse-prs' makes.")

(defvar switchboard--pr-soon (make-hash-table :test 'equal)
  "Repository root to the timer that reads its pull requests again soon,
while a check on one of them is still running.")

(defconst switchboard--pr-check-again 60
  "Seconds between reads of a repository's pull requests while checks run.")

(defconst switchboard--pr-jq-all
  "map({number, head: .headRefName, oid: .headRefOid, state, draft: .isDraft})"
  "Cuts gh's list of every recent pull request down to what Switchboard reads.")

(defconst switchboard--pr-jq-open
  (concat "map({number, review: .reviewDecision, mergeable,"
          " feedback: ([.comments[]? | {at: .createdAt, by: .author.login}]"
          " + [.reviews[]? | select(.body != \"\" or .state == \"COMMENTED\""
          " or .state == \"CHANGES_REQUESTED\") | {at: .submittedAt, by: .author.login}]),"
          " checks: [.statusCheckRollup[]? | {name: (.name // .context),"
          " state: (if .status then (if .status == \"COMPLETED\" then .conclusion"
          " else \"PENDING\" end) else .state end)}]})")
  "Cuts gh's list of your open pull requests down to their checks, review
and feedback.  A check run has a status and, once completed, a
conclusion; a commit status has a state.")

(defconst switchboard--pr-command
  (list "sh" "-c"
        (concat "all=$(gh pr list --state all --limit 100"
                " --json number,headRefName,headRefOid,state,isDraft --jq \"$0\") || exit 1;"
                " echo \"$all\"; echo @@;"
                " gh pr list --state open --author @me --limit 50"
                " --json number,reviewDecision,mergeable,statusCheckRollup,comments,reviews"
                " --jq \"$1\" || true")
        switchboard--pr-jq-all switchboard--pr-jq-open)
  "Reads a repository's pull requests, for `switchboard--parse-prs': the
newest 100, with their state, then your open ones in detail, split by @@.
In two: comments, reviews and checks of 100 at once are more than
GitHub answers on a busy repository.")

(defun switchboard--prs-of (root &optional fetch)
  "The pull requests of the repository at ROOT, as last read, or nil.
With FETCH, read them now if they haven't been: that waits on gh."
  (let ((true (file-name-as-directory (file-truename root))))
    (or (gethash root switchboard--prs)
        ;; Read under a session's root, which may be spelled another way.
        (cl-loop for key being the hash-keys of switchboard--prs using (hash-values table)
                 when (equal (file-name-as-directory (file-truename key)) true)
                 return table)
        (when (and fetch (executable-find "gh") (file-directory-p root))
          (with-temp-buffer
            (let ((default-directory root))
              (when (eq 0 (apply #'call-process (car switchboard--pr-command) nil '(t nil) nil
                                 (cdr switchboard--pr-command)))
                (when-let* ((table (ignore-errors (switchboard--parse-prs (buffer-string)))))
                  (puthash root (float-time) switchboard--pr-checked)
                  (puthash root (switchboard--add-pushed root table) switchboard--prs)))))))))

(defun switchboard--merged-by-pr-p (root branch &optional fetch)
  "Non-nil if BRANCH, in the repository at ROOT, went in through a merged
pull request: squashed or rebased, it isn't an ancestor of the base.
Only if all of its commits were in that pull request; any made after it
merged keep it unmerged.  FETCH as `switchboard--prs-of' says."
  (when-let* ((table (switchboard--prs-of root fetch))
              (pr (gethash branch table))
              ((eq (plist-get pr :state) 'merged))
              (oid (plist-get pr :oid)))
    (switchboard--git root "merge-base" "--is-ancestor" branch oid)))

(defcustom switchboard-pr-bots
  '("\\[bot\\]\\'" "-bot\\'" "\\`github-actions\\'" "\\`copilot-pull-request-reviewer\\'"
    "\\`dependabot" "\\`codecov" "\\`coderabbit")
  "Regexps for the GitHub logins of bots, whose comments aren't for you to review."
  :type '(repeat regexp))

(defvar switchboard--gh-login 'unknown
  "Your GitHub login, as gh says: nil if it couldn't say, `unknown'
before it's asked, `asking' while it is.")

(defun switchboard--read-gh-login ()
  "Ask gh for your login, in the background, once; then reread pull requests."
  (when (and (eq switchboard--gh-login 'unknown) (executable-find "gh"))
    (setq switchboard--gh-login 'asking)
    (make-process
     :name "switchboard-gh-login" :noquery t :connection-type 'pipe
     :buffer (generate-new-buffer " *switchboard-gh-login*")
     :stderr (make-pipe-process :name " *switchboard-gh-login-stderr*" :noquery t
                                :filter #'ignore :sentinel #'ignore)
     :command '("gh" "api" "user" "--jq" ".login")
     :sentinel (lambda (proc _event)
                 (unless (process-live-p proc)
                   (let ((login (with-current-buffer (process-buffer proc)
                                  (string-trim (buffer-string)))))
                     (kill-buffer (process-buffer proc))
                     (setq switchboard--gh-login
                           (and (zerop (process-exit-status proc)) (not (string-empty-p login))
                                login))
                     (mapc #'switchboard--apply-pr switchboard--sessions)
                     (switchboard--schedule-render)))))))

(defun switchboard--others-feedback-p (by)
  "Non-nil if feedback by login BY is for you: not yours, and not a bot's."
  (and by
       (not (equal by switchboard--gh-login))
       (not (cl-some (lambda (re) (string-match-p re by)) switchboard-pr-bots))))

(defun switchboard--new-feedback (pr &optional opened)
  "The feedback on PR for you since its last push and since you OPENED it.
Others' comments and reviews, as (AT . BY), newest last.  Times are ISO
8601 in UTC, which compare as strings."
  (let ((since (car (sort (delq nil (list (plist-get pr :pushed) opened)) :reverse t))))
    (cl-remove-if-not (pcase-lambda (`(,at . ,by))
                        (and at (or (null since) (string> at since))
                             (switchboard--others-feedback-p by)))
                      (plist-get pr :feedback))))

(defun switchboard--checks-state (checks)
  "`failing', `pending' or `passing', summing up CHECKS; nil if none."
  (let ((states (mapcar (lambda (c) (alist-get 'state c)) checks)))
    (cond ((null states) nil)
          ((cl-intersection states '("FAILURE" "ERROR" "TIMED_OUT" "ACTION_REQUIRED"
                                     "STARTUP_FAILURE")
                            :test #'equal)
           'failing)
          ((cl-intersection states '("PENDING" "EXPECTED" "QUEUED" "IN_PROGRESS" "WAITING"
                                     "REQUESTED")
                            :test #'equal)
           'pending)
          (t 'passing))))

(defun switchboard--parse-prs (output)
  "Pull requests from OUTPUT of `switchboard--pr-command', as a hash table
from head branch to (:number N :state STATE :draft BOOL :oid OID), and
for your open ones also :review REVIEW :conflicts BOOL :checks CHECKS
:failed NAMES :comments N :feedback ((AT . BY) ...).  STATE is `open',
`merged' or `closed'; OID the commit its branch is at; REVIEW `changes',
`approved' or nil; CHECKS as `switchboard--checks-state' says.  FEEDBACK
is its comments and the reviews that say something, inline or not, as
when and by whom, in ISO 8601; N is how many.  The newest pull request
from a branch wins, and gh lists the newest first."
  (pcase-let* ((`(,all ,open . ,_) (split-string output "^@@\n"))
               (parse (lambda (json) (json-parse-string json :object-type 'alist :array-type 'list
                                                        :null-object nil :false-object nil)))
               (details (make-hash-table))
               (table (make-hash-table :test 'equal)))
    (dolist (pr (ignore-errors (funcall parse open)))
      (puthash (alist-get 'number pr) pr details))
    (dolist (pr (funcall parse all))
      (let* ((head (alist-get 'head pr))
             (more (gethash (alist-get 'number pr) details))
             (checks (alist-get 'checks more)))
        (unless (gethash head table)
          (puthash head
                   (append
                    (list :number (alist-get 'number pr)
                          :state (intern (downcase (alist-get 'state pr)))
                          :draft (alist-get 'draft pr)
                          :oid (alist-get 'oid pr))
                    (when more
                      (list :review (pcase (alist-get 'review more)
                                      ("CHANGES_REQUESTED" 'changes) ("APPROVED" 'approved))
                            :conflicts (equal (alist-get 'mergeable more) "CONFLICTING")
                            :checks (switchboard--checks-state checks)
                            :failed (cl-loop for c in checks
                                             when (member (alist-get 'state c)
                                                          '("FAILURE" "ERROR" "TIMED_OUT"
                                                            "ACTION_REQUIRED" "STARTUP_FAILURE"))
                                             collect (alist-get 'name c))
                            :comments (length (alist-get 'feedback more))
                            :feedback (mapcar (lambda (f) (cons (alist-get 'at f) (alist-get 'by f)))
                                              (alist-get 'feedback more)))))
                   table))))
    table))

(defvar switchboard--commit-times (make-hash-table :test 'equal)
  "Commit id to when it was committed, in ISO 8601 UTC, or `none'.")

(defun switchboard--add-pushed (root table)
  "Give each pull request in TABLE with feedback :pushed, when its head
commit was made, as git at ROOT says: what came after it is new."
  (maphash (lambda (_head pr)
             (when-let* (((plist-get pr :feedback))
                         (oid (plist-get pr :oid))
                         (time (or (gethash oid switchboard--commit-times)
                                   (puthash oid
                                            (if-let* ((epoch (switchboard--git root "show" "-s"
                                                                               "--format=%ct" oid))
                                                      ((string-match-p "\\`[0-9]+\\'" epoch)))
                                                (format-time-string
                                                 "%FT%TZ" (string-to-number epoch) t)
                                              'none)
                                            switchboard--commit-times)))
                         ((stringp time)))
               (plist-put pr :pushed time)))
           table)
  table)

(defun switchboard--pr-branch-p (branch)
  "Non-nil if a pull request from BRANCH would be a session's own: not
from main or master, whose pull requests aren't."
  (and branch (not (member branch '("main" "master")))))

(defun switchboard--apply-pr (s)
  "Give S the pull request its repository's last read lists for its branch.
A branch missing from it keeps what was known: gh lists only the newest
pull requests, and an old one doesn't go away."
  (let ((branch (switchboard-session-branch s)))
    (if (not (switchboard--pr-branch-p branch))
        (when (switchboard-session-pr s)
          (setf (switchboard-session-pr s) nil)
          (switchboard--schedule-render))
      (when-let* ((table (gethash (switchboard-session-root s) switchboard--prs))
                  (pr (gethash branch table))
                  ((not (equal pr (switchboard-session-pr s)))))
        (let ((old (switchboard-session-pr s)))
          (setf (switchboard-session-pr s) pr)
          (switchboard--save-soon)
          (switchboard--schedule-render)
          (switchboard--pr-moved s old pr))))))

(defun switchboard--pr-moved (s old new)
  "S's pull request changed from OLD to NEW: tell you if it moved to a
stage you're notified of, and have its agent fix it if that's on.  Not
when it's first seen: that's no news."
  (let ((was (switchboard--pr-stage old (switchboard--opened s)))
        (now (switchboard--pr-stage new (switchboard--opened s))))
    (unless (and (eq was now) (eql (plist-get old :number) (plist-get new :number)))
      (when (and old (memq now switchboard-notify))
        (switchboard--notify s now))
      (switchboard--auto-fix-stage s now))))

(defun switchboard--update-pr (s &optional force)
  "Bring S's pull request up to date: from its repository's last read
now, and from a new one if that's over a minute old, or FORCE."
  (switchboard--apply-pr s)
  (when (switchboard--pr-branch-p (switchboard-session-branch s))
    (switchboard--read-prs (switchboard-session-root s) force)))

(defun switchboard--read-prs (root &optional force)
  "Read the pull requests of the repository at ROOT with one gh call, in
the background, and give each of its sessions its own.  Not again within
50 seconds unless FORCE."
  (switchboard--read-gh-login)                ; to tell your comments apart
  (let ((checked (gethash root switchboard--pr-checked)))
    (unless (or (process-live-p (gethash root switchboard--pr-procs))
                (not (executable-find "gh"))
                (not (file-directory-p root))
                ;; Not 60: a timer a moment early would skip a read.
                (and (not force) checked (< (- (float-time) checked) 50)))
      (puthash root (float-time) switchboard--pr-checked)
      (let ((default-directory root))
        (puthash root
                 (make-process
                  :name "switchboard-pr" :noquery t :connection-type 'pipe
                  :buffer (generate-new-buffer " *switchboard-pr*")
                  ;; Dropped: a failed read only keeps what was known.
                  :stderr (make-pipe-process :name " *switchboard-pr-stderr*" :noquery t
                                             :filter #'ignore :sentinel #'ignore)
                  :command switchboard--pr-command
                  :sentinel (lambda (proc _event)
                              (unless (process-live-p proc)
                                (switchboard--prs-done root proc))))
                 switchboard--pr-procs)))))

(defun switchboard--prs-done (root proc)
  (let ((output (with-current-buffer (process-buffer proc) (buffer-string))))
    (kill-buffer (process-buffer proc))
    (remhash root switchboard--pr-procs)
    ;; A failed read (offline, not a GitHub repo) keeps what was known.
    (when-let* (((eq (process-exit-status proc) 0))
                (table (ignore-errors (switchboard--parse-prs output))))
      (puthash root (switchboard--add-pushed root table) switchboard--prs)
      (let ((sessions (cl-remove-if-not (lambda (s) (equal (switchboard-session-root s) root))
                                        switchboard--sessions)))
        (mapc #'switchboard--apply-pr sessions)
        (switchboard--read-prs-again-soon root sessions)))))

(defun switchboard--read-prs-again-soon (root sessions)
  "While a check runs on one of SESSIONS' pull requests, read ROOT's
again in a minute, not in `switchboard-pr-interval'."
  (unless (gethash root switchboard--pr-soon)
    (when (cl-find-if (lambda (s)
                        (let ((pr (switchboard-session-pr s)))
                          (and (eq (plist-get pr :state) 'open)
                               (eq (plist-get pr :checks) 'pending))))
                      sessions)
      (puthash root (run-at-time switchboard--pr-check-again nil
                                 (lambda ()
                                   (remhash root switchboard--pr-soon)
                                   (switchboard--read-prs root t)))
               switchboard--pr-soon))))

(defvar switchboard--pr-timer nil)

(defun switchboard--update-prs ()
  "Re-read every session's branch, and so its pull request.
Git, not just gh: a branch you switched in a session's shell sends no
hook event."
  (dolist (s switchboard--sessions)
    (switchboard--update-git s)))

(when switchboard--pr-timer (cancel-timer switchboard--pr-timer))
(setq switchboard--pr-timer
      (and switchboard-pr-interval
           (run-with-timer 10 switchboard-pr-interval #'switchboard--update-prs)))

(defun switchboard--parse-git (output)
  "Parse `switchboard--git-script' OUTPUT into (BRANCH . CHANGES).
BRANCH is nil when detached or not a repository; CHANGES is
(ADDED DELETED UNTRACKED), or nil if there are none."
  (pcase-let* ((`(,branch ,diff ,others . ,_) (split-string output "^@@\n"))
               (branch (string-trim (or branch "")))
               (added 0) (deleted 0)
               (untracked (length (split-string (or others "") "\n" t))))
    ;; Binary files show as "-	-".
    (dolist (line (split-string (or diff "") "\n" t))
      (pcase (split-string line "\t")
        (`(,a ,d . ,_) (cl-incf added (string-to-number a)) (cl-incf deleted (string-to-number d)))))
    (cons (and (not (string-empty-p branch)) branch)
          (and (or (> added 0) (> deleted 0) (> untracked 0))
               (list added deleted untracked)))))

;;; Subagents

(defvar switchboard--pending-agents (make-hash-table :test 'equal)
  "Session id to its Agent tool calls whose subagent hasn't started yet,
oldest first: (TYPE DESCRIPTION BACKGROUND) each.  SubagentStart only
names the agent's type; the call says what it's for.")

(defconst switchboard--agent-linger 60
  "Seconds a finished subagent stays listed.")

(defun switchboard--agent-live-p (a)
  (memq (switchboard-agent-status a) '(running waiting)))

(defun switchboard--live-agents (s)
  (cl-count-if #'switchboard--agent-live-p (switchboard-session-agents s)))

(defun switchboard--agent-name (a)
  "A's type, short: general-purpose is most of them."
  (pcase (switchboard-agent-type a)
    ('nil "agent") ((or "general-purpose" "default") "general") (type type)))

(defun switchboard--expect-agent (s input)
  "Note an Agent tool call S made with INPUT; its subagent starts next.
Codex's spawn_agent names a task and encrypts the rest."
  (let ((id (switchboard-session-id s))
        (task (alist-get 'task_name input)))
    (puthash id (append (gethash id switchboard--pending-agents)
                        (list (list (or (alist-get 'subagent_type input)
                                        (alist-get 'agent_type input)
                                        (if task "default" "general-purpose"))
                                    (or (alist-get 'description input)
                                        (and task (subst-char-in-string ?_ ?\s task)))
                                    (eq (alist-get 'run_in_background input) t))))
             switchboard--pending-agents)))

(defun switchboard--agent (s id type)
  "S's subagent ID, added as a TYPE agent if it isn't listed yet.
A new one takes the description of the oldest Agent call for its type."
  (or (cl-find id (switchboard-session-agents s) :key #'switchboard-agent-id :test #'equal)
      (let* ((pending (gethash (switchboard-session-id s) switchboard--pending-agents))
             (call (cl-find type pending :key #'car :test #'equal))
             (a (switchboard--agent-create :id id :type type :description (nth 1 call)
                                           :background (nth 2 call))))
        (puthash (switchboard-session-id s) (remq call pending) switchboard--pending-agents)
        (setf (switchboard-session-agents s) (append (switchboard-session-agents s) (list a)))
        a)))

(defun switchboard--change-agent (s a &rest slots)
  "Replace S's agent A with a copy that has SLOTS, a plist; return the copy."
  (let ((new (copy-switchboard-agent a)))
    (cl-loop for (key value) on slots by #'cddr
             do (setf (cl-struct-slot-value 'switchboard-agent
                                            (intern (substring (symbol-name key) 1)) new)
                      value))
    (setf (switchboard-session-agents s)
          (mapcar (lambda (x) (if (eq x a) new x)) (switchboard-session-agents s)))
    new))

(defun switchboard--end-agents (s pred)
  "Mark S's running subagents that satisfy PRED as done."
  (dolist (a (switchboard-session-agents s))
    (when (and (switchboard--agent-live-p a) (funcall pred a))
      (switchboard--change-agent s a :status 'done :end (float-time) :tool nil))))

(defun switchboard--clear-agents (s)
  (setf (switchboard-session-agents s) nil)
  (remhash (switchboard-session-id s) switchboard--pending-agents))

(defun switchboard--agent-blocked (s a)
  "A asks for permission: S needs you, and comes back to what it was after."
  (let ((was (switchboard-session-status s)))
    (switchboard--change-agent
     s a :status 'waiting
     :resume (if (eq was 'waiting)
                 (cl-some #'switchboard-agent-resume (switchboard-session-agents s))
               was))))

(defun switchboard--agent-resumed (s a)
  "A, which needed you, runs again; once no agent needs you, so does S."
  (let ((resume (switchboard-agent-resume a)))
    (switchboard--change-agent s a :status 'running :resume nil)
    (when (and (eq (switchboard-session-status s) 'waiting)
               (not (cl-find 'waiting (switchboard-session-agents s)
                             :key #'switchboard-agent-status)))
      (setf (switchboard-session-detail s) nil)
      (switchboard--set s (or resume 'working)))))

(defun switchboard--reconcile-agents (s payload)
  "Match S's subagents to the background work a Stop PAYLOAD lists.
Agents it lists that S missed are added; running ones it doesn't list
are done, since a foreground agent always ends before its turn does.
Return how many still run."
  (let ((tasks (alist-get 'background_tasks payload 'none)))
    (unless (eq tasks 'none)            ; Claude Code before background_tasks
      (let (seen)
        (dolist (task (append tasks nil))
          (when (equal (alist-get 'type task) "subagent")
            (let* ((id (alist-get 'id task))
                   (desc (alist-get 'description task))
                   (a (or (cl-find-if (lambda (a)
                                        (and (switchboard--agent-live-p a)
                                             (or (equal (switchboard-agent-id a) id)
                                                 (and desc (equal (switchboard-agent-description a)
                                                                  desc)))))
                                      (switchboard-session-agents s))
                          (switchboard--agent s id (alist-get 'agent_type task)))))
              (push (switchboard--change-agent
                     s a :background t
                     :description (or (switchboard-agent-description a) desc))
                    seen))))
        (switchboard--end-agents s (lambda (a) (not (memq a seen))))))
    (remhash (switchboard-session-id s) switchboard--pending-agents)
    (switchboard--live-agents s)))

(defun switchboard--prune-agents ()
  "Drop subagents that finished `switchboard--agent-linger' seconds ago.
Return non-nil if any were."
  (let ((cutoff (- (float-time) switchboard--agent-linger))
        pruned)
    (dolist (s switchboard--sessions)
      (let ((agents (cl-remove-if (lambda (a) (and (switchboard-agent-end a)
                                                   (< (switchboard-agent-end a) cutoff)))
                                  (switchboard-session-agents s))))
        ;; `cl-remove-if' hands back the same list when it drops nothing.
        (unless (eq agents (switchboard-session-agents s))
          (setf (switchboard-session-agents s) agents
                pruned t))))
    pruned))

(defun switchboard--finish-turn (s status)
  (setf (switchboard-session-unread s) (and (not (switchboard--nested-p s))
                                            (not (switchboard--watching-p s))))
  (switchboard--set s status))

(defvar switchboard--codex-hooked (make-hash-table :test 'equal)
  "Ids of Codex sessions whose hooks have reported, so Codex trusts them.")

(defun switchboard--codex-untrusted-p (s)
  "Non-nil if S is a Codex session whose hooks haven't reported."
  (and (eq (switchboard-session-harness s) 'codex)
       (not (gethash (switchboard-session-id s) switchboard--codex-hooked))))

(defvar switchboard--codex-turns (make-hash-table :test 'equal)
  "Session id to the Codex turn its last prompt started.")

(defvar switchboard--codex-sizes (make-hash-table :test 'equal)
  "Rollout to its size when last read for errors.")

(defvar switchboard--codex-watch-timer nil)

(defun switchboard--codex-turn-error (rollout turn)
  "Why TURN failed, from Codex's ROLLOUT; nil if it hasn't, or hasn't ended."
  (switchboard--with-file-tail rollout
    (catch 'done
      (while (search-backward "\"type\":\"task_complete\"" nil t)
        (let ((payload (alist-get 'payload (switchboard--line-json))))
          (when (equal (alist-get 'type payload) "task_complete")
            (throw 'done (and (equal (alist-get 'turn_id payload) turn)
                              (when-let* ((e (alist-get 'error payload)))
                                (or (alist-get 'message e) "API error"))))))
        (beginning-of-line))
      nil)))

(defun switchboard--codex-check-errors ()
  "Mark Codex sessions whose turn failed.  Return non-nil if any still runs."
  (let (running)
    (dolist (s switchboard--sessions running)
      (when-let* (((eq (switchboard-session-harness s) 'codex))
                  ((eq (switchboard-session-status s) 'working))
                  (turn (gethash (switchboard-session-id s) switchboard--codex-turns))
                  (rollout (switchboard-session-transcript s)))
        (let ((size (file-attribute-size (file-attributes rollout))))
          (unless (eql size (gethash rollout switchboard--codex-sizes))
            (puthash rollout size switchboard--codex-sizes)
            (when-let* ((why (switchboard--codex-turn-error rollout turn)))
              (setf (switchboard-session-detail s) why)
              (switchboard--finish-turn s 'error))))
        (when (eq (switchboard-session-status s) 'working)
          (setq running t))))))

(defun switchboard--codex-watch-tick ()
  (unless (switchboard--codex-check-errors)
    (cancel-timer switchboard--codex-watch-timer)
    (setq switchboard--codex-watch-timer nil)))

(defun switchboard--codex-watch-errors (s payload)
  "Watch the turn PAYLOAD, a prompt S was sent, starts."
  (puthash (switchboard-session-id s) (alist-get 'turn_id payload) switchboard--codex-turns)
  (unless switchboard--codex-watch-timer
    (setq switchboard--codex-watch-timer
          (run-at-time 2 2 #'switchboard--codex-watch-tick))))

;;;###autoload
(defun switchboard-hook (id event &optional file)
  "Record EVENT for session ID; FILE holds its JSON payload.
Called by switchboard-hook.sh through emacsclient."
  (let* ((payload (switchboard--read-payload file))
         (conversation (alist-get 'session_id payload))
         ;; The conversation's id first: SWITCHBOARD_ID can belong to
         ;; another session.  Claude Code's daemon inherits the env of the
         ;; session that started it, and so does every session it runs
         ;; in the background, forked from whichever terminal sent it.
         (named (switchboard--find id))
         (s (or (switchboard--find-conversation conversation)
                ;; Only Claude Code forks; looking for one runs ps.
                (and (or (null named) (eq (switchboard-session-harness named) 'claude))
                     (switchboard--adopt-fork conversation))
                named))
         ;; Set when a subagent, not the main agent, sent EVENT.
         (agent-id (alist-get 'agent_id payload)))
    ;; A paused session's process may still report the turn it was cut off in.
    (when (and s (not (eq (switchboard-session-status s) 'paused)))
      (switchboard--note-cwd s (alist-get 'cwd payload))
      (switchboard--heard-from s)
      (when (and (eq (switchboard-session-harness s) 'codex) (not (equal event "notify")))
        (puthash (switchboard-session-id s) t switchboard--codex-hooked)
        ;; Hooks you trust mid-session never sent that session's SessionStart.
        (when (and conversation (not (switchboard-session-resume-id s)))
          (setf (switchboard-session-resume-id s) conversation)
          (switchboard--save-soon)))
      (pcase event
        ("SessionStart"
         ;; Compacting keeps the conversation and its background agents,
         ;; and so does Pi reloading its extensions.
         (unless (member (alist-get 'source payload) '("compact" "reload"))
           (switchboard--clear-agents s))
         (setf (switchboard-session-resume-id s) (alist-get 'session_id payload))
         (switchboard--update-git s)
         (switchboard--update-tokens s payload)
         (switchboard--save-soon))
        ("UserPromptSubmit"
         (unless (switchboard-session-task s)
           (setf (switchboard-session-task s) (alist-get 'prompt payload))
           (switchboard--save-soon))
         (setf (switchboard-session-detail s) nil)
         (switchboard--update-tokens s payload)
         (switchboard--set s 'working)
         (when (eq (switchboard-session-harness s) 'codex)
           (switchboard--codex-watch-errors s payload)))
        ((or "PreToolUse" "PostToolUse" "PostToolUseFailure")
         (when (equal event "PostToolUse")
           ;; Not a subagent's: one can have a worktree of its own.
           (unless agent-id
             (switchboard--follow-tool s (alist-get 'tool_input payload)))
           (switchboard--update-git-soon s))
         (if agent-id
             ;; A subagent's tool call: it shows on the agent, not on S,
             ;; which may well have ended its turn.
             (let ((a (switchboard--agent s agent-id (alist-get 'agent_type payload))))
               (when (equal event "PreToolUse")
                 (setq a (switchboard--change-agent s a :tool (alist-get 'tool_name payload))))
               (when (eq (switchboard-agent-status a) 'waiting)
                 (switchboard--agent-resumed s a))
               (switchboard--schedule-render))
           (when (and (equal event "PreToolUse")
                      (let ((tool (or (alist-get 'tool_name payload) "")))
                        (or (member tool '("Agent" "Task"))
                            (string-suffix-p "spawn_agent" tool))))
             (switchboard--expect-agent s (alist-get 'tool_input payload)))
           ;; The main agent running a tool, here Codex polling wait_agent,
           ;; doesn't answer a prompt one of its agents is waiting on.
           (unless (and (eq (switchboard-session-status s) 'waiting)
                        (cl-find 'waiting (switchboard-session-agents s)
                                 :key #'switchboard-agent-status))
             (when (eq (switchboard-session-status s) 'waiting)
               (setf (switchboard-session-detail s) nil))
             (switchboard--set s 'working))))
        ("PermissionRequest"
         (let* ((input (alist-get 'tool_input payload))
                (what (format "%s: %s" (alist-get 'tool_name payload)
                              (or (alist-get 'command input) (alist-get 'file_path input)
                                  (alist-get 'url input) ""))))
           (setf (switchboard-session-detail s)
                 (if agent-id
                     (let ((a (switchboard--agent s agent-id (alist-get 'agent_type payload))))
                       (switchboard--agent-blocked s a)
                       (format "%s · %s" (switchboard--agent-name a) what))
                   what)))
         (switchboard--set s 'waiting))
        ("SubagentStart"
         (let ((a (switchboard--agent s agent-id (alist-get 'agent_type payload))))
           ;; Pi's extension says what it's for; Claude Code's Agent call did.
           (when-let* ((desc (alist-get 'description payload)))
             (unless (switchboard-agent-description a)
               (setq a (switchboard--change-agent s a :description desc))))
           ;; Codex's agents all outlive the turn that spawned them, even
           ;; one you interrupt.
           (when (or (alist-get 'background payload)
                     (eq (switchboard-session-harness s) 'codex))
             (switchboard--change-agent s a :background t)))
         (switchboard--schedule-render))
        ("SubagentStop"
         (when-let* ((a (cl-find-if (lambda (a) (and (equal (switchboard-agent-id a) agent-id)
                                                     (eq (switchboard-agent-status a) 'waiting)))
                                    (switchboard-session-agents s))))
           (switchboard--agent-resumed s a))
         (switchboard--end-agents s (lambda (a) (equal (switchboard-agent-id a) agent-id)))
         (switchboard--update-git-soon s)
         ;; The last background agent is done: the main agent picks up
         ;; its results in a turn of its own.  Codex's waits for your next
         ;; prompt instead.
         (cond ((not (and (eq (switchboard-session-status s) 'agents)
                          (zerop (switchboard--live-agents s))
                          ;; Claude Code ends agents of its own after a turn.
                          ;; If S is waiting on a helper, nothing changed.
                          (zerop (switchboard--live-helpers s))))
                (switchboard--schedule-render))
               ((eq (switchboard-session-harness s) 'codex)
                (switchboard--finish-turn s 'ready))
               (t (switchboard--set s 'working))))
        ("Stop"
         (switchboard--update-git s)
         (switchboard--update-tokens s payload)
         (let ((live (switchboard--reconcile-agents s payload))
               (blocked (cl-remove 'waiting (switchboard-session-agents s)
                                   :key #'switchboard-agent-status :test-not #'eq)))
           ;; An agent still needs you, and S waits on it once you answer.
           (if blocked
               (dolist (a blocked) (switchboard--change-agent s a :resume 'agents))
             (setf (switchboard-session-detail s) nil)
             (if (> (+ live (switchboard--live-helpers s)) 0)
                 (switchboard--set s 'agents)
               (switchboard--finish-turn s 'ready)))))
        ("StopFailure"
         (setf (switchboard-session-detail s)
               (let ((e (or (alist-get 'error payload) (alist-get 'error_type payload)
                            (alist-get 'message payload))))
                 (if (stringp e) e "API error")))
         (switchboard--finish-turn s 'error))
        ((or "Aborted" "Interrupt")     ; Pi, Codex: you interrupted it
         (when (memq (switchboard-session-status s) '(working waiting))
           (switchboard--stop-turn s)))
        ("SessionInfo"                  ; Pi: its name changed
         (switchboard--update-tokens s payload)
         (switchboard--schedule-render))
        ("notify"                       ; Codex: a turn finished
         ;; Stop says the same, and knows about agents still running.
         (when-let* (((switchboard--codex-untrusted-p s))
                     (thread (alist-get 'thread-id payload))
                     (rollout (switchboard--codex-main-rollout thread)))
           (setf (switchboard-session-resume-id s) thread)
           (switchboard--update-tokens s `((transcript_path . ,rollout)))
           (switchboard--save-soon)
           (setf (switchboard-session-detail s) nil)
           (switchboard--finish-turn s 'ready)
           (message "Switchboard: %s reports little until you trust its hooks: run /hooks in it"
                    (switchboard--title s)))))))
  nil)

;; Claude Code has no event for an interrupt, and Codex without its hooks has
;; none for a turn starting, so watch what goes to the terminal. These are ghostel internals: every key
;; ends up in one of them, whichever keymap or evil state sent it.
(defun switchboard--note-key (key-name &rest _)
  (switchboard--note-input (pcase key-name ("escape" 'escape) ("return" 'return))))

(defun switchboard--note-string (string &rest _)
  ;; Ctrl-C interrupts a turn just like ESC.
  (switchboard--note-input (pcase string ((or "\e" "\x03") 'escape) ("\r" 'return))))

(defun switchboard--stop-turn (s)
  "You interrupted S's turn, which takes its foreground agents with it.
So too any agent waiting on a prompt: under Codex, ESC aborts its turn
and no SubagentStop follows."
  (switchboard--end-agents s (lambda (a) (or (not (switchboard-agent-background a))
                                             (eq (switchboard-agent-status a) 'waiting))))
  (switchboard--set s 'stopped))

(defun switchboard--note-input (key)
  (when-let* ((s switchboard--session))
    (setf (switchboard-session-last-input s) (float-time))
    (let ((status (switchboard-session-status s)))
      (cond ((and (eq key 'escape) (memq status '(working waiting)))
             (switchboard--stop-turn s))
            ((and (eq key 'return) (switchboard--codex-untrusted-p s)
                  (memq status '(ready stopped error)))
             (switchboard--set s 'working))))))

(defun switchboard--on-exit (buf event)
  ;; Killing the buffer (x) doesn't get here, ghostel only calls this for
  ;; a live one; a clean exit is /exit or Ctrl-D, so only a failure notifies.
  (when-let* ((s (buffer-local-value 'switchboard--session buf))
              ((not (eq (switchboard-session-status s) 'paused))))
    (let ((switchboard-notify (if (string-prefix-p "finished" event)
                                  (remq 'exited switchboard-notify)
                                switchboard-notify)))
      (unless (string-prefix-p "finished" event)
        (setf (switchboard-session-detail s) (string-trim event)))
      (switchboard--clear-agents s)
      (switchboard--stop-helpers s)
      (switchboard--set s 'exited)))
  ;; A drawer whose shell exited closes its split.
  (when (buffer-local-value 'switchboard--drawer-of buf)
    (dolist (w (get-buffer-window-list buf nil t))
      (ignore-errors (delete-window w)))))

(with-eval-after-load 'ghostel
  (advice-add 'ghostel--send-encoded :before #'switchboard--note-key)
  (advice-add 'ghostel--send-string :before #'switchboard--note-string)
  (add-hook 'ghostel-exit-functions #'switchboard--on-exit))

(defun switchboard--mark-seen (&rest _)
  "Clear the unread flag of the session in the selected window."
  (when-let* ((s (buffer-local-value 'switchboard--session (window-buffer (selected-window)))))
    (when (switchboard-session-unread s)
      (setf (switchboard-session-unread s) nil)
      (switchboard--schedule-render))))

(defun switchboard--on-select (&rest _)
  "Redraw so the headers and the list's selection show where focus is."
  (when switchboard--sessions (switchboard--schedule-render)))

(add-hook 'window-selection-change-functions #'switchboard--mark-seen)
(add-hook 'window-selection-change-functions #'switchboard--on-select)
(defun switchboard--on-resize (_frame)
  (when switchboard--sessions (switchboard--schedule-render)))

(add-hook 'window-size-change-functions #'switchboard--on-resize)
(add-hook 'window-buffer-change-functions #'switchboard--mark-seen)


;;; Saving

(defcustom switchboard-save-file
  (expand-file-name (locate-user-emacs-file "switchboard/sessions.eld"))
  "Where the session list is saved between Emacs runs."
  :type 'file)

(defconst switchboard--saved-slots
  '(id name title named harness root dir branch task resume-id transcript tokens pr
    seen auto-fix cwd reported worktree)
  "The session fields worth keeping; status and buffers are not.")

(defvar switchboard--save-timer nil)

(defun switchboard--save ()
  "Write the session list to `switchboard-save-file'."
  (setq switchboard--save-timer nil)
  (make-directory (file-name-directory switchboard-save-file) t)
  (with-temp-file switchboard-save-file
    (let ((print-length nil) (print-level nil))
      (prin1 (mapcar #'switchboard--plist
                     (cl-remove-if #'switchboard--nested-p switchboard--sessions))
             (current-buffer)))))

(defun switchboard--plist (s)
  "S's `switchboard--saved-slots' as a plist, which makes it again."
  (mapcan (lambda (slot)
            (list (intern (format ":%s" slot))
                  (cl-struct-slot-value 'switchboard-session slot s)))
          switchboard--saved-slots))

(defvar switchboard--recent nil
  "The last sessions you killed, newest first: their plists, with :closed.")

(defconst switchboard--recent-max 10)

(with-eval-after-load 'savehist
  (add-to-list 'savehist-additional-variables 'switchboard--recent))

(defun switchboard--remember-closed (s)
  (setq switchboard--recent
        (seq-take (cons (append (list :closed (float-time)) (switchboard--plist s))
                        (cl-remove (switchboard-session-id s) switchboard--recent
                                   :key (lambda (e) (plist-get e :id)) :test #'equal))
                  switchboard--recent-max)))

(defun switchboard--save-soon ()
  (unless switchboard--save-timer
    (setq switchboard--save-timer (run-with-idle-timer 1 nil #'switchboard--save))))

(add-hook 'kill-emacs-hook (lambda () (when switchboard--sessions (switchboard--save))))

(defun switchboard--sanitize (s)
  "Drop saved values of S's that can't be right: a session saved while its
record was misread holds one slot's value in another."
  (unless (and (listp (switchboard-session-seen s))
               (cl-evenp (length (switchboard-session-seen s))))
    (setf (switchboard-session-seen s) nil))
  (unless (memq (switchboard-session-auto-fix s) '(nil on off))
    (setf (switchboard-session-auto-fix s) nil))
  (unless (or (null (switchboard-session-pr s)) (plist-get (switchboard-session-pr s) :number))
    (setf (switchboard-session-pr s) nil))
  (unless (or (null (switchboard-session-cwd s)) (stringp (switchboard-session-cwd s)))
    (setf (switchboard-session-cwd s) nil)))

(defun switchboard--load ()
  "Add saved sessions that aren't already listed, as EXITED.
Return the ones added.  Sessions whose directory is gone are dropped."
  (when (file-readable-p switchboard-save-file)
    (let ((saved (with-temp-buffer
                   (insert-file-contents switchboard-save-file)
                   (ignore-errors (read (current-buffer)))))
          added)
      (dolist (plist saved)
        (let ((s (apply #'switchboard--session-create :status 'exited plist)))
          (switchboard--sanitize s)
          (cond ((switchboard--find (switchboard-session-id s)))
                ((not (file-directory-p (switchboard-session-dir s)))
                 (message "Switchboard: dropping %s, %s is gone" (switchboard--title s)
                          (switchboard-session-dir s)))
                (t (push s added)))))
      (setq added (nreverse added)
            switchboard--sessions (append switchboard--sessions added))
      ;; Their notifications from the last run may still be up: opening
      ;; one clears its own.
      (dolist (s added)
        (cl-pushnew (switchboard-session-id s) switchboard--notified :test #'equal))
      added)))

;;;###autoload
(defun switchboard-resume-all ()
  "Restore saved sessions, then restart every exited one.
Each continues its conversation, or if it never reported one, the
folder's latest."
  (interactive)
  (switchboard--load)
  (let ((exited (cl-remove-if-not (lambda (s) (eq (switchboard-session-status s) 'exited))
                                  switchboard--sessions)))
    (if (not exited)
        (message "No exited sessions to resume")
      (switchboard--display-sidebar)
      ;; One that can't resume doesn't keep the rest from it.
      (let ((resumed 0) problems)
        (dolist (s exited)
          (condition-case err
              (progn (switchboard-resume s) (cl-incf resumed))
            (user-error (push (error-message-string err) problems))))
        (message "Resumed %d session%s%s" resumed (if (= resumed 1) "" "s")
                 (mapconcat (lambda (p) (concat "\n" p)) (nreverse problems) ""))))))


;;; Helpers
;;
;; Agents started by other agents through bin/sb.  Each is an ordinary
;; session, so hooks, notifications and its terminal work as usual, with
;; `parent' set to the id of the one that started it.  The list draws it under
;; that session instead of in a group.  They aren't saved: their processes end
;; with Emacs, and a worktree left behind is for `switchboard-prune-worktrees'.

(defconst switchboard--helper-max-depth 2
  "How many levels of helpers a top-level session can have under it.")

(defconst switchboard--helper-max 10
  "How many helpers a whole tree can have running at once.")

(defconst switchboard--helper-report-max 2000
  "Longest report typed into a parent's terminal; `sb read' has the rest.")

(defconst switchboard--helper-input-grace 5
  "Seconds a parent's terminal must have had no keys before a report is typed.
Pasting into it submits whatever you were in the middle of typing.")

(defconst switchboard--sb-directory
  (expand-file-name "bin" (file-name-directory switchboard--hook-script))
  "The folder holding `sb', put on each session's PATH.")

(defvar switchboard--helper-results (make-hash-table :test 'equal)
  "\"PARENT-ID/NAME\" to (STATUS REPORT SCREEN) for helpers since removed.")

(defun switchboard--helper-p (s) (and (switchboard-session-parent s) t))

(defun switchboard--helper-elsewhere (h)
  "The name of H's project, if it isn't its parent's."
  (when-let* ((parent (switchboard--parent h))
              ((not (equal (file-name-as-directory (expand-file-name (switchboard-session-root h)))
                           (file-name-as-directory
                            (expand-file-name (switchboard-session-root parent)))))))
    (switchboard--project h)))

(defun switchboard--nested-p (s)
  "Non-nil if S is drawn under its parent: a helper in its parent's project.
One started in another project is a session of that project's, listed
in its group, though its parent can still steer it with sb."
  (and (switchboard--helper-p s) (not (switchboard--helper-elsewhere s))))

(defun switchboard--parent (s)
  (and (switchboard-session-parent s) (switchboard--find (switchboard-session-parent s))))

(defun switchboard--helpers (s)
  "The helpers S started itself."
  (let ((id (switchboard-session-id s)))
    (cl-remove-if-not (lambda (h) (equal (switchboard-session-parent h) id))
                      switchboard--sessions)))

(defun switchboard--descendants (s)
  "S's helpers, each followed by its own."
  (mapcan (lambda (h) (cons h (switchboard--descendants h))) (switchboard--helpers s)))

(defun switchboard--nested-helpers (s)
  "The helpers drawn under S: those in its project."
  (cl-remove-if-not #'switchboard--nested-p (switchboard--helpers s)))

(defun switchboard--nested-descendants (s)
  "What's drawn under S: its nested helpers, each followed by its own."
  (mapcan (lambda (h) (cons h (switchboard--nested-descendants h)))
          (switchboard--nested-helpers s)))

(defun switchboard--tree-root (s)
  (let ((parent (switchboard--parent s)))
    (if parent (switchboard--tree-root parent) s)))

(defun switchboard--helper-depth (s)
  "0 for a top-level session, 1 for its helpers, and so on."
  (let ((parent (switchboard--parent s)))
    (if parent (1+ (switchboard--helper-depth parent)) 0)))

(defun switchboard--helper-finished-p (h)
  "Non-nil if H is done with its task.  STOPPED isn't: you stopped it, to
take it somewhere else, and it shouldn't be cleaned up under you."
  (memq (switchboard-session-status h) '(ready error exited)))

(defun switchboard--live-helpers (s)
  (cl-count-if-not #'switchboard--helper-finished-p (switchboard--descendants s)))

(defun switchboard--helper-needing-you (s)
  "The first of S's helpers waiting on a prompt to you."
  (cl-find 'waiting (switchboard--nested-descendants s) :key #'switchboard-session-status))

(defun switchboard--helpers-key (s)
  "What S's row shows of its helpers, for a cache key: they're sessions of
their own, so a copy of S doesn't change when they do."
  (mapcar (lambda (h) (list (switchboard-session-status h) (switchboard-session-detail h)))
          (switchboard--nested-descendants s)))

(defun switchboard--bar-agents (s)
  "S's helpers and subagents as subagents, in the order the bar draws them."
  (cl-stable-sort
   (append (mapcar (lambda (h)
                     (switchboard--agent-create
                      :id (switchboard-session-id h)
                      :status (cond ((eq (switchboard-session-status h) 'waiting) 'waiting)
                                    ((switchboard--helper-finished-p h) 'done)
                                    (t 'running))))
                   (switchboard--nested-descendants s))
           (copy-sequence (switchboard-session-agents s)))
   #'< :key (lambda (a) (pcase (switchboard-agent-status a)
                          ('waiting 0) ('running 1) (_ 2)))))

(defun switchboard--listed-helpers (sessions)
  "The helpers with a line of their own under SESSIONS."
  (mapcan (lambda (s) (and (switchboard--agents-expanded-p s) (switchboard--nested-descendants s)))
          (copy-sequence sessions)))

;;;; Telling the parent

(defun switchboard--helper-report-text (h)
  "What H's parent gets told now that H is done."
  (let* ((name (switchboard--title h))
         (report (switchboard-session-report h))
         (long (and report (> (length report) switchboard--helper-report-max)))
         (status (pcase (switchboard-session-status h)
                   ('error "error") ('exited "exited") (_ "finished")))
         (branch (and (switchboard-session-worktree h) (switchboard-session-branch h))))
    (format "<sb from=%S status=%S%s>%s</sb>"
            name status
            (if branch (format " branch=%S" branch) "")
            (cond (long (concat (substring report 0 switchboard--helper-report-max)
                                (format "\n[cut short; the rest is in: sb read %s]" name)))
                  (report)
                  ((and (eq (switchboard-session-status h) 'error)
                        (switchboard-session-detail h)))
                  (t (format "No report; see: sb read %s" name))))))

(defun switchboard--helper-told (h)
  "H's parent has its result: start the clock on cleaning it up."
  (setf (switchboard-session-pending h) nil
        (switchboard-session-told h) (float-time))
  (run-at-time (1+ switchboard--agent-linger) nil #'switchboard--prune-helpers))

(defun switchboard--deliver-reports (s)
  "Type the results of S's finished helpers into S, if it's free to take them."
  (when (and (memq (switchboard-session-status s) '(ready agents))
             (buffer-live-p (switchboard-session-buffer s)))
    (let ((pending (cl-remove-if-not #'switchboard-session-pending (switchboard--helpers s)))
          (quiet (- (float-time) (or (switchboard-session-last-input s) 0))))
      (cond
       ((null pending)
        ;; Its last helper's result was read with `sb wait': nothing will wake it.
        (when (and (eq (switchboard-session-status s) 'agents)
                   (zerop (switchboard--live-agents s))
                   (zerop (switchboard--live-helpers s)))
          (switchboard--finish-turn s 'ready)))
       ((< quiet switchboard--helper-input-grace)
        (run-at-time (- switchboard--helper-input-grace quiet -0.1) nil
                     #'switchboard--deliver-reports s))
       (t
        (switchboard--send s (mapconcat #'switchboard--helper-report-text pending "\n"))
        (mapc #'switchboard--helper-told pending))))))

(defun switchboard--helpers-status-changed (s)
  "S moved to a new status: settle what that means for helpers and parents."
  (when (switchboard--helper-p s)
    (if (switchboard--helper-finished-p s)
        (unless (switchboard-session-told s)
          (setf (switchboard-session-pending s) t))
      ;; Back at work, so whatever it reported is out of date.
      (setf (switchboard-session-pending s) nil
            (switchboard-session-told s) nil
            (switchboard-session-held s) nil))
    (when-let* ((parent (switchboard--parent s)))
      (switchboard--deliver-reports parent)))
  (switchboard--deliver-reports s))

;;;; Cleaning up

(defun switchboard--helper-worktree (h)
  "H's own worktree, if it has one nobody else uses: (DIR . INFO).
INFO is what `switchboard--worktree-info' says, with MERGED also true if
the branch is merged into its parent's."
  (let* ((dir (file-name-as-directory (expand-file-name (switchboard-session-dir h))))
         (own (and (string-prefix-p (expand-file-name switchboard-worktree-directory) dir)
                   (not (cl-find dir (remq h switchboard--sessions)
                                 :key (lambda (o) (file-name-as-directory
                                                   (expand-file-name (switchboard-session-dir o))))
                                 :test #'equal))))
         (info (and own (file-directory-p dir) (switchboard--worktree-info dir)))
         (parent (switchboard--parent h)))
    (when info
      (when (and parent (not (nth 2 info)) (nth 1 info)
                 (switchboard--git (switchboard--work-dir parent)
                                   "merge-base" "--is-ancestor" (nth 1 info) "HEAD"))
        (setq info (list (nth 0 info) (nth 1 info) t (nth 3 info))))
      (cons dir info))))

(defun switchboard--helper-holds-work-p (h)
  (when-let* ((worktree (switchboard--helper-worktree h)))
    (pcase-let ((`(,_root ,_branch ,merged ,dirty) (cdr worktree)))
      (or dirty (not merged)))))

(defun switchboard--helper-screen (h &optional lines)
  "The last LINES lines of H's terminal, without the blank ones after them."
  (when (buffer-live-p (switchboard-session-buffer h))
    (with-current-buffer (switchboard-session-buffer h)
      ;; From the terminal itself: ghostel only draws a buffer that's on screen.
      (when-let* (((bound-and-true-p ghostel--term))
                  (text (ghostel--copy-all-text ghostel--term)))
        (string-join (last (split-string (string-trim-right text) "\n") (or lines 50))
                     "\n")))))

(defun switchboard--end-process (s)
  "Let S's agent save its conversation and exit, as `switchboard-pause' does."
  (when-let* ((proc (and (buffer-live-p (switchboard-session-buffer s))
                         (get-buffer-process (switchboard-session-buffer s))))
              ((process-live-p proc)))
    (signal-process (or (process-get proc 'ghostel--native-pid) proc) 'SIGTERM)))

(defun switchboard--discard-helper (h)
  "Stop H and its helpers and take them off the list.
Return what became of its worktree, as a sentence, or nil if it had none."
  (mapc #'switchboard--discard-helper (switchboard--helpers h))
  (when-let* ((parent (switchboard-session-parent h)))
    (puthash (format "%s/%s" parent (switchboard--title h))
             (list (switchboard-session-status h) (switchboard-session-report h)
                   (switchboard--helper-screen h 200))
             switchboard--helper-results))
  (let ((worktree (switchboard--helper-worktree h)))
    (dolist (buf (list (switchboard-session-buffer h)
                       (get-buffer (switchboard--drawer-name h "shell"))))
      (when (buffer-live-p buf)
        (let ((kill-buffer-query-functions nil)
              (ghostel-query-before-killing nil))
          (kill-buffer buf))))
    (switchboard--clear-notification h)
    (setq switchboard--sessions (delq h switchboard--sessions))
    (switchboard--schedule-render)
    (when worktree
      (pcase-let ((`(,dir ,root ,branch ,merged ,dirty) worktree))
        (if (and merged (not dirty))
            (progn
              (switchboard--remove-worktree
               (switchboard--title h) dir root branch t
               (lambda (ok)
                 (unless ok
                   (message "Switchboard: couldn't remove %s's worktree, %s"
                            (switchboard--title h) (abbreviate-file-name dir)))))
              (format "Removing its worktree and branch %s." branch))
          (format "Kept its worktree, %s, and branch %s: it has %s."
                  (abbreviate-file-name dir) branch
                  (if dirty "uncommitted changes" "unmerged commits")))))))

(defun switchboard--stop-helpers (s)
  "S is going away, and its helpers go with it.  Those in other projects
stay, as sessions of their own."
  (dolist (h (switchboard--helpers s))
    (if (switchboard--nested-p h)
        (switchboard--discard-helper h)
      (setf (switchboard-session-parent h) nil
            (switchboard-session-keep h) nil
            (switchboard-session-pending h) nil))))

(defun switchboard--prune-helpers ()
  "Clean up helpers whose parent got their result a while ago.
One you're looking at stays until you leave it.  One holding work that
isn't merged yet stays listed, without its process, until it is."
  (let ((cutoff (- (float-time) switchboard--agent-linger)))
    (dolist (h (copy-sequence switchboard--sessions))
      (when (and (switchboard--helper-p h)
                 (switchboard-session-told h)
                 (< (switchboard-session-told h) cutoff)
                 (not (switchboard-session-keep h))
                 (switchboard--helper-finished-p h)
                 (null (switchboard--helpers h)))
        (cond ((switchboard--on-screen-p h)
               (run-at-time 10 nil #'switchboard--prune-helpers))
              ((switchboard--helper-holds-work-p h)
               (setf (switchboard-session-held h) t
                     (switchboard-session-told h) (float-time))
               (switchboard--end-process h)
               (run-at-time (1+ switchboard--agent-linger) nil #'switchboard--prune-helpers)
               (switchboard--schedule-render))
              (t (switchboard--discard-helper h)))))))

;;;; A helper stuck at startup

;; An agent can stop at a prompt before it sends a single event: Claude Code
;; and Codex ask whether to trust a folder they haven't seen, and Codex to
;; review changed hooks.  You'd see that in a terminal on screen, but a helper's
;; isn't, and its row would say WORKING for good.  These are yours to answer.

(defconst switchboard--startup-check 8
  "Seconds between looks at a helper that hasn't reported anything yet.")

(defconst switchboard--startup-checks 60
  "How many looks to take before leaving it alone.")

(defun switchboard--heard-from (s)
  "An event came from S, so it's past startup."
  (setf (switchboard-session-heard s) t)
  (when (switchboard-session-stalled s)
    (setf (switchboard-session-stalled s) nil
          (switchboard-session-detail s) nil)
    (switchboard--set s 'working)))

(defun switchboard--watch-startup (h &optional screen checks)
  "If H's terminal hasn't changed since SCREEN and H hasn't reported, it's
waiting on you.  If it changes after that, you answered."
  (when (and (memq h switchboard--sessions)
             (not (switchboard-session-heard h))
             (< (or checks 0) switchboard--startup-checks)
             (memq (switchboard-session-status h) '(working waiting)))
    (let ((now (switchboard--helper-screen h)))
      (cond ((and (switchboard-session-stalled h) (not (equal now screen)))
             (setf (switchboard-session-stalled h) nil
                   (switchboard-session-detail h) nil)
             (switchboard--set h 'working))
            ((and (not (switchboard-session-stalled h))
                  now (not (string-blank-p now)) (equal now screen))
             (setf (switchboard-session-stalled h) t
                   (switchboard-session-detail h) "Asking something in its terminal")
             (switchboard--set h 'waiting)))
      (run-at-time switchboard--startup-check nil #'switchboard--watch-startup
                   h now (1+ (or checks 0))))))

;;;; Starting one

(defun switchboard--sb-instructions (s)
  "What S's agent is told about `sb', in a line: `sb --skill' has the rest."
  (concat
   "You can run other coding agents as helpers with the sb command; run `sb --skill` to learn how."
   (when (switchboard--helper-p s)
     (format " You are a helper named %s, started by another agent. When you are done, give it your result with `sb report \"...\"`."
             (switchboard--title s)))))

(defun switchboard--helper-start (caller harness name task worktree keep &optional project)
  "Start helper NAME of CALLER, running HARNESS on TASK.  Return the new session.
It works in CALLER's folder, or in PROJECT's main checkout if that's given."
  (let* ((root (or project (switchboard-session-root caller)))
         (work (or project (switchboard--work-dir caller)))
         (handle (format "%s-%04x" name (random #xffff)))
         (place (if worktree
                    (switchboard--add-worktree root handle
                                               (switchboard--git work "rev-parse" "HEAD"))
                  (cons work (switchboard--git work "branch" "--show-current"))))
         (h (switchboard--session-create
             :id handle :name handle :title name :named t
             :harness harness :root root :dir (car place) :branch (cdr place)
             :parent (switchboard-session-id caller) :keep keep)))
    (setq switchboard--sessions (append switchboard--sessions (list h)))
    ;; A task that starts with - would be read as an option.
    (switchboard--spawn h (if (string-prefix-p "-" task) (concat "Task: " task) task))
    (switchboard--update-git h)
    (switchboard--watch-startup h)
    h))

;;;; The sb command

(defun switchboard--known-projects ()
  "Roots of the projects Switchboard has sessions in, then the other known ones."
  (require 'project)
  (delete-dups
   (mapcar (lambda (d) (file-name-as-directory (expand-file-name d)))
           (append (mapcar #'switchboard-session-root switchboard--sessions)
                   (and (fboundp 'projectile-relevant-known-projects)
                        (projectile-relevant-known-projects))
                   (project-known-project-roots)))))

(defun switchboard--sb-project (caller spec)
  "The root of the project SPEC names, for CALLER's `sb run --project'.
SPEC is a folder, relative to CALLER's, or the folder name of a known project."
  (when (string-blank-p spec) (user-error "--project needs a folder or a project's name"))
  (let* ((path-p (string-match-p "\\`[/~.]" spec))
         (dir (if path-p
                  (expand-file-name spec (switchboard--work-dir caller))
                (let ((matches (cl-remove-if-not
                                (lambda (r) (equal (file-name-nondirectory
                                                    (directory-file-name r))
                                                   spec))
                                (switchboard--known-projects))))
                  (when (cdr matches)
                    (user-error "More than one project is called %s; give its folder: %s"
                                spec (mapconcat #'abbreviate-file-name matches ", ")))
                  (or (car matches)
                      (user-error "No project called %s; give its folder, or see: sb projects"
                                  spec))))))
    (unless (file-directory-p dir)
      (user-error "No such folder: %s" (abbreviate-file-name dir)))
    (file-name-as-directory
     (expand-file-name (or (switchboard--git dir "rev-parse" "--show-toplevel") dir)))))

(defun switchboard--sb-projects (caller)
  (let ((own (file-name-as-directory (expand-file-name (switchboard-session-root caller)))))
    (mapconcat (lambda (r)
                 (format "%s  %s%s" (file-name-nondirectory (directory-file-name r))
                         (abbreviate-file-name r) (if (equal r own) "  (yours)" "")))
               (switchboard--known-projects) "\n")))

(defun switchboard--sb-options (args flags)
  "Split ARGS into (OPTIONS . REST).  FLAGS lists the ones that take no value;
any other --option takes the next argument."
  (let (options rest)
    (while args
      (let ((a (pop args)))
        (cond ((member a flags) (push (cons a t) options))
              ((string-prefix-p "--" a)
               (unless args (user-error "%s needs a value" a))
               (push (cons a (pop args)) options))
              (t (push a rest)))))
    (cons options (nreverse rest))))

(defun switchboard--sb-helper (caller name)
  "CALLER's own helper NAME."
  (unless name (user-error "Which helper? See: sb ls"))
  (or (cl-find name (switchboard--helpers caller) :key #'switchboard--title :test #'equal)
      (user-error "You have no helper named %s; see: sb ls" name)))

(defun switchboard--sb-describe (h)
  (format "%s  %s  %s  %s  %s"
          (switchboard--title h) (switchboard-session-harness h)
          (switchboard--label h) (switchboard--age h)
          (concat
           (if (switchboard-session-worktree h)
               (format "worktree on %s%s" (switchboard-session-branch h)
                       (if (switchboard-session-held h) " (unmerged)" ""))
             "shared folder")
           (if-let* ((elsewhere (switchboard--helper-elsewhere h)))
               (format " in %s" elsewhere)
             ""))))

(defun switchboard--sb-run-detached (caller harness task title worktree project)
  "Start a top-level session for CALLER's `sb run --detach': yours, as if
you had started it, with no parent to report to or be steered by.
TITLE, if given, also names its branch and worktree."
  (when (and title (or (cl-find title switchboard--sessions :key #'switchboard--title :test #'equal)
                       (cl-find title switchboard--sessions :key #'switchboard-session-name
                                :test #'equal)))
    (user-error "There is already a session named %s" title))
  (let* ((root (or project (switchboard-session-root caller)))
         (work (or project (switchboard--work-dir caller)))
         (dirty (and worktree
                     (not (string-empty-p (or (switchboard--git work "status" "--porcelain") "")))))
         (s (switchboard--start harness root
                                ;; A task that starts with - would be read as an option.
                                (if (string-prefix-p "-" task) (concat "Task: " task) task)
                                (and worktree (or (switchboard--git work "rev-parse" "HEAD") t))
                                title (and (not worktree) work) t title)))
    (concat (format "Started %s (%s) in %s" (or title (switchboard-session-name s)) harness
                    (abbreviate-file-name (switchboard-session-dir s)))
            (if worktree (format " on branch %s." (switchboard-session-branch s)) ".")
            (if dirty
                "\nIts folder had uncommitted changes this session can't see."
              "")
            "\nIt's a session of its own, listed with "
            (switchboard--project s)
            "'s sessions. It won't report to you, and sb can't reach it.")))

(cl-defun switchboard--sb-run (caller args)
  (pcase-let* ((`(,options . ,rest) (switchboard--sb-options args '("--worktree" "--keep" "--detach")))
               (task (car rest))
               (project (when-let* ((spec (alist-get "--project" options nil nil #'equal)))
                          (switchboard--sb-project caller spec)))
               (agent (or (alist-get "--agent" options nil nil #'equal)
                          (symbol-name (switchboard-session-harness caller))))
               (harness (or (car (member (intern agent) '(claude codex pi)))
                            (user-error "Unknown agent %s; use claude, codex or pi" agent)))
               (root (switchboard--tree-root caller))
               (tree (switchboard--descendants root))
               (name (or (alist-get "--name" options nil nil #'equal)
                         (format "%s-%d" agent (1+ (length tree))))))
    (unless (and task (not (string-blank-p task)) (null (cdr rest)))
      (user-error "Give the task as one quoted argument"))
    (unless (string-match-p "\\`[a-z0-9][a-z0-9-]*\\'" name)
      (user-error "Names use lowercase letters, digits and hyphens: %s" name))
    (unless (executable-find (symbol-name harness))
      (user-error "%s isn't installed" harness))
    (when (alist-get "--detach" options nil nil #'equal)
      (when (alist-get "--keep" options nil nil #'equal)
        (user-error "--keep is for helpers; a detached session stays until the user closes it"))
      (cl-return-from switchboard--sb-run
        (switchboard--sb-run-detached caller harness task
                                      (alist-get "--name" options nil nil #'equal)
                                      (alist-get "--worktree" options nil nil #'equal)
                                      project)))
    (when (>= (switchboard--helper-depth caller) switchboard--helper-max-depth)
      (user-error "Helpers can only go %d levels deep; do this yourself"
                  switchboard--helper-max-depth))
    (when (>= (cl-count-if-not #'switchboard--helper-finished-p tree) switchboard--helper-max)
      (user-error "This tree already has %d helpers running; wait for one to finish"
                  switchboard--helper-max))
    (when (cl-find name (cons root tree) :key #'switchboard--title :test #'equal)
      (user-error "There is already a helper named %s" name))
    (let* ((worktree (alist-get "--worktree" options nil nil #'equal))
           (dirty (and worktree
                       (not (string-empty-p
                             (or (switchboard--git (or project (switchboard--work-dir caller))
                                                   "status" "--porcelain")
                                 "")))))
           ;; In another project it's a session of that project's, so it
           ;; stays until someone closes it.
           (keep (or (alist-get "--keep" options nil nil #'equal)
                     (and project (not (equal project (file-name-as-directory
                                                       (expand-file-name
                                                        (switchboard-session-root caller))))))))
           (h (switchboard--helper-start caller harness name task worktree keep project)))
      (concat (format "Started %s (%s) in %s" name harness
                      (abbreviate-file-name (switchboard-session-dir h)))
              (if worktree (format " on branch %s." (switchboard-session-branch h)) ".")
              (if dirty
                  (if project
                      "\nThat project has uncommitted changes this helper can't see."
                    "\nYour folder has uncommitted changes this helper can't see. Commit them and start it again if it needs them.")
                "")
              "\nIts result will be typed into your session when it finishes."
              (if (switchboard--helper-elsewhere h)
                  (format "\nIt's listed with %s's sessions and stays open after that; close it with: sb stop %s"
                          (switchboard--project h) name)
                "")))))

(defun switchboard--sb-wait (caller name)
  "Return (CODE . TEXT): 3 while CALLER's helper NAME is still going."
  (let ((h (cl-find name (switchboard--helpers caller)
                    :key #'switchboard--title :test #'equal)))
    (cond
     ((and h (switchboard--helper-finished-p h))
      (switchboard--helper-told h)
      (cons 0 (switchboard--helper-report-text h)))
     (h (cons 3 (format "%s is still running: %s" name (switchboard--label h))))
     ((gethash (format "%s/%s" (switchboard-session-id caller) name)
               switchboard--helper-results)
      (cons 0 (format "%s has finished and was cleaned up; see: sb read %s" name name)))
     (t (user-error "You have no helper named %s; see: sb ls" name)))))

(defun switchboard--sb-read (caller args)
  (pcase-let* ((`(,options . ,rest) (switchboard--sb-options args nil))
               (name (car rest))
               (lines (string-to-number (or (alist-get "--lines" options nil nil #'equal) "50")))
               (h (cl-find name (switchboard--helpers caller)
                           :key #'switchboard--title :test #'equal))
               (gone (gethash (format "%s/%s" (switchboard-session-id caller) name)
                              switchboard--helper-results)))
    (cond
     (h (concat (when-let* ((report (switchboard-session-report h)))
                  (format "Its report:\n%s\n\nIts terminal:\n" report))
                (or (switchboard--helper-screen h lines) "")))
     (gone (pcase-let ((`(,_status ,report ,screen) gone))
             (concat (and report (format "Its report:\n%s\n\nIts terminal when it ended:\n" report))
                     (string-join (last (split-string (or screen "") "\n") lines) "\n"))))
     (t (switchboard--sb-helper caller name)))))

(defun switchboard--sb-send (caller name text)
  (let ((h (switchboard--sb-helper caller name)))
    (unless (and text (not (string-blank-p text)))
      (user-error "Give the message as one quoted argument"))
    (pcase (switchboard-session-status h)
      ('waiting (user-error "%s is waiting on a permission prompt, which only the user can answer" name))
      ((or 'exited 'paused) (user-error "%s isn't running" name)))
    (switchboard--send h text)
    (format "Sent to %s." name)))

(defun switchboard--sb-dispatch (caller command args)
  "Run `sb COMMAND ARGS' for session CALLER.  Return TEXT, or (CODE . TEXT)."
  (pcase command
    ("run" (switchboard--sb-run caller args))
    ("projects" (switchboard--sb-projects caller))
    ("ls" (if-let* ((helpers (switchboard--helpers caller)))
              (mapconcat #'switchboard--sb-describe helpers "\n")
            "You have no helpers."))
    ("read" (switchboard--sb-read caller args))
    ("send" (switchboard--sb-send caller (car args) (cadr args)))
    ("wait" (switchboard--sb-wait caller (cadr (switchboard--sb-options args nil))))
    ("stop" (let* ((h (switchboard--sb-helper caller (car args)))
                   (worktree (switchboard--discard-helper h)))
              (concat (format "Stopped %s." (car args)) (and worktree (concat " " worktree)))))
    ("keep" (setf (switchboard-session-keep (switchboard--sb-helper caller (car args))) t)
     (format "Keeping %s until you run: sb release %s" (car args) (car args)))
    ("release" (setf (switchboard-session-keep (switchboard--sb-helper caller (car args))) nil)
     (run-at-time (1+ switchboard--agent-linger) nil #'switchboard--prune-helpers)
     (format "%s will be cleaned up when it's done." (car args)))
    ("report"
     (unless (switchboard--helper-p caller)
       (user-error "Only a helper can report; you weren't started with sb run"))
     (unless (and (car args) (not (string-blank-p (car args))))
       (user-error "Give the result as one quoted argument"))
     (setf (switchboard-session-report caller) (car args))
     "Reported. It reaches your parent when this turn ends.")
    (_ (user-error "Unknown command %s; see: sb --skill" command))))

;;;###autoload
(defun switchboard-sb (id args-file reply-file)
  "Handle one run of bin/sb from session ID.
ARGS-FILE holds its arguments as strings; this writes its exit code and
output to REPLY-FILE.  They come through files so that nothing an agent
passes is ever part of an expression Emacs evaluates."
  (let* ((args (with-temp-buffer
                 (insert-file-contents args-file)
                 (let (forms form)
                   (while (setq form (ignore-errors (read (current-buffer))))
                     (push form forms))
                   (nreverse forms))))
         (result (condition-case err
                     (let ((caller (or (switchboard--find id)
                                       (user-error "This session is no longer in Switchboard"))))
                       (unless (cl-every #'stringp args)
                         (user-error "Couldn't read the arguments"))
                       (switchboard--sb-dispatch caller (car args) (cdr args)))
                   (error (cons 1 (error-message-string err)))))
         (result (if (consp result) result (cons 0 result)))
         (coding-system-for-write 'utf-8))
    ;; Written beside it and renamed, so sb never reads half of it.
    (let ((partial (concat reply-file ".partial")))
      (with-temp-file partial
        (insert (format "%d\n%s\n" (car result) (cdr result))))
      (rename-file partial reply-file t))
    nil))

(defvar switchboard--sb-timer nil)

(defun switchboard--sb-spool ()
  "The folder bin/sb leaves requests in, private to you."
  (let ((dir (expand-file-name (locate-user-emacs-file "switchboard/sb/"))))
    (unless (file-directory-p dir)
      (make-directory dir t)
      (set-file-modes dir #o700))
    (directory-file-name dir)))

(defun switchboard--sb-poll ()
  "Answer the requests waiting in the spool, or stop looking once there
are no sessions to ask."
  (if (null switchboard--sessions)
      (progn (cancel-timer switchboard--sb-timer)
             (setq switchboard--sb-timer nil))
    (dolist (request (directory-files (switchboard--sb-spool) t "--[^.]+\\.req\\'"))
      (let* ((base (file-name-sans-extension request))
             (working (concat base ".working"))
             (id (car (split-string (file-name-nondirectory base) "--"))))
        ;; Moved first: running it can take long enough for the next tick.
        (when (ignore-errors (rename-file request working) t)
          (unwind-protect (switchboard-sb id working (concat base ".reply"))
            (ignore-errors (delete-file working))))))))

(defun switchboard--sb-listen ()
  (unless switchboard--sb-timer
    (setq switchboard--sb-timer (run-with-timer 0.3 0.3 #'switchboard--sb-poll))))

;;; The list

(defvar switchboard--group 'project
  "Group the list by `project', `stage' (whose move it is) or `status'.")
(defvar switchboard--folded nil "Group keys that are folded.")
(defvar switchboard--filter nil "Only list sessions matching this string.")
(defvar switchboard--render-timer nil)
(defvar switchboard--tick-timer nil)

(defconst switchboard--status-order
  '(waiting error failing changes conflicts stopped unread review approved committed working agents
    pending open draft ready merged closed paused exited))
(defconst switchboard--status-titles
  '((waiting . "Needs you") (error . "Errored") (failing . "Checks failed")
    (changes . "Changes requested") (conflicts . "Conflicts") (stopped . "Stopped")
    (unread . "Finished") (review . "To review") (approved . "Approved") (committed . "Committed, no pull request")
    (working . "Working") (agents . "Waiting on agents") (pending . "Checks running")
    (open . "Pull request open") (draft . "Draft pull request") (ready . "Ready")
    (merged . "Merged") (closed . "Closed") (paused . "Paused") (exited . "Exited")))

(defconst switchboard--stages
  '((yours . "Yours") (theirs . "Waiting on others") (agent . "Agent's turn")
    (idle . "Idle") (done . "Done") (off . "Paused or exited"))
  "The groups of the list by stage: whose move it is, in order.")

(defun switchboard--stage-key (s)
  "Whose move it is in S, as a key of `switchboard--stages'."
  (pcase (switchboard--status-key s)
    ((or 'waiting 'error 'stopped 'unread 'failing 'changes 'conflicts 'review 'approved 'committed)
     'yours)
    ((or 'pending 'open 'draft) 'theirs)
    ((or 'working 'agents) 'agent)
    ('ready 'idle)
    ((or 'merged 'closed) 'done)
    (_ 'off)))

(defun switchboard--pr-state (s)
  "The state of S's branch's pull request, nil if none.
One of `open', `draft', `merged' or `closed'."
  (when-let* ((pr (switchboard-session-pr s)))
    (if (and (eq (plist-get pr :state) 'open) (plist-get pr :draft))
        'draft
      (plist-get pr :state))))

(defun switchboard--work-stage (s)
  "How far S's work has got, whatever its agent is doing, or nil.
From its pull request, as `switchboard--pr-stage' says.  Without one,
`committed' if its branch is ahead of its base."
  (let ((stage (switchboard--pr-stage (switchboard-session-pr s) (switchboard--opened s))))
    (cond (stage)
          ((and (switchboard--pr-branch-p (switchboard-session-branch s))
                (> (or (switchboard-session-ahead s) 0) 0))
           'committed))))

(defun switchboard--pr-stage (pr &optional opened)
  "Where pull request PR stands: `merged', `closed', and while it's open,
`review' (others commented since its last push and since you OPENED it),
`failing' (checks), `conflicts', `changes' (requested), `approved',
`pending' (checks running), `draft' or `open', the first that applies."
  (pcase (plist-get pr :state)
    ('merged 'merged)
    ('closed 'closed)
    ('open (cond ((switchboard--new-feedback pr opened) 'review)
                 ((eq (plist-get pr :checks) 'failing) 'failing)
                 ((plist-get pr :conflicts) 'conflicts)
                 ((eq (plist-get pr :review) 'changes) 'changes)
                 ((eq (plist-get pr :review) 'approved) 'approved)
                 ((eq (plist-get pr :checks) 'pending) 'pending)
                 ((plist-get pr :draft) 'draft)
                 (t 'open)))))

(defun switchboard--opened (s)
  "When you last opened S's pull request, in ISO 8601, or nil."
  (plist-get (switchboard-session-seen s) :opened))

(defcustom switchboard-attention '(review failing changes conflicts approved committed merged)
  "Where a finished session's work can stand that makes it yours.
\\[switchboard-next-attention] goes to these after prompts and errors, and
the header counts them."
  :type '(set (const :tag "Its checks failed" failing)
              (const :tag "A reviewer asked for changes" changes)
              (const :tag "It conflicts with its base" conflicts)
              (const :tag "New comments on its pull request" review)
              (const :tag "Approved, to merge" approved)
              (const :tag "Committed, with no pull request" committed)
              (const :tag "Merged, to close" merged)))

(defconst switchboard--attention-order
  '(waiting error review failing changes conflicts unread approved committed merged)
  "What a session can need from you, most urgent first.")

(defun switchboard--attention (s)
  "What S needs from you, as a key of `switchboard--attention-order'.
Nil if nothing: it's busy, or idle with nothing for you to do.  Only a
session whose agent is idle has its work counted."
  (pcase (switchboard-session-status s)
    ('waiting 'waiting)
    ('error 'error)
    ('ready
     (let ((stage (switchboard--work-stage s)))
       (car (sort (delq nil (list (and (memq stage switchboard-attention) stage)
                                  (and (switchboard-session-unread s) 'unread)))
                  :key (lambda (key) (cl-position key switchboard--attention-order))))))))

(defun switchboard--attention-queue ()
  "Sessions that need you, most urgent first, the oldest first within each."
  (let ((rank (lambda (s) (cl-position (switchboard--attention s) switchboard--attention-order))))
    (sort (cl-remove-if-not rank switchboard--sessions)
          (lambda (a b) (let ((ra (funcall rank a)) (rb (funcall rank b)))
                          (if (= ra rb)
                              (< (switchboard-session-changed a) (switchboard-session-changed b))
                            (< ra rb)))))))

(defconst switchboard--wrong '(failing changes conflicts)
  "Work stages where something went wrong, which the banner names.")

(defun switchboard--banner-sessions ()
  "What the banner names: (KIND . SESSIONS).  The sessions that need
you, or if none do, those whose work went wrong in the first way any did."
  (let ((waiting (cl-remove-if-not (lambda (s) (eq (switchboard-session-status s) 'waiting))
                                   switchboard--sessions)))
    (if waiting
        (cons 'waiting waiting)
      (when-let* ((first (cl-find-if (lambda (s) (memq (switchboard--attention s) switchboard--wrong))
                                     (switchboard--attention-queue))))
        (let ((kind (switchboard--attention first)))
          (cons kind (cl-remove-if-not (lambda (s) (eq (switchboard--attention s) kind))
                                       (switchboard--attention-queue))))))))

(defun switchboard--pill-key (s)
  "The header pill S counts under: its status's, unless it's idle and its
work needs you, which goes under `fix', `committed' or `approved'."
  (let ((key (switchboard--status-key s)))
    (pcase key
      ((or 'failing 'changes 'conflicts) 'fix)
      ((or 'pending 'open 'draft) 'pending)
      ('closed 'ready)
      ((or 'ready 'unread)
       (pcase (switchboard--attention s)
         ((or 'failing 'changes 'conflicts) 'fix)
         ((and k (or 'committed 'approved 'review)) k)
         (_ key)))
      (_ key))))

(defun switchboard--work-badge (s)
  "The badge S's row shows for its work, as (TEXT . FACE), or nil.
None when its label already says it, but for the commits' count."
  (pcase (let ((stage (switchboard--work-stage s)))
           (and (or (eq stage 'committed) (not (eq stage (switchboard--shown-status s))))
                stage))
    ('failing '("✗ CI" . switchboard-failing))
    ('pending '("○ CI" . switchboard-pending))
    ('changes '("↺ changes" . switchboard-changes))
    ('conflicts '("≠ conflicts" . switchboard-conflicts))
    ('approved '("✓ approved" . switchboard-approved))
    ('committed (cons (format "↑%d" (switchboard-session-ahead s)) 'switchboard-committed))
    ('review (cons (format "%d new" (length (switchboard--new-feedback
                                             (switchboard-session-pr s) (switchboard--opened s))))
                   'switchboard-review))))

(defun switchboard--shown-status (s)
  "S's status as the list shows it: while it's idle and you've seen its
turn, its work's stage, from `switchboard--work-stage', if it has one; a
turn that needs you still shows.  An exited or paused session keeps its
status, and its label adds the stage, if it's one for you.  A helper
needing you shows on its parent too, which may be collapsed over it."
  (let ((status (switchboard-session-status s)))
    (cond ((and (memq status '(working agents ready)) (switchboard--helper-needing-you s))
           'waiting)
          ((and (eq status 'ready) (not (switchboard-session-unread s)))
           (or (switchboard--work-stage s) status))
          (t status))))

(defun switchboard--status-key (s)
  (if (and (eq (switchboard-session-status s) 'ready) (switchboard-session-unread s))
      'unread
    (switchboard--shown-status s)))

(defun switchboard--face (s)
  (intern (format "switchboard-%s" (switchboard--shown-status s))))

(defun switchboard--agents-count (n)
  (format "%d AGENT%s" n (if (= n 1) "" "S")))

(defconst switchboard--stage-labels
  '((failing . "CHECKS FAILED") (changes . "CHANGES REQUESTED") (conflicts . "CONFLICTS")
    (pending . "CHECKS RUNNING") (approved . "APPROVED") (draft . "DRAFT PR") (open . "PR OPEN")
    (committed . "COMMITTED") (review . "TO REVIEW") (merged . "MERGED") (closed . "PR CLOSED"))
  "What a row's label says for each work stage.")

(defun switchboard--label-parts (s)
  "S's label as ((TEXT . FACE) ...): its status, how many subagents it
has running, and for an exited or paused session whose work stands
somewhere for you (failed, merged...), \" | \" and that too.  Idle with
its work at a stage, it's READY and that stage: READY · DRAFT PR."
  (let* ((agents (+ (switchboard--live-agents s) (switchboard--live-helpers s)))
         (shown (switchboard--shown-status s))
         (stage (switchboard--work-stage s))
         (status (pcase shown
                  ('working "WORKING") ('waiting "NEEDS YOU") ('error "ERROR")
                  ('agents (concat "WAITING ON " (switchboard--agents-count agents)))
                  ('stopped "STOPPED") ('paused "PAUSED") ('exited "EXITED")
                  ((pred (lambda (k) (assq k switchboard--stage-labels)))
                   (alist-get shown switchboard--stage-labels))
                  (_ (if (switchboard-session-unread s) "READY · NEW" "READY")))))
    (append
     (if (and (assq shown switchboard--stage-labels)
              (eq (switchboard-session-status s) 'ready))
         ;; Idle with its work somewhere: READY, then where.
         `(("READY" . switchboard-ready) (" · " . shadow) (,status . ,(switchboard--face s)))
       (list (cons status (switchboard--face s))))
          (append
           (when-let* ((fix (switchboard--fix-label s)))
             `((" · " . shadow) (,fix . switchboard-failing)))
           (if (and (> agents 0) (memq (switchboard-session-status s) '(working waiting stopped)))
               `((" · " . shadow) (,(switchboard--agents-count agents) . switchboard-working))
             (and (memq (switchboard-session-status s) '(exited paused))
                  (memq stage '(failing changes conflicts approved merged))
                  `((" | " . shadow)
                    (,(alist-get stage switchboard--stage-labels)
                     . ,(intern (format "switchboard-%s" stage))))))))))

(defun switchboard--stage-detail (s)
  "What the row says beside its stage: the checks that failed, or how many
new comments there are, and from whom."
  (pcase (switchboard--shown-status s)
    ('failing (string-join (plist-get (switchboard-session-pr s) :failed) ", "))
    ('review (let ((new (switchboard--new-feedback (switchboard-session-pr s)
                                                   (switchboard--opened s))))
               (format "%d new from %s" (length new)
                       (string-join (delete-dups (mapcar #'cdr new)) ", "))))))

(defun switchboard--label (s)
  (mapconcat #'car (switchboard--label-parts s)))

(defun switchboard--draw-label (svg s x y size)
  "Draw S's label from X on baseline Y; return its width."
  (let ((x0 x))
    (pcase-dolist (`(,text . ,face) (switchboard--label-parts s))
      (switchboard--svg-text svg text x y size (switchboard--color face)
                             :font-weight "bold" :letter-spacing "0.06em" :xml:space "preserve")
      (setq x (+ x (* 1.08 (switchboard--text-width text size)))))
    (- x x0)))

(defun switchboard--duration (seconds)
  (let ((sec (floor seconds)))
    (cond ((< sec 60) (format "%ds" sec))
          ((< sec 3600) (format "%dm" (/ sec 60)))
          (t (format "%dh" (/ sec 3600))))))

(defun switchboard--age (s)
  (switchboard--duration (- (float-time) (switchboard-session-changed s))))

(defun switchboard--agent-age (a)
  "How long A has run, or ran."
  (switchboard--duration (- (or (switchboard-agent-end a) (float-time))
                            (switchboard-agent-start a))))

(defun switchboard--tokens (s)
  (let ((n (switchboard-session-tokens s)))
    (cond ((null n) "")
          ((< n 1000) (number-to-string n))
          (t (format "%dk" (round n 1000))))))

(defun switchboard--matches-p (s)
  (or (null switchboard--filter)
      (cl-every (lambda (word)
                  (string-match-p (regexp-quote word)
                                  (format "%s %s %s %s %s %s"
                                          (switchboard-session-name s)
                                          (or (switchboard-session-title s) "")
                                          (switchboard--project s)
                                          (switchboard-session-harness s)
                                          (switchboard-session-status s)
                                          (or (switchboard-session-task s) ""))))
                (split-string switchboard--filter))))

(defvar switchboard--group-order nil
  "Project groups in the order you put them with J and K.")

(with-eval-after-load 'savehist
  (add-to-list 'savehist-additional-variables 'switchboard--group-order))

(defun switchboard--groups ()
  "Return ((KEY TITLE . SESSIONS) ...) in display order."
  (let ((sessions (cl-remove-if-not #'switchboard--matches-p
                                    ;; Helpers are drawn under their parents.
                                    (cl-remove-if #'switchboard--nested-p switchboard--sessions))))
    (pcase switchboard--group
      ('status
       (cl-loop for key in switchboard--status-order
                for members = (cl-remove-if-not (lambda (s) (eq (switchboard--status-key s) key))
                                                sessions)
                when members
                collect (cons key (cons (alist-get key switchboard--status-titles) members))))
      ('stage
       (cl-loop for (key . title) in switchboard--stages
                for members = (cl-remove-if-not (lambda (s) (eq (switchboard--stage-key s) key))
                                                sessions)
                when members
                ;; Most urgent first, as n goes through them.
                collect (cons key (cons title (cl-stable-sort
                                               members #'<
                                               :key (lambda (s)
                                                      (cl-position (switchboard--status-key s)
                                                                   switchboard--status-order)))))))
      (_
      (let (groups)
        (dolist (s sessions)
          (let* ((key (switchboard--project s))
                 (group (assoc key groups)))
            (if group
                (setcdr (cdr group) (append (cddr group) (list s)))
              (push (cons key (cons key (list s))) groups))))
        ;; Projects you've placed (J/K) first, in your order; the rest after,
        ;; in the order their sessions started.
        (cl-stable-sort (nreverse groups) #'<
                        :key (lambda (g) (or (cl-position (car g) switchboard--group-order
                                                          :test #'equal)
                                             most-positive-fixnum))))))))

(defun switchboard--shown-p (key s)
  "Folded groups still show sessions that need you or errored."
  (or (not (member key switchboard--folded))
      (memq (switchboard--shown-status s) '(waiting error))))

(defun switchboard--visible ()
  "Sessions in list order, as numbered by 1-9."
  (cl-loop for (key _title . members) in (switchboard--groups)
           append (cl-remove-if-not (lambda (s) (switchboard--shown-p key s)) members)))

;;; Drawing
;;
;; The list, its header and each terminal's header are SVG images, styled
;; like the HTML prototype. Text properties can't do rounded corners, boxes
;; sized to their text, or several sizes on one line. Each row is a single
;; image on its own line, so point and line-based keys keep working.

(defcustom switchboard-font nil
  "Font family list for the drawn list; nil uses the default face's family."
  :type '(choice (const :tag "Default face" nil) string))

(defun switchboard--font-family ()
  (or switchboard-font
      (concat (face-attribute 'default :family nil t) ", monospace")))

(defvar switchboard--header-image nil
  "The list's header line, drawn by `switchboard--render'.")

(defvar-local switchboard--terminal-header-image nil
  "This terminal's header line, drawn by `switchboard--render'.")

(defun switchboard--font-size ()
  "Pixel size of the list's main text: 85% of the default font."
  ;; Outside the list, whose own text is half size (`switchboard-list-mode').
  (with-temp-buffer
    (round (* 0.85 (or (ignore-errors (aref (font-info (face-font 'default)) 2)) 19)))))

(defun switchboard--color (face &optional background)
  (or (if background (face-background face nil t) (face-foreground face nil t))
      (if background "#ffffff" "#000000")))

(defun switchboard--palette ()
  (list :bg (switchboard--color 'switchboard-sidebar t)
        :paper (switchboard--color 'default t)
        :fg (switchboard--color 'default)
        :dim (switchboard--color 'shadow)
        :blue (switchboard--color 'switchboard-working)
        :claude (switchboard--color 'font-lock-builtin-face)
        :codex (switchboard--color 'font-lock-constant-face)
        :pi (switchboard--color 'font-lock-keyword-face)))

(defun switchboard--text-width (string size)
  "Width of STRING at SIZE pixels, assuming a monospaced font."
  (* 0.6 size (string-width string)))

(defun switchboard--clip (string size pixels)
  "STRING cut with an ellipsis to fit PIXELS at SIZE."
  (let ((chars (floor (/ (max 0 pixels) (* 0.6 size)))))
    (if (<= (string-width string) chars)
        string
      (concat (truncate-string-to-width string (max 0 (1- chars))) "…"))))

(defun switchboard--svg-text (svg string x y size fill &rest props)
  (apply #'svg-text svg string :x x :y y :font-size size :fill fill
         :font-family (switchboard--font-family) props))

(defvar switchboard--images nil
  "Images drawn since the last render began, which keep their cache entries.")

(defvar switchboard--drawn-images nil
  "Images the last render drew.")

(defvar switchboard--older-images nil
  "Images the render before the last drew.")

(defun switchboard--image (svg)
  ;; :scale 1, or `image-scaling-factor' enlarges it with big fonts.
  (let ((image (svg-image svg :scale 1 :ascent 'center)))
    (push image switchboard--images)
    (propertize " " 'display image)))

(defvar switchboard--cache (make-hash-table :test 'equal)
  "The images the last render drew, by what they show.")

(defvar switchboard--cache-next nil
  "The images this render has drawn or reused, by what they show.")

(defvar switchboard--cache-env nil
  "What every image shows: the palette, font and layout of this render.")

(defun switchboard--cached (key draw)
  "The image DRAW returns, reused from the last render if KEY is the same.
KEY must hold everything the image shows that the render's palette,
font and layout don't; a session goes in as a copy, since it changes in
place.  While a session works only its row and header change, so this
spares redrawing all the others twice a second."
  (let* ((key (cons switchboard--cache-env key))
         (image (gethash key switchboard--cache)))
    (if image
        (push (get-text-property 0 'display image) switchboard--images)
      (setq image (funcall draw)))
    (when switchboard--cache-next        ; nil outside a render
      (puthash key image switchboard--cache-next))
    image))

(defun switchboard--spinner-key (s)
  "S's spinner, for a cache key: it turns, so it never matches, while S works."
  (and (memq (switchboard-session-status s) '(working agents)) (float-time)))

(defun switchboard--flush-images ()
  "Drop the images that neither this render nor the last one drew.
Emacs caches each image for `image-cache-eviction-delay' seconds, and a
working session's spinner draws new ones twice a second: unflushed, they
add up to hundreds of megabytes.

An image the last render drew may still be on screen, so it stays
cached a render longer.  Flushing it frees its id, the next image takes
that id, and a frame showing the old one sees the same glyph and keeps
the old picture.  Emacs only redraws the first frame in `frame-list'
after a flush: in any other frame, the list would freeze."
  (dolist (image switchboard--older-images)
    (unless (or (member image switchboard--drawn-images)
                (member image switchboard--images))
      (image-flush image t)))
  (setq switchboard--older-images switchboard--drawn-images
        switchboard--drawn-images switchboard--images
        switchboard--images nil
        switchboard--cache (or switchboard--cache-next switchboard--cache)
        switchboard--cache-next nil))

(defun switchboard--draw-spinner (svg cx cy r ink &optional width)
  "A spinning arc of radius R at CX, CY; each redraw advances it."
  (let ((width (or width 2)))
    (svg-circle svg cx cy r :fill "none" :stroke ink :stroke-width width :stroke-opacity 0.35)
    (svg-circle svg cx cy r :fill "none" :stroke ink :stroke-width width
                :stroke-linecap "round"
                :stroke-dasharray (format "%.1f 100" (* 1.7 r))
                :transform (format "rotate(%d %.1f %.1f)"
                                   (mod (round (* 270 (float-time))) 360) cx cy))))

(defun switchboard--draw-chip (svg s x y w h pal)
  "The status square: filled, or outlined for a READY you've seen."
  (let* ((status (switchboard--shown-status s))
         (color (switchboard--color (switchboard--face s)))
         ;; Outlined: idle, or WAITING ON AGENTS, whose turn is over too, or
         ;; waiting on someone else's move.
         (outline (or (memq status '(agents pending open draft closed))
                      (and (memq status '(ready paused exited))
                           (not (switchboard-session-unread s)))))
         (ink (if outline color (plist-get pal :paper)))
         (cx (+ x (/ w 2.0)))
         (cy (+ y (/ h 2.0)))
         (glyph (lambda (string)
                  (switchboard--svg-text svg string cx (+ cy (* 0.36 h)) (round (* 0.82 h)) ink
                                         :text-anchor "middle" :font-weight "bold"))))
    (if outline
        (svg-rectangle svg (+ x 0.75) (+ y 0.75) (- w 1.5) (- h 1.5) :rx 4
                       :fill "none" :stroke color :stroke-width 1.5)
      (svg-rectangle svg x y w h :rx 4 :fill color))
    (pcase status
      ((or 'working 'agents) (switchboard--draw-spinner svg cx cy (* 0.27 h) ink))
      ('stopped
       (let ((side (* 0.36 h)))
         (svg-rectangle svg (- cx (/ side 2)) (- cy (/ side 2)) side side :rx 1.5 :fill ink)))
      ('waiting (funcall glyph "?"))
      ('error (funcall glyph "!"))
      ('paused
       (let ((bar-w (* 0.12 h)) (bar-h (* 0.42 h)))
         (dolist (bx (list (- cx (* 1.5 bar-w)) (+ cx (* 0.5 bar-w))))
           (svg-rectangle svg bx (- cy (/ bar-h 2)) bar-w bar-h :rx 0.5 :fill color))))
      ('exited (funcall glyph "×"))
      ('merged (switchboard--draw-pr-icon svg 'merged (- cx (* 0.4 h)) cy (* 0.8 h) ink))
      ((or 'open 'draft 'closed)
       (switchboard--draw-pr-icon svg status (- cx (* 0.4 h)) cy (* 0.8 h) ink))
      ('failing (funcall glyph "✗"))
      ('changes (funcall glyph "↺"))
      ('conflicts (funcall glyph "≠"))
      ('pending (funcall glyph "○"))
      ('approved (funcall glyph "✓"))
      ('committed (funcall glyph "↑"))
      ('review (funcall glyph "±"))
      (_ (if (switchboard-session-unread s)
             (funcall glyph "✓")
           (svg-circle svg cx cy 2 :fill color))))))

(defun switchboard--draw-pr-icon (svg kind x cy size color)
  "Draw a SIZE-pixel KIND icon at X, centered on CY, in COLOR.
KIND is `worktree', `branch', or a pull request's `open', `draft', `merged'
or `closed'."
  (let* ((k (/ size 16.0))
         (g (svg-node svg 'g :transform (format "translate(%.2f %.2f) scale(%.3f)"
                                                 x (- cy (/ size 2.0)) k)
                      :fill "none" :stroke color :stroke-width 1.6
                      :stroke-linecap "round" :stroke-linejoin "round"))
         (dot (lambda (cx cy) (svg-circle g cx cy 1.9)))
         (path (lambda (d &rest props) (apply #'svg-node g 'path :d d props))))
    (pcase kind
      ('comment                         ; a speech bubble
       (funcall path "M2.5 3.6 Q2.5 2.2 3.9 2.2 H12.1 Q13.5 2.2 13.5 3.6 V9.4 Q13.5 10.8 12.1 10.8 H7.2 L4.3 13.6 V10.8 H3.9 Q2.5 10.8 2.5 9.4 Z"))
      ('worktree                        ; a folder: a checkout of its own
       (funcall path "M2 4.6 Q2 3 3.6 3 H6.4 L8 4.6 H12.4 Q14 4.6 14 6.2 V11.4 Q14 13 12.4 13 H3.6 Q2 13 2 11.4 Z"))
      ('branch
       (funcall dot 4.5 3.5) (funcall dot 4.5 12.5) (funcall dot 11.5 4.5)
       (funcall path "M4.5 5.4 V10.6")
       (funcall path "M11.5 6.4 C11.5 9.5 4.5 8 4.5 10.6"))
      ('merged
       (funcall dot 4.5 3.5) (funcall dot 4.5 12.5) (funcall dot 11.5 9.5)
       (funcall path "M4.5 5.4 V10.6")
       (funcall path "M4.5 5.4 C4.5 8.5 7 9.5 9.6 9.5"))
      (_                                ; a pull request: open, draft or closed
       (funcall dot 4.5 3.5) (funcall dot 4.5 12.5) (funcall dot 11.5 12.5)
       (funcall path "M4.5 5.4 V10.6")
       (pcase kind
         ('closed (funcall path "M11.5 10.6 V8")
                  (funcall path "M9.8 2 L13.2 5.4 M13.2 2 L9.8 5.4"))
         ('draft (funcall path "M11.5 10.6 V5.5" :stroke-dasharray "1.4 2"))
         (_ (funcall path "M11.5 10.6 V6 Q11.5 3.5 9 3.5 H8.2")
            (funcall path "M9.8 1.8 L8.1 3.5 L9.8 5.2")))))))

(defun switchboard--pr-color (s pal)
  "The color of S's pull request: its state's, and while it's open, its
checks' or review's if they want something."
  (pcase (switchboard--pr-state s)
    ('open (switchboard--color (pcase (switchboard--work-stage s)
                                 ((and stage (or 'failing 'changes 'conflicts 'pending))
                                  (intern (format "switchboard-%s" stage)))
                                 (_ 'switchboard-ready))))
    ('merged (switchboard--color 'switchboard-merged))
    ('closed (switchboard--color 'switchboard-error))
    (_ (plist-get pal :dim))))

(defun switchboard--draw-branch-icon (svg s x cy size pal)
  "S's branch icon at X, centered on CY: its pull request's state, colored."
  (switchboard--draw-pr-icon svg (or (switchboard--pr-state s) 'branch) x cy size
                             (switchboard--pr-color s pal)))

(defun switchboard--third-line-p (s)
  "Non-nil if S's row has a third line, for where its work lives: it has a
pull request, or a branch of its own."
  (and (not switchboard-compact)
       (or (switchboard-session-pr s)
           (switchboard--pr-branch-p (switchboard-session-branch s)))))

(defun switchboard--draw-badge (svg s x y size pal)
  "The cc/cx/pi tag with its left edge at X; return its width."
  (let* ((harness (switchboard-session-harness s))
         (color (plist-get pal (intern (format ":%s" harness))))
         (w (+ 8 (switchboard--text-width "cc" size)))
         (h (round (* 1.35 size))))
    (svg-rectangle svg (+ x 0.5) (+ (- y h) 0.5 (* 0.28 size)) (- w 1) (- h 1)
                   :rx 3 :fill "none" :stroke color :stroke-width 1)
    (switchboard--svg-text svg (pcase harness ('claude "cc") ('codex "cx") (_ "pi"))
                           (+ x (/ w 2.0)) y size color
                           :text-anchor "middle")
    w))

(defun switchboard--changes-parts (s)
  "S's uncommitted changes as ((TEXT . FACE) ...), left to right."
  (pcase (switchboard-session-changes s)
    ('nil nil)
    (`(0 0 ,_) '(("•" . switchboard-stopped)))   ; only new, untracked files
    (`(,a ,d ,_) `((,(format "+%d" a) . switchboard-ready)
                   (,(format "−%d" d) . switchboard-error)))))

(defun switchboard--changes-width (s size)
  "Pixels `switchboard--draw-changes' takes for S, with the gap before it."
  (let ((parts (switchboard--changes-parts s)))
    (if parts
        (+ 8 (cl-reduce #'+ (mapcar (lambda (p) (+ 4 (switchboard--text-width (car p) size)))
                                    parts)))
      0)))

(defun switchboard--draw-changes (svg s x y size)
  "Draw S's uncommitted changes ending at X."
  (dolist (part (reverse (switchboard--changes-parts s)))
    (switchboard--svg-text svg (car part) x y size (switchboard--color (cdr part))
                           :text-anchor "end")
    (setq x (- x (switchboard--text-width (car part) size) 4))))

(defun switchboard--work-badge-width (s size)
  "Pixels `switchboard--draw-work-badge' takes for S, with the gap after it."
  (if-let* ((badge (switchboard--work-badge s)))
      (+ 8 (switchboard--text-width (car badge) size) 8)
    0))

(defun switchboard--draw-work-badge (svg s x y size)
  "Draw S's work badge ending at X, on baseline Y."
  (when-let* ((badge (switchboard--work-badge s)))
    (let* ((color (switchboard--color (cdr badge)))
           (w (+ 8 (switchboard--text-width (car badge) size)))
           (h (round (* 1.35 size))))
      (svg-rectangle svg (+ (- x w) 0.5) (+ (- y h) 0.5 (* 0.28 size)) (- w 1) (- h 1)
                     :rx 3 :fill "none" :stroke color :stroke-width 1)
      (switchboard--svg-text svg (car badge) (- x (/ w 2.0)) y size color
                             :text-anchor "middle" :font-weight "bold"))))

(defun switchboard--row-tint (s pal)
  "The background S's status gives its row."
  (let ((face (intern (format "switchboard-row-%s" (switchboard--shown-status s)))))
    (if (facep face)
        (switchboard--color face t)
      (plist-get pal :bg))))

(defun switchboard--on-screen-p (s)
  (and (buffer-live-p (switchboard-session-buffer s))
       (get-buffer-window (switchboard-session-buffer s) t)))

(defun switchboard--eol (face)
  "A newline that paints the rest of its line in FACE, an :extend face.
Emacs never draws text in a window's last column (it keeps it for the `$'
of a cut-off line), and leaves it the frame's background: white, beside
a grey list.  A newline that starts before that column is drawn, though,
and its face extends to the window's edge; so rows stop a column and a
pixel short of the edge, and end with this."
  (propertize "\n" 'face face))

(defconst switchboard--agent-lines 4
  "Most subagent lines under a session; a bar sums up all of them past that.")

(defun switchboard--agents-shown (s)
  "S's subagents in drawing order: any that need you, running, then done."
  (cl-stable-sort (copy-sequence (switchboard-session-agents s)) #'<
                  :key (lambda (a) (pcase (switchboard-agent-status a)
                                     ('waiting 0) ('running 1) (_ 2)))))

(defun switchboard--agents-expanded-p (s)
  "Non-nil if S's subagents and helpers get a line each, under its row: its
terminal or a helper's is on screen, or one of them needs you.  Otherwise
its row has a bar.  Not point's row: rows would change height as you moved
through them."
  (let ((helpers (switchboard--nested-descendants s)))
    (and (or (switchboard-session-agents s) helpers)
         (or (switchboard--on-screen-p s)
             (cl-some #'switchboard--on-screen-p helpers)
             (cl-find 'waiting (switchboard-session-agents s) :key #'switchboard-agent-status)
             (cl-find 'waiting helpers :key #'switchboard-session-status))
         t)))

(defun switchboard--agent-face (a &optional bar)
  (pcase (switchboard-agent-status a)
    ('waiting (if bar 'switchboard-bar-waiting 'switchboard-waiting))
    ('running (if bar 'switchboard-bar-running 'switchboard-working))
    (_ (if bar 'switchboard-bar-done 'switchboard-ready))))

(defun switchboard--draw-agent-bar (svg agents x0 x1 cy size)
  "One segment per agent in AGENTS, from X0 to X1 and centered on CY.
One that needs you stands taller, so it shows without telling colors apart."
  (let* ((gap 3)
         (w (max 2 (/ (- x1 x0 (* gap (1- (length agents)))) (float (length agents)))))
         (h (max 4 (round (* 0.38 size))))
         (tall (round (* 0.7 size)))
         (x x0))
    (dolist (a agents)
      (let ((sh (if (eq (switchboard-agent-status a) 'waiting) tall h)))
        (svg-rectangle svg x (- cy (/ sh 2.0)) w sh :rx (/ h 2.0)
                       :fill (switchboard--color (switchboard--agent-face a t))))
      (setq x (+ x w gap)))))

(defun switchboard--agent-indent (fs)
  "Where a subagent line's tree line and chip go: (TREE-X . CHIP-X).
The tree hangs from under the session's status square."
  (let ((tree-x (+ 28 (round (* 0.35 (round (* 1.55 fs)))))))
    (cons tree-x (+ tree-x (round (* 0.6 fs))))))

(defun switchboard--agent-row (a last width pal)
  "Image for subagent A's line under its session; LAST ends the tree.
Its square, type, what it's for and the tool it runs, and for how long."
  (pcase-let* ((fs (switchboard--font-size))
               (h (round (* 1.55 fs)))
               (cy (/ h 2.0))
               (y (+ cy (* 0.35 fs)))
               (`(,tree-x . ,chip-x) (switchboard--agent-indent fs))
               (chip-w (round (* 1.25 fs)))
               (chip-h (round (* 0.95 fs)))
               (chip-y (/ (- h chip-h) 2.0))
               (status (switchboard-agent-status a))
               (color (switchboard--color (switchboard--agent-face a)))
               (dim (plist-get pal :dim))
               (name (switchboard--agent-name a))
               (name-x (+ chip-x chip-w 8))
               (age (switchboard--agent-age a))
               (age-x (- width 10))
               (text-x (+ name-x (switchboard--text-width name fs) 9))
               (text (string-join (delq nil (list (switchboard-agent-description a)
                                                  (switchboard-agent-tool a)))
                                  " · "))
               (svg (svg-create width h)))
    (svg-rectangle svg 0 0 width h :fill (plist-get pal :bg))
    (svg-line svg tree-x 0 tree-x (if last cy h) :stroke dim :stroke-opacity 0.6 :stroke-width 1.5)
    (svg-line svg tree-x cy (- chip-x 2) cy :stroke dim :stroke-opacity 0.6 :stroke-width 1.5)
    (if (eq status 'done)
        (svg-rectangle svg (+ chip-x 0.75) (+ chip-y 0.75) (- chip-w 1.5) (- chip-h 1.5) :rx 3
                       :fill "none" :stroke color :stroke-width 1.5)
      (svg-rectangle svg chip-x chip-y chip-w chip-h :rx 3 :fill color))
    (let ((cx (+ chip-x (/ chip-w 2.0))))
      (if (eq status 'running)
          (switchboard--draw-spinner svg cx cy (* 0.25 chip-h) (plist-get pal :paper) 1.5)
        (switchboard--svg-text svg (if (eq status 'done) "✓" "?") cx (+ cy (* 0.3 chip-h))
                               (round (* 0.8 chip-h))
                               (if (eq status 'done) color (plist-get pal :paper))
                               :text-anchor "middle" :font-weight "bold")))
    (switchboard--svg-text svg name name-x y fs (if (eq status 'done) dim color)
                           :font-weight (if (eq status 'done) "normal" "bold"))
    (switchboard--svg-text svg (switchboard--clip
                                text fs (- age-x (switchboard--text-width age fs) 10 text-x))
                           text-x y fs dim)
    (switchboard--svg-text svg age age-x y fs dim :text-anchor "end")
    (switchboard--image svg)))

(defun switchboard--helper-row (h depth last width selected pal)
  "Image for helper H's line under its parent, DEPTH steps in.
LAST ends the tree; SELECTED is point's row.  Its square, name and agent,
then what it needs from you, its branch and changes if it has its own
worktree, or else its task; and how long it's been in this state."
  (pcase-let* ((fs (switchboard--font-size))
               (h-px (round (* 1.55 fs)))
               (cy (/ h-px 2.0))
               (y (+ cy (* 0.35 fs)))
               (`(,tree0 . ,chip0) (switchboard--agent-indent fs))
               (step (round (* 1.2 fs)))
               (tree-x (+ tree0 (* depth step)))
               (chip-x (+ chip0 (* depth step)))
               (chip-w (round (* 1.25 fs)))
               (chip-h (round (* 0.95 fs)))
               (status (switchboard-session-status h))
               (dim (plist-get pal :dim))
               (color (switchboard--color (switchboard--face h)))
               (name (switchboard--title h))
               (name-x (+ chip-x chip-w 8))
               (age (switchboard--age h))
               (age-x (- width 10))
               (end-x (- age-x (switchboard--text-width age fs) 8))
               (changes-w (switchboard--changes-width h fs))
               (svg (svg-create width h-px)))
    (svg-rectangle svg 0 0 width h-px :fill (plist-get pal :bg))
    (when (or selected (switchboard--on-screen-p h))
      (apply #'svg-rectangle svg 8.5 0.5 (- width 11) (- h-px 1) :rx 3
             :fill (if selected
                       (switchboard--color 'switchboard-header-focused t)
                     (plist-get pal :bg))
             (list :stroke (switchboard--color 'window-divider) :stroke-width 1)))
    (svg-line svg tree-x 0 tree-x (if last cy h-px) :stroke dim :stroke-opacity 0.6 :stroke-width 1.5)
    (svg-line svg tree-x cy (- chip-x 2) cy :stroke dim :stroke-opacity 0.6 :stroke-width 1.5)
    (switchboard--draw-chip svg h chip-x (/ (- h-px chip-h) 2.0) chip-w chip-h pal)
    (switchboard--svg-text svg name name-x y fs (if (eq status 'waiting) color (plist-get pal :fg))
                           :font-weight (if (eq status 'waiting) "bold" "normal"))
    (let* ((badge-x (+ name-x (switchboard--text-width name fs) 8))
           (text-x (+ badge-x (switchboard--draw-badge svg h badge-x y fs pal) 8))
           (text (string-replace
                  "\n" " "
                  (cond ((and (eq status 'waiting) (switchboard-session-detail h)))
                        ((switchboard-session-worktree h)
                         (concat (or (switchboard-session-branch h) "")
                                 (if (switchboard-session-held h) " unmerged" "")))
                        (t (or (switchboard-session-task h) ""))))))
      (switchboard--svg-text svg (switchboard--clip text fs (- end-x changes-w text-x))
                             text-x y fs dim))
    (switchboard--draw-changes svg h end-x y fs)
    (switchboard--svg-text svg age age-x y fs dim :text-anchor "end")
    (switchboard--image svg)))

(defun switchboard--agents-more-row (agents hidden width pal)
  "Image under a session's last subagent line when HIDDEN more didn't
fit: a bar for all its AGENTS, and +HIDDEN."
  (let* ((fs (switchboard--font-size))
         (h (round (* 1.3 fs)))
         (cy (/ h 2.0))
         (more (format "+%d" hidden))
         (age-x (- width 10))
         (svg (svg-create width h)))
    (svg-rectangle svg 0 0 width h :fill (plist-get pal :bg))
    (switchboard--draw-agent-bar svg agents (cdr (switchboard--agent-indent fs))
                                 (- age-x (switchboard--text-width more fs) 10) cy fs)
    (switchboard--svg-text svg more age-x (+ cy (* 0.35 fs)) fs (plist-get pal :dim)
                           :text-anchor "end")
    (switchboard--image svg)))

(defun switchboard--row (s index width selected pal)
  "Image for S's row, WIDTH pixels wide.
SELECTED is `focused' on point's row, which highlights it whichever window
has focus; another session on screen (in a split) only gets an outline."
  (let* ((fs (switchboard--font-size))
         ;; Details and the second line as big as the name, as in the prototype.
         (small fs)
         (sub fs)
         (status (switchboard--shown-status s))
         (color (switchboard--color (switchboard--face s)))
         (l1 (round (* 1.6 fs)))
         (l2 (if switchboard-compact 0 (round (* 1.45 fs))))
         (third (switchboard--third-line-p s))
         (l3 (if third (round (* 1.35 fs)) 0))
         ;; Subagents without a line each get a bar along the bottom.
         (bar (and (or (switchboard-session-agents s) (switchboard--nested-helpers s))
                   (not (switchboard--agents-expanded-p s))))
         (bar-h (if bar (round (* 0.8 fs)) 0))
         (h (+ l1 l2 l3 bar-h (if switchboard-compact 2 6)))
         (y1 (+ 2 (/ (+ l1 (* 0.7 fs)) 2)))
         (y2 (+ l1 (/ (+ l2 (* 0.7 sub)) 2)))
         (y3 (+ l1 l2 -2 (/ (+ l3 (* 0.7 sub)) 2)))
         (chip-h (round (* 1.15 fs)))
         (chip-w (round (* 1.55 fs)))
         (chip-x 28)
         (name-x (+ chip-x chip-w 9))
         (age-x (- width 10))
         (tokens-x (- age-x (switchboard--text-width "00m" small) 8))
         (badge-x (- tokens-x (switchboard--text-width "000k" small) 10
                     (+ 8 (switchboard--text-width "cc" small))))
         (shown (switchboard--on-screen-p s))
         (name-face (cond ((memq status '(waiting error stopped failing changes conflicts)) color)
                          (t (plist-get pal :fg))))
         (svg (svg-create width h)))
    ;; Each row is a rounded card in its status's tint, on the plain
    ;; background; point's is yellow, like the focused header, and outlined,
    ;; and one on screen gets a thin outline.
    (let* ((focused (eq selected 'focused))
           (inset 1.5))
      (svg-rectangle svg 0 0 width h :fill (plist-get pal :bg))
      (apply #'svg-rectangle svg (+ 7 inset) inset (- width 10 inset) (- h inset inset) :rx 4
             :fill (if focused
                       (switchboard--color 'switchboard-header-focused t)
                     (switchboard--row-tint s pal))
             (and (or focused shown)
                  (list :stroke (switchboard--color 'window-divider) :stroke-width 1))))
    (svg-rectangle svg 0 0 5 h :fill color)
    (when (<= index 9)
      (switchboard--svg-text svg (number-to-string index) 16 y1 small (plist-get pal :dim)))
    (switchboard--draw-chip svg s chip-x (+ 2 (/ (- l1 chip-h) 2)) chip-w chip-h pal)
    (switchboard--svg-text svg (switchboard--clip (concat (if (switchboard-session-marked s) "* " "")
                                                         (switchboard--title s))
                                                 fs (- badge-x name-x 10))
                           name-x y1 fs name-face
                           :font-weight (if (or (switchboard-session-unread s)
                                                (memq status '(waiting error)))
                                            "bold" "normal"))
    (switchboard--draw-badge svg s badge-x y1 small pal)
    (switchboard--svg-text svg (switchboard--tokens s) tokens-x y1 small (plist-get pal :dim)
                           :text-anchor "end")
    (switchboard--svg-text svg (switchboard--age s) age-x y1 small (plist-get pal :dim)
                           :text-anchor "end")
    (unless switchboard-compact
      (let* ((label (switchboard--label s))
             (label-w (* 1.08 (switchboard--text-width label small)))
             (text-x (+ name-x label-w 14))
             ;; What's pending (a permission request, an error), if anything.
             ;; Not the first prompt: Claude's title for the session says it.
             (text (string-replace
                    "\n" " "
                    (or (switchboard-session-detail s)
                        (switchboard--stage-detail s)
                        (when-let* ((h (switchboard--helper-needing-you s)))
                          (format "%s · %s" (switchboard--title h)
                                  (or (switchboard-session-detail h) "")))
                        "")))
             (changes-w (switchboard--changes-width s small))
             (work-w (if third 0 (switchboard--work-badge-width s small)))
             (icon-w (round (* 0.9 small)))
             (wt-w (if (switchboard-session-worktree s) (+ icon-w 4) 0))
             (branch (and (not third) (switchboard--branch-label s)
                          (switchboard--clip (switchboard--row-branch-label s)
                                             small (- (* (if (string-empty-p text) 1 0.4)
                                                         (- age-x text-x changes-w work-w))
                                                      icon-w 5 wt-w))))
             (branch-x (- age-x changes-w      ; where the branch, and its icons, start
                          (if branch (+ wt-w icon-w 5 (switchboard--text-width branch small)) 0)))
             (branch-w (+ (- age-x branch-x) (if branch 12 0) work-w)))
        (switchboard--draw-label svg s name-x y2 small)
        (switchboard--svg-text svg (switchboard--clip text sub (- age-x text-x branch-w))
                               text-x y2 sub (plist-get pal :dim))
        (when branch
          (let ((end (- age-x changes-w)))
            (switchboard--svg-text svg branch end y2 small (plist-get pal :dim)
                                   :text-anchor "end")
            (let ((icon-x (- end (switchboard--text-width branch small) 5 icon-w)))
              (switchboard--draw-branch-icon svg s icon-x (- y2 (* 0.35 small)) icon-w pal)
              (when (switchboard-session-worktree s)
                (switchboard--draw-pr-icon svg 'worktree (- icon-x wt-w) (- y2 (* 0.35 small))
                                           icon-w (plist-get pal :dim))))))
        (unless third
          (switchboard--draw-work-badge svg s (- branch-x (if branch 8 0)) y2 small))
        (switchboard--draw-changes svg s age-x y2 small)
        (when third
          (switchboard--draw-where svg s name-x age-x y3 small pal))))
    (when bar
      (switchboard--draw-agent-bar svg (switchboard--bar-agents s) name-x age-x
                                   (+ l1 l2 l3 (/ bar-h 2.0) 1) fs))
    (switchboard--image svg)))

(defun switchboard--draw-where (svg s x0 x1 y size pal)
  "Draw S's third line from X0 to X1 on baseline Y: its worktree and branch
on the left; its pull request, how many comments it has and its work badge
on the right."
  (let* ((dim (plist-get pal :dim))
         (icon-w (round (* 0.9 size)))
         (cy (- y (* 0.35 size)))
         (x x1))
    ;; From the right: the badge, the pull request, its icon.
    (when (switchboard--work-badge s)
      (switchboard--draw-work-badge svg s x y size)
      (setq x (- x (switchboard--work-badge-width s size))))
    ;; Right of the pull request: how many comments it has.
    (when-let* ((n (plist-get (switchboard-session-pr s) :comments))
                ((> n 0))
                (text (number-to-string n)))
      (switchboard--svg-text svg text x y size dim :text-anchor "end")
      (setq x (- x (switchboard--text-width text size) 3 icon-w))
      (switchboard--draw-pr-icon svg 'comment x cy icon-w dim)
      (setq x (- x 8)))
    (when-let* ((pr (switchboard--pr-label s)))
      (switchboard--svg-text svg pr x y size (switchboard--pr-color s pal)
                             :text-anchor "end" :font-weight "bold")
      (setq x (- x (switchboard--text-width pr size) 5 icon-w))
      (switchboard--draw-branch-icon svg s x cy icon-w pal)
      (setq x (- x 12)))
    ;; From the left: the worktree, the branch, cut to what's left.
    (let ((lx x0))
      (when (switchboard-session-worktree s)
        (switchboard--draw-pr-icon svg 'worktree lx cy icon-w dim)
        (setq lx (+ lx icon-w 4)))
      (when-let* ((branch (switchboard--branch-label s)))
        (switchboard--draw-pr-icon svg 'branch lx cy icon-w dim)
        (setq lx (+ lx icon-w 5))
        (switchboard--svg-text svg (switchboard--clip branch size (- x lx)) lx y size dim)))))

(defun switchboard--ago (time)
  (let ((sec (floor (- (float-time) time))))
    (cond ((< sec 60) "just now")
          ((< sec 3600) (format "%dm ago" (/ sec 60)))
          ((< sec 86400) (format "%dh ago" (/ sec 3600)))
          (t (format "%dd ago" (/ sec 86400))))))

(defun switchboard--cleaning-row (entry width pal)
  "One dim line for ENTRY, a worktree being removed."
  (let* ((fs (switchboard--font-size))
         (h (round (* 1.7 fs)))
         (y (+ (/ h 2.0) (* 0.35 fs)))
         (title (plist-get entry :title))
         (meta (format "removing %s" (abbreviate-file-name
                                      (directory-file-name (plist-get entry :dir)))))
         (meta-w (+ 12 (switchboard--text-width meta fs)))
         (svg (svg-create width h)))
    (svg-rectangle svg 0 0 width h :fill (plist-get pal :bg))
    (switchboard--svg-text svg "⋯" 20 y fs (plist-get pal :dim))
    (switchboard--svg-text svg (switchboard--clip title fs (max 40 (- width 37 meta-w 10)))
                           37 y fs (plist-get pal :dim))
    (switchboard--svg-text svg (switchboard--clip meta fs (- width 60)) (- width 10) y fs
                           (plist-get pal :dim) :text-anchor "end")
    (switchboard--image svg)))

(defun switchboard--recent-row (entry width pal &optional selected)
  "One dim line for a closed session ENTRY; SELECTED when point is on it."
  (let* ((fs (switchboard--font-size))
         (small fs)
         (h (round (* 1.7 fs)))
         (y (+ (/ h 2.0) (* 0.35 fs)))
         (ago (switchboard--ago (plist-get entry :closed)))
         (project (file-name-nondirectory (directory-file-name (plist-get entry :root))))
         (title (or (plist-get entry :title) (plist-get entry :name)))
         (gone (not (file-directory-p (plist-get entry :dir))))
         (svg (svg-create width h)))
    (svg-rectangle svg 0 0 width h :fill (plist-get pal :bg))
    (when selected
      (svg-rectangle svg 9 2 (- width 12) (- h 4) :rx 4
                     :fill (switchboard--color 'switchboard-header-focused t)
                     :stroke (switchboard--color 'window-divider) :stroke-width 1))
    (let* ((right (- width 10 (switchboard--text-width ago small)))
           (meta (concat project (if gone ", folder gone" "")))
           (meta-w (+ 12 (switchboard--text-width meta small)))
           (name-w (- right 37 meta-w 12)))
      (switchboard--svg-text svg "↺" 20 y small (plist-get pal :dim))
      (switchboard--svg-text svg (switchboard--clip title fs name-w) 37 y fs
                             (if selected (plist-get pal :fg) (plist-get pal :dim)))
      (switchboard--svg-text svg meta (- right 12) y small (plist-get pal :dim)
                             :text-anchor "end")
      (switchboard--svg-text svg ago (- width 10) y small (plist-get pal :dim)
                             :text-anchor "end"))
    (switchboard--image svg)))

(defun switchboard--fold-summary (members)
  "How many of MEMBERS run, are paused and have exited, as \"2 active · 1 paused\".
Only the nonzero ones; nil when none are."
  (let ((paused (cl-count 'paused members :key #'switchboard-session-status))
        (exited (cl-count 'exited members :key #'switchboard-session-status)))
    (string-join (delq nil (list (let ((n (- (length members) paused exited)))
                                   (and (> n 0) (format "%d active" n)))
                                 (and (> paused 0) (format "%d paused" paused))
                                 (and (> exited 0) (format "%d exited" exited))))
                 " · ")))

(defun switchboard--group-row (title count folded width pal &optional selected summary)
  "Image for a group's header; SELECTED when point is on it.
SUMMARY, if any, replaces the count: what a folded group hides."
  (let* ((fs (switchboard--font-size))
         (title-size (round (* 1.15 fs)))   ; a heading, a bit over the rows' text
         (h (round (* 2.0 fs)))
         (y (- h (round (* 0.5 fs))))
         (svg (svg-create width h)))
    (svg-rectangle svg 0 0 width h :fill (plist-get pal :bg))
    (when selected                      ; the same yellow card as a session's
      (svg-rectangle svg 4 2 (- width 7) (- h 4) :rx 4
                     :fill (switchboard--color 'switchboard-header-focused t)
                     :stroke (switchboard--color 'window-divider) :stroke-width 1))
    (switchboard--svg-text svg (if folded "▸" "▾") 10 y fs (plist-get pal :fg))
    (switchboard--svg-text svg title 28 y title-size (plist-get pal :fg) :font-weight "bold")
    ;; The summary adds up to the count, so it stands in for it.
    (let ((x (+ 28 (switchboard--text-width title title-size) 10)))
      (switchboard--svg-text svg (switchboard--clip (if (and summary (not (string-empty-p summary)))
                                                        summary
                                                      (number-to-string count))
                                                    fs (- width x 8))
                             x y fs (plist-get pal :dim)))
    (switchboard--image svg)))

(defun switchboard--banner (kind sessions width pal)
  "The inset pill naming SESSIONS: those that need you, if KIND is
`waiting', or else those whose work went wrong that way."
  (let* ((fs (switchboard--font-size))
         (size fs)
         (h (round (* 2.4 fs)))
         (color (switchboard--color (intern (format "switchboard-%s" kind))))
         (svg (svg-create width h)))
    (svg-rectangle svg 0 0 width h :fill (plist-get pal :bg))
    (svg-rectangle svg 6 4 (- width 12) (- h 8) :rx 4
                   :fill (switchboard--color (if (eq kind 'changes) 'switchboard-row-waiting
                                               (intern (format "switchboard-row-%s"
                                                               (if (eq kind 'waiting) 'waiting 'error))))
                                             t))
    (switchboard--svg-text svg
                           (switchboard--clip
                            (format "▲ %s: %s"
                                    (pcase kind
                                      ('waiting (if (cdr sessions)
                                                    (format "%d need you" (length sessions))
                                                  "needs you"))
                                      ('failing "checks failed")
                                      ('changes "changes requested")
                                      (_ "conflicts"))
                                    (mapconcat #'switchboard--title sessions ", "))
                            size (- width 60))
                           14 (+ (/ h 2.0) (* 0.35 size)) size color)
    (switchboard--svg-text svg "n" (- width 14) (+ (/ h 2.0) (* 0.35 size))
                           size color :text-anchor "end" :opacity 0.7)
    (switchboard--image svg)))

(defun switchboard--header (width pal &optional focused)
  "Header pills: one per non-empty state, short labels if long ones don't fit.
FOCUSED means the list's window is selected."
  (let* ((fs (switchboard--font-size))
         (size fs)
         (h (round (* 2.1 fs)))
         ;; By their own status: a parent showing its helper's prompt isn't a second one.
         (count (lambda (key)
                  (cl-count-if (lambda (s)
                                 (and (eq (switchboard--pill-key s) key)
                                      (or (not (eq key 'waiting))
                                          (eq (switchboard-session-status s) 'waiting))))
                               switchboard--sessions)))
         (pills (delq nil
                      (mapcar (pcase-lambda (`(,n ,face ,long ,short))
                                (and (> n 0) (list n face long short)))
                              `((,(funcall count 'waiting) switchboard-waiting "need you" "?")
                                (,(funcall count 'error) switchboard-error "error" "!")
                                (,(funcall count 'fix) switchboard-failing "to fix" "✗")
                                (,(funcall count 'stopped) switchboard-stopped "stopped" "■")
                                (,(+ (funcall count 'working) (funcall count 'agents))
                                 switchboard-working "working" "◐")
                                (,(+ (funcall count 'ready) (funcall count 'unread))
                                 switchboard-ready "ready" "✓")
                                (,(funcall count 'review) switchboard-review "to review" "±")
                                (,(funcall count 'pending) switchboard-pending "in review" "○")
                                (,(funcall count 'approved) switchboard-approved "approved" "✓")
                                (,(funcall count 'committed) switchboard-committed "no PR" "↑")
                                (,(funcall count 'merged) switchboard-merged "merged" "◆")))))
         (label (lambda (p long) (if long (format "%d %s" (car p) (nth 2 p))
                                   (format "%s %d" (nth 3 p) (car p)))))
         (fits (<= (cl-reduce #'+ (mapcar (lambda (p) (+ 16 (switchboard--text-width
                                                             (funcall label p t) size)))
                                          pills)
                              :initial-value 10)
                   width))
         (svg (svg-create width h))
         (x 8))
    (svg-rectangle svg 0 0 width h :fill (if focused
                                             (switchboard--color 'switchboard-header-focused t)
                                           (plist-get pal :bg)))
    (svg-line svg 0 0.5 width 0.5 :stroke (switchboard--color 'window-divider))
    (svg-line svg 0 (- h 0.5) width (- h 0.5) :stroke (plist-get pal :dim) :stroke-opacity 0.25)
    (if (null pills)
        (switchboard--svg-text svg "No sessions" x (+ (/ h 2.0) (* 0.35 size)) size
                               (plist-get pal :dim))
      (dolist (p pills)
        (let* ((text (funcall label p fits))
               (w (+ 10 (switchboard--text-width text size))))
          (svg-rectangle svg x (- (/ h 2.0) (* 0.68 size)) w (* 1.36 size) :rx 3
                         :fill (switchboard--color (nth 1 p)))
          (switchboard--svg-text svg text (+ x 5) (+ (/ h 2.0) (* 0.36 size)) size
                                 (plist-get pal :paper) :font-weight "bold")
          (setq x (+ x w 6)))))
    (let ((hint (if switchboard--filter (concat "/" switchboard--filter) "? help")))
      (when (or switchboard--filter (<= (+ x (switchboard--text-width hint size) 8) width))
        (switchboard--svg-text svg hint (- width 8) (+ (/ h 2.0) (* 0.35 size)) size
                               (plist-get pal :dim) :text-anchor "end")))
    (switchboard--image svg)))

(defun switchboard--terminal-header (s width pal &optional focused)
  "Header for S's terminal: status square, name, tag, state, branch and path.
FOCUSED means its window is selected."
  (let* ((fs (switchboard--font-size))
         (size fs)
         (h (round (* 2.1 fs)))
         (y (+ (/ h 2.0) (* 0.35 fs)))
         (chip-h (round (* 1.15 fs)))
         (svg (svg-create width h))
         (x 10))
    (svg-rectangle svg 0 0 width h :fill (if focused
                                             (switchboard--color 'switchboard-header-focused t)
                                           (plist-get pal :paper)))
    (svg-line svg 0 0.5 width 0.5 :stroke (switchboard--color 'window-divider))
    (svg-line svg 0 (- h 0.5) width (- h 0.5) :stroke (plist-get pal :dim) :stroke-opacity 0.25)
    (switchboard--draw-chip svg s x (/ (- h chip-h) 2) (round (* 1.55 fs)) chip-h pal)
    (setq x (+ x (round (* 1.55 fs)) 10))
    (switchboard--svg-text svg (switchboard--title s) x y fs (plist-get pal :fg)
                           :font-weight "bold")
    (setq x (+ x (switchboard--text-width (switchboard--title s) fs) 10))
    (setq x (+ x (switchboard--draw-badge svg s x y size pal) 12))
    (setq x (+ x (switchboard--draw-label svg s x y size) 18))
    (let ((icon-w (round (* 0.9 size))))
      (when (switchboard-session-worktree s)
        (switchboard--draw-pr-icon svg 'worktree x (- y (* 0.35 size)) icon-w (plist-get pal :dim))
        (setq x (+ x icon-w 4)))
      (when (switchboard--branch-label s)
        (switchboard--draw-branch-icon svg s x (- y (* 0.35 size)) icon-w pal)
        (setq x (+ x icon-w 6)))
      (switchboard--svg-text svg (switchboard--clip
                                  (concat (if-let* ((pr (switchboard--pr-label s)))
                                              (concat pr " ")
                                            "")
                                          (or (switchboard--branch-label s) "")
                                          "   " (abbreviate-file-name (switchboard--work-dir s)))
                                  size (- width x 10))
                             x y size (plist-get pal :dim)))
    (switchboard--image svg)))

(defun switchboard--header-width (win)
  "Pixels a header image needs to span WIN's header line, fringes included."
  (- (window-pixel-width win) (window-right-divider-width win) (window-scroll-bar-width win)))

(defun switchboard--update-terminal-headers (pal)
  (dolist (s switchboard--sessions)
    (when-let* ((buf (switchboard-session-buffer s))
                ((buffer-live-p buf)))
      (let ((win (get-buffer-window buf t)))
        (with-current-buffer buf
          (let ((width (if win (switchboard--header-width win) 1200))
                (focused (and win (eq win (selected-window)))))
            (setq switchboard--terminal-header-image
                  (switchboard--cached
                   (list 'terminal (copy-sequence s) width focused (switchboard--spinner-key s))
                   (lambda () (switchboard--terminal-header s width pal focused)))))
          (when win (force-mode-line-update)))))))

(defvar-local switchboard--drawn-selection nil
  "The session, or group key, drawn as selected, so moving point knows to redraw.")

(defvar switchboard--drawn-clock nil
  "`switchboard--clock' as of the last render.")

(defun switchboard--clock ()
  "What passing time changes in the list: the spinner, while a session
works, and the ages shown."
  (list (and (cl-find-if (lambda (s) (or (memq (switchboard-session-status s) '(working agents))
                                          (> (switchboard--live-agents s) 0)))
                         switchboard--sessions)
             (float-time))
        (mapcar #'switchboard--age switchboard--sessions)
        (mapcar (lambda (s) (mapcar #'switchboard--agent-age (switchboard-session-agents s)))
                switchboard--sessions)
        (mapcar (lambda (e) (switchboard--ago (plist-get e :closed))) switchboard--recent)))

(defun switchboard--render ()
  (switchboard--prune-agents)
  (with-demoted-errors "Switchboard menu bar: %S" (switchboard--menubar-update))
  (setq switchboard--render-timer nil
        switchboard--drawn-clock (switchboard--clock))
  (let ((pal (switchboard--palette)))
    (setq switchboard--cache-next (make-hash-table :test 'equal)
          switchboard--cache-env (list pal (switchboard--font-size) (switchboard--font-family)
                                       switchboard-compact custom-enabled-themes))
    (switchboard--update-terminal-headers pal)
    (when-let* ((buf (get-buffer switchboard--buffer-name)))
      (with-current-buffer buf
        (let* ((inhibit-read-only t)
               (win (get-buffer-window buf t))
               (width (- (if win (window-body-width win t)
                           (* switchboard-sidebar-width (frame-char-width)))
                         (default-font-width) 1)) ; see `switchboard--eol'
               (bg 'switchboard-sidebar)
               (visible (switchboard--visible))
               ;; Each row is one line, so read it at the line's start: point
               ;; can end up on a row's newline, which has no properties.
               (bol (line-beginning-position))
               (at (get-text-property bol 'switchboard-session))
               ;; Point can rest on a group's header, to fold or unfold it.
               (at-group (and (not at) (get-text-property bol 'switchboard-group)))
               (at-closed (and (not at) (get-text-property bol 'switchboard-recent)))
               (listed (append visible (switchboard--listed-helpers visible)))
               (selected (cond ((or at-group at-closed) nil)
                               ((memq at listed) at)
                               ;; Point lost its row: stay where the list was,
                               ;; or on what's shown, before falling back to the top.
                               ((car (memq switchboard--drawn-selection listed)))
                               ((car (memq (buffer-local-value
                                            'switchboard--session
                                            (window-buffer (switchboard--main-window)))
                                           listed)))
                               (t (car visible))))
               (focused (and win (eq win (selected-window))))
               (banner (switchboard--banner-sessions))
               (index 0))
          (setq switchboard--header-image
                (let ((width (if win (switchboard--header-width win) width)))
                  (switchboard--cached
                   (list 'header width focused switchboard--filter
                         (mapcar #'switchboard--pill-key switchboard--sessions))
                   (lambda () (switchboard--header width pal focused)))))
          (erase-buffer)
          (when banner
            (insert (propertize (switchboard--cached
                                 (list 'banner width (car banner)
                                       (mapcar #'switchboard--title (cdr banner)))
                                 (lambda () (switchboard--banner (car banner) (cdr banner)
                                                                 width pal)))
                                'switchboard-banner t)
                    (switchboard--eol bg)))
          (unless switchboard--sessions
            (insert (propertize "\n  c starts a session.\n"
                                'face '(:inherit shadow :height 2.0)))) ; full size
          (pcase-dolist (`(,key ,title . ,members) (switchboard--groups))
            (insert (propertize (let* ((folded (and (member key switchboard--folded) t))
                                       (selected (equal key at-group))
                                       (summary (and folded (switchboard--fold-summary members))))
                                  (switchboard--cached
                                   (list 'group title (length members) folded width selected
                                         summary)
                                   (lambda ()
                                     (switchboard--group-row title (length members) folded
                                                             width pal selected summary))))
                                'switchboard-group key)
                    (switchboard--eol bg))
            (dolist (s members)
              (when (switchboard--shown-p key s)
                (insert (propertize (let ((index (cl-incf index))
                                          (sel (and (eq s selected) 'focused)))
                                      (switchboard--cached
                                       (list 'row (copy-sequence s) index width sel
                                             (and (switchboard--on-screen-p s) t)
                                             (switchboard--age s) (switchboard--spinner-key s)
                                             (switchboard--helpers-key s))
                                       (lambda () (switchboard--row s index width sel pal))))
                                    'switchboard-session s)
                        (switchboard--eol bg))
                (when (switchboard--agents-expanded-p s)
                  (switchboard--insert-helpers s 0 selected width pal bg)
                  (switchboard--insert-agents s width pal bg)))))
          (when switchboard--cleaning
            (insert (switchboard--cached
                     (list 'group "Cleaning up" (length switchboard--cleaning) nil width nil)
                     (lambda ()
                       (switchboard--group-row "Cleaning up" (length switchboard--cleaning)
                                               nil width pal)))
                    (switchboard--eol bg))
            (dolist (entry switchboard--cleaning)
              (insert (switchboard--cached
                       (list 'cleaning (plist-get entry :title) (plist-get entry :dir) width)
                       (lambda () (switchboard--cleaning-row entry width pal)))
                      (switchboard--eol bg))))
          (when switchboard--recent
            (insert (propertize (let ((folded (and (memq 'recent switchboard--folded) t))
                                      (selected (eq at-group 'recent)))
                                  (switchboard--cached
                                   (list 'group "Recently closed" (length switchboard--recent)
                                         folded width selected)
                                   (lambda ()
                                     (switchboard--group-row "Recently closed"
                                                             (length switchboard--recent)
                                                             folded width pal selected))))
                                'switchboard-group 'recent)
                    (switchboard--eol bg))
            (unless (memq 'recent switchboard--folded)
              (dolist (entry switchboard--recent)
                (insert (propertize (let ((selected (eq entry at-closed)))
                                      (switchboard--cached
                                       (list 'recent entry width selected
                                             (switchboard--ago (plist-get entry :closed))
                                             (file-directory-p (plist-get entry :dir)))
                                       (lambda ()
                                         (switchboard--recent-row entry width pal selected))))
                                    'switchboard-recent entry)
                        (switchboard--eol bg)))))
          (goto-char (point-min))
          (when-let* ((m (cond (at-group
                                (text-property-search-forward 'switchboard-group at-group #'equal))
                               (at-closed
                                (text-property-search-forward 'switchboard-recent at-closed #'eq))
                               (selected
                                (text-property-search-forward 'switchboard-session selected #'eq)))))
            (goto-char (prop-match-beginning m)))
          (setq switchboard--drawn-selection (or selected at-group at-closed))
          (when win (set-window-point win (point)))
          (force-mode-line-update)))))
  (switchboard--flush-images))

(defun switchboard--insert-helpers (s depth selected width pal bg)
  "Insert a line for each of S's helpers, DEPTH steps in, and for theirs.
Unlike a subagent's, a helper's line is a session's: moving by rows lands
on it, and the keys for a session work on it."
  (let* ((helpers (switchboard--nested-helpers s))
         (final (car (last helpers))))
    (dolist (h helpers)
      (let ((last (and (eq h final) (null (switchboard-session-agents s))))
            (sel (eq h selected)))
        (insert (propertize (switchboard--cached
                             (list 'helper (copy-sequence h) depth last width sel
                                   (and (switchboard--on-screen-p h) t)
                                   (switchboard--age h) (switchboard--spinner-key h))
                             (lambda () (switchboard--helper-row h depth last width sel pal)))
                            'switchboard-session h)
                (switchboard--eol bg)))
      (switchboard--insert-helpers h (1+ depth) selected width pal bg))))

(defun switchboard--insert-agents (s width pal bg)
  "Insert a line for each of S's subagents, up to `switchboard--agent-lines'.
They carry no `switchboard-session', so moving by rows passes over them."
  (let* ((agents (switchboard--agents-shown s))
         (lines (seq-take agents switchboard--agent-lines))
         (hidden (- (length agents) (length lines))))
    (dolist (a lines)
      (let ((last (eq a (car (last lines)))))
        (insert (propertize (switchboard--cached
                             (list 'agent a last width (switchboard--agent-age a)
                                   (and (eq (switchboard-agent-status a) 'running) (float-time)))
                             (lambda () (switchboard--agent-row a last width pal)))
                            'switchboard-agent-of s)
                (switchboard--eol bg))))
    (when (> hidden 0)
      (insert (propertize (switchboard--cached
                           (list 'agents-more (mapcar #'switchboard-agent-status agents) hidden width)
                           (lambda () (switchboard--agents-more-row agents hidden width pal)))
                          'switchboard-agent-of s)
              (switchboard--eol bg)))))

(defun switchboard--row-key ()
  "The session, group key or closed session's entry of the row at point."
  (let ((bol (line-beginning-position)))
    (or (get-text-property bol 'switchboard-session)
        (get-text-property bol 'switchboard-group)
        (get-text-property bol 'switchboard-recent))))

(defun switchboard--follow-point ()
  "Redraw when point lands on a different row, to move the highlight."
  (unless (equal (switchboard--row-key) switchboard--drawn-selection)
    (switchboard--render)))

(defun switchboard--schedule-render ()
  (unless switchboard--render-timer
    (setq switchboard--render-timer (run-at-time 0.05 nil #'switchboard--render))))

(defun switchboard--on-theme-change (&rest _)
  "Redraw in the new theme's colors; the images take them from its faces."
  (when (get-buffer switchboard--buffer-name)
    (switchboard--schedule-render)))

(add-hook 'enable-theme-functions #'switchboard--on-theme-change)

(defun switchboard--tick ()
  "Redraw for the spinner and ages while the list is on screen.
An error stops the ticking, rather than repeating twice a second: g
redraws, and starts it again."
  (condition-case err
      (if (get-buffer-window switchboard--buffer-name t)
          (unless (and (not (switchboard--prune-agents))
                       (equal (switchboard--clock) switchboard--drawn-clock))
            (switchboard--render))
        (switchboard--stop-tick))
    (error
     (switchboard--stop-tick)
     (message "Switchboard: stopped redrawing after an error, %S; g tries again"
              (error-message-string err)))))

(defun switchboard--start-tick ()
  (unless switchboard--tick-timer
    (setq switchboard--tick-timer (run-at-time 0.5 0.5 #'switchboard--tick))))

(defun switchboard--stop-tick ()
  (when switchboard--tick-timer
    (cancel-timer switchboard--tick-timer)
    (setq switchboard--tick-timer nil)))

(defvar-keymap switchboard-list-mode-map
  :parent special-mode-map
  "RET" #'switchboard-open
  "<mouse-1>" #'switchboard-click
  "<down-mouse-1>" #'ignore           ; no drag-to-select over the images
  "SPC" #'switchboard-peek
  "j" #'switchboard-next-line
  "k" #'switchboard-previous-line
  "n" #'switchboard-next-attention
  "c" #'switchboard-new
  "m" #'switchboard-mark
  "u" #'switchboard-unmark-all
  "b" #'switchboard-broadcast
  "r" #'switchboard-resume
  "p" #'switchboard-pause
  "R" #'switchboard-rename
  "x" #'switchboard-kill
  "P" #'switchboard-prune-worktrees
  "d" #'switchboard-diff
  "D" #'switchboard-magit
  "." #'switchboard-act
  "o" #'switchboard-open-pr
  "/" #'switchboard-filter
  "TAB" #'switchboard-fold
  "K" #'switchboard-move-group-up
  "J" #'switchboard-move-group-down
  "M-<up>" #'switchboard-move-group-up
  "M-<down>" #'switchboard-move-group-down
  "t" #'switchboard-toggle-grouping
  "v" #'switchboard-toggle-compact
  "s" #'switchboard-split
  "!" #'switchboard-shell
  "z" #'switchboard-zoom
  "g" #'switchboard-refresh
  "?" #'switchboard-help
  "q" #'quit-window
  "1" #'switchboard-jump "2" #'switchboard-jump "3" #'switchboard-jump
  "4" #'switchboard-jump "5" #'switchboard-jump "6" #'switchboard-jump
  "7" #'switchboard-jump "8" #'switchboard-jump "9" #'switchboard-jump)

(define-derived-mode switchboard-list-mode special-mode "Switchboard"
  "The session list.

\\{switchboard-list-mode-map}"
  (setq-local truncate-lines t
              cursor-type nil
              ;; Evil would bring back its box cursor, which draws a second
              ;; border around the row's image.  (nil) means no cursor to it.
              evil-emacs-state-cursor '(nil)
              ;; No fringes, so the rows reach the window's edges.
              left-fringe-width 0
              right-fringe-width 0
              ;; The list draws its own selection; hl-line would paint the
              ;; end of the selected row's line.  Global hl-line takes the
              ;; buffers this matches (Doom has it match special modes).
              global-hl-line-buffers nil
              line-spacing 0
              ;; None, so its bottom lines up with the terminal's, which has none.
              mode-line-format nil
              header-line-format '(:eval switchboard--header-image))
  ;; Half-size text: the list is images, and Emacs keeps a window's last
  ;; column (see `switchboard--eol') a character wide, so a smaller one
  ;; leaves less of a gap at the rows' right.
  (face-remap-add-relative 'default 'switchboard-sidebar '(:height 0.5))
  (face-remap-add-relative 'header-line 'switchboard-sidebar '(:box nil :underline nil))
  (face-remap-add-relative 'fringe 'switchboard-sidebar)
  ;; Every redraw erases the rows, and undo would keep each one's SVG data.
  ;; Undo limits count characters, a row is one, so it grew past a gigabyte.
  (buffer-disable-undo)
  (add-hook 'post-command-hook #'switchboard--follow-point nil t))

(with-eval-after-load 'hl-line
  ;; Emacs opens on the list before hl-line loads, and Doom then sets its
  ;; `global-hl-line-buffers' with `setq': run with the list current, that
  ;; replaced the list's nil, and hl-line painted the column at the rows'
  ;; right.  Doom's setup was added first, so this runs after it.
  (dolist (buf (buffer-list))
    (with-current-buffer buf
      (when (derived-mode-p 'switchboard-list-mode)
        (setq-local global-hl-line-buffers nil)))))

(with-eval-after-load 'evil
  (evil-set-initial-state 'switchboard-list-mode 'emacs))

(defun switchboard--buffer ()
  (or (get-buffer switchboard--buffer-name)
      (with-current-buffer (get-buffer-create switchboard--buffer-name)
        (switchboard-list-mode)
        (current-buffer))))

(defun switchboard--display-sidebar ()
  "Show the list in a left side window; return the window."
  (let ((win (display-buffer-in-side-window
              (switchboard--buffer)
              `((side . left) (slot . 0) (window-width . ,switchboard-sidebar-width)
                (preserve-size . (t . nil))
                (window-parameters . ((no-delete-other-windows . t)))))))
    (set-window-dedicated-p win t)
    (set-window-fringes win 0 0)
    (switchboard--start-tick)
    (switchboard--menubar-autostart)
    (switchboard--render)
    win))

;;;###autoload
(defun switchboard ()
  "Show the session list and select it.
After a restart, saved sessions come back as EXITED; r or
`switchboard-resume-all' restarts them."
  (interactive)
  (unless switchboard--sessions
    (when-let* ((added (switchboard--load)))
      (message "Restored %d saved session%s; %s resumes them all"
               (length added) (if (cdr added) "s" "")
               (substitute-command-keys "\\[switchboard-resume-all]"))))
  (select-window (switchboard--display-sidebar)))

;;;###autoload
(defun switchboard-maybe-open ()
  "Open the session list if `switchboard-open-at-startup' says to.
Emacs must have a frame to show it in, and no file or directory to open."
  (when (and switchboard-open-at-startup
             (not noninteractive)
             (not (daemonp))
             (not (cl-some (lambda (arg) (not (string-prefix-p "-" arg)))
                           (cdr command-line-args))))
    (switchboard)))

;; Checks the setting first, so that leaving it off doesn't load this file.
;;;###autoload (add-hook 'window-setup-hook (lambda () (when switchboard-open-at-startup (switchboard-maybe-open))) 90)

;;;###autoload
(defun switchboard-toggle-focus ()
  "Move between the session list and the terminal you last used."
  (interactive)
  (if (eq (current-buffer) (get-buffer switchboard--buffer-name))
      (select-window (switchboard--main-window))
    (switchboard)))


;;; Drawer: a shell under a session

(defcustom switchboard-drawer-height 0.35
  "Fraction of a session's window that a drawer split takes."
  :type 'float)

(defvar-local switchboard--drawer-of nil
  "The session whose worktree this drawer terminal runs in.
Separate from `switchboard--session' so a drawer's keys and exit never
touch the agent's status.")
(put 'switchboard--drawer-of 'permanent-local t)

(defun switchboard--drawer-window-p (window)
  (buffer-local-value 'switchboard--drawer-of (window-buffer window)))

(defun switchboard--drawer-name (s kind)
  (format "*sb:%s %s*" (switchboard-session-name s) kind))

(defun switchboard--current ()
  "The session meant: at point in the list, this buffer's, or the main window's."
  (or (and (eq (current-buffer) (get-buffer switchboard--buffer-name))
           (get-text-property (point) 'switchboard-session))
      switchboard--session
      switchboard--drawer-of
      (buffer-local-value 'switchboard--session (window-buffer (switchboard--main-window)))
      (user-error "No session here")))

(defun switchboard--open-drawer (s kind program args)
  "Show S's KIND terminal in a split below S, starting PROGRAM if it isn't running."
  (require 'ghostel)
  (unless (buffer-live-p (switchboard-session-buffer s))
    (user-error "%s has no terminal; r resumes it" (switchboard--title s)))
  (let* ((buf (get-buffer-create (switchboard--drawer-name s kind)))
         (fresh (not (process-live-p (get-buffer-process buf))))
         (above (or (get-buffer-window (switchboard-session-buffer s))
                    (switchboard--show s)))
         (win (or (get-buffer-window buf)
                  (seq-find #'switchboard--drawer-window-p (window-list nil 'nomini))
                  (split-window above (- (max 6 (round (* switchboard-drawer-height
                                                          (window-total-height above)))))
                                'below))))
    (set-window-buffer win buf)
    (select-window win)
    (when fresh
      (with-current-buffer buf (setq default-directory (switchboard--work-dir s)))
      (let ((default-directory (switchboard--work-dir s))
            (process-environment
             (cl-remove-if (lambda (v) (string-match-p switchboard--inherited-env v))
                           process-environment)))
        (ghostel-exec buf program args))
      (with-current-buffer buf
        (setq-local switchboard--drawer-of s
                    nobreak-char-display nil)
        (switchboard-terminal-mode)))
    buf))

(defun switchboard--follow-drawer (s)
  "When switching to S, point an open drawer at S's shell, or close it."
  (dolist (w (window-list nil 'nomini))
    (let ((of (switchboard--drawer-window-p w)))
      (when (and of (not (eq of s)))
        (let ((shell (get-buffer (switchboard--drawer-name s "shell"))))
          (if (and shell (process-live-p (get-buffer-process shell)))
              (set-window-buffer w shell)
            (ignore-errors (delete-window w))))))))

;;;###autoload
(defun switchboard-shell ()
  "Toggle a shell in the current session's worktree, in a split below it.
The shell keeps running while hidden; `exit' closes it for good."
  (interactive)
  (let* ((s (switchboard--current))
         (buf (get-buffer (switchboard--drawer-name s "shell")))
         (win (and buf (get-buffer-window buf))))
    (if win
        (progn
          (when (eq win (selected-window))
            (select-window (or (get-buffer-window (switchboard-session-buffer s))
                               (switchboard--main-window))))
          (delete-window win))
      (let ((shell (ensure-list ghostel-shell)))
        (switchboard--open-drawer s "shell" (car shell) (cdr shell))))))

;;;###autoload
(defun switchboard-zoom ()
  "Give the whole area to the agent or its shell, whichever you're in.
Again brings the split back; the hidden one keeps running.  Outside a
session it maximizes the window instead (`doom/window-maximize-buffer')."
  (interactive)
  (let* ((s (or (and (eq (current-buffer) (get-buffer switchboard--buffer-name))
                     (get-text-property (point) 'switchboard-session))
                switchboard--session switchboard--drawer-of))
         (agent (and s (switchboard-session-buffer s)))
         (shell (and s (get-buffer (switchboard--drawer-name s "shell"))))
         (agent-w (and (buffer-live-p agent) (get-buffer-window agent)))
         (shell-w (and shell (get-buffer-window shell))))
    (cond
     ((not s)
      (if (fboundp 'doom/window-maximize-buffer)
          (call-interactively #'doom/window-maximize-buffer)
        (delete-other-windows)))
     ;; Both showing: keep the one you're in.
     ((and agent-w shell-w)
      (delete-window (if (eq (selected-window) shell-w) agent-w shell-w)))
     ;; Agent alone: bring its shell back below.
     (agent-w
      (unless (and shell (process-live-p (get-buffer-process shell)))
        (user-error (substitute-command-keys
                     "No shell to split with; \\[switchboard-shell] opens one")))
      (let ((win (split-window agent-w (- (max 6 (round (* switchboard-drawer-height
                                                            (window-total-height agent-w)))))
                               'below)))
        (set-window-buffer win shell)))
     ;; Shell alone: bring the agent back above, keeping the shell's size.
     (shell-w
      (let ((win (split-window shell-w (- (window-total-height shell-w)
                                          (max 6 (round (* switchboard-drawer-height
                                                           (window-total-height shell-w)))))
                               'below)))
        ;; split-window gives the new window the bottom; swap so the shell stays below.
        (set-window-buffer win shell)
        (set-window-buffer shell-w agent)
        (when (eq (selected-window) shell-w) (select-window win))))
     (t (user-error "%s isn't on screen" (switchboard--title s))))))


;;; Commands

(defun switchboard--at-point (&optional or-closed)
  "The session on this line, or with OR-CLOSED a recently closed one's entry."
  (or (get-text-property (point) 'switchboard-session)
      (and or-closed (get-text-property (point) 'switchboard-recent))
      (user-error "No session on this line")))

(defun switchboard--main-window ()
  "The window sessions open in: the most recent one outside the list and drawers."
  (let ((usable (lambda (w) (not (or (window-parameter w 'window-side)
                                     (switchboard--drawer-window-p w))))))
    (if (funcall usable (selected-window))
        (selected-window)
      (or (car (sort (seq-filter usable (window-list nil 'nomini))
                     (lambda (a b) (> (window-use-time a) (window-use-time b)))))
          (window-main-window)))))

(defun switchboard--show (s &optional select)
  (let ((win (switchboard--main-window)))
    (set-window-buffer win (switchboard-session-buffer s))
    (switchboard--follow-drawer s)
    (when select (select-window win))
    (switchboard--refit win)
    (switchboard--select-row s)
    (switchboard--clear-notification s)
    (switchboard--schedule-render)
    win))

(defun switchboard--select-row (s)
  "Move the list's point to S's row, so the highlight follows what's shown."
  (when-let* ((buf (get-buffer switchboard--buffer-name)))
    (with-current-buffer buf
      (let ((pos (save-excursion
                   (goto-char (point-min))
                   (when-let* ((m (text-property-search-forward 'switchboard-session s #'eq)))
                     (prop-match-beginning m)))))
        (when pos
          (goto-char pos)
          (when-let* ((win (get-buffer-window buf t)))
            (set-window-point win pos)))))))

(defun switchboard--refit (win)
  "Resize WIN's terminal to WIN and scroll it to the bottom.
Sometimes a terminal ends up taller than its window, cutting off the
last rows; this puts it right whenever you switch to it."
  (with-current-buffer (window-buffer win)
    (when (bound-and-true-p ghostel--term)
      (redisplay)                       ; settle the header line's height
      (ghostel--adjust-size win t)
      (ghostel--anchor-window win t))))

(defun switchboard-open (s)
  "Show session S and select its terminal; reopen it if it was closed."
  (interactive (list (switchboard--at-point t)))
  (cond ((not (switchboard-session-p s)) (switchboard-reopen s))
        ((buffer-live-p (switchboard-session-buffer s)) (switchboard--show s t))
        (t (user-error "%s has no buffer; r resumes it" (switchboard--title s)))))

(defun switchboard-peek (s)
  "Show session S without leaving the list."
  (interactive (list (switchboard--at-point)))
  (when (buffer-live-p (switchboard-session-buffer s))
    (switchboard--show s)))

;;;###autoload
(defun switchboard-next-session (&optional n)
  "Show the Nth next session in list order, like switching tabs.
In the list it moves the selection and previews; in a session it shows
the next one in the same window. Anywhere else it is `next-buffer'."
  (interactive "p")
  (let* ((n (or n 1))
         (list-p (eq (current-buffer) (get-buffer switchboard--buffer-name)))
         (here (if list-p (get-text-property (point) 'switchboard-session) switchboard--session))
         (order (cl-remove-if-not (lambda (s) (buffer-live-p (switchboard-session-buffer s)))
                                  (switchboard--visible))))
    (cond
     ((not (or list-p here))
      (if (< n 0) (previous-buffer (- n)) (next-buffer n)))
     (order
      (let* ((i (cl-position here order))
             (next (nth (if i (mod (+ i n) (length order)) (if (> n 0) 0 (1- (length order))))
                        order)))
        (if (not list-p)
            (switchboard--show next t)
          (switchboard-peek next)))))))

;;;###autoload
(defun switchboard-previous-session (&optional n)
  "Show the Nth previous session in list order; see `switchboard-next-session'."
  (interactive "p")
  (switchboard-next-session (- (or n 1))))

(defun switchboard-click (event)
  "Do what RET, TAB or n would on the line clicked: open, fold, or jump."
  (interactive "e")
  (mouse-set-point event)
  (cond ((get-text-property (point) 'switchboard-session)
         (switchboard-open (get-text-property (point) 'switchboard-session)))
        ((get-text-property (point) 'switchboard-recent)
         (switchboard-reopen (get-text-property (point) 'switchboard-recent)))
        ((get-text-property (point) 'switchboard-group) (switchboard-fold))
        ((get-text-property (point) 'switchboard-banner) (switchboard-next-attention))))

(defun switchboard-jump ()
  "Open the Nth listed session, N being the digit typed."
  (interactive)
  (let ((s (nth (1- (- last-command-event ?0)) (switchboard--visible))))
    (if s (switchboard-open s) (user-error "No session %c" last-command-event))))

(defun switchboard-next-line (&optional n)
  "Move to the next session or group row (previous with negative N)."
  (interactive "p")
  (let ((here (switchboard--row-key))
        (step (if (< (or n 1) 0) -1 1)))
    (dotimes (_ (abs (or n 1)))
      (while (and (zerop (forward-line step))
                  (not (bobp)) (not (eobp))
                  (let ((k (switchboard--row-key)))
                    (or (null k) (equal k here)))))
      (setq here (switchboard--row-key)))
    ;; Land on the first line of a two-line row.
    (while (and (not (bobp))
                (eq (get-text-property (1- (line-beginning-position)) 'switchboard-session)
                    (get-text-property (point) 'switchboard-session))
                (get-text-property (point) 'switchboard-session))
      (forward-line -1))))

(defun switchboard-previous-line (&optional n)
  "Move to the previous session or group row."
  (interactive "p")
  (switchboard-next-line (- (or n 1))))

;;;###autoload
(defun switchboard-next-attention ()
  "Open the next session that needs you.
Order: permission prompts (oldest first), errors, then work gone wrong:
failed checks, changes requested and conflicts; then unread finished
turns, and the rest of `switchboard-attention'."
  (interactive)
  (let* ((queue (switchboard--attention-queue))
         (current (buffer-local-value 'switchboard--session
                                      (window-buffer (switchboard--main-window))))
         (next (or (cadr (memq current queue)) (car queue))))
    (if (not next)
        (message "Nothing needs you")
      (switchboard-open next)
      (message "%s: %s (%d in queue)" (switchboard--title next)
               (switchboard--attention-text next) (length queue)))))

(defun switchboard--attention-text (s)
  "What S needs from you, in words, for the echo area."
  (let ((pr (switchboard-session-pr s)))
    (pcase (switchboard--attention s)
      ('failing (format "checks failed on #%d%s" (plist-get pr :number)
                        (if (plist-get pr :failed)
                            (concat ": " (string-join (plist-get pr :failed) ", "))
                          "")))
      ('changes (format "changes requested on #%d" (plist-get pr :number)))
      ('conflicts (format "#%d conflicts with its base" (plist-get pr :number)))
      ('approved (format "#%d is approved" (plist-get pr :number)))
      ('review (let ((n (length (switchboard--new-feedback pr (switchboard--opened s)))))
                 (format "%d new comment%s on #%d; o opens it"
                         n (if (= n 1) "" "s") (plist-get pr :number))))
      ('committed (format "%d commit%s with no pull request" (switchboard-session-ahead s)
                          (if (= 1 (switchboard-session-ahead s)) "" "s")))
      ('merged (format "#%d is merged; x closes it" (plist-get pr :number)))
      (_ (switchboard--label s)))))

(defun switchboard-mark (s)
  "Toggle the broadcast mark on S."
  (interactive (list (switchboard--at-point)))
  (setf (switchboard-session-marked s) (not (switchboard-session-marked s)))
  (switchboard--render)
  (switchboard-next-line))

(defun switchboard-unmark-all ()
  "Clear every broadcast mark."
  (interactive)
  (dolist (s switchboard--sessions) (setf (switchboard-session-marked s) nil))
  (switchboard--render))

(defun switchboard--send (s text)
  "Type TEXT into S and press RET."
  (with-current-buffer (switchboard-session-buffer s)
    (ghostel-paste-string text)
    ;; Give the TUI a beat to take the paste before submitting it.
    (run-at-time 0.15 nil (lambda (buf)
                            (when (buffer-live-p buf)
                              (with-current-buffer buf (ghostel-send-key "return"))))
                 (current-buffer))))

(defun switchboard-broadcast (text)
  "Send TEXT to every marked session that is ready for it."
  (interactive
   (let ((targets (cl-remove-if-not #'switchboard-session-marked switchboard--sessions)))
     (unless targets (user-error "Mark sessions with m first"))
     (list (read-string (format "Send to %s: "
                                (mapconcat #'switchboard--title targets ", "))))))
  (let ((sent 0))
    (dolist (s switchboard--sessions)
      (when (and (switchboard-session-marked s)
                 (memq (switchboard-session-status s) '(ready stopped error))
                 (buffer-live-p (switchboard-session-buffer s)))
        (switchboard--send s text)
        (setf (switchboard-session-marked s) nil)
        (cl-incf sent)))
    (message "Sent to %d session%s; busy ones stay marked" sent (if (= sent 1) "" "s"))
    (switchboard--render)))

(defun switchboard-rename (s name)
  "Call session S NAME from now on; its agent's titles no longer replace it.
An empty NAME hands naming back to the agent."
  (interactive (let ((s (switchboard--at-point)))
                 (list s (read-string "Rename to (empty: let the agent name it): "
                                      (switchboard--title s)))))
  (if (string-blank-p name)
      (setf (switchboard-session-named s) nil
            (switchboard-session-title s) (switchboard--harness-title s))
    (setf (switchboard-session-title s) name
          (switchboard-session-named s) t))
  (switchboard--rename-buffer s)
  (switchboard--save-soon)
  (switchboard--render))

(defun switchboard-kill (s)
  "Kill session S.
If it works in a worktree no other session uses, ask first whether to
remove that too, and its branch if it's merged.  Kept, it's for
`switchboard-prune-worktrees' to clear later."
  (interactive (list (switchboard--at-point t)))
  (if (not (switchboard-session-p s))
      (switchboard-forget s)
    (when-let* ((worktree (switchboard--session-worktree s))
                (choice (switchboard--kill-choice s worktree)))
      (when (buffer-live-p (switchboard-session-buffer s))
        (let ((kill-buffer-query-functions nil)
              (ghostel-query-before-killing nil))
          (kill-buffer (switchboard-session-buffer s))))
      (when-let* ((buf (get-buffer (switchboard--drawer-name s "shell"))))
        (let ((kill-buffer-query-functions nil)
              (ghostel-query-before-killing nil))
          (kill-buffer buf)))
      (switchboard--clear-notification s)
      (switchboard--stop-helpers s)
      (setq switchboard--sessions (delq s switchboard--sessions))
      ;; One whose worktree goes is listed under "Cleaning up" until it's gone.
      (unless (or (switchboard--nested-p s) (eq choice 'remove))
        (switchboard--remember-closed s))
      (switchboard--after-kill s worktree choice)
      (switchboard--save-soon)
      (switchboard--render))))

(defun switchboard-reopen (entry)
  "Bring back a closed session, ENTRY in the list's recent ones.
It resumes in its folder, or where `switchboard--resume-dir' says if
that's gone, continuing the same conversation."
  (let ((s (apply #'switchboard--session-create :status 'exited
                  (cl-loop for (k v) on entry by #'cddr
                           unless (eq k :closed) nconc (list k v)))))
    (switchboard--resume-dir s)         ; stays listed if there's nowhere to
    (setq switchboard--recent (delq entry switchboard--recent)
          switchboard--sessions (append switchboard--sessions (list s)))
    (switchboard--save-soon)
    (switchboard-resume s)))

(defun switchboard--resume-dir (s)
  "The folder to resume S in: the one it started in.
If that's gone, a worktree removed since, it's the checkout S last
worked in, or else its project's main one.  Signal an error if S can't
continue its conversation from another folder."
  (let ((dir (switchboard-session-dir s))
        (cwd (switchboard-session-cwd s))
        (root (switchboard-session-root s)))
    (cond ((file-directory-p dir) dir)
          ;; Without an id it would continue that folder's latest, someone
          ;; else's; Pi looks an id up by folder, and starts afresh.
          ((and (switchboard-session-resume-id s)
                (not (eq (switchboard-session-harness s) 'pi))
                (cond ((and cwd (file-directory-p cwd))
                       (or (car (switchboard--checkout cwd)) (file-name-as-directory cwd)))
                      ((and root (file-directory-p root))
                       (switchboard--main-checkout root)))))
          (t (user-error "Can't resume %s: its folder, %s, is gone"
                         (switchboard--title s) (abbreviate-file-name dir))))))

(defun switchboard-forget (entry)
  "Drop ENTRY from the list's recently closed sessions."
  (setq switchboard--recent (delq entry switchboard--recent))
  (switchboard--render))

(defun switchboard--session-worktree (s)
  "The linked worktree S works in, if no other session uses it:
\(DIR ROOT BRANCH MERGED DIRTY), as `switchboard--worktree-info' says.
Its own, made when it started, or one its agent moved to.  t if none."
  (let* ((norm (lambda (d) (file-name-as-directory (expand-file-name d))))
         ;; Its helpers in this project go when it does.
         (gone (cons s (switchboard--nested-descendants s)))
         (used (cl-loop for o in switchboard--sessions
                        unless (memq o gone)
                        nconc (list (funcall norm (switchboard-session-dir o))
                                    (funcall norm (switchboard--work-dir o)))))
         (candidates (delete-dups
                      (delq nil (list (and (switchboard-session-worktree s)
                                           (funcall norm (switchboard--work-dir s)))
                                      (let ((dir (funcall norm (switchboard-session-dir s))))
                                        (and (string-prefix-p (expand-file-name
                                                               switchboard-worktree-directory)
                                                              dir)
                                             dir)))))))
    (or (cl-loop for dir in candidates
                 for info = (and (file-directory-p dir) (not (member dir used))
                                 (switchboard--worktree-info dir t))
                 ;; The main checkout isn't one to remove.
                 when (and info (not (equal (funcall norm (car info)) dir)))
                 return (cons dir info))
        t)))

(defun switchboard--kill-choice (s worktree)
  "Ask whether to kill S, and if WORKTREE isn't t, whether to remove it.
Return `remove', `keep' or nil, to leave S be."
  (let ((working (if (eq (switchboard-session-status s) 'working) " (working!)" "")))
    (pcase worktree
      ('t (and (y-or-n-p (format "Kill %s%s? " (switchboard--title s) working)) 'keep))
      (`(,dir ,_ ,branch ,merged ,dirty)
       (let ((answer (car (read-multiple-choice
                           (format "Kill %s%s?  It works in %s on %s, %s.  Remove that worktree?"
                                   (switchboard--title s) working
                                   (abbreviate-file-name (directory-file-name dir))
                                   (if (string-empty-p (or branch "")) "no branch" branch)
                                   (cond (dirty "with uncommitted changes")
                                         (merged "merged")
                                         (t "not merged; its branch stays")))
                           '((?y "yes" "Kill it, then remove its worktree, and its branch if merged")
                             (?k "keep" "Kill it and keep its worktree")
                             (?n "cancel" "Leave it running"))))))
         (pcase answer
           (?y (and (or (not dirty)
                        (yes-or-no-p (format "Throw away the uncommitted changes in %s? "
                                             (abbreviate-file-name dir))))
                    'remove))
           (?k 'keep)))))))

(defun switchboard--after-kill (s worktree choice)
  "Start removing WORKTREE, S's, if CHOICE is `remove'; say what happens."
  (pcase worktree
    ('t (message "Killed %s" (switchboard--title s)))
    (`(,dir ,root ,branch ,merged ,_)
     (let ((where (abbreviate-file-name (directory-file-name dir)))
           (title (switchboard--title s)))
       (if (not (eq choice 'remove))
           (message "Killed %s; kept %s.  P removes it later" title where)
         (message "Killed %s; removing %s" title where)
         (switchboard--remove-worktree
          title dir root branch merged
          (lambda (ok)
            (cond ((not ok) (message "Couldn't remove %s, %s's worktree" where title))
                  ((or merged (string-empty-p (or branch "")))
                   (message "Removed %s%s, %s's worktree" where
                            (if merged (format " and branch %s" branch) "") title))
                  (t (message "Removed %s, %s's worktree; kept unmerged branch %s"
                              where title branch))))
          (and (not (switchboard--nested-p s))
               (append (list :closed (float-time)) (switchboard--plist s)))))))))

(defvar switchboard--cleaning nil
  "Worktrees being removed, or waiting their turn, oldest first: plists
of :title, what the list calls it, :dir, :root, :branch, :delete-branch,
:process once it's started, :done, called with whether it went, and
:closed, a killed session's entry for recently closed.")

(defvar switchboard--cleaning-timer nil)

(defun switchboard--remove-worktree (title dir root branch delete-branch &optional done closed)
  "Remove the worktree at DIR from ROOT, and BRANCH if DELETE-BRANCH, in
the background: a big one takes a while.  It's listed as TITLE under
\"Cleaning up\" until it's gone; then DONE, if any, is called with
whether it went, and CLOSED, a killed session's entry, is listed as
recently closed.  One removal runs at a time: git locks the refs that
deleting a branch changes."
  (setq switchboard--cleaning
        (append switchboard--cleaning
                (list (list :title title :dir dir :root root :branch branch
                            :delete-branch delete-branch :done done :closed closed))))
  (switchboard--check-cleaning)
  (unless switchboard--cleaning-timer
    (setq switchboard--cleaning-timer (run-with-timer 1 1 #'switchboard--check-cleaning))))

(defun switchboard--start-removal (e)
  "Start removing the worktree cleanup entry E names; return the process."
  (let ((default-directory (plist-get e :root))
        (branch (plist-get e :branch)))
    (make-process
     :name "switchboard-remove-worktree" :noquery t :connection-type 'pipe :buffer nil
     :command (list "sh" "-c"
                    (concat "git worktree remove --force \"$1\" > /dev/null 2>&1 || exit 1;"
                            " [ -z \"$2\" ] || git branch -D \"$2\" > /dev/null 2>&1; exit 0")
                    "sh" (directory-file-name (plist-get e :dir))
                    (if (and (plist-get e :delete-branch) branch) branch ""))
     :sentinel #'ignore)))

(defun switchboard--check-cleaning ()
  "Finish the worktree removals that ended and start the next one.
Run every second while any are listed under \"Cleaning up\"."
  (let ((changed nil))
    (while (when-let* ((e (car switchboard--cleaning))
                       (proc (or (plist-get e :process)
                                 (let ((p (switchboard--start-removal e)))
                                   (setf (plist-get (car switchboard--cleaning) :process) p)
                                   (setq changed t)
                                   p))))
             (unless (process-live-p proc)
               (pop switchboard--cleaning)
               (setq changed t)
               (when-let* ((closed (plist-get e :closed)))
                 (setq switchboard--recent
                       (seq-take (cons closed
                                       (cl-remove (plist-get closed :id) switchboard--recent
                                                  :key (lambda (r) (plist-get r :id))
                                                  :test #'equal))
                                 switchboard--recent-max)))
               (when-let* ((done (plist-get e :done)))
                 (funcall done (eq (process-exit-status proc) 0)))
               t)))
    (when changed (switchboard--render)))
  (when (and (null switchboard--cleaning) switchboard--cleaning-timer)
    (cancel-timer switchboard--cleaning-timer)
    (setq switchboard--cleaning-timer nil)))

(defun switchboard--linked-worktrees (root)
  "The linked worktrees of the repository at ROOT, not its main checkout."
  (when-let* (((file-directory-p root))
              (out (switchboard--git root "worktree" "list" "--porcelain")))
    (cdr (cl-loop for line in (split-string out "\n" t)
                  when (string-prefix-p "worktree " line)
                  collect (file-name-as-directory (substring line (length "worktree ")))))))

(defun switchboard--orphan-worktrees ()
  "Worktrees no session uses: those under `switchboard-worktree-directory',
and every linked worktree of the projects Switchboard knows, wherever
its agent made it.  Return a list of (DIR ROOT BRANCH MERGED DIRTY).
Folders are compared with links resolved, as git reports them."
  (let* ((norm (lambda (d) (file-name-as-directory (file-truename d))))
         (used (cl-loop for s in switchboard--sessions
                        nconc (list (funcall norm (switchboard-session-dir s))
                                    (funcall norm (switchboard--work-dir s)))))
         (top (expand-file-name switchboard-worktree-directory))
         (dirs (delete-dups
                (mapcar norm
                        (append
                         (cl-loop for repo in (and (file-directory-p top)
                                                   (directory-files top t "\\`[^.]"))
                                  when (file-directory-p repo)
                                  append (directory-files repo t "\\`[^.]"))
                         (cl-loop for root in (delete-dups
                                               (append (switchboard--known-projects)
                                                       (mapcar (lambda (e)
                                                                 (funcall norm (plist-get e :root)))
                                                               switchboard--recent)))
                                  append (switchboard--linked-worktrees root)))))))
    (cl-loop for dir in dirs
             for info = (and (file-directory-p dir) (not (member dir used))
                             (switchboard--worktree-info dir t))
             ;; The main checkout isn't one to remove.
             when (and info (not (equal (funcall norm (car info)) dir)))
             collect (cons dir info))))

(defun switchboard--worktree-info (dir &optional fetch)
  "(ROOT BRANCH MERGED DIRTY) for the worktree at DIR, or nil if it isn't one.
ROOT is its project's main checkout; MERGED means BRANCH is merged into
the branch checked out there, or went in through a merged pull request;
DIRTY, that DIR has uncommitted changes.  With FETCH, the repository's
pull requests are read for that if they haven't been."
  (when-let* ((common (switchboard--git dir "rev-parse" "--path-format=absolute"
                                        "--git-common-dir")))
    (let ((root (file-name-as-directory (file-name-directory (directory-file-name common))))
          (branch (switchboard--git dir "branch" "--show-current")))
      (list root branch
            (and branch (not (string-empty-p branch))
                 (or (switchboard--git root "merge-base" "--is-ancestor" branch "HEAD")
                     (switchboard--merged-by-pr-p root branch fetch))
                 t)
            (not (string-empty-p (or (switchboard--git dir "status" "--porcelain") "")))))))

(defun switchboard-prune-worktrees ()
  "Remove worktrees that no session uses, with their branches.
You pick which; each is marked merged (into its project's checked-out
branch) or not, and dirty if it has uncommitted changes.  A dirty
worktree or an unmerged branch is only removed once you confirm it."
  (interactive)
  (let* ((orphans (or (switchboard--orphan-worktrees)
                      (user-error "No worktrees without a session")))
         (label (pcase-lambda (`(,dir ,_ ,branch ,merged ,dirty))
                  (format "%s  %s%s%s" (abbreviate-file-name (directory-file-name dir))
                          (or branch "?") (if merged "  merged" "  unmerged")
                          (if dirty "  dirty" ""))))
         (choices (mapcar (lambda (o) (cons (funcall label o) o)) orphans))
         (picked (completing-read-multiple "Remove worktrees: " choices nil t))
         ;; Asked about each first; then they go in the background.
         (go (cl-loop
              for o in (mapcar (lambda (p) (cdr (assoc p choices))) picked)
              for (dir _root branch merged dirty) = o
              when (or (not dirty)
                       (yes-or-no-p (format "%s has uncommitted changes.  Throw them away? "
                                            (abbreviate-file-name dir))))
              collect (append o (list (or merged
                                          (and branch (not (string-empty-p branch))
                                               (y-or-n-p (format "%s isn't merged.  Delete it anyway? "
                                                                 branch))))))))
         (left (length go))
         (removed 0))
    (if (null go)
        (message "Removed no worktrees")
      (message "Removing %d worktree%s" left (if (= left 1) "" "s"))
      (pcase-dolist (`(,dir ,root ,branch ,_ ,_ ,delete) go)
        (switchboard--remove-worktree
         (file-name-nondirectory (directory-file-name dir)) dir root branch delete
         (lambda (ok)
           (if ok (cl-incf removed)
             (message "Switchboard: couldn't remove %s" (abbreviate-file-name dir)))
           (when (zerop (cl-decf left))
             (message "Removed %d worktree%s" removed (if (= removed 1) "" "s")))))))))

(defun switchboard-pause (s)
  "Stop session S's process but keep it listed, to resume later.
Its terminal stays, with what it showed; on a paused session, resume it."
  (interactive (list (switchboard--at-point)))
  (let ((proc (and (buffer-live-p (switchboard-session-buffer s))
                   (get-buffer-process (switchboard-session-buffer s)))))
    (cond ((eq (switchboard-session-status s) 'paused) (switchboard-resume s))
          ((not (process-live-p proc))
           (user-error "%s isn't running; r resumes it" (switchboard--title s)))
          ((or (not (memq (switchboard-session-status s) '(working waiting agents)))
               (y-or-n-p (format "Pause %s mid-turn? " (switchboard--title s))))
           ;; SIGTERM, not Ctrl-C: it lets the agent save its conversation.
           ;; ghostel's native terminal hands Emacs a pipe, which has no pid
           ;; of its own; the agent's is kept on it.
           (signal-process (or (process-get proc 'ghostel--native-pid) proc) 'SIGTERM)
           (setf (switchboard-session-detail s) nil)
           (switchboard--clear-agents s)
           (switchboard--stop-helpers s)
           (switchboard--set s 'paused)))))

(defun switchboard-resume (s)
  "Restart an exited or paused session S where its conversation left off.
On a recently closed one, reopen it."
  (interactive (list (switchboard--at-point t)))
  (if (not (switchboard-session-p s))
      (switchboard-reopen s)
    (when (and (buffer-live-p (switchboard-session-buffer s))
               (process-live-p (get-buffer-process (switchboard-session-buffer s))))
      (user-error "%s is still running" (switchboard--title s)))
    (setf (switchboard-session-dir s) (switchboard--resume-dir s)
          (switchboard-session-detail s) nil)   ; why it exited
    (switchboard--set s 'ready)
    (switchboard--update-git s)        ; it may have moved while nothing ran
    (switchboard--spawn s nil t)))

(defun switchboard--git-string (dir &rest args)
  "The output of git ARGS in DIR, or nil if it fails or prints nothing."
  (let ((out (apply #'switchboard--git dir args)))
    (and out (not (string-empty-p out)) out)))

(defun switchboard--base-ref (s)
  "The branch S's work goes into, as git names it, or nil."
  (let ((dir (switchboard--work-dir s)))
    (or (switchboard--base s)
        (switchboard--git-string dir "symbolic-ref" "-q" "--short" "refs/remotes/origin/HEAD")
        (cl-find-if (lambda (b) (switchboard--git-string dir "rev-parse" "-q" "--verify"
                                                         (concat "refs/heads/" b)))
                    '("main" "master")))))

(defconst switchboard--snapshot-script
  (concat "i=$(mktemp) && cp \"$(git rev-parse --git-path index)\" \"$i\""
          " && GIT_INDEX_FILE=$i git add -A"
          " && t=$(GIT_INDEX_FILE=$i git write-tree); rm -f \"$i\"; [ -n \"$t\" ]"
          " && git -c user.name=Switchboard -c user.email=switchboard@localhost"
          " commit-tree \"$t\" -p HEAD -m \"Switchboard: the worktree as it is\"")
  "Prints a commit of the worktree as it is, new files included, on top of
HEAD.  It's built in a copy of the index, so the real one isn't touched.")

(defun switchboard--snapshot (dir)
  "A commit of the worktree at DIR as it is now, or nil if there's none to make."
  (with-temp-buffer
    (let ((default-directory dir))
      (and (eq 0 (call-process "sh" nil '(t nil) nil "-c" switchboard--snapshot-script))
           (let ((out (string-trim (buffer-string))))
             (and (string-match-p "\\`[0-9a-f]+\\'" out) out))))))

(defun switchboard-diff (s)
  "Show S's changes against its base: its commits and what's uncommitted,
new files included.  In magit if you have it."
  (interactive (list (switchboard--at-point)))
  (let* ((dir (switchboard--work-dir s))
         (base (switchboard--base-ref s))
         (from (or (and base (switchboard--git-string dir "merge-base" base "HEAD")) "HEAD"))
         (to (progn (unless (switchboard--git-string dir "rev-parse" "--git-dir")
                      (user-error "%s isn't in a git repository" (switchboard--title s)))
                    (or (switchboard--snapshot dir) "HEAD"))))
    (select-window (switchboard--main-window))
    (if (fboundp 'magit-diff-range)
        (let ((default-directory dir)) (magit-diff-range (concat from ".." to)))
      (let ((buf (get-buffer-create (format "*switchboard-diff: %s*" (switchboard--title s)))))
        (with-current-buffer buf
          (let ((inhibit-read-only t))
            (erase-buffer)
            (diff-mode)
            ;; diff-mode finds the files from here.
            (setq default-directory dir)
            (call-process "git" nil t nil "diff" from to)
            (goto-char (point-min))
            (setq buffer-read-only t)))
        (switch-to-buffer buf)))))

(defun switchboard--ask-text (s stage)
  "What to ask S's agent to do about its work at STAGE, or nil."
  (let* ((pr (switchboard-session-pr s))
         (n (plist-get pr :number)))
    (pcase stage
      ('failing
       (format "The checks on pull request #%d failed%s. See why with `gh pr checks %d` and `gh run view --log-failed`, fix it, and push."
               n (if (plist-get pr :failed)
                     (concat ": " (string-join (plist-get pr :failed) ", "))
                   "")
               n))
      ('changes
       (format "A reviewer asked for changes on pull request #%d. Read them with `gh pr view %d --comments`, make them, and push."
               n n))
      ('conflicts
       (format "Pull request #%d conflicts with its base branch. Rebase onto it, resolve the conflicts, and push."
               n))
      ('review
       (format "There are new comments on pull request #%d. Read them with `gh pr view %d --comments` and `gh api repos/{owner}/{repo}/pulls/%d/comments`, address them, and push."
               n n n))
      ('committed
       "Push this branch and open a pull request for it with `gh pr create`."))))

(defun switchboard--ask (s stage)
  "Type what S's agent should do about STAGE into its terminal."
  (unless (buffer-live-p (switchboard-session-buffer s))
    (user-error "%s isn't running: r resumes it" (switchboard--title s)))
  (unless (memq (switchboard-session-status s) '(ready stopped error))
    (user-error "%s is busy" (switchboard--title s)))
  (switchboard--send s (switchboard--ask-text s stage))
  (message "Asked %s's agent" (switchboard--title s)))

(defun switchboard--auto-fix-p (s)
  "Non-nil if S's agent is asked to fix its pull request on its own."
  (pcase (switchboard-session-auto-fix s)
    ('on t)
    ('off nil)
    (_ (or (eq switchboard-auto-fix t)
           (and (listp switchboard-auto-fix)
                (member (switchboard--project s) switchboard-auto-fix))))))

(defun switchboard--auto-fix-stage (s stage)
  "S's pull request moved to STAGE.  If it went wrong, S's agent is owed
a fix, sent when it's free.  Tries count until it's fixed: checks running
on the fix don't reset them."
  (let* ((n (plist-get (switchboard-session-pr s) :number))
         (fix (switchboard-session-fix s))
         (fix (if (eql (plist-get fix :pr) n) fix (list :pr n :tries 0))))
    (setf (switchboard-session-fix s)
          (cond ((memq stage switchboard--wrong) (plist-put (copy-sequence fix) :want stage))
                ((eq stage 'pending) fix)
                (t (list :pr n :tries 0))))
    (switchboard--auto-fix-try s)))

(defun switchboard--auto-fix-try (s)
  "Send S's agent the fix it's owed, if auto-fixing is on for it, it's
idle and it has tries left.  You typing in it holds the fix back a moment."
  (let ((fix (switchboard-session-fix s)))
    (when-let* ((stage (plist-get fix :want))
                ((switchboard--auto-fix-p s))
                ((< (plist-get fix :tries) switchboard-auto-fix-tries))
                ((eq (switchboard--pr-stage (switchboard-session-pr s) (switchboard--opened s))
                     stage))
                ((buffer-live-p (switchboard-session-buffer s)))
                ((eq (switchboard-session-status s) 'ready)))
      (let ((quiet (- (float-time) (or (switchboard-session-last-input s) 0))))
        (if (< quiet switchboard--helper-input-grace)
            (run-at-time (- switchboard--helper-input-grace quiet -0.1) nil
                         #'switchboard--auto-fix-try s)
          (let ((tries (1+ (plist-get fix :tries))))
            (setf (switchboard-session-fix s) (list :pr (plist-get fix :pr) :tries tries :fixing t))
            (switchboard--send s (format "[Switchboard, on its own: try %d of %d] %s"
                                         tries switchboard-auto-fix-tries
                                         (switchboard--ask-text s stage)))
            (message "Switchboard: asked %s to fix #%d (try %d of %d)" (switchboard--title s)
                     (plist-get fix :pr) tries switchboard-auto-fix-tries)))))))

(defun switchboard--fix-label (s)
  "\"FIX N/M\" while S's agent works on a fix it was sent on its own."
  (let ((fix (switchboard-session-fix s)))
    (and (plist-get fix :fixing)
         (memq (switchboard-session-status s) '(working agents))
         (format "FIX %d/%d" (plist-get fix :tries) switchboard-auto-fix-tries))))

(defun switchboard--act-session ()
  (transient-scope 'switchboard-act))

(defun switchboard--act-stage-p (&rest stages)
  (memq (switchboard--work-stage (switchboard--act-session)) stages))

(defun switchboard--act-pr ()
  (plist-get (switchboard-session-pr (switchboard--act-session)) :number))

(defun switchboard--gh-pr (s &rest args)
  "Run gh pr ARGS in S's folder, showing its output if it has any."
  (let ((default-directory (switchboard--work-dir s)))
    (apply #'switchboard--gh "pr" args)))

(defun switchboard--gh (&rest args)
  "Run gh ARGS here, showing its output if it has any.
With --web, all it says on success is that it opened the browser:
that goes unseen, and only a failure shows."
  (let ((buf (get-buffer-create "*switchboard-gh*"))
        (web (member "--web" args)))
    (with-current-buffer buf (let ((inhibit-read-only t)) (erase-buffer)))
    (make-process :name "switchboard-gh" :buffer buf :noquery t
                  :command (cons "gh" args)
                  :sentinel (lambda (proc _event)
                              (unless (process-live-p proc)
                                (when (and (> (buffer-size (process-buffer proc)) 0)
                                           (not (and web (zerop (process-exit-status proc)))))
                                  (display-buffer (process-buffer proc))))))))

(defun switchboard--mark-opened (s)
  "You opened S's pull request now: what was said on it before isn't new."
  (setf (switchboard-session-seen s)
        (plist-put (copy-sequence (switchboard-session-seen s))
                   :opened (format-time-string "%FT%TZ" nil t)))
  (switchboard--save-soon)
  (switchboard--schedule-render))

(defun switchboard-open-pr (s)
  "Open S's pull request in the browser, which also clears TO REVIEW until
someone comments again.  With none yet, push S's branch
and open GitHub's page for making one.  On main or master, or no branch,
open the repository instead.  Its worktree, if it has one, is where the
branch is read."
  (interactive (list (switchboard--current)))
  (let ((branch (switchboard-session-branch s))
        (pr (switchboard-session-pr s)))
    (unless (executable-find "gh")
      (user-error "Pull requests need gh: brew install gh"))
    (cond
     ((not (switchboard--pr-branch-p branch))
      (let ((default-directory (switchboard--work-dir s)))
        (switchboard--gh "repo" "view" "--web")))
     (pr
      (switchboard--gh-pr s "view" "--web" (number-to-string (plist-get pr :number)))
      (switchboard--mark-opened s))
     (t
      (let ((default-directory (switchboard--work-dir s))
            (buf (get-buffer-create "*switchboard-gh*")))
        (with-current-buffer buf (let ((inhibit-read-only t)) (erase-buffer)))
        (message "Pushing %s..." branch)
        (make-process
         :name "switchboard-pr-create" :buffer buf :noquery t
         :command (list "sh" "-c" "git push -u origin HEAD && gh pr create --web")
         :sentinel (lambda (proc _event)
                     (unless (process-live-p proc)
                       (if (zerop (process-exit-status proc))
                           (progn (message "Opened a new pull request for %s in the browser" branch)
                                  ;; Made there, it shows here at the next read.
                                  (switchboard--read-prs (switchboard-session-root s) t))
                         (display-buffer (process-buffer proc))
                         (message "Couldn't open a pull request for %s" branch))))))))))

(transient-define-suffix switchboard--act-diff ()
  :description "Diff of its changes"
  (interactive)
  (switchboard-diff (switchboard--act-session)))

(transient-define-suffix switchboard--act-ask ()
  :description (lambda ()
                 (pcase (switchboard--work-stage (switchboard--act-session))
                   ('review "Ask the agent to address the new comments")
                   ('failing "Ask the agent to fix the failed checks")
                   ('changes "Ask the agent to make the requested changes")
                   ('conflicts "Ask the agent to rebase and resolve the conflicts")
                   (_ "Ask the agent to open a pull request")))
  (interactive)
  (let ((s (switchboard--act-session)))
    (switchboard--ask s (switchboard--work-stage s))))

(transient-define-suffix switchboard--act-checks ()
  :description (lambda () (format "Show #%d's checks" (switchboard--act-pr)))
  (interactive)
  (switchboard--gh-pr (switchboard--act-session) "checks" (number-to-string (switchboard--act-pr))))

(transient-define-suffix switchboard--act-browse ()
  :description (lambda ()
                 (cond ((switchboard--act-pr) (format "Open #%d in the browser" (switchboard--act-pr)))
                       ((switchboard--pr-branch-p
                         (switchboard-session-branch (switchboard--act-session)))
                        "Push it and open a pull request in the browser")
                       (t "Open the repository in the browser")))
  (interactive)
  (switchboard-open-pr (switchboard--act-session)))

(transient-define-suffix switchboard--act-auto-fix ()
  :description (lambda ()
                 (format "Fix its pull request on its own: %s"
                         (if (switchboard--auto-fix-p (switchboard--act-session)) "on" "off")))
  :transient t
  (interactive)
  (let ((s (switchboard--act-session)))
    (setf (switchboard-session-auto-fix s) (if (switchboard--auto-fix-p s) 'off 'on))
    (switchboard--save-soon)
    (when (switchboard--auto-fix-p s)
      (switchboard--auto-fix-stage
       s (switchboard--pr-stage (switchboard-session-pr s) (switchboard--opened s))))))

(transient-define-suffix switchboard--act-close ()
  :description "Close the session"
  (interactive)
  (switchboard-kill (switchboard--act-session)))

(transient-define-suffix switchboard--act-magit ()
  :description "Magit status"
  (interactive)
  (switchboard-magit (switchboard--act-session)))

(defun switchboard--act-description ()
  (let ((s (switchboard--act-session)))
    (format "%s: %s" (switchboard--title s)
            (if (switchboard--attention s)
                (switchboard--attention-text s)
              (alist-get (switchboard--shown-status s) switchboard--stage-labels
                         (downcase (switchboard--label s)))))))

;;;###autoload (autoload 'switchboard-act "switchboard" nil t)
(transient-define-prefix switchboard-act ()
  "Do the next thing with the work of the session at point: review its
changes, ask its agent to fix or ship them, or close it once merged."
  [:description switchboard--act-description
   ("." switchboard--act-ask
    :if (lambda () (switchboard--act-stage-p 'review 'failing 'changes 'conflicts 'committed)))
   ("d" switchboard--act-diff)
   ("c" switchboard--act-checks :if (lambda () (eq (plist-get (switchboard-session-pr (switchboard--act-session)) :state) 'open)))
   ("o" switchboard--act-browse)
   ("a" switchboard--act-auto-fix :if switchboard--act-pr)
   ("x" switchboard--act-close :if (lambda () (switchboard--act-stage-p 'merged 'closed)))
   ("D" switchboard--act-magit :if (lambda () (fboundp 'magit-status-setup-buffer)))]
  (interactive)
  (transient-setup 'switchboard-act nil nil :scope (switchboard--current)))

(defun switchboard-magit (s)
  "Open magit-status for S's worktree in the main window."
  (interactive (list (switchboard--at-point)))
  (unless (fboundp 'magit-status-setup-buffer)
    (user-error "Magit isn't installed"))
  (select-window (switchboard--main-window))
  (magit-status-setup-buffer (switchboard--work-dir s)))

(defun switchboard-filter (text)
  "Only list sessions matching every word of TEXT; empty clears it."
  (interactive (list (read-string "Filter: " switchboard--filter)))
  (setq switchboard--filter (and (not (string-blank-p text)) text))
  (switchboard--render))

(defun switchboard-fold ()
  "Fold or unfold the group at point."
  (interactive)
  (let ((key (or (get-text-property (point) 'switchboard-group)
                 (let ((s (switchboard--at-point)))
                   (pcase switchboard--group
                     ('status (switchboard--status-key s))
                     ('stage (switchboard--stage-key s))
                     (_ (switchboard--project s)))))))
    (setq switchboard--folded (if (member key switchboard--folded)
                                  (delete key switchboard--folded)
                                (cons key switchboard--folded)))
    ;; Stay on its header, so TAB again unfolds it.
    (goto-char (point-min))
    (when-let* ((m (text-property-search-forward 'switchboard-group key #'equal)))
      (goto-char (prop-match-beginning m)))
    (switchboard--render)))

(defun switchboard-move-group-down (&optional n)
  "Move the project group at point N places down the list (up if negative)."
  (interactive "p")
  (unless (eq switchboard--group 'project)
    (user-error "Groups by stage or status keep their order; t groups by project"))
  (when (or (eq (get-text-property (point) 'switchboard-group) 'recent)
            (get-text-property (point) 'switchboard-recent))
    (user-error "Recently closed sessions stay at the bottom"))
  (let* ((key (or (get-text-property (point) 'switchboard-group)
                  (switchboard--project (switchboard--at-point))))
         ;; Every group, not just those the filter shows, so none lose their place.
         (order (mapcar #'car (let ((switchboard--filter nil)) (switchboard--groups))))
         (i (cl-position key order :test #'equal))
         (j (max 0 (min (1- (length order)) (+ i (or n 1))))))
    (unless (= i j)
      (setq order (delete key order)
            switchboard--group-order (append (cl-subseq order 0 j) (list key)
                                             (nthcdr j order)))
      (switchboard--render))))

(defun switchboard-move-group-up (&optional n)
  "Move the project group at point N places up the list."
  (interactive "p")
  (switchboard-move-group-down (- (or n 1))))

(defun switchboard-toggle-grouping ()
  "Group the list by project, then by stage (whose move it is), then by status."
  (interactive)
  (setq switchboard--group (pcase switchboard--group ('project 'stage) ('stage 'status) (_ 'project))
        switchboard--folded nil)
  (message "Grouped by %s" switchboard--group)
  (switchboard--render))

(defun switchboard-toggle-compact ()
  "Switch between one- and two-line rows."
  (interactive)
  (setq switchboard-compact (not switchboard-compact))
  (switchboard--render))

(defun switchboard-split (s)
  "Show S in a new window beside the main one."
  (interactive (list (switchboard--at-point)))
  (unless (buffer-live-p (switchboard-session-buffer s))
    (user-error "%s has no buffer" (switchboard--title s)))
  (let ((win (split-window (switchboard--main-window) nil 'right)))
    (set-window-buffer win (switchboard-session-buffer s))
    (select-window win)))

(defun switchboard--slots ()
  "The session record's slot names, in order, tag slot first."
  (mapcar #'car (cl-struct-slot-info 'switchboard-session)))

(defun switchboard--migrate-sessions (old-slots)
  "Rebuild sessions made with OLD-SLOTS in the current record layout.
A reload that adds or moves a slot leaves running sessions in the old
layout, which the new accessors would read shifted.  Copy each slot by
name, and point the terminal and drawer buffers at the new records.
Only records as long as OLD-SLOTS say are rebuilt: any already in the
new layout are left as they are."
  (unless (equal old-slots (switchboard--slots))
    (let ((map nil))
      (setq switchboard--sessions
            (mapcar
             (lambda (s)
               (if (/= (length s) (length old-slots))
                   s
               (let ((new (apply #'switchboard--session-create
                                 (cl-loop for slot in (cdr old-slots) for i from 1
                                          when (memq slot (switchboard--slots))
                                          nconc (list (intern (format ":%s" slot)) (aref s i))))))
                 (push (cons s new) map)
                 new)))
             switchboard--sessions))
      (dolist (buf (buffer-list))
        (with-current-buffer buf
          (when-let* ((new (cdr (assq switchboard--session map))))
            (setq switchboard--session new))
          (when-let* ((new (cdr (assq switchboard--drawer-of map))))
            (setq switchboard--drawer-of new))))
      (message "Switchboard: rebuilt %d session%s for the new layout"
               (length map) (if (cdr map) "s" "")))))

(defun switchboard--compile (file)
  "Byte-compile FILE if its .elc is missing or older; return the file to load.
Interpreted, the list's redraws run slower and allocate several times
more.  If compiling fails, return FILE itself."
  (let ((elc (byte-compile-dest-file file)))
    (if (or (not (file-newer-than-file-p file elc))
            (let ((byte-compile-warnings nil)
                  (inhibit-message t))
              (ignore-errors (byte-compile-file file))))
        elc
      file)))

(defun switchboard-reload ()
  "Load this file again, picking up changes; running sessions carry on.
A plain `load-file' would miss changes to the list's keys and faces,
since `defvar-keymap' and `defface' keep existing values."
  (interactive)
  (let ((file (expand-file-name "switchboard.el" (file-name-directory switchboard--hook-script)))
        ;; From before this file kept it: then the struct's own, which is
        ;; right unless the file was compiled since it was loaded.
        (slots (or switchboard--layout (switchboard--slots))))
    (makunbound 'switchboard-list-mode-map)
    (dolist (face (get 'switchboard 'custom-group))
      (when (eq (cadr face) 'custom-face) (put (car face) 'face-defface-spec nil)))
    (load (switchboard--compile file) nil t t)
    (switchboard--migrate-sessions slots)
    (dolist (face (get 'switchboard 'custom-group))
      (when (eq (cadr face) 'custom-face)
        (face-spec-set (car face) (get (car face) 'face-defface-spec) 'face-defface-spec)))
    (when-let* ((buf (get-buffer switchboard--buffer-name)))
      (with-current-buffer buf (switchboard-list-mode)))
    ;; Cached images were drawn by the old code; keys don't say which.
    (clrhash switchboard--cache)
    (switchboard--render)
    (message "Switchboard reloaded; %d session%s untouched" (length switchboard--sessions)
             (if (= 1 (length switchboard--sessions)) "" "s"))))

(defun switchboard-refresh ()
  "Redraw the list, and keep redrawing it if an error stopped that."
  (interactive)
  (switchboard--render)
  (when (get-buffer-window switchboard--buffer-name t)
    (switchboard--start-tick)))

(defconst switchboard--help
  '((switchboard-open "Open the session at point, or reopen a closed one")
    (switchboard-peek "Show it without leaving the list")
    (switchboard-jump "Open the Nth listed session")
    (switchboard-next-line "Next row")
    (switchboard-previous-line "Previous row")
    (switchboard-next-attention "Open the next session that needs you")
    (switchboard-new "Start a new session")
    (switchboard-rename "Rename the session at point")
    (switchboard-pause "Pause it, stopping its process; on a paused one, resume it")
    (switchboard-resume "Resume an exited or paused session, or reopen a closed one")
    (switchboard-kill "Kill it (it's listed as recently closed); on a closed one, forget it")
    (switchboard-prune-worktrees "Remove worktrees no session uses")
    (switchboard-diff "Its changes against its base, new files included")
    (switchboard-act "What to do next with its work: review, fix, ship or close it")
    (switchboard-open-pr "Open its pull request, or push it and open one; on main, its repository")
    (switchboard-mark "Toggle its broadcast mark")
    (switchboard-unmark-all "Clear every broadcast mark")
    (switchboard-broadcast "Send text to every marked session")
    (switchboard-split "Show it in a split beside the main window")
    (switchboard-shell "Toggle a shell in its worktree")
    (switchboard-zoom "Give the whole area to the agent or its shell")
    (switchboard-magit "Magit status for its worktree")
    (switchboard-filter "Filter the list; empty clears it")
    (switchboard-fold "Fold or unfold the group at point")
    (switchboard-move-group-up "Move its group up the list")
    (switchboard-move-group-down "Move its group down the list")
    (switchboard-toggle-grouping "Group by project, stage or status")
    (switchboard-toggle-compact "One- or two-line rows")
    (switchboard-refresh "Redraw")
    (switchboard-help "This help")
    (quit-window "Hide the list"))
  "The list's commands, in the order `switchboard-help' shows them.")

(defun switchboard-help ()
  "List the session list's keys."
  (interactive)
  (help-setup-xref (list #'switchboard-help) (called-interactively-p 'interactive))
  (with-help-window (help-buffer)
    (princ "Switchboard keys\n\n")
    (pcase-dolist (`(,cmd ,desc) switchboard--help)
      (when-let* ((keys (sort (seq-remove (lambda (k) (mouse-event-p (aref k 0)))
                                          (where-is-internal cmd (list switchboard-list-mode-map)))
                              :key #'key-description)))
        (princ (format "  %-8s %s\n"
                       (if (cdr keys)   ; the digits
                           (concat (key-description (car keys)) "-"
                                   (key-description (car (last keys))))
                         (key-description (car keys)))
                       desc))))))


;;; Menu bar
;;
;; `switchboard-menubar-mode' shows how many sessions need you, errored,
;; work and finished in the macOS menu bar, for when Emacs is behind other
;; windows. A small Swift app draws it. Emacs builds it with swiftc the
;; first time, runs it as a subprocess and writes it a JSON snapshot per
;; line on each change; it writes back what you click. It exits with Emacs,
;; so the menu bar never shows the state of an Emacs that's gone.

(defconst switchboard--menubar-source
  (expand-file-name "bin/switchboard-menubar.swift" (file-name-directory switchboard--hook-script))
  "The menu bar app's source, built on first use.")

(defcustom switchboard-menubar t
  "Whether the list starts `switchboard-menubar-mode' when it first opens.
Only on macOS with swiftc, which the Command Line Tools provide.  Turning
the icon off from its menu keeps it off until Emacs restarts."
  :type 'boolean)

(defcustom switchboard-menubar-program
  (expand-file-name (locate-user-emacs-file "switchboard/switchboard-menubar"))
  "Where the menu bar app is built to."
  :type 'file)

(defvar switchboard-menubar-mode)      ; a minor mode below
(defvar switchboard--menubar-proc nil "The running menu bar app.")
(defvar switchboard--menubar-sent nil "The last snapshot sent to it.")
(defvar switchboard--menubar-autostarted nil
  "Non-nil once the list has started the menu bar: it does that only once.")

(defun switchboard--menubar-autostart ()
  "Start the menu bar the first time the list opens, if `switchboard-menubar'."
  (unless switchboard--menubar-autostarted
    (setq switchboard--menubar-autostarted t)
    (when (and switchboard-menubar (not switchboard-menubar-mode)
               (eq system-type 'darwin) (not noninteractive)
               (executable-find "swiftc"))
      (switchboard-menubar-mode 1))))

(defun switchboard--menubar-ordered ()
  "Every session as (S DEPTH GROUP), in list order, grouped as the list
is: helpers under their parent."
  (let ((switchboard--filter nil))
    (cl-loop for (_key title . members) in (switchboard--groups)
             append (cl-loop for s in members
                             append (cons (list s 0 title)
                                          (mapcar (lambda (h)
                                                    (list h (switchboard--helper-depth h) title))
                                                  (switchboard--nested-descendants s)))))))

(defun switchboard--menubar-snapshot ()
  "What the menu bar shows, as a plist for `json-serialize'.
Counts: sessions that need you and that errored, helpers included, as
in notifications; and those working, finished and unread, or whose work
went wrong, helpers not: a parent already shows its helpers' work."
  (let ((waiting 0) (errors 0) (working 0) (unread 0) (todo 0))
    (dolist (s switchboard--sessions)
      (let ((top (not (switchboard--nested-p s))))
        (pcase (switchboard-session-status s)
          ('waiting (cl-incf waiting))
          ('error (cl-incf errors)))
        (when top
          ;; Not the shown status: a parent whose helper needs you still works.
          (pcase (switchboard-session-status s)
            ((or 'working 'agents) (cl-incf working))
            ('ready (when (switchboard-session-unread s) (cl-incf unread))))
          (when (memq (switchboard--attention s) switchboard--wrong)
            (cl-incf todo)))))
    (list :counts (list :waiting waiting :error errors :working working :unread unread
                        :todo todo)
          :sessions
          (vconcat
           (mapcar (pcase-lambda (`(,s ,depth ,group))
                     (list :id (switchboard-session-id s)
                           :title (switchboard--title s)
                           :project (switchboard--project s)
                           :group group
                           :key (symbol-name (switchboard--status-key s))
                           :label (switchboard--label s)
                           :detail (or (switchboard-session-detail s)
                                       (switchboard--stage-detail s) "")
                           :since (switchboard-session-changed s)
                           :depth depth))
                   (switchboard--menubar-ordered))))))

(defun switchboard--menubar-update ()
  "Send the menu bar app a snapshot, if it's running and anything changed."
  (when (process-live-p switchboard--menubar-proc)
    (let ((json (json-serialize (switchboard--menubar-snapshot))))
      (unless (equal json switchboard--menubar-sent)
        (setq switchboard--menubar-sent json)
        (process-send-string switchboard--menubar-proc (concat json "\n"))))))

(defun switchboard--menubar-raise ()
  (select-frame-set-input-focus (window-frame (switchboard--main-window))))

(defun switchboard--menubar-command (line)
  "Do what the menu bar app asks for in LINE: what you clicked."
  (pcase (split-string line " ")
    (`("open" ,id) (switchboard--notification-clicked id))
    ('("list") (switchboard--menubar-raise) (switchboard))
    ('("next") (switchboard--menubar-raise) (switchboard-next-attention))
    ('("clear") (switchboard-clear-notifications))
    ('("off") (switchboard-menubar-mode -1))))

(defun switchboard--menubar-filter (proc output)
  (let ((pending (concat (process-get proc 'pending) output)))
    (while (string-match "\n" pending)
      (let ((line (substring pending 0 (match-beginning 0))))
        (setq pending (substring pending (match-end 0)))
        (with-demoted-errors "Switchboard menu bar: %S"
          (switchboard--menubar-command line))))
    (process-put proc 'pending pending)))

(defun switchboard--menubar-sentinel (proc event)
  (unless (process-live-p proc)
    (when (eq proc switchboard--menubar-proc)
      (setq switchboard--menubar-proc nil)
      (when switchboard-menubar-mode
        (message "Switchboard: the menu bar app stopped (%s); %s restarts it"
                 (string-trim event) "M-x switchboard-menubar-mode")))))

(defun switchboard--menubar-start ()
  "Run the menu bar app, and send it the current state."
  (setq switchboard--menubar-sent nil
        switchboard--menubar-proc
        (make-process :name "switchboard-menubar"
                      :command (list switchboard-menubar-program)
                      :connection-type 'pipe
                      :noquery t
                      :filter #'switchboard--menubar-filter
                      :sentinel #'switchboard--menubar-sentinel
                      :stderr (get-buffer-create " *switchboard-menubar-stderr*")))
  (switchboard--menubar-update))

(defun switchboard--menubar-build (then)
  "Build the menu bar app with swiftc, then call THEN."
  (let ((swiftc (executable-find "swiftc"))
        (out switchboard-menubar-program))
    (if (not swiftc)
        (progn (switchboard-menubar-mode -1)
               (user-error "The menu bar needs swiftc: run xcode-select --install"))
      (make-directory (file-name-directory out) t)
      (message "Switchboard: building the menu bar app...")
      (let ((buf (get-buffer-create "*switchboard-menubar-build*")))
        (with-current-buffer buf (erase-buffer))
        (make-process
         :name "switchboard-menubar-build" :buffer buf :noquery t
         ;; Build beside it and rename, so a failed build keeps the old one.
         :command (list swiftc "-O" "-o" (concat out ".new") switchboard--menubar-source)
         :sentinel (lambda (proc _event)
                     (unless (process-live-p proc)
                       (if (and (zerop (process-exit-status proc)) (file-exists-p (concat out ".new")))
                           (progn (rename-file (concat out ".new") out t)
                                  (message "Switchboard: built the menu bar app")
                                  (when switchboard-menubar-mode (funcall then)))
                         (switchboard-menubar-mode -1)
                         (message "Switchboard: building the menu bar app failed; see %s"
                                  (buffer-name buf))))))))))

;;;###autoload
(define-minor-mode switchboard-menubar-mode
  "Show the sessions' status in the macOS menu bar.
The icon counts sessions that need you, that errored, that are working
and that finished with news, and its menu lists them all; pick one to
go to it. It's built with swiftc the first time, and again after
Switchboard updates it."
  :global t
  :group 'switchboard
  (cond
   ((not switchboard-menubar-mode)
    (when (process-live-p switchboard--menubar-proc)
      (delete-process switchboard--menubar-proc))
    (setq switchboard--menubar-proc nil))
   ((not (eq system-type 'darwin))
    (setq switchboard-menubar-mode nil)
    (user-error "The menu bar icon is only for macOS"))
   (t
    (unless (process-live-p switchboard--menubar-proc)
      (if (file-newer-than-file-p switchboard--menubar-source switchboard-menubar-program)
          (switchboard--menubar-build #'switchboard--menubar-start)
        (switchboard--menubar-start))))))

(provide 'switchboard)
;;; switchboard.el ends here
