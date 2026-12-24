;; org_shift_oracle.el: S-arrows on timestamps for org_todo_compare.lua.
;; Usage: emacs --batch -Q -l scripts/org_shift_oracle.el -- INPUTS OUT
;; INPUTS lines: COLUMN<TAB>left|right|up|down<TAB>STAMP; OUT gets the changed stamps.
(require 'org)
(let* ((args (if (string= (car command-line-args-left) "--") (cdr command-line-args-left) command-line-args-left))
       (lines (with-temp-buffer
                (insert-file-contents (nth 0 args))
                (split-string (buffer-string) "\n" t)))
       (out nil))
  (dolist (line lines)
    (let ((parts (split-string line "\t")))
      (with-temp-buffer
        (org-mode)
        (insert (nth 2 parts))
        (goto-char (+ (point-min) (string-to-number (nth 0 parts))))
        (condition-case err
            (progn
              (pcase (nth 1 parts)
                ("left" (org-shiftleft)) ("right" (org-shiftright))
                ("up" (org-shiftup)) ("down" (org-shiftdown)))
              (push (buffer-string) out))
          (error (push (format "ERR %S" err) out))))))
  (with-temp-file (nth 1 args)
    (dolist (l (nreverse out)) (insert l "\n"))))
