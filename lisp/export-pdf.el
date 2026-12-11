;;; export-pdf.el --- batch org -> LaTeX for a PDF of one note  -*- lexical-binding: t -*-
;;
;; Used by mk/litnote.mk (`make out/notes/x.pdf'); not meant to be loaded
;; interactively.
;;
;;   emacs -Q --batch -l $LITNOTE/lisp/export-pdf.el \
;;         --eval '(note/export-latex "note/x.org")'
;;
;; writes note/x.tex; make runs latexmk -xelatex on it and moves the PDF to
;; the output folder.  A PDF is one self-contained file, for readers who get
;; the note without the project (no image files, no links to other notes).
;;
;; It reuses export-note.el's settings (babel off: ship what the runs wrote)
;; and its notebook reading, as plain-text labels: "-> FILE" over a tangled
;; block, "run" over a :run cell, "output" over its output.  What the HTML
;; does in the browser is laid out on paper instead:
;;   - a figure with :data-frames shows every frame, stacked, each under its
;;     label from :data-labels;
;;   - a figure with :data-swipe shows the two images one under the other,
;;     labelled with :data-swipe-labels;
;;   - code and outputs are listings that wrap long lines; an output's font
;;     shrinks with its widest line, so report tables keep their columns.
;; XeLaTeX with the DejaVu fonts, so Greek, degrees, primes and arrows in the
;; prose, captions and code print as they are.

(load (expand-file-name "export-note.el" (file-name-directory (or load-file-name buffer-file-name))))
(require 'ox-latex)

(setq org-latex-compiler "xelatex"
      org-latex-listings t
      org-latex-prefer-user-labels t
      org-latex-image-default-width "\\linewidth"
      org-latex-default-packages-alist
      '(("" "graphicx" t) ("" "longtable" nil) ("" "wrapfig" nil) ("" "rotating" nil)
        ("normalem" "ulem" t) ("" "amsmath" t) ("" "amssymb" t)
        ("" "hyperref" nil))
      org-latex-packages-alist nil
      org-latex-hyperref-template "\\hypersetup{pdfauthor={%a}, pdftitle={%t}, pdfcreator={%c},
  colorlinks=true, linkcolor=notelabel, urlcolor=notelabel, citecolor=notelabel}\n"
      org-latex-classes
      '(("article" "\\documentclass[10pt,a4paper]{article}
\\usepackage[margin=2cm]{geometry}
\\usepackage{fontspec}
\\setmainfont{DejaVu Serif}
\\setsansfont{DejaVu Sans}
\\setmonofont{DejaVu Sans Mono}[Scale=0.95]
\\usepackage{xcolor}
\\usepackage{listings}
\\usepackage{array}
\\usepackage{tabularx}
\\usepackage[font=small,labelfont=bf]{caption}
\\definecolor{notelabel}{HTML}{2a5d8f}
\\definecolor{noterun}{HTML}{1f7a4d}
\\definecolor{noteout}{HTML}{8a6d1f}
\\definecolor{notebg}{HTML}{f6f8fa}
\\lstset{basicstyle=\\ttfamily\\footnotesize, breaklines=true, breakatwhitespace=false,
  columns=fullflexible, keepspaces=true, showstringspaces=false, upquote=true,
  backgroundcolor=\\color{notebg}, frame=none, xleftmargin=0.5em, xrightmargin=0.5em,
  aboveskip=0.4em, belowskip=0.8em,
  keywordstyle=\\color{notelabel}\\bfseries, commentstyle=\\color{gray}\\itshape,
  stringstyle=\\color{noterun}, identifierstyle=\\color{black}, postbreak=\\mbox{\\textcolor{gray}{$\\hookrightarrow$}\\space}}
\\setlength{\\parskip}{0.5em}
\\setlength{\\parindent}{0pt}
\\setlength{\\emergencystretch}{3em}"
         ("\\section{%s}" . "\\section*{%s}")
         ("\\subsection{%s}" . "\\subsection*{%s}")
         ("\\subsubsection{%s}" . "\\subsubsection*{%s}")
         ("\\paragraph{%s}" . "\\paragraph*{%s}"))))

(defvar note/journal nil "The journal settings of the document being exported, or nil (see Journal papers below).")

(defun note/latex-label (colour text)
  (format "\\par\\noindent{\\sffamily\\scriptsize\\textcolor{%s}{%s}}\\nopagebreak\n" colour text))

(defun note/latex-escape (text)
  (org-latex--protect-text (org-latex-plain-text text nil)))

(defun note/listing (code size &optional language)
  (let ((lst (cdr (assoc language '(("python" . "Python") ("sh" . "bash") ("bash" . "bash")
                                    ("emacs-lisp" . "Lisp") ("elisp" . "Lisp") ("c" . "C")
                                    ("c++" . "C++") ("sql" . "SQL"))))))
    (format "\\begin{lstlisting}[basicstyle=\\ttfamily%s%s]\n%s\\end{lstlisting}\n"
            size (if lst (concat ",language=" lst) "") code)))

(defun note/latex-src (_orig src-block _contents info)
  (let* ((params (org-element-property :parameters src-block))
         (target (note/param params "tangle"))
         (run (note/param params "run"))
         (code (org-export-format-code-default src-block info))
         (listing (note/listing code "\\footnotesize" (org-element-property :language src-block))))
    (cond
     ((and (stringp target) (not (member target '("no" "yes"))))
      (concat (note/latex-label "notelabel" (concat "$\\rightarrow$ \\texttt{"
                                                    (note/latex-escape (note/relpath target)) "}"))
              listing))
     ((assoc (org-element-property :name src-block) (note/chunks info))
      (concat (note/latex-label "notelabel" (concat "$\\langle$"
                                                    (note/latex-escape (org-element-property :name src-block))
                                                    "$\\rangle$"))
              listing))
     (run (concat (note/latex-label "noterun" (if (stringp run) (format "run (%s)" (note/latex-escape run)) "run"))
                  listing))
     (t listing))))
(advice-add 'org-latex-src-block :around #'note/latex-src)

(defun note/output-size (text)
  "The font size that fits TEXT's widest line on the page: about 100
characters at footnotesize, 114 at scriptsize, 160 at tiny."
  (let ((width (apply #'max 0 (mapcar #'length (split-string text "\n")))))
    (cond ((<= width 100) "\\footnotesize") ((<= width 114) "\\scriptsize") (t "\\tiny"))))

(defun note/latex-example (_orig el _contents info)
  (let* ((code (org-export-format-code-default el info))
         (listing (note/listing code (note/output-size code))))
    (if (note/output-p el info)
        (concat (note/latex-label "noteout" "output") listing)
      listing)))
(advice-add 'org-latex-example-block :around #'note/latex-example)
(advice-add 'org-latex-fixed-width :around #'note/latex-example)

(defun note/absolute-image (path info)
  "PATH made absolute against the directory of the note being exported.
LaTeX runs from the project root, so a path relative to the note would
otherwise resolve against the wrong directory.  LaTeX cannot include an SVG:
an .svg path is replaced by the .pdf of the same name, which must exist."
  (let ((absolute (if (file-name-absolute-p path)
                      path
                    (expand-file-name path (file-name-directory (plist-get info :input-file))))))
    (if (string-suffix-p ".svg" absolute)
        (let ((pdf (concat (file-name-sans-extension absolute) ".pdf")))
          (unless (file-exists-p pdf)
            (error "LaTeX cannot include %s: make %s from it first" absolute pdf))
          pdf)
      absolute)))

(defun note/latex-frames (orig link info)
  "A figure with frames or a swipe pair: every image, stacked and labelled.
Relative image paths are made absolute first (`note/absolute-image').  The
path is changed on the link itself, then restored: ox-latex floats an image
with a caption only when the link is the paragraph's one object, by identity."
  (let* ((original (org-element-property :path link))
         (figure (unwind-protect
                     (progn (org-element-put-property link :path (note/absolute-image original info))
                            (funcall orig link info))
                   (org-element-put-property link :path original)))
         (absolute-path (note/absolute-image original info))
         (attr (org-export-read-attribute :attr_html (org-export-get-parent-element link)))
         (frames (plist-get attr :data-frames))
         (swipe (plist-get attr :data-swipe))
         (absolutes (lambda (list) (mapcar (lambda (p) (note/absolute-image p info)) (split-string list " " t))))
         (images (cond (frames (cons absolute-path (funcall absolutes frames)))
                       (swipe (cons absolute-path (funcall absolutes swipe)))))
         (labels (split-string (or (plist-get attr (if frames :data-labels :data-swipe-labels)) "") "|")))
    (if (and images (string-match "\\\\includegraphics\\(\\[[^]]*\\]\\)?{[^}]*}" figure))
        (let ((options (format "[width=\\linewidth,height=%.2f\\textheight,keepaspectratio]"
                               (/ 0.8 (length images))))
              (n -1))
          (replace-match
           (replace-regexp-in-string
            "\\\\" "\\\\\\\\"
            (mapconcat (lambda (image)
                         (setq n (1+ n))
                         (concat (if (nth n labels)
                                     (format "{\\sffamily\\small %s}\\\\[0.2em]\n" (note/latex-escape (nth n labels)))
                                   "")
                                 (format "\\includegraphics%s{%s}" options image)))
                       images "\\\\[0.8em]\n"))
           t nil figure))
      figure)))
