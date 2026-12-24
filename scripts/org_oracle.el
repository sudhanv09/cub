;; org_oracle.el: canonical Org tree dump driven by Emacs Org 9.7.
;;
;; Usage: emacs --batch -Q -l scripts/org_oracle.el -- MANIFEST
;; MANIFEST holds one file path per line.  For each file the script prints
;;   @@DOC <path>
;; followed by canonical lines:
;;   kind<TAB>begin<TAB>end<TAB>parent<TAB>key=value<TAB>...
;; begin/end are 0-based byte offsets (end excludes post-blank); fields are
;; sorted by key and escaped.  plain-text strings, org-data and section
;; wrappers are omitted; parents name the nearest real container.
(setq org-todo-keywords '((sequence "TODO" "DONE")))
(setq org-element-use-cache nil)
(setq org-modules nil)
(setq tab-width 8)
(require 'org)
(require 'org-element)

(defconst or-types
  '((headline . "heading") (plain-list . "list") (table-row . "table_row")
    (table-cell . "table_cell") (src-block . "code_block")
    (example-block . "example") (quote-block . "quote") (verse-block . "verse")
    (center-block . "block")
    (special-block . "block") (export-block . "export")
    (comment-block . "comment_block") (property-drawer . "properties")
    (node-property . "property") (footnote-definition . "footnote_definition")
    (horizontal-rule . "rule") (fixed-width . "fixed_width")
    (strike-through . "strike") (footnote-reference . "footnote_ref")
    (statistics-cookie . "stat_cookie") (radio-target . "tag_target")
    (target . "tag_target") (line-break . "line_break")
    (latex-fragment . "math") (subscript . "subscript")
    (superscript . "superscript")))

(defconst or-objects
  '(bold italic underline strike-through code verbatim link
    footnote-reference statistics-cookie radio-target target entity timestamp
    subscript superscript line-break latex-fragment macro export-snippet
    inline-src-block inline-babel-call))

(defun or-esc (s)
  (if (stringp s)
      (let* ((s (substring-no-properties s))
             (mb (multibyte-string-p s)))
        (mapconcat (lambda (c)
                     (cond ((eq c ?\n) "\\n") ((eq c ?\t) "\\t")
                           ((eq c ?\r) "\\r") ((eq c ?\\) "\\\\")
                           (mb (char-to-string c))
                           (t (unibyte-string c))))
                   s ""))
    (format "%s" s)))

(defun or-type (e)
  (let ((ty (org-element-type e)))
    (cond ((eq ty 'link) (if (eq (org-element-property :format e) 'plain) "url" "link"))
          (t (or (cdr (assq ty or-types)) (symbol-name ty))))))

