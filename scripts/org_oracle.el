;; org_oracle.el: print org-element nodes of a file in a simple text form.
;; Usage: emacs --batch -Q -l scripts/org_oracle.el -- FILE.org
(require 'org-element)
(let* ((file (car command-line-args-left))
       (buf (find-file-noselect file)))
  (with-current-buffer buf
    (org-mode)
    (org-element-map (org-element-parse-buffer) t
      (lambda (e)
        (let ((type (org-element-type e))
              (b (org-element-property :begin e))
              (en (org-element-property :end e)))
          (princ (format "%s %S %S" type b en))
          (dolist (k '(:level :todo-keyword :priority :tags :value :language
                       :switches :parameters :name :key :label :checkbox :bullet
                       :structure :raw-value))
            (let ((v (org-element-property k e)))
              (when (and v (not (eq v 'nil)))
                (princ (format " %s=%S" k v)))))
          (princ "\n"))))))
