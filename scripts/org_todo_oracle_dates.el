;; org_todo_oracle_dates.el: read dates with Emacs org-read-date for each line.
;; Usage: emacs --batch -Q -l scripts/org_todo_oracle_dates.el -- INPUTS OUT
(require 'org)
(let* ((args (if (string= (car command-line-args-left) "--")
                 (cdr command-line-args-left) command-line-args-left))
       (inp (nth 0 args))
       (out (nth 1 args))
       (lines (with-temp-buffer
                (insert-file-contents inp)
                (split-string (buffer-string) "\n" t))))
  (with-temp-file out
    (dolist (line lines)
      (condition-case err
          (let ((tm (org-read-date nil t line)))
            (insert (format "%s\t%s\t%s\n" line
                            (format-time-string "%Y-%m-%d" tm)
                            (format-time-string "%H:%M" tm))))
        (error (insert (format "%s\tERR\n" line))))))))
