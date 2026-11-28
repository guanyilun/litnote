;;; note-session.el --- long-lived org-babel session for org notes  -*- lexical-binding: t -*-
;;
;; Keeps one Emacs daemon holding the note open with its python session alive,
;; so work can continue across separate commands instead of re-running the
;; whole buffer each time.
;;
;;   bin/note start                       ; emacs --daemon=note-<project>
;;   bin/note open notes/x.org
;;   bin/note stale                       ; what needs re-running
;;   bin/note run                         ; re-run just that
;;   bin/note py 'print(df.shape)'
;;   bin/note block fit-all
;;
;; ns/py evaluates in the *same* interpreter the note's blocks ran in, so
;; every variable they defined is still bound.
;;
;; Staleness
;; ---------
;; The blocks in a note share one interpreter and run in buffer order, so a
;; block's output depends on every block above it, not only on its own source.
;; That is what makes partial re-runs feel unsafe and pushes everything back
;; towards `ns/run-all', which reloads the data and costs minutes even when the
;; edit was a typo in the last block.
;;
;; `ns/run-stale' resolves that honestly.  After each run the sha1 of every
;; block's body is written to out/cache/<note>.hashes.el.  On the next call the
;; hashes are compared in order, and execution starts at the *first* block that
;; changed and continues to the end of the buffer.  Edit the appendix and only
;; the appendix re-runs; edit the setup block and everything re-runs, which is
;; the correct answer rather than a cautious one.  Inserting or deleting a
;; block shifts every later hash, so it re-runs the tail too -- again erring
;; towards running, never towards a note whose prose describes output that its
;; code no longer produces.
;;
;; `ns/stale' reports the same analysis without running anything, and also
;; names blocks whose #+RESULTS: is missing or empty.  An empty result is
;; nearly always a block that failed or never ran while the prose beneath it
;; went on quoting numbers, so it is worth seeing separately.

(require 'org)
(require 'ob-python)
(require 'json)

(eval-and-compile
  (defconst ns/--lisp-dir
    (file-name-directory (or load-file-name
                             (bound-and-true-p byte-compile-current-file)
                             buffer-file-name))
    "Directory of this file and its companions."))

(load (expand-file-name "babel-setup.el" ns/--lisp-dir) nil t)
;; Cheap: only advice registered for when emacs-jupyter loads, plus the
;; availability check.  emacs-jupyter itself loads with the jupyter engine.
(require 'litnote-jupyter-setup (expand-file-name "jupyter-setup.el" ns/--lisp-dir))

(defvar ns/file nil "Note currently held open by this daemon.")

(defun ns/open (file)
  "Open FILE and make its babel blocks executable in this daemon."
  (org-babel-do-load-languages
   'org-babel-load-languages '((emacs-lisp . t) (shell . t) (python . t)))
  (setq org-confirm-babel-evaluate nil)
  (setq ns/file (expand-file-name file))
  ;; Through ns/--buffer, never a bare find-file-noselect: if the daemon
  ;; already visits FILE and the file has been edited on disk since, the bare
  ;; call asks "changed on disk; reread?" in a minibuffer no one can answer,
  ;; and every later emacsclient call waits behind it.  That hung a session
  ;; for thirteen minutes on 2026-09-23.
  (ns/--buffer)
  (format "open: %s" ns/file))

(defun ns/--buffer ()
  "The note buffer, refreshed from disk without ever prompting.

A daemon has no frame on which to answer a yes-or-no prompt, so a single
confirmation deadlocks every later emacsclient call.  Clearing the modified
flag avoids find-file-noselect's \"changed on disk\" query, and binding
`revert-without-query' avoids revert-buffer's own."
  (let ((buf (find-file-noselect ns/file t)))
    (with-current-buffer buf
      (set-buffer-modified-p nil)
      (let ((revert-without-query (list (regexp-quote ns/file))))
        (revert-buffer t t t)))
    buf))