(defun or-parent (e)
  (let ((p (org-element-property :parent e)))
    (while (and p (memq (org-element-type p) '(section org-data)))
      (setq p (org-element-property :parent p)))
    (if (and p (not (eq (org-element-type p) 'plain-text))) (or-type p) "")))

(defun or-end-pos (e)
  (let* ((ty (org-element-type e))
         (end (org-element-property :end e))
         (pb (or (org-element-property :post-blank e) 0))
         (p end))
    (cond
     ((memq ty or-objects)
      (setq p (- p pb)))
     ((eq ty 'fixed-width)
      ;; Org counts the final newline of a fixed-width element as post-blank.
      (dotimes (_ (max 0 (1- pb)))
        (setq p (max (point-min) (1- p)))
        (while (and (> p (point-min))
                    (not (eq (char-before p) ?\n)))
          (setq p (1- p)))))
     (t
      (dotimes (_ pb)
        (setq p (max (point-min) (1- p)))
        (while (and (> p (point-min))
                    (not (eq (char-before p) ?\n)))
          (setq p (1- p))))))
    (1- (position-bytes p))))

(defun or-ts-summary (ts)
  (if (null ts) ""
    (cl-flet ((g (k) (or (org-element-property k ts) "")))
      (format "%s|%s|%s|%s,%s,%s,%s,%s|%s,%s,%s,%s,%s|%s,%s,%s|%s,%s,%s"
        (or-esc (g :raw-value)) (g :type) (g :range-type)
        (g :year-start) (g :month-start) (g :day-start) (g :hour-start) (g :minute-start)
        (g :year-end) (g :month-end) (g :day-end) (g :hour-end) (g :minute-end)
        (g :repeater-type) (g :repeater-value) (g :repeater-unit)
        (g :warning-type) (g :warning-value) (g :warning-unit)))))

(defun or-field (e k)
  (let ((v (org-element-property k e)))
    (cond ((null v) nil)
          ((listp v) (mapconcat #'or-esc v ","))
          ((eq k :priority) (if (numberp v) (char-to-string v) (or-esc v)))
          ((symbolp v) (symbol-name v))
          (t (or-esc v)))))

(defun or-emit (e)
  (when (and (listp e) (org-element-property :begin e)
             (not (memq (org-element-type e) '(plain-text org-data section))))
    (let* ((ty (org-element-type e))
           (kind (or-type e))
           (bpos (org-element-property :begin e))
           (epos (or (org-element-property :end e) bpos))
           (begin (1- (position-bytes bpos)))
           (finish (or-end-pos e))
           (parent (or-parent e))
           (fields nil))
      (cl-flet ((put (key val) (when (and val (not (equal val ""))) (push (cons key val) fields))))
        (pcase ty
          ('headline
           (put "level" (or-field e :level))
           (put "todo" (or-field e :todo-keyword))
           (put "priority" (or-field e :priority))
           (put "tags" (or-field e :tags))
           (put "title" (or-field e :raw-value)))
          ('plain-list (put "type" (or-field e :type)))
          ('item
           (put "bullet" (let ((b (or-field e :bullet))) (and b (replace-regexp-in-string "[ \t]+$" "" b))))
           (put "checkbox" (or-field e :checkbox)))
          ('table-row (put "type" (or-field e :type)))
          ('src-block
           (put "language" (or-field e :language))
           (put "parameters" (or-field e :parameters))
           (put "switches" (or-field e :switches))
           (put "value" (or-field e :value)))
          ((or 'example-block 'comment-block) (put "value" (or-field e :value)))
          ('export-block
           (put "type" (let ((v (or-field e :type))) (and v (upcase v))))
           (put "value" (or-field e :value)))
          ('special-block
           (put "type" (or-field e :type))
           (put "parameters" (or-field e :parameters)))
          ('center-block (put "type" "center"))
          ('drawer
           (put "name" (or-field e :name))
           (let ((nm (let ((txt (buffer-substring-no-properties
                                 bpos (min epos (+ bpos 400))))
                           (lines nil) (res nil))
                       (setq lines (split-string txt "\n"))
                       (while (and lines (not res))
                         (let ((m (string-match "^[ \t]*:\\([^:\n]+\\):" (car lines))))
                           (when m (setq res (match-string 1 (car lines)))))
                         (setq lines (cdr lines)))
                       res)))
             (put "name" nm)))
          ('property-drawer (put "name" "PROPERTIES"))
          ('node-property
           (put "key" (or-field e :key)) (put "value" (or-field e :value)))
          ('planning
           (put "scheduled" (or-ts-summary (org-element-property :scheduled e)))
           (put "deadline" (or-ts-summary (org-element-property :deadline e)))
           (put "closed" (or-ts-summary (org-element-property :closed e))))
          ('keyword
           (put "key" (or-field e :key)) (put "value" (or-field e :value)))
          ('footnote-definition (put "label" (or-field e :label)))
          ('fixed-width (put "value" (or-field e :value)))
          ('comment (put "value" (or-field e :value)))
          ('link
           (put "type" (or-field e :type))
           (put "path" (or-field e :path))
           (put "format" (or-field e :format))
           (let ((d (org-element-property :description e)))
             (when (stringp d) (put "desc" (or-esc d)))))
          ('timestamp (put "ts" (or-ts-summary e)))
          ('entity (put "name" (or-field e :name)))
          ('statistics-cookie (put "value" (or-field e :value)))
          ('radio-target (put "value" (or-field e :value)) (put "radio" "true"))
          ('target (put "value" (or-field e :value)) (put "radio" "false"))
          ((or 'code 'verbatim) (put "value" (or-field e :value)))
          ('footnote-reference (put "label" (or-field e :label)))
          ('latex-fragment (put "value" (or-field e :value))))
      (setq fields (sort fields (lambda (a b) (string< (car a) (car b)))))
      (princ (format "%s\t%d\t%d\t%s" kind begin finish parent))
      (dolist (f fields) (princ (format "\t%s=%s" (car f) (cdr f))))
      (princ "\n")))))

(defun or-dump-file (path)
  (with-temp-buffer
    ;; Valid UTF-8 text is read as Emacs normally reads it; positions are
    ;; converted to UTF-8 byte offsets with `position-bytes`.
    (let ((coding-system-for-read 'utf-8))
      (insert-file-contents path))
    ;; Treat CRLF as one line ending, as Emacs does when visiting a file.
    (goto-char (point-min))
    (while (search-forward "\r\n" nil t) (replace-match "\n" t t))
    (let ((case-fold-search nil)) (org-mode))
    (let ((tree (org-element-parse-buffer)))
      (org-element-map tree t #'or-emit))))

(let* ((args (seq-remove (lambda (x) (equal x "--")) command-line-args-left))
       (manifest (car args)))
  (with-temp-buffer
    (insert-file-contents manifest)
    (dolist (path (split-string (buffer-string) "\n" t))
      (princ (format "@@DOC %s\n" path))
      (condition-case err
          (or-dump-file path)
        (error (princ (format "@@ERROR %S\n" (error-message-string err))))))))