(advice-add 'org-latex--inline-image :around #'note/latex-frames)

(defun note/latex-table (orig table contents info)
  "A table wider than the page becomes a tabularx at the line width whose
columns wrap; the widest columns get the most room.  Not in a journal
paper, whose class clashes with tabularx: there the table stays a tabular
in a smaller font, shrunk to the line width only if it is wider."
  (let ((latex (funcall orig table contents info))
        (widths nil))
    (org-element-map table 'table-row
      (lambda (row)
        (let ((i 0))
          (org-element-map row 'table-cell
            (lambda (cell)
              (let ((n (length (org-element-interpret-data (org-element-contents cell)))))
                (if (nth i widths) (setcar (nthcdr i widths) (max n (nth i widths)))
                  (setq widths (append widths (list n)))))
              (setq i (1+ i)))))))
    (if (and widths (> (apply #'+ widths) 95) (not note/journal)
             (string-match "\\\\begin{tabular}{\\([lcr|]+\\)}" latex))
        (let* ((total (float (apply #'+ widths)))
               (n (length widths))
               (spec (mapconcat (lambda (w)
                                  (format ">{\\raggedright\\arraybackslash\\hsize=%.3f\\hsize}X"
                                          (/ (* n w) total)))
                                widths "")))
          (setq latex (replace-match (concat "\\begin{tabularx}{\\linewidth}{" spec "}") t t latex))
          (replace-regexp-in-string "\\\\end{tabular}" "\\end{tabularx}" latex t t))
      (if note/journal
          (replace-regexp-in-string
           "\\\\end{tabular}" "\\end{tabular}}"
           (replace-regexp-in-string
            "\\\\begin{tabular}"
            "\\footnotesize\n\\resizebox{\\ifdim\\width>\\linewidth\\linewidth\\else\\width\\fi}{!}{\\begin{tabular}"
            latex t t)
           t t)
        latex))))
(advice-add 'org-latex-table :around #'note/latex-table)

;;; Journal papers.  A document whose #+LATEX_CLASS is not "article" (e.g.
;;; aastex701 for an AAS journal) is typeset with that class instead of the
;;; note layout: pdflatex, a minimal preamble, plain listings.  It reads
;;;   #+LATEX_CLASS: aastex701        #+LATEX_CLASS_OPTIONS: [twocolumn]
;;;   #+AUTHOR: ...                   #+AFFILIATION: ...  (one line per affiliation)
;;;   #+EMAIL: ...  (AASTeX 7 requires one per author)
;;;   #+LATEX_BIBLIOGRAPHY_STYLE: aasjournalv7  (citations through natbib)
;;; A top-level heading "Abstract" becomes the abstract environment; with the
;;; twocolumn option, figures and tables span both columns.  Non-ASCII
;;; characters are mapped to LaTeX (`note/journal-characters'); an unmapped
;;; one stops the export and names it (exit status 1, no backtrace).

(defconst note/journal-characters
  '(("±" . "\\ensuremath{\\pm}") ("−" . "\\ensuremath{-}") ("∥" . "\\ensuremath{\\parallel}") ("⊥" . "\\ensuremath{\\perp}")
    ("×" . "\\ensuremath{\\times}") ("°" . "\\ensuremath{^\\circ}") ("≈" . "\\ensuremath{\\approx}")
    ("≤" . "\\ensuremath{\\leq}") ("≥" . "\\ensuremath{\\geq}") ("∼" . "\\ensuremath{\\sim}")
    ("→" . "\\ensuremath{\\rightarrow}") ("χ" . "\\ensuremath{\\chi}") ("ν" . "\\ensuremath{\\nu}")
    ("Δ" . "\\ensuremath{\\Delta}") ("σ" . "\\ensuremath{\\sigma}") ("φ" . "\\ensuremath{\\phi}")
    ("μ" . "\\ensuremath{\\mu}") ("ϖ" . "\\ensuremath{\\varpi}") ("ψ" . "\\ensuremath{\\psi}")
    ("α" . "\\ensuremath{\\alpha}") ("β" . "\\ensuremath{\\beta}") ("θ" . "\\ensuremath{\\theta}")
    ("û" . "\\ensuremath{\\hat u}") ("·" . "\\ensuremath{\\cdot}") ("′" . "\\ensuremath{'}")
    ("⁻" . "\\ensuremath{^{-}}") ("⁰" . "\\ensuremath{^{0}}") ("¹" . "\\ensuremath{^{1}}")
    ("²" . "\\ensuremath{^{2}}") ("³" . "\\ensuremath{^{3}}") ("⁴" . "\\ensuremath{^{4}}")
    ("⁵" . "\\ensuremath{^{5}}") ("⁶" . "\\ensuremath{^{6}}") ("⁷" . "\\ensuremath{^{7}}")
    ("⁸" . "\\ensuremath{^{8}}") ("⁹" . "\\ensuremath{^{9}}") ("₀" . "\\ensuremath{_{0}}")
    ("’" . "'") ("‘" . "`") ("“" . "``") ("”" . "''") ("–" . "--") ("—" . "---")
    ("…" . "\\ldots{}") ("\u00A0" . "~"))
  "Characters pdflatex cannot print as they are, and their LaTeX.")

(defun note/journal-settings ()
  "The journal settings of the current buffer, or nil for a note."
  (let* ((keywords (org-collect-keywords '("LATEX_CLASS" "AFFILIATION" "EMAIL" "LATEX_BIBLIOGRAPHY_STYLE")))
         (class (cadr (assoc "LATEX_CLASS" keywords))))
    (when (and class (not (equal class "article")))
      (list :class class
            :affiliations (cdr (assoc "AFFILIATION" keywords))
            :email (cadr (assoc "EMAIL" keywords))
            :bibstyle (cadr (assoc "LATEX_BIBLIOGRAPHY_STYLE" keywords))))))

(defun note/journal-setup (journal)
  "Make ox-latex typeset JOURNAL's class instead of the note layout."
  (setq note/journal journal
        org-latex-compiler "pdflatex"
        org-latex-listings nil
        org-latex-default-packages-alist
        '(("T1" "fontenc" t) ("" "graphicx" t) ("" "amsmath" t) ("" "amssymb" t))
        org-latex-packages-alist nil
        org-latex-hyperref-template ""
        org-latex-title-command
        (concat "\\title{%t}\n\\author{%a}\n"
                (if (plist-get journal :email)
                    (format "\\email{%s}\n" (replace-regexp-in-string "%" "%%" (plist-get journal :email)))
                  "")
                (mapconcat (lambda (a) (format "\\affiliation{%s}\n" a))
                           (plist-get journal :affiliations) "")))
  (add-to-list 'org-latex-classes
               (list (plist-get journal :class)
                     (format "\\documentclass{%s}\n[DEFAULT-PACKAGES]\n[PACKAGES]\n[EXTRA]"
                             (plist-get journal :class))
                     '("\\section{%s}" . "\\section*{%s}")
                     '("\\subsection{%s}" . "\\subsection*{%s}")
                     '("\\subsubsection{%s}" . "\\subsubsection*{%s}")))
  (require 'oc-natbib)
  (setq org-cite-export-processors
        `((latex natbib ,(or (plist-get journal :bibstyle) "plainnat")) (t basic))))

(defun note/journal-headline (orig headline contents info)
  "In a journal paper, a top-level heading named Abstract is the abstract environment."
  (if (and note/journal
           (= (org-element-property :level headline) 1)
           (string-equal (downcase (org-element-property :raw-value headline)) "abstract"))
      (format "\\begin{abstract}\n%s\\end{abstract}\n" (or contents ""))
    (funcall orig headline contents info)))
(advice-add 'org-latex-headline :around #'note/journal-headline)

(defun note/journal-final (output backend info)
  "Finish a journal paper's LaTeX: \\title and \\author only once, after
\\begin{document}; no \\date, table of contents or References heading (the class
writes one); no hand-written section
numbers (\"2. Data\"), since the class numbers sections; bibliography
paths absolute, since BibTeX runs in the build folder; floats across both columns in a two-column
layout; non-ASCII characters mapped, an unmapped one an error."
  (when (and note/journal (org-export-derived-backend-p backend 'latex))
    (let ((start (string-match "\\\\begin{document}" output)))
      (setq output (concat (replace-regexp-in-string
                            "^\\\\\\(author\\|title\\|date\\){\\(?:.\\|\n\\)*?}\n" "" (substring output 0 start))
                           (substring output start))))
    (setq output (replace-regexp-in-string "^\\\\tableofcontents\n" "" output t t))
    (setq output (replace-regexp-in-string
                  "^\\\\section\\*?{References}\n\\(\\\\label{[^}]*}\n\\)?\\(\\(?:.\\|\n\\)*?\\\\bibliographystyle\\)"
                  "\\2" output t))
    (setq output (replace-regexp-in-string
                  "^\\\\bibliography{\\([^}]*\\)}"
                  (lambda (match)
                    (format "\\bibliography{%s}"
                            (mapconcat (lambda (bib)
                                         (file-name-sans-extension
                                          (expand-file-name bib (file-name-directory (plist-get info :input-file)))))
                                       (split-string (match-string 1 match) ",") ",")))
                  output t t))
    (setq output (replace-regexp-in-string
                  "\\(\\\\\\(?:sub\\)*section\\*?{\\)[0-9]+\\(?:\\.[0-9]+\\)*\\.? +" "\\1" output))
    (when (string-match-p "twocolumn" (or (plist-get info :latex-class-options) ""))
      (setq output (replace-regexp-in-string
                    "\\\\\\(begin\\|end\\){\\(figure\\|table\\)}" "\\\\\\1{\\2*}" output)))
    (setq output (replace-regexp-in-string "F\u0304" "\\ensuremath{\\bar F}" output t t))
    (dolist (pair note/journal-characters)
      (setq output (replace-regexp-in-string (regexp-quote (car pair)) (cdr pair) output t t)))
    (let ((left (delete-dups (seq-filter (lambda (c) (> c 127)) (string-to-list output)))))
      (when left
        (message "journal export: no LaTeX for %s; add them to note/journal-characters"
                 (mapconcat (lambda (c) (format "%c (U+%04X)" c c)) left ", "))
        (kill-emacs 1)))
    (setq output (concat "% !TEX program = pdflatex\n" output)))
  output)
(add-to-list 'org-export-filter-final-output-functions #'note/journal-final)

(defun note/export-latex (file)
  (find-file file)
  (let ((journal (note/journal-settings)))
    (when journal (note/journal-setup journal)))
  (message "exported %s" (org-latex-export-to-latex)))

(provide 'export-pdf)
;;; export-pdf.el ends here