;;; ---------------------------------------------------------------- engines
;;
;; Python blocks run on one of two engines:
;;
;;   jupyter  a Jupyter kernel, through emacs-jupyter.  The sturdier one: a
;;            failing block reports its traceback, a long block cannot wedge
;;            a comint buffer, and the kernel can live on another machine
;;            (:session /ssh:host:name) while the note stays local.
;;   python   ob-python's comint session, litnote's original engine, with
;;            babel-setup.el's traceback fix.
;;
;; A note chooses with a keyword line:  #+LITNOTE_BACKEND: jupyter  (or
;; python).  Without one, `ns/default-engine' decides.  Its default, `auto',
;; picks jupyter when it can run the note's interpreter as a kernel --
;; emacs-jupyter is installed with its ZMQ module and a local `jupyter'
;; command, and the interpreter (the :python header argument, as for
;; ob-python) can import ipykernel -- and python otherwise.  An existing note
;; therefore runs exactly as before until its environment gains ipykernel.
;; A remote session name always means jupyter.
;;
;; Blocks stay `python' blocks with either engine: emacs-jupyter's src-block
;; override reroutes their execution, so tangling, export and the checks see
;; no difference.  A local note's kernel runs the note's interpreter through
;; a kernelspec litnote writes under ~/.cache/litnote/jupyter, with
;; plain-text tracebacks and matplotlib's agg backend, as under ob-python:
;; figures are written by code, not displayed.  A remote note names the
;; host's kernelspec with :kernel (default python3).
;;
;; Execution is always synchronous here, whatever :async says: the staleness
;; hashes record what has run, so a block must have finished when its
;; command returns.

;; emacs-jupyter loads only with the jupyter engine.
(defvar jupyter-current-client)
(defvar org-babel-jupyter-session-clients)
(defvar org-babel-default-header-args:python)
(declare-function jupyter-eval "jupyter-client")
(declare-function jupyter-kernelspecs "jupyter-kernelspec")
(declare-function org-babel-jupyter-session-key "ob-jupyter")
(declare-function org-babel-jupyter-make-language-alias "ob-jupyter")
(declare-function org-babel-jupyter-override-src-block "ob-jupyter")
(declare-function org-babel-jupyter-restore-src-block "ob-jupyter")

