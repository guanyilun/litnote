;;; jupyter-setup.el --- make emacs-jupyter usable for org notes  -*- lexical-binding: t -*-
;;
;; The jupyter engine of `note-session.el' loads this, as `babel-setup.el'
;; is loaded for the python engine.  It can also be loaded from an Emacs
;; configuration to get the same fixes in interactive use:
;;
;;   (require 'litnote-jupyter-setup "~/software/litnote/lisp/jupyter-setup.el")
;;
;; Each fix names the failure it addresses.  All are advice, added once;
;; nothing here changes behaviour that already works.
;;
;; Remote kernels (:session /ssh:host:name) need `jupyter' and `ipykernel'
;; on the host, found through TRAMP's remote PATH (`tramp-remote-path';
;; a connection-local profile can put an environment's bin/ first for one
;; host).  Locally, emacs-jupyter needs its compiled ZMQ module; without it
;; the first request to a kernel asks a y-or-n question, which a daemon can
;; never answer.  `litnote-jupyter-available-p' checks for it without asking.

(require 'cl-lib)
(require 'ansi-color)
(require 'org-element)

(defun litnote-jupyter-zmq-module-p ()
  "Non-nil when the emacs-zmq module is built, so loading it will not prompt."
  (or (featurep 'zmq-core)
      (let ((lib (locate-library "zmq.el")))
        (and lib module-file-suffix
             (file-exists-p (expand-file-name
                             (concat "emacs-zmq" module-file-suffix)
                             (file-name-directory lib)))))))

(defun litnote-jupyter-available-p ()
  "Non-nil when jupyter blocks can run here without any interactive prompt.
Needs emacs-jupyter, its ZMQ module, and a local `jupyter' command (used to
list kernelspecs and find the runtime directory, even for remote kernels)."
  (and (locate-library "ob-jupyter")
       (litnote-jupyter-zmq-module-p)
       (executable-find (if (boundp 'jupyter-executable) jupyter-executable "jupyter"))
       t))

;; 1. `jupyter-locate-python' searches upward from Jupyter's data directories
;;    and usually finds the system /bin/python3, which has no jupyter_client,
;;    so a remote kernel never starts.  Remotely, take python3 from the remote
;;    PATH instead.
(defun litnote-jupyter--remote-python (orig &rest args)
  (if-let* (((file-remote-p default-directory))
            (py (executable-find "python3" t)))
      (file-local-name py)
    (apply orig args)))

;; 2. Tunnels to a remote kernel run `ssh -f'.  Started under a pty, the
;;    backgrounded ssh dies when Emacs closes the pty, so no tunnel survives
;;    and the kernel never answers.  Use a pipe.
(defun litnote-jupyter--tunnel-pipe (orig &rest args)
  (let ((process-connection-type nil))
    (apply orig args)))

;; 3. After starting a kernel, emacs-jupyter waits for the connection file's
;;    atime to change.  On noatime mounts (NFS home directories) it never
;;    does, and the wait, inside TRAMP calls, never times out: Emacs hangs.
;;    For a remote file report no attributes, which the code treats as
;;    "read"; the kernel_info handshake that follows confirms the kernel.
(defun litnote-jupyter--skip-remote-atime (orig name kernelspec conn-file)
  (if (file-remote-p conn-file)
      (let ((real (symbol-function 'file-attributes)))
        (cl-letf (((symbol-function 'file-attributes)
                   (lambda (file &rest rest)
                     (unless (equal file conn-file)
                       (apply real file rest)))))
          (funcall orig name kernelspec conn-file)))
    (funcall orig name kernelspec conn-file)))

;; 4. Org 9.7+ prints a drawer with (make-string :pre-blank ...), but the
;;    RESULTS drawer emacs-jupyter builds has no :pre-blank, so a block with
;;    several results (printed text and a value, or a figure) fails with
;;    (wrong-type-argument wholenump nil).
(defun litnote-jupyter--drawer-pre-blank (drawer)
  (unless (org-element-property :pre-blank drawer)
    (org-element-put-property drawer :pre-blank 0))
  drawer)

;; 5. A traceback arrives with terminal colour codes, which would land in
;;    #+RESULTS: as escape characters.  Strip them before insertion.
(defun litnote-jupyter--plain-traceback (orig &rest args)
  (let ((add (symbol-function 'jupyter-org--add-result)))
    (cl-letf (((symbol-function 'jupyter-org--add-result)
               (lambda (req result)
                 (funcall add req (if (stringp result)
                                      (ansi-color-filter-apply result)
                                    result)))))
      (apply orig args))))

(with-eval-after-load 'jupyter-env
  (advice-add 'jupyter-locate-python :around #'litnote-jupyter--remote-python))
(with-eval-after-load 'jupyter-base
  (advice-add 'jupyter-make-ssh-tunnel :around #'litnote-jupyter--tunnel-pipe))
(with-eval-after-load 'jupyter-kernel-process
  (advice-add 'jupyter--start-kernel-process :around
              #'litnote-jupyter--skip-remote-atime))
(with-eval-after-load 'jupyter-org-client
  (advice-add 'jupyter-org-results-drawer :filter-return
              #'litnote-jupyter--drawer-pre-blank)
  (advice-add 'jupyter-handle-error :around #'litnote-jupyter--plain-traceback))

;; Kernel start-up on a cluster filesystem can take tens of seconds.
(defvar jupyter-long-timeout)
(with-eval-after-load 'jupyter-base
  (when (< jupyter-long-timeout 30)
    (setq jupyter-long-timeout 30)))

(provide 'litnote-jupyter-setup)
;;; jupyter-setup.el ends here
