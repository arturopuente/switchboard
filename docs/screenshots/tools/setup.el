;;; setup.el --- An Emacs for the README's screenshots  -*- lexical-binding: t; -*-

;; Loaded by shoot.sh into its own `emacs -Q': sample sessions, no real
;; agents, nothing saved and nothing sent.  See ../README.md.
;;
;; Read from the environment:
;;   SHOTS_WORK       scratch folder: settings, sample projects, transcripts
;;   SHOTS_PACKAGES   folder whose subfolders are packages to load: ghostel,
;;                    transient and their dependencies, modus-themes
;;   SHOTS_FONT       font family; SHOTS_FONT_SIZE its pixel size

(defvar shots-tools (file-name-directory (or load-file-name buffer-file-name)))
(defvar shots-work (file-name-as-directory (getenv "SHOTS_WORK")))
(defvar shots-home (expand-file-name "home/" shots-work)
  "Where the sample projects live; shown as ~/.")

(setq user-emacs-directory (expand-file-name "emacs.d/" shots-work)
      inhibit-startup-screen t initial-scratch-message nil)
(dolist (dir (directory-files (getenv "SHOTS_PACKAGES") t "\\`[^.]"))
  (when (file-directory-p dir) (add-to-list 'load-path dir t)))
(add-to-list 'load-path (expand-file-name "../../../" shots-tools))
(setq load-prefer-newer t)
(require 'ghostel)
(require 'switchboard)
(require 'modus-themes)

;; shoot.sh talks to this Emacs through its own server.
(setq server-name "sbshots")
(server-start)
;; Each session's spawn would start it again, and ask about its clients.
(advice-add 'server-start :override #'ignore)

;;;; Looks

(tool-bar-mode -1) (scroll-bar-mode -1) (blink-cursor-mode -1)
(setq-default mode-line-format nil)
(setq frame-title-format "%b – Emacs" ring-bell-function #'ignore)
(set-face-attribute 'default nil
                    :font (font-spec :family (or (getenv "SHOTS_FONT") "Berkeley Mono")
                                     :size (string-to-number (or (getenv "SHOTS_FONT_SIZE") "18"))))
;; Claude Code's ⏺ and ⏵: text, not emoji.
(set-fontset-font t '(#x23e9 . #x23fa) "STIX Two Math")
(setq modus-themes-italic-constructs t modus-themes-bold-constructs nil
      modus-themes-common-palette-overrides '((bg-region bg-lavender) (fg-region unspecified)))

;; Terminals in Ghostty's Monokai Pro colors: Light Sun under a light theme,
;; Monokai Pro under a dark one, with its taller rows.
(add-hook 'ghostel-mode-hook (lambda () (setq-local line-spacing 1)))
(add-hook 'ghostel-mode-hook (lambda () (face-remap-add-relative 'fringe 'ghostel-default)))
(defconst shots-ghostel-palettes
  '((light "#2c232e" "#f8efe7"
           (black . "#f8efe7") (red . "#ce4770") (green . "#218871") (yellow . "#b16803")
           (blue . "#d4572b") (magenta . "#6851a2") (cyan . "#2473b6") (white . "#2c232e")
           (bright-black . "#a59c9c"))
    (dark "#fcfcfa" "#2d2a2e"
          (black . "#403e41") (red . "#ff6188") (green . "#a9dc76") (yellow . "#ffd866")
          (blue . "#fc9867") (magenta . "#ab9df2") (cyan . "#78dce8") (white . "#fcfcfa")
          (bright-black . "#727072"))))

(defun shots-ghostel-match-theme (&rest _)
  (pcase-let* ((mode (if (color-dark-p (color-name-to-rgb (face-background 'default nil t)))
                         'dark 'light))
               (`(,fg ,bg . ,colors) (alist-get mode shots-ghostel-palettes)))
    (set-face-attribute 'ghostel-default nil :foreground fg :background bg)
    (pcase-dolist (`(,name . ,color) colors)
      (set-face-attribute (intern (format "ghostel-color-%s" name)) nil :foreground color)
      (unless (eq name 'bright-black)
        (set-face-attribute (intern (format "ghostel-color-bright-%s" name)) nil
                            :foreground color)))))
(add-hook 'enable-theme-functions #'shots-ghostel-match-theme -50)

(defun shots-theme (theme)
  "Switch to THEME alone."
  (mapc #'disable-theme custom-enabled-themes)
  (load-theme theme t))
(shots-theme 'modus-operandi)

;;;; Nothing real

;; No notifications, menu bar, saving, or reading git and GitHub: the
;; sessions show what the scenes give them.
(setq switchboard-notify nil switchboard-menubar nil)
(when switchboard--pr-timer (cancel-timer switchboard--pr-timer))
(setq switchboard--pr-timer nil)
(advice-add 'switchboard--save :override #'ignore)
(advice-add 'switchboard--update-git :override #'ignore)

;; The sample projects show as ~/.
(add-to-list 'directory-abbrev-alist (cons (concat "\\`" (regexp-quote shots-home)) "~/"))

;; Each terminal prints a transcript, made by make_tx.py, instead of
;; running an agent.
(defvar shots-tx (make-hash-table :test 'equal) "Session id to its transcript's name.")

(defun shots-transcript (s)
  "The transcript S's terminal prints, for the theme that's on."
  (expand-file-name (format "%s/%s.txt"
                            (if (eq (car custom-enabled-themes) 'modus-vivendi) "tx-dark" "tx")
                            (or (gethash (switchboard-session-id s) shots-tx) "idle"))
                    shots-work))

(advice-add 'switchboard--command :override
            (lambda (s &rest _)
              (list "sh" "-c" (format "printf '\\033[?25h'; cat %s; exec sleep 999999"
                                      (shell-quote-argument (shots-transcript s))))))

;;;; Building scenes

(defun shots-dir-of (path) (expand-file-name path shots-home))
(defun shots-ago (sec) (- (float-time) sec))

(cl-defun shots-mk (id title harness status &key project worktree branch pr changes ahead tokens
                       age detail parent agents unread tx sig)
  "A sample session.  PROJECT is its folder under ~/dev/, WORKTREE its own
under ~/.worktrees/PROJECT/, TX its transcript; the rest are its slots."
  (let* ((root (shots-dir-of (concat "dev/" project "/")))
         (dir (if worktree (shots-dir-of (format ".worktrees/%s/%s/" project worktree)) root))
         (s (switchboard--session-create
             :id id :name (or worktree id) :title title :named t :harness harness :status status
             :root root :dir dir :branch branch :worktree (and worktree t) :pr pr :changes changes
             :ahead ahead :tokens tokens :detail detail :parent parent :agents agents
             :unread unread :sig sig :changed (shots-ago (or age 60))
             :turn-start (shots-ago (or age 60)))))
    (when tx (puthash id tx shots-tx))
    (make-directory dir t)
    s))

(defun shots-agent (id type desc tool status age &optional background)
  "A sample subagent, running for AGE seconds, or done."
  (switchboard--agent-create :id id :type type :description desc :tool tool :status status
                             :background background :start (shots-ago age)
                             :end (and (eq status 'done) (shots-ago 2))))

(defun shots-reset ()
  "Close the last scene: its menus, terminals and diffs."
  (ignore-errors (transient--emergency-exit))
  (when-let* ((b (get-buffer " *transient*"))) (kill-buffer b))
  (dolist (b (buffer-list))
    (when (or (buffer-local-value 'switchboard--session b)
              (string-match-p "\\`\\*switchboard-diff" (buffer-name b)))
      (let ((kill-buffer-query-functions nil) (ghostel-query-before-killing nil))
        (kill-buffer b))))
  (setq switchboard--sessions nil switchboard--recent nil switchboard--folded nil
        switchboard--group 'project switchboard--filter nil)
  (clrhash shots-tx)
  (clrhash switchboard--cache))

(defun shots-start (sessions)
  "List SESSIONS, and give each with a transcript a terminal."
  (setq switchboard--sessions sessions)
  (switchboard)
  (dolist (s sessions)
    (when (gethash (switchboard-session-id s) shots-tx)
      (let ((status (switchboard-session-status s)))
        (switchboard--spawn s)
        (setf (switchboard-session-status s) status)))))

(defun shots-show (id &optional list-focused)
  "Show session ID's terminal, with focus there or, LIST-FOCUSED, on its row."
  (let ((s (switchboard--find id)))
    (switchboard--show s t)
    (when list-focused
      (switchboard--select-row s)
      (select-window (get-buffer-window switchboard--buffer-name)))
    (switchboard--render)
    (message nil)))

(defun shots-menu (command)
  "Open COMMAND's menu from the list, once this request is done."
  (run-at-time 0.3 nil (lambda ()
                         (with-current-buffer switchboard--buffer-name
                           (call-interactively command)))))

(defun shots-recent ()
  (setq switchboard--recent
        (cl-loop for (title project hours) in '(("Retry failed webhooks" "billing" 22)
                                                ("Review tax rounding" "billing" 26)
                                                ("Tidy the CI config" "storefront" 72))
                 for dir = (shots-dir-of (format "dev/%s/" project))
                 do (make-directory dir t)
                 collect (list :closed (shots-ago (* hours 3600)) :id title :name title
                               :title title :root dir :dir dir))))

(defun shots-frame (w h)
  (set-frame-size nil w h t)
  (set-frame-position nil 60 40))

(defun shots-git (dir &rest args)
  (let ((default-directory dir))
    (apply #'call-process "git" nil nil nil "-c" "user.name=Sam" "-c" "user.email=sam@example.com"
           args)))

;;; setup.el ends here