(defvar ns/default-engine 'auto
  "Engine for notes without a #+LITNOTE_BACKEND: line.
`auto' (jupyter when the note's interpreter has ipykernel, else python),
`jupyter' or `python'.")

(defvar ns/engine nil "Engine of the note held open: `jupyter' or `python'.")
(defvar ns/engine-reason nil "Why `ns/engine' was chosen, for `ns/status'.")

(defvar ns/kernelspec-dir
  (expand-file-name "litnote/jupyter/" (or (getenv "XDG_CACHE_HOME") "~/.cache"))
  "Jupyter data directory holding the kernelspecs written for local notes.
It is added to JUPYTER_PATH in this daemon, so its kernels/ are listed.")

(defvar ns/--ipykernel-cache (make-hash-table :test #'equal)
  "Interpreter -> t or :no: whether it can import ipykernel.")

(defvar ns/--overridden nil
  "Non-nil while python blocks are rerouted to emacs-jupyter.")

(defvar ns/--default-kernel nil
  "The :kernel this file put into python's default header arguments.")

(defun ns/--keyword (name)
  "Value of the #+NAME: keyword line in the current buffer, or nil."
  (let ((v (cadr (assoc name (org-collect-keywords (list name))))))
    (and v (string-trim v))))

(defun ns/--explicit-params ()
  "Header arguments the note itself gives its first session block.
Properties and the block's own line only, without org-babel's language
defaults: those change when the engine changes, and the choice must not
depend on its own outcome."
  (save-excursion
    (goto-char (point-min))
    (let (found)
      (while (and (not found) (ignore-errors (org-babel-next-src-block) t))
        (let* ((el (org-element-at-point))
               (lang (org-element-property :language el))
               (params (apply #'org-babel-merge-params
                              (append (org-babel-params-from-properties lang t)
                                      (list (org-babel-parse-header-arguments
                                             (or (org-element-property :parameters el) "")
                                             t)))))
               (s (cdr (assq :session params))))
          (when (and s (not (equal s "none")))
            (setq found params))))
      found)))

(defun ns/--session-params ()
  "Full header arguments of the note's first session block, defaults included.
This is what org-babel itself evaluates the block with."
  (save-excursion
    (goto-char (point-min))
    (let (found)
      (while (and (not found) (ignore-errors (org-babel-next-src-block) t))
        (let* ((params (nth 2 (org-babel-get-src-block-info t)))
               (s (cdr (assq :session params))))
          (when (and s (not (equal s "none")))
            (setq found params))))
      found)))

(defun ns/--interpreter (params)
  "The python ob-python would run for PARAMS."
  (or (cdr (assq :python params))
      (bound-and-true-p org-babel-python-command)
      (bound-and-true-p python-shell-interpreter)
      "python3"))

(defun ns/--ipykernel-p (python)
  "Non-nil when PYTHON can import ipykernel.  Cached per daemon."
  (let ((v (gethash python ns/--ipykernel-cache)))
    (unless v
      (setq v (if (eq 0 (ignore-errors
                          (process-file python nil nil nil "-c" "import ipykernel")))
                  t :no))
      (puthash python v ns/--ipykernel-cache))
    (eq v t)))

(defun ns/--choose-engine ()
  "Return (ENGINE . REASON) for the note in the current buffer."
  (let* ((kw (ns/--keyword "LITNOTE_BACKEND"))
         (choice (if kw (intern (downcase kw)) ns/default-engine))
         (params (ns/--explicit-params))
         (session (cdr (assq :session params)))
         (python (ns/--interpreter params)))
    (pcase choice
      ('python
       (cons 'python (if kw "#+LITNOTE_BACKEND" "ns/default-engine")))
      ('jupyter
       (unless (litnote-jupyter-available-p)
         (error "jupyter engine requested but emacs-jupyter, its ZMQ module \
or a local `jupyter' command is missing"))
       (cons 'jupyter (if kw "#+LITNOTE_BACKEND" "ns/default-engine")))
      ('auto
       (cond ((not (litnote-jupyter-available-p))
              (cons 'python "auto: emacs-jupyter, its ZMQ module or a local jupyter command is missing"))
             ((and session (file-remote-p session))
              (cons 'jupyter "auto: remote session"))
             ((ns/--ipykernel-p python)
              (cons 'jupyter (format "auto: %s has ipykernel" python)))
             (t
              (cons 'python (format "auto: %s has no ipykernel" python)))))
      (_ (error "#+LITNOTE_BACKEND must be jupyter or python, not %S" kw)))))

(defun ns/--local-kernel (python)
  "Name of a kernelspec that runs PYTHON, written under `ns/kernelspec-dir'."
  (let* ((py (if (file-name-absolute-p python)
                 python
               (or (executable-find python) python)))
         (name (concat "litnote-" (substring (secure-hash 'sha1 py) 0 10)))
         (dir (expand-file-name (concat "kernels/" name) ns/kernelspec-dir))
         (file (expand-file-name "kernel.json" dir))
         (json (json-encode
                `((argv . [,py "-m" "ipykernel_launcher" "-f" "{connection_file}"
                               "--InteractiveShell.colors=nocolor"])
                  (display_name . ,(concat "litnote " py))
                  (language . "python")
                  (env . ((MPLBACKEND . "agg"))))))
         (stale nil))
    (unless (and (file-exists-p file)
                 (equal json (with-temp-buffer
                               (insert-file-contents file) (buffer-string))))
      (make-directory dir t)
      (with-temp-file file (insert json))
      (setq stale t))
    (let ((path (getenv "JUPYTER_PATH"))
          (data (directory-file-name (expand-file-name ns/kernelspec-dir))))
      (unless (member data (and path (split-string path path-separator)))
        (setenv "JUPYTER_PATH" (if path (concat data path-separator path) data))
        (setq stale t)))
    (when stale
      (jupyter-kernelspecs default-directory 'refresh))
    name))

(defun ns/--set-default-kernel (kernel)
  "Make KERNEL python's default :kernel, without touching jupyter-python's."
  (setq ns/--default-kernel kernel)
  (setq org-babel-default-header-args:python
        (cons (cons :kernel kernel)
              (assq-delete-all :kernel
                               (copy-alist org-babel-default-header-args:python)))))

(defun ns/--use-engine (engine params)
  "Set org-babel up to run python blocks on ENGINE.
PARAMS are the note's explicit header arguments."
  (pcase engine
    ('jupyter
     (require 'ob-jupyter)
     (unless (fboundp 'org-babel-execute:jupyter-python)
       (org-babel-jupyter-make-language-alias nil "python"))
     (unless ns/--overridden
       (org-babel-jupyter-override-src-block "python")
       (setq ns/--overridden t))
     (let ((session (cdr (assq :session params))))
       (unless (cdr (assq :kernel params))
         (ns/--set-default-kernel
          (if (and session (file-remote-p session))
              "python3"
            (ns/--local-kernel (ns/--interpreter params)))))))
    ('python
     (when ns/--overridden
       (org-babel-jupyter-restore-src-block "python")
       (setq ns/--overridden nil
             ns/--default-kernel nil)))))

(defun ns/--ensure-engine ()
  "Choose the note's engine and set org-babel up for it.
Call in the note buffer, before anything runs code."
  (let ((choice (ns/--choose-engine)))
    (setq ns/engine (car choice)
          ns/engine-reason (cdr choice))
    (ns/--use-engine ns/engine (ns/--explicit-params))
    ns/engine))

(defun ns/--execute-index (i)
  "Execute block I synchronously, whatever its :async says."
  (save-excursion
    (goto-char (nth 0 (nth i (ns/--blocks))))
    (org-babel-execute-src-block nil nil '((:async . "no")))))

(defun ns/--execute-indices (indices)
  "Execute the blocks at INDICES, in that order, on the note's engine."
  (ns/--ensure-engine)
  (dolist (i indices)
    (ns/--execute-index i)))

;;; ---------------------------------------------------------------- staleness

(defun ns/--hash-file ()
  "Where the per-block hashes for the current note are kept."
  (let ((dir (expand-file-name "../out/cache/" (file-name-directory ns/file))))
    (make-directory dir t)
    (expand-file-name (concat (file-name-base ns/file) ".hashes.el") dir)))

(defun ns/--blocks ()
  "One (POSITION LABEL HASH NAME NOEVAL) per source block, in buffer order.

NAME is the block's #+name: or nil.  LABEL is that name when it has one and
otherwise the heading it sits under, so `ns/stale' can print something that
is also a valid argument to `ns/section' or `ns/block'.  NOEVAL marks the
blocks that are meant to show nothing -- :eval no, an illustration of a
command rather than a run of it, and :results silent, a block that does its
work in the session and has nothing to say about it -- so that the empty
results report stays free of false positives and keeps being worth reading."
  (org-element-map (org-element-parse-buffer) 'src-block
    (lambda (el)
      (let ((name (org-element-property :name el))
            (params (or (org-element-property :parameters el) "")))
        (list (org-element-property :begin el)
              (or name
                  (let ((h (org-element-lineage el '(headline))))
                    (and h (org-element-property :raw-value h)))
                  "(top)")
              (secure-hash 'sha1 (or (org-element-property :value el) ""))
              name
              (and (string-match-p
                    ":eval\\s-+\\(no\\|never\\)\\b\\|:results\\s-[^:]*\\b\\(silent\\|none\\)\\b"
                    params)
                   t))))))

(defun ns/--saved-hashes ()
  (let ((f (ns/--hash-file)))
    (and (file-exists-p f)
         (with-temp-buffer (insert-file-contents f) (read (current-buffer))))))

(defun ns/--save-hashes (hashes)
  (with-temp-file (ns/--hash-file)
    (insert ";; sha1 of each source block as last executed by ns/run-stale.\n"
            ";; Delete this file to force the whole note to re-run.\n")
    (prin1 hashes (current-buffer))
    (insert "\n")))

(defun ns/--first-missing-result ()
  "Index of the first block that has no output, or nil.

Hashes alone are not enough.  A block's results can go missing while its body
stays byte-identical -- rewriting a whole section, or an editor mishap, takes
the results node with it -- and such a block looks perfectly fresh to a
comparison of bodies.  It is not fresh: the note is about to export a gap."
  (let ((i 0) (found nil))
    (save-excursion
      (dolist (b (ns/--blocks))
        (goto-char (nth 0 b))
        (when (and (null found) (not (nth 4 b)) (ns/--result-empty-p))
          (setq found i))
        (setq i (1+ i))))
    found))

(defun ns/--first-changed ()
  "Index of the first block that needs re-running, or nil.

Whichever comes first: a block whose body no longer matches the last run, or
a block with no output at all.  A note with no saved hashes is entirely
stale, so that returns 0."
  (let* ((was (ns/--saved-hashes))
         (changed (if (null was) 0
                    (ns/--mismatch (mapcar (lambda (b) (nth 2 b)) (ns/--blocks))
                                   was)))
         (missing (ns/--first-missing-result)))
    (cond ((null changed) missing)
          ((null missing) changed)
          (t (min changed missing)))))

(defun ns/--mismatch (a b)
  "Index of the first differing element of A and B, or nil when neither
runs out before they disagree."
  (let ((i 0) (found nil))
    (while (and (not found) (< i (min (length a) (length b))))
      (unless (equal (nth i a) (nth i b)) (setq found i))
      (setq i (1+ i)))
    (or found (and (/= (length a) (length b)) (min (length a) (length b))))))

(defun ns/--result-empty-p ()
  "Non-nil when the block at point produced nothing.
Point must be inside a source block."
  (save-excursion
    (let ((pos (org-babel-where-is-src-block-result)))
      (if (not pos)
          t
        (goto-char pos)
        (forward-line 1)
        (let ((line (string-trim (buffer-substring-no-properties
                                  (point) (line-end-position)))))
          (or (string-empty-p line) (string-prefix-p "*" line)))))))

(defun ns/stale ()
  "Report which blocks would re-run, and which produced no output.
Runs nothing."
  (with-current-buffer (ns/--buffer)
    (let* ((blocks (ns/--blocks))
           (from (ns/--first-changed))
           (empty '())
           (i 0))
      (save-excursion
        (dolist (b blocks)
          (goto-char (nth 0 b))
          (when (and (not (nth 4 b)) (ns/--result-empty-p))
            (push (format "  %2d  %s" i (nth 1 b)) empty))
          (setq i (1+ i))))
      (concat
       (if (null from)
           (format "up to date: all %d blocks match the last run\n" (length blocks))
         (format "stale from block %d (%s); %d of %d blocks would re-run\n"
                 from (nth 1 (nth from blocks)) (- (length blocks) from)
                 (length blocks)))
       (if empty
           (concat "blocks with no output:\n"
                   (mapconcat #'identity (nreverse empty) "\n") "\n")
         "every block has output\n")))))

(defun ns/--exec-range (from &optional to)
  "Execute blocks [FROM, TO) by index and record hashes.  TO defaults to the end.

Each execution inserts or rewrites a results node and so moves every block
below it, which is why the block list is rebuilt on each step rather than
walked once."
  (let* ((n (length (ns/--blocks)))
         (to (or to n)))
    (ns/--execute-indices (number-sequence from (1- to)))
    (ns/--save-hashes (mapcar (lambda (b) (nth 2 b)) (ns/--blocks)))
    (save-buffer)
    (- to from)))

(defun ns/run-stale ()
  "Re-run from the first changed block to the end of the note, and save.
This is the everyday command.  See the staleness note at the top of this
file for why it runs the tail rather than only the blocks you edited."
  (with-current-buffer (ns/--buffer)
    (let ((from (ns/--first-changed)))
      (if (null from)
          "nothing to do; every block matches the last run"
        (format "ran %d block(s), from %d to the end"
                (ns/--exec-range from) from)))))

(defun ns/run-all ()
  "Execute every block in the note and save.  Slow; prefer `ns/run-stale'."
  (with-current-buffer (ns/--buffer)
    (format "ran all %d blocks" (ns/--exec-range 0))))

(defun ns/run-from (heading)
  "Execute every block from HEADING to the end of the note, and save.
Use when the change is not in the source at all -- a script under bin/ that
a block shells out to, or a file it reads -- so the hashes cannot see it."
  (with-current-buffer (ns/--buffer)
    (let ((pos (save-excursion
                 (goto-char (point-min))
                 (or (re-search-forward
                      (concat "^\\*+ " (regexp-quote heading) "\\s-*$") nil t)
                     (error "No heading matching %S" heading))))
          (i 0) (from nil))
      (dolist (b (ns/--blocks))
        (when (and (null from) (> (nth 0 b) pos)) (setq from i))
        (setq i (1+ i)))
      (unless from (error "No blocks under or after %S" heading))
      (format "ran %d block(s), from %d to the end"
              (ns/--exec-range from) from))))

(defun ns/--refresh-hashes-for (indices)
  "Mark the blocks at INDICES as freshly run.

Only those blocks are touched, so a section run does not claim the rest of
the note is current.  If the buffer has gained or lost a block since the
last full run the indices no longer line up, and rather than write hashes
that quietly point at the wrong blocks this leaves the file as it was: the
note then still reads as stale from the edit onwards, which is true."
  (let ((was (ns/--saved-hashes))
        (now (ns/--blocks)))
    (when (and was (= (length was) (length now)))
      (dolist (i indices)
        (setf (nth i was) (nth 2 (nth i now))))
      (ns/--save-hashes was))))

(defun ns/--subtree-block-indices (heading)
  "Indices, in buffer order, of the source blocks under HEADING.

Indices rather than buffer positions: executing a block rewrites its results
node and moves everything below it, so a position captured before the run
points somewhere else after it.  The count and order of blocks do not
change, so an index survives."
  (save-excursion
    (goto-char (point-min))
    (unless (re-search-forward
             (concat "^\\*+ " (regexp-quote heading) "\\s-*$") nil t)
      (error "No heading matching %S" heading))
    (let ((beg (point)) (end (save-excursion (org-end-of-subtree t t)))
          (i -1))
      (delq nil (mapcar (lambda (b)
                          (setq i (1+ i))
                          (and (> (nth 0 b) beg) (< (nth 0 b) end) i))
                        (ns/--blocks))))))

(defun ns/section (heading)
  "Execute only the blocks under HEADING, in the session already running.
Re-running the whole buffer reloads the data; this does not.

This trusts you that nothing above HEADING matters.  When you are not sure,
`ns/run-stale' works the dependency out instead of assuming."
  (with-current-buffer (ns/--buffer)
    (let ((indices (ns/--subtree-block-indices heading)))
      (ns/--execute-indices indices)
      (ns/--refresh-hashes-for indices)
      (save-buffer)
      (format "ran %d block(s) under %S" (length indices) heading))))

(defun ns/session-buffer ()
  "The live python comint buffer for the note, or nil.
The session is that of the first block that has one, so a shell block
at the top of the note (with no session) does not hide it."
  (with-current-buffer (ns/--buffer)
    (let ((name (save-excursion
                  (goto-char (point-min))
                  (let (found)
                    (while (and (not found)
                                (ignore-errors (org-babel-next-src-block) t))
                      (let ((s (cdr (assq :session
                                          (nth 2 (org-babel-get-src-block-info t))))))
                        (when (and s (not (equal s "none")))
                          (setq found s))))
                    found))))
      (and name (get-buffer (format "*%s*" name))))))

(defun ns/--jupyter-client ()
  "The note's live emacs-jupyter client, or nil.
Looked up the way ob-jupyter files it: by the session block's :session and
:kernel, so it is the very kernel the note's blocks ran in."
  (with-current-buffer (ns/--buffer)
    (when (and (eq (ns/--ensure-engine) 'jupyter)
               (boundp 'org-babel-jupyter-session-clients))
      (let* ((params (ns/--session-params))
             (key (and params (org-babel-jupyter-session-key params t))))
        (and key (gethash key org-babel-jupyter-session-clients))))))

(defconst ns/--jupyter-py-wrapper "\
def __ns_py(src):
    import contextlib, io, traceback
    out = io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
        try:
            exec(compile(src, '<ns/py>', 'exec'), globals())
        except BaseException:
            traceback.print_exc(file=out)
    class Output:
        def __repr__(self):
            return out.getvalue()
    return Output()
__ns_py(__import__('base64').b64decode('%s').decode('utf-8'))"
  "Runs code in the kernel's namespace and returns everything it printed.
The code travels base64-encoded, so no quoting can break it.  As with
babel-setup.el, a traceback is part of the output rather than lost.")

(defun ns/--jupyter-alive-p (client)
  "Non-nil when CLIENT's kernel answers within a few seconds.
Asked directly rather than through `jupyter-alive-p': for an org client
that goes through `jupyter-kernel', which builds a kernel from its
arguments and, given a client, asks for a kernelspec in the minibuffer --
a question a daemon can never answer."
  (and client
       (condition-case nil
           (let ((jupyter-current-client client))
             (with-timeout (5 nil)
               (equal (jupyter-eval "1") "1")))
         (error nil))))

(defun ns/--jupyter-py (client code)
  "Evaluate CODE in CLIENT's kernel; return what it printed."
  (let ((jupyter-current-client client))
    (jupyter-eval
     (format ns/--jupyter-py-wrapper
             (base64-encode-string (encode-coding-string code 'utf-8) t)))))

(defun ns/py (code)
  "Evaluate CODE in the note's existing python session; return its stdout."
  (with-current-buffer (ns/--buffer)
    (pcase (ns/--ensure-engine)
      ('jupyter
       (let ((client (ns/--jupyter-client)))
         (unless (ns/--jupyter-alive-p client)
           (error "No live session; run (ns/run-all) first"))
         (ns/--jupyter-py client code)))
      (_
       (let ((buf (ns/session-buffer)))
         (unless buf
           (error "No live session; run (ns/run-all) first"))
         (org-babel-python-evaluate-session buf code 'output))))))

(defun ns/py-file (path)
  "Evaluate the python in PATH in the note's session; return its stdout.
Quoting python through `emacsclient --eval' is unreliable, so put the code
in a file and pass the path."
  (ns/py (with-temp-buffer (insert-file-contents path) (buffer-string))))

(defun ns/block (&rest names)
  "Execute the blocks called NAMES (their #+name:), in the order given, and save.

The finest-grained of these commands, and the one to reach for when an edit
touches a few scattered blocks and you know nothing between them matters --
adding a helper to the setup block, say, and re-running only its callers.
Blocks have to be named for this to reach them."
  (with-current-buffer (ns/--buffer)
    (let ((indices '()))
      (dolist (name names)
        (let ((i 0) (hit nil))
          (dolist (b (ns/--blocks))
            (when (equal (nth 3 b) name) (setq hit i))
            (setq i (1+ i)))
          (unless hit (error "No block named %S" name))
          (push hit indices)))
      ;; Pushed in reverse; run in the order the names were given.
      (setq indices (nreverse indices))
      (ns/--execute-indices indices)
      (ns/--refresh-hashes-for indices)
      (save-buffer)
      (format "ran %d named block(s)" (length names)))))

(defun ns/sections (&rest headings)
  "Execute the blocks under each of HEADINGS, in order, in one session.
Running the whole buffer reloads the data and redoes the expensive work even
when only a later section changed.  Naming the sections avoids that; list
the cheap setup sections a later one depends on."
  (with-current-buffer (ns/--buffer)
    (let ((indices '()))
      (dolist (h headings)
        (setq indices (append indices (ns/--subtree-block-indices h))))
      (ns/--execute-indices indices)
      (ns/--refresh-hashes-for indices)
      (save-buffer)
      (format "ran %d block(s) across %d section(s)"
              (length indices) (length headings)))))

(defun ns/status ()
  "Report whether the session is alive, what it is holding, and on which engine."
  (let* ((engine (condition-case err
                     (and ns/file (with-current-buffer (ns/--buffer)
                                    (ns/--ensure-engine)))
                   (error (setq ns/engine-reason (error-message-string err))
                          nil)))
         (file (file-name-nondirectory (or ns/file "none")))
         (tail (format " engine=%s (%s)" (or engine "none")
                       (or ns/engine-reason "no note open"))))
    (if (eq engine 'jupyter)
        (let ((client (ns/--jupyter-client)))
          (concat (format "file=%s session=%s alive=%s"
                          file
                          (or (cdr (assq :session (with-current-buffer (ns/--buffer)
                                                    (ns/--session-params))))
                              "none")
                          (and (ns/--jupyter-alive-p client) t))
                  tail))
      (let ((buf (ns/session-buffer)))
        (concat (format "file=%s session=%s alive=%s"
                        file
                        (if buf (buffer-name buf) "none")
                        (and buf (process-live-p (get-buffer-process buf))))
                tail)))))

(provide 'note-session)
;;; note-session.el ends here
