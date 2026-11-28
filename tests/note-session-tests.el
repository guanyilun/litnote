;;; note-session-tests.el --- Engine choice in the notes daemon -*- lexical-binding: t; -*-
;;
;;   emacs -Q --batch -L lisp -l tests/note-session-tests.el -f ert-run-tests-batch-and-exit
;;
;; These cover how a note's engine is chosen and set up, with emacs-jupyter
;; stubbed out; running blocks on a real kernel is checked by hand with a
;; scaffolded project (see AGENTS.md).

(require 'ert)
(require 'cl-lib)
(require 'note-session)

(defmacro ns-test--with-note (text &rest body)
  "Run BODY in an org buffer holding TEXT."
  (declare (indent 1))
  ;; Text first, then the mode: org reads #+PROPERTY lines when it starts,
  ;; as it does for a note visited from its file.
  `(with-temp-buffer
     (insert ,text)
     (org-mode)
     (goto-char (point-min))
     ,@body))

(defmacro ns-test--with-env (available ipykernel &rest body)
  "Run BODY with jupyter AVAILABLE or not, and ipykernel importable or not."
  (declare (indent 2))
  `(let ((ns/default-engine 'auto)
         (ns/--ipykernel-cache (make-hash-table :test #'equal)))
     (cl-letf (((symbol-function 'litnote-jupyter-available-p)
                (lambda () ,available))
               ((symbol-function 'ns/--ipykernel-p)
                (lambda (_python) ,ipykernel)))
       ,@body)))

(defconst ns-test--note "\
#+PROPERTY: header-args:python :session demo :results output :python /venv/bin/python

#+begin_src python
x = 1
#+end_src
")

(ert-deftest ns-auto-picks-jupyter-when-the-interpreter-has-ipykernel ()
  (ns-test--with-note ns-test--note
    (ns-test--with-env t t
      (let ((choice (ns/--choose-engine)))
        (should (eq (car choice) 'jupyter))
        (should (string-match-p "/venv/bin/python has ipykernel" (cdr choice)))))))

(ert-deftest ns-auto-keeps-python-without-ipykernel ()
  (ns-test--with-note ns-test--note
    (ns-test--with-env t nil
      (should (eq (car (ns/--choose-engine)) 'python)))))

(ert-deftest ns-auto-keeps-python-without-emacs-jupyter ()
  (ns-test--with-note ns-test--note
    (ns-test--with-env nil t
      (let ((choice (ns/--choose-engine)))
        (should (eq (car choice) 'python))
        (should (string-match-p "missing" (cdr choice)))))))

(ert-deftest ns-remote-session-means-jupyter ()
  (ns-test--with-note "\
#+PROPERTY: header-args:python :session /ssh:host:demo :results output

#+begin_src python
x = 1
#+end_src
"
    (ns-test--with-env t nil
      (should (eq (car (ns/--choose-engine)) 'jupyter)))))

(ert-deftest ns-keyword-overrides-auto ()
  (ns-test--with-note (concat "#+LITNOTE_BACKEND: python\n" ns-test--note)
    (ns-test--with-env t t
      (should (equal (ns/--choose-engine) '(python . "#+LITNOTE_BACKEND"))))))

(ert-deftest ns-keyword-jupyter-without-emacs-jupyter-is-an-error ()
  (ns-test--with-note (concat "#+LITNOTE_BACKEND: Jupyter\n" ns-test--note)
    (ns-test--with-env nil t
      (should-error (ns/--choose-engine)))))

(ert-deftest ns-unknown-keyword-is-an-error ()
  (ns-test--with-note (concat "#+LITNOTE_BACKEND: julia\n" ns-test--note)
    (ns-test--with-env t t
      (should-error (ns/--choose-engine)))))

(ert-deftest ns-explicit-params-ignore-language-defaults ()
  ;; After the jupyter override, python's defaults carry a :kernel; the
  ;; note did not ask for it, so the choice must not see it.
  (ns-test--with-note ns-test--note
    (let ((org-babel-default-header-args:python '((:kernel . "from-defaults"))))
      (let ((params (ns/--explicit-params)))
        (should (equal (cdr (assq :session params)) "demo"))
        (should (equal (cdr (assq :python params)) "/venv/bin/python"))
        (should-not (assq :kernel params))))))

(ert-deftest ns-session-params-skip-blocks-without-a-session ()
  (ns-test--with-note "\
#+begin_src sh
echo setup
#+end_src

#+begin_src python :session late
x = 1
#+end_src
"
    (should (equal (cdr (assq :session (ns/--explicit-params))) "late"))))

(ert-deftest ns-local-kernelspec-runs-the-note-interpreter ()
  (let* ((ns/kernelspec-dir (file-name-as-directory (make-temp-file "ns-kernels" t)))
         (process-environment (copy-sequence process-environment))
         (refreshed 0))
    (unwind-protect
        (cl-letf (((symbol-function 'jupyter-kernelspecs)
                   (lambda (&rest _) (setq refreshed (1+ refreshed)))))
          (setenv "JUPYTER_PATH" nil)
          (let* ((name (ns/--local-kernel "/venv/bin/python"))
                 (file (expand-file-name (format "kernels/%s/kernel.json" name)
                                         ns/kernelspec-dir))
                 (spec (json-read-file file)))
            (should (string-prefix-p "litnote-" name))
            (should (equal (aref (cdr (assq 'argv spec)) 0) "/venv/bin/python"))
            (should (member "--InteractiveShell.colors=nocolor"
                            (append (cdr (assq 'argv spec)) nil)))
            (should (equal (cdr (assq 'MPLBACKEND (cdr (assq 'env spec)))) "agg"))
            (should (member (directory-file-name ns/kernelspec-dir)
                            (split-string (getenv "JUPYTER_PATH") path-separator)))
            (should (= refreshed 1))
            ;; Same interpreter: same name, nothing rewritten or refreshed.
            (should (equal (ns/--local-kernel "/venv/bin/python") name))
            (should (= refreshed 1))
            ;; Another interpreter: another kernel.
            (should-not (equal (ns/--local-kernel "/other/bin/python") name))))
      (delete-directory ns/kernelspec-dir t))))

(ert-deftest ns-execution-is-synchronous ()
  (let (seen)
    (cl-letf (((symbol-function 'org-babel-execute-src-block)
               (lambda (&optional _arg _info params) (setq seen params))))
      (ns-test--with-note "#+begin_src python :async yes\nx = 1\n#+end_src\n"
        (ns/--execute-index 0)
        (should (equal (cdr (assq :async seen)) "no"))))))

(ert-deftest ns-default-kernel-leaves-jupyter-python-defaults-alone ()
  (let* ((shared (list (cons :kernel "python3") (cons :session "s")))
         (org-babel-default-header-args:python shared)
         (ns/--default-kernel nil))
    (ns/--set-default-kernel "litnote-abc")
    (should (equal (cdr (assq :kernel org-babel-default-header-args:python)) "litnote-abc"))
    ;; The list python's defaults were copied from is untouched.
    (should (equal (cdr (assq :kernel shared)) "python3"))))

(ert-deftest ns-py-wrapper-returns-printed-output-and-tracebacks ()
  ;; The wrapper's value is what the kernel reports as text/plain; run it in
  ;; a plain interpreter and print the repr to see the same thing.
  (skip-unless (executable-find "python3"))
  (let* ((code "print('a', 1 + 1)\nimport sys\nprint('err', file=sys.stderr)\nraise ValueError('boom')")
         (program (concat (format ns/--jupyter-py-wrapper
                                  (base64-encode-string (encode-coding-string code 'utf-8) t))
                          "\n"))
         (lines (split-string program "\n" t))
         ;; Turn the final expression into a printed repr.
         (program (concat (string-join (butlast lines) "\n")
                          "\nprint(repr(" (car (last lines)) "), end='')\n"))
         (out (with-temp-buffer
                (insert program)
                (call-process-region (point-min) (point-max) "python3" t t nil "-")
                (buffer-string))))
    (should (string-match-p "^a 2$" out))
    (should (string-match-p "^err$" out))
    (should (string-match-p "ValueError: boom" out))))

(provide 'note-session-tests)
;;; note-session-tests.el ends here
