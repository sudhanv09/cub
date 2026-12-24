;; org_agenda_oracle.el: which heading Emacs' agenda shows on which day, for org_agenda_compare.lua.
;; Usage: TODAY=N FIRST=N DAYS=N emacs --batch -Q -l scripts/org_agenda_oracle.el -- MANIFEST OUT
;; Days are day numbers since 1970-01-01. MANIFEST has one path per line; OUT gets lines
;; PATH<TAB>DAY<TAB>LINE<TAB>TYPE.
(require 'org)
(require 'org-agenda)
(defconst oracle-epoch (time-to-days (encode-time 0 0 12 1 1 1970)))
(defun oracle-env (name) (string-to-number (getenv name)))
(defconst oracle-today (+ oracle-epoch (oracle-env "TODAY")))
(advice-add 'org-today :override (lambda (&rest _) oracle-today))
(setq org-agenda-skip-scheduled-if-done t
      org-agenda-skip-deadline-if-done t
      org-agenda-skip-timestamp-if-done t)
(let* ((args (cdr command-line-args-left))
       (paths (with-temp-buffer
                (insert-file-contents (nth 0 args))
                (split-string (buffer-string) "\n" t)))
       (first (+ oracle-epoch (oracle-env "FIRST")))
       (lines nil))
  (dolist (path paths)
    (setq org-agenda-files (list path))
    (org-agenda-prepare-buffers (list path))
    (dotimes (i (oracle-env "DAYS"))
      (let* ((day (+ first i))
             (entries (org-agenda-get-day-entries
                       path (calendar-gregorian-from-absolute day) :deadline :scheduled :timestamp)))
        (dolist (e entries)
          (let ((marker (or (get-text-property 0 'org-hd-marker e) (get-text-property 0 'org-marker e))))
            (push (format "%s\t%d\t%d\t%s" path (- day oracle-epoch)
                          (with-current-buffer (marker-buffer marker)
                            (1- (line-number-at-pos marker t)))
                          (concat (get-text-property 0 'type e) "\t"
                                  (with-current-buffer (marker-buffer marker)
                                    (save-excursion
                                      (goto-char marker)
                                      (mapconcat #'substring-no-properties (sort (org-get-tags) #'string<) " ")))))
                  lines)))))
    (kill-buffer (get-file-buffer path)))
  (with-temp-file (nth 1 args)
    (dolist (l (nreverse lines)) (insert l "\n"))))
