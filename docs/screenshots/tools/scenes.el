;;; scenes.el --- One function per screenshot  -*- lexical-binding: t; -*-

;; shoot.sh calls these by name, in the Emacs setup.el made.  Each builds
;; its sample sessions from scratch.  See ../README.md.

(defconst shots-size '(1400 . 1040) "The frame's size in pixels, title bar aside.")

(defun shots-overview-sessions ()
  (list
   (shots-mk "heron" "Rate limit login" 'claude 'working :project "storefront" :worktree "heron"
             :branch "sb/heron" :changes '(84 12 0) :tokens 46000 :age 120 :tx "rate"
             :agents (list (shots-agent "a1" "general-purpose" "Write tests" "Bash" 'running 60 t)
                           (shots-agent "a2" "Explore" "Find auth routes" "Grep" 'running 43 t)))
   (shots-mk "owl" "owl" 'codex 'ready :project "storefront" :parent "heron" :age 60)
   (shots-mk "finch" "finch" 'claude 'working :project "storefront" :parent "heron" :worktree "finch"
             :branch "sb/finch" :changes '(18 3 0) :age 62 :tx "finch")
   (shots-mk "kite" "kite" 'pi 'working :project "storefront" :parent "finch" :age 31)
   (shots-mk "wren" "Fix flaky checkout test" 'claude 'waiting :project "storefront" :worktree "wren"
             :branch "sb/wren" :changes '(6 2 0) :tokens 21000 :age 48 :detail "npm test" :tx "idle")
   (shots-mk "lark" "Upgrade to React 19" 'codex 'ready :project "storefront" :worktree "lark"
             :branch "sb/lark" :tokens 88000 :age 300 :tx "react"
             :pr '(:number 412 :state open :checks failing :failed ("test/unit") :comments 3))
   (shots-mk "wolf" "Paginate orders" 'claude 'agents :project "orders-api" :worktree "wolf"
             :branch "sb/wolf" :changes '(42 6 0) :tokens 33000 :age 720 :tx "idle"
             :pr '(:number 88 :state open :checks pending :comments 1)
             :agents (list (shots-agent "b1" "general-purpose" "Backfill cursors" "Bash" 'running 300 t)
                           (shots-agent "b2" "Explore" "Find list endpoints" "Grep" 'running 200 t)))
   (shots-mk "newt" "Investigate slow search" 'pi 'ready :project "orders-api" :worktree "newt"
             :branch "sb/newt" :changes '(6 1 1) :sig "1 2" :tokens 9000 :age 1500 :tx "search")
   (shots-mk "moth" "Move settings to TOML" 'codex 'error :project "orders-api" :worktree "moth"
             :branch "sb/moth" :tokens 12000 :age 180 :detail "Overloaded" :tx "idle")
   (shots-mk "swan" "Remove old invoices flag" 'claude 'ready :project "billing" :worktree "swan"
             :branch "sb/swan" :tokens 64000 :age 3600 :tx "idle"
             :pr '(:number 301 :state merged))))

(defun shots-scene-overview ()
  "The list by project, beside a working session with subagents and helpers."
  (shots-reset)
  (shots-frame (car shots-size) (cdr shots-size))
  (shots-start (shots-overview-sessions))
  (shots-recent)
  (shots-show "heron"))

(defun shots-scene-helpers ()
  "A helper's terminal, open from its row under its parent."
  (shots-scene-overview)
  (shots-show "finch"))

(defun shots-scene-new-session ()
  "The new-session menu, from a row."
  (shots-scene-overview)
  (shots-show "heron" t)
  (shots-menu #'switchboard-new))

(defun shots-scene-subagents ()
  "Subagents listed under a session, one asking for permission; a bar under another."
  (shots-reset)
  (shots-frame (car shots-size) 760)
  (shots-start
   (list
    (shots-mk "heron" "Audit auth module" 'claude 'waiting :project "storefront" :worktree "heron"
              :branch "sb/heron" :changes '(31 4 0) :tokens 58000 :age 60 :tx "audit"
              :agents (list (shots-agent "a1" "general-purpose" "Update packages" "Bash" 'waiting 60)
                            (shots-agent "a2" "Explore" "Find auth routes" "Grep" 'running 44)
                            (shots-agent "a3" "general-purpose" "Write tests" "Bash" 'running 60)
                            (shots-agent "a4" "Explore" "Read the middleware" nil 'done 38)))
    (shots-mk "wolf" "Paginate orders" 'claude 'agents :project "storefront" :worktree "wolf"
              :branch "sb/wolf" :changes '(42 6 0) :tokens 33000 :age 240 :tx "idle"
              :agents (list (shots-agent "b1" "general-purpose" "Backfill cursors" "Bash" 'running 200 t)
                            (shots-agent "b2" "Explore" "Find list endpoints" "Grep" 'running 150 t)
                            (shots-agent "b3" "Explore" "Read the API" nil 'done 100 t)))
    (shots-mk "lark" "Upgrade to React 19" 'codex 'ready :project "storefront" :worktree "lark"
              :branch "sb/lark" :tokens 88000 :age 300 :tx "react"
              :pr '(:number 412 :state open :checks passing))))
  (shots-show "heron"))

(defun shots-stage-sessions ()
  (list
   (shots-mk "heron" "Rate limit login" 'claude 'working :project "storefront" :worktree "heron"
             :branch "sb/heron" :changes '(84 12 0) :tokens 46000 :age 120 :tx "rate")
   (shots-mk "wren" "Fix flaky checkout test" 'claude 'waiting :project "storefront" :worktree "wren"
             :branch "sb/wren" :changes '(6 2 0) :tokens 21000 :age 48 :detail "npm test" :tx "idle")
   (shots-mk "lark" "Upgrade to React 19" 'codex 'ready :project "storefront" :worktree "lark"
             :branch "sb/lark" :tokens 88000 :age 300 :tx "react"
             :pr '(:number 412 :state open :checks failing :failed ("test/unit") :comments 3))
   (shots-mk "newt" "Investigate slow search" 'pi 'ready :project "orders-api" :worktree "newt"
             :branch "sb/newt" :changes '(6 1 1) :sig "1 2" :tokens 9000 :age 1500 :tx "search")
   (shots-mk "otter" "Onboarding copy" 'claude 'ready :project "storefront" :worktree "otter"
             :branch "sb/otter" :ahead 3 :tokens 14000 :age 2400 :tx "idle")
   (shots-mk "jay" "Bump the Stripe SDK" 'codex 'ready :project "billing" :worktree "jay"
             :branch "sb/jay" :tokens 7000 :age 5400 :tx "idle"
             :pr '(:number 96 :state open :checks passing :review approved :comments 2))
   (shots-mk "moth" "Export orders as CSV" 'codex 'ready :project "orders-api" :worktree "moth"
             :branch "sb/moth" :tokens 12000 :age 600 :tx "idle"
             :pr '(:number 91 :state open :checks pending))
   (shots-mk "crow" "Cache product images" 'claude 'ready :project "storefront" :worktree "crow"
             :branch "sb/crow" :tokens 31000 :age 4000 :tx "idle"
             :pr '(:number 415 :state open :draft t :checks passing :comments 4))
   (shots-mk "swan" "Remove old invoices flag" 'claude 'ready :project "billing" :worktree "swan"
             :branch "sb/swan" :tokens 64000 :age 3600 :tx "idle"
             :pr '(:number 301 :state merged))))

(defun shots-scene-stages ()
  "The list grouped by stage, beside a session whose checks failed."
  (shots-reset)
  (shots-frame (car shots-size) (cdr shots-size))
  (shots-start (shots-stage-sessions))
  (setq switchboard--group 'stage)
  (shots-show "lark"))

(defun shots-scene-next-step ()
  "The . menu on a session whose checks failed."
  (shots-scene-stages)
  (shots-show "lark" t)
  (shots-menu #'switchboard-act))

(defun shots-scene-auto-fix ()
  "A session fixing its failed checks on its own, with what Switchboard typed in."
  (shots-scene-stages)
  (let ((lark (switchboard--find "lark")))
    (puthash "lark" "autofix" shots-tx)
    (let ((kill-buffer-query-functions nil) (ghostel-query-before-killing nil))
      (kill-buffer (switchboard-session-buffer lark)))
    (switchboard--spawn lark)
    (setf (switchboard-session-status lark) 'working
          (switchboard-session-changes lark) '(3 1 0)
          (switchboard-session-fix lark) '(:pr 412 :tries 1 :fixing t)))
  (shots-show "lark"))

(defun shots-scene-review ()
  "d's diff of what a session changed since you last looked, in a real repository."
  (shots-scene-stages)
  (let* ((newt (switchboard--find "newt"))
         (dir (switchboard-session-dir newt))
         (migration (expand-file-name "db/migrations/0042_products_name_trgm.sql" dir)))
    ;; A fresh repository: the branch's first commit is what you looked at.
    (delete-directory (expand-file-name ".git" dir) t)
    (dolist (f (directory-files dir t "\\`[^.]")) (if (file-directory-p f) (delete-directory f t) (delete-file f)))
    (make-directory (file-name-directory migration) t)
    (make-directory (expand-file-name "test" dir) t)
    (with-temp-file (expand-file-name "schema.sql" dir) (insert "CREATE TABLE products (name text);\n"))
    (shots-git dir "init" "-q" "-b" "main")
    (shots-git dir "add" "-A")
    (shots-git dir "commit" "-qm" "Start")
    (shots-git dir "checkout" "-qb" "sb/newt")
    (with-temp-file migration
      (insert "-- Product search matches names by trigram.\n"
              "CREATE EXTENSION IF NOT EXISTS pg_trgm;\n"
              "CREATE INDEX products_name_trgm ON products USING gin (name gin_trgm_ops);\n"))
    (shots-git dir "add" "-A")
    (shots-git dir "commit" "-qm" "Add the trigram index back")
    (switchboard--mark-reviewed newt)
    ;; What it did since.
    (with-temp-file migration
      (insert "-- Product search matches names by trigram.\n"
              "CREATE EXTENSION IF NOT EXISTS pg_trgm;\n"
              "CREATE INDEX CONCURRENTLY products_name_trgm\n"
              "  ON products USING gin (name gin_trgm_ops);\n"))
    (with-temp-file (expand-file-name "test/search_speed.test.ts" dir)
      (insert "it(\"finds red shoes in under 50 ms\", async () => {\n"
              "  const start = performance.now();\n"
              "  await searchProducts(\"red shoes\");\n"
              "  expect(performance.now() - start).toBeLessThan(50);\n"
              "});\n"))
    (setf (switchboard-session-sig newt) "3 4"
          (switchboard-session-changes newt) '(2 1 1))
    (shots-show "newt" t)
    (switchboard-diff newt)
    ;; Git isn't read here: what it would find, the commit ahead of main.
    (setf (switchboard-session-ahead newt) 1)
    (switchboard--render)))

;;;; The menu bar app
;; Its icon in three states, and its menu.  No terminals: the app only sees
;; the list's sessions.  shoot.sh starts it with `switchboard-menubar-mode'.

(defun shots-menubar (sessions)
  (shots-reset)
  (setq switchboard--sessions sessions)
  (switchboard--render))

(defun shots-menubar-working ()
  "Blue: sessions at work, none needing you."
  (shots-menubar
   (list (shots-mk "heron" "Rate limit login" 'claude 'working :project "storefront")
         (shots-mk "wolf" "Paginate orders" 'claude 'agents :project "orders-api")
         (shots-mk "swan" "Remove old invoices flag" 'claude 'ready :project "billing"))))

(defun shots-menubar-to-fix ()
  "Red belly: a pull request whose checks failed."
  (shots-menubar
   (list (shots-mk "heron" "Rate limit login" 'claude 'working :project "storefront")
         (shots-mk "lark" "Upgrade to React 19" 'codex 'ready :project "storefront" :branch "sb/lark"
                   :pr '(:number 412 :state open :checks failing :failed ("test/unit"))))))

(defun shots-menubar-needs-you ()
  "All red, with how many need you or errored."
  (shots-menubar (shots-overview-sessions)))

(defun shots-menubar-menu ()
  "Its menu, open on the overview's sessions."
  (shots-menubar-needs-you)
  (process-send-string switchboard--menubar-proc "menu\n"))

;;; scenes.el ends here
