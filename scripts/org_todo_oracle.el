;; org_todo_oracle.el: apply Org todo/planning/tag operations for org_todo_compare.lua.
;; Usage: emacs --batch -Q -l scripts/org_todo_oracle.el -- MANIFEST OUT
;; MANIFEST lines: PATH<TAB>OP<TAB>LINE<TAB>ARG
(require 'org)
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
               ((string= op "todo") (org-todo 'right))
               ((string= op "priority")
                (if (string= arg "remove") (org-priority 'remove)
                  (org-priority (string-to-char arg))))
               ((string= op "tags") (org-set-tags arg))
               ((string= op "schedule") (org-schedule nil arg))
               ((string= op "deadline") (org-deadline nil arg)))
            (error nil))
          (write-region (point-min) (point-max) path nil 'silent))))))
