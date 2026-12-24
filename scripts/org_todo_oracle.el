;; org_todo_oracle.el: apply Org todo/planning/tag operations for org_todo_compare.lua.
;; Usage: emacs --batch -Q -l scripts/org_todo_oracle.el -- MANIFEST OUT
;; MANIFEST lines: PATH<TAB>OP<TAB>LINE<TAB>ARG
;; NOW in the environment is the time of day to work at, in seconds since the epoch.
(require 'org)
(defconst oracle-now (seconds-to-time (string-to-number (getenv "NOW"))))
(advice-add 'org-current-effective-time :override (lambda (&rest _) oracle-now))
(advice-add 'org-today :override (lambda (&rest _) (time-to-days oracle-now)))
(advice-add 'float-time :filter-args (lambda (args) (if (car args) args (list oracle-now))))
(advice-add 'time-less-p :filter-args
            (lambda (args) (list (or (car args) oracle-now) (or (cadr args) oracle-now))))
(setq org-log-done 'time)
(setq org-log-repeat nil)
(advice-add 'y-or-n-p :override (lambda (&rest _) t))
(setq org-adapt-indentation nil)
(setq org-tags-column -77)
(let* ((args (if (string= (car command-line-args-left) "--")
                 (cdr command-line-args-left) command-line-args-left))
       (manifest (nth 0 args))
       (out (nth 1 args))
       (lines (with-temp-buffer
                (insert-file-contents manifest)
                (split-string (buffer-string) "\n" t))))
  (with-temp-file out
    (dolist (line lines)
      (let* ((parts (split-string line "\t" nil))
             (path (nth 0 parts))
             (op (nth 1 parts))
             (ln (string-to-number (nth 2 parts)))
             (arg (or (nth 3 parts) "")))
        (with-temp-buffer
          (insert-file-contents path)
          (org-mode)
          (goto-char (point-min))
          (forward-line (1- ln))
          (condition-case nil
              (cond
               ((string= op "todo") (let ((org-use-fast-todo-selection nil)) (org-todo)))
               ((string= op "state") (org-todo (if (string= arg "") 'none arg)))
               ((string= op "priority")
                (if (string= arg "remove") (org-priority 'remove)
                  (org-priority (string-to-char arg))))
               ((string= op "tags") (org-set-tags arg))
               ((string= op "schedule") (org-schedule nil arg))
               ((string= op "deadline") (org-deadline nil arg)))
            (error nil))
          (write-region (point-min) (point-max) path nil 'silent))))))
