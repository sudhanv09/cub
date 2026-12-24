;; org_table_oracle.el: apply table operations as Emacs Org does, for org_table_compare.lua.
;; Usage: emacs --batch -Q -l scripts/org_table_oracle.el -- MANIFEST OUT
;; MANIFEST lines: PATH<TAB>OP<TAB>LINE<TAB>CELL (both from 1). The file is replaced by the result,
;; aligned; OUT gets PATH<TAB>LINE<TAB>CELL of point, or PATH<TAB>error.
(require 'org)
(let* ((args (cdr command-line-args-left)) (out nil))
  (dolist (line (with-temp-buffer
                  (insert-file-contents (nth 0 args))
                  (split-string (buffer-string) "\n" t)))
    (pcase-let ((`(,path ,op ,ln ,cell) (split-string line "\t")))
      (with-temp-buffer
        (insert-file-contents path)
        (org-mode)
        (goto-char (point-min))
        (forward-line (1- (string-to-number ln)))
        (org-table-align)
        (unless (org-at-table-hline-p) (org-table-goto-column (string-to-number cell)))
        (push
         (condition-case nil
             (progn
               (pcase op
                 ("align" nil)
                 ("next_cell" (org-table-next-field))
                 ("previous_cell" (org-table-previous-field))
                 ("next_row" (org-table-next-row))
                 ("insert_row" (org-table-insert-row))
                 ("delete_row" (org-table-kill-row))
                 ("row_up" (org-table-move-row 'up))
                 ("row_down" (org-table-move-row nil))
                 ("insert_column" (org-table-insert-column))
                 ("delete_column" (org-table-delete-column))
                 ("column_left" (org-table-move-column 'left))
                 ("column_right" (org-table-move-column nil))
                 ("insert_rule" (org-table-insert-hline)))
               (when (org-at-table-p) (org-table-align))
               (format "%s\t%d\t%d" path (line-number-at-pos)
                       (if (and (org-at-table-p) (not (org-at-table-hline-p)))
                           (org-table-current-column) 0)))
           (error (format "%s\terror" path)))
         out)
        (write-region (point-min) (point-max) path nil 'silent))))
  (with-temp-file (nth 1 args)
    (dolist (l (nreverse out)) (insert l "\n"))))
