;;; scrollview-faces.el --- Faces and bitmaps for scrollview -*- lexical-binding: t; -*-

;; Copyright (C) 2026

;; This file is not part of GNU Emacs.

;;; Commentary:

;; Internal module for scrollview.el.

;;; Code:

(require 'cl-lib)
(require 'diff-mode)
(require 'fringe)
(require 'subr-x)
(require 'scrollview-custom)

;;; Faces and bitmaps

(defface scrollview-thumb-face
  '((t (:inherit region)))
  "Face for the scrollbar thumb.
The face is synchronized with the current `region' background color when
scrollview is loaded and after themes are enabled."
  :group 'scrollview)

(defface scrollview-search-face
  '((t (:inherit font-lock-function-name-face)))
  "Face for search signs."
  :group 'scrollview)

(defface scrollview-symbol-overlay-face
  '((t (:inherit (symbol-overlay-default-face highlight))))
  "Face for symbol-overlay signs."
  :group 'scrollview)

(defface scrollview-bookmark-face
  '((t (:inherit font-lock-constant-face)))
  "Face for bookmark signs."
  :group 'scrollview)

(defface scrollview-eglot-face
  '((t (:inherit (eglot-highlight-symbol-face highlight))))
  "Face for Eglot highlight signs."
  :group 'scrollview)

(defface scrollview-highlight-changes-face
  '((t (:inherit highlight-changes)))
  "Face for Highlight Changes change signs."
  :group 'scrollview)

(defface scrollview-highlight-changes-delete-face
  '((t (:inherit highlight-changes-delete)))
  "Face for Highlight Changes deletion signs."
  :group 'scrollview)

(defface scrollview-diagnostic-error-face
  '((t (:inherit error)))
  "Face for diagnostic error signs."
  :group 'scrollview)

(defface scrollview-diagnostic-warning-face
  '((t (:inherit warning)))
  "Face for diagnostic warning signs."
  :group 'scrollview)

(defface scrollview-diagnostic-info-face
  '((t (:inherit success)))
  "Face for diagnostic info/note signs."
  :group 'scrollview)

(defface scrollview-conflict-top-face
  '((t (:inherit diff-removed)))
  "Face for conflict start signs."
  :group 'scrollview)

(defface scrollview-conflict-middle-face
  '((t (:inherit diff-changed)))
  "Face for conflict separator signs."
  :group 'scrollview)

(defface scrollview-conflict-bottom-face
  '((t (:inherit diff-added)))
  "Face for conflict end signs."
  :group 'scrollview)

(defface scrollview-spell-face
  '((t (:inherit flyspell-incorrect)))
  "Face for spelling signs."
  :group 'scrollview)

(defface scrollview-vc-add-face
  '((t (:inherit diff-added)))
  "Face for added-line VC signs.
The foreground is synchronized from `diff-added'."
  :group 'scrollview)

(defface scrollview-vc-change-face
  '((t (:inherit diff-changed)))
  "Face for changed-line VC signs.
The foreground is synchronized from `diff-changed'."
  :group 'scrollview)

(defface scrollview-vc-delete-face
  '((t (:inherit diff-removed)))
  "Face for deleted-line VC signs.
The foreground is synchronized from `diff-removed'."
  :group 'scrollview)

(define-fringe-bitmap 'scrollview-search-bitmap
  [0 0 0 126 126 0 0 0] nil nil 'center)

(define-fringe-bitmap 'scrollview-symbol-bitmap
  [0 24 24 126 24 24 0 0] nil nil 'center)

(define-fringe-bitmap 'scrollview-diagnostic-bitmap
  [0 60 126 126 126 126 60 0] nil nil 'center)

(define-fringe-bitmap 'scrollview-sign-dot-bitmap
  [0 24 60 126 126 60 24 0] nil nil 'center)

(define-fringe-bitmap 'scrollview-bookmark-bitmap
  [0 96 102 12 24 48 102 6] nil nil 'center)

(defconst scrollview--vc-bar-bitmap-vector
  [24 24 24 24 24 24 24 24
   24 24 24 24 24 24 24 24
   24 24 24 24 24 24 24 24
   24 24 24 24 24 24 24 24]
  "Bitmap vector for VC add/change vertical bar signs.")

(define-fringe-bitmap 'scrollview-sign-bar-bitmap
  scrollview--vc-bar-bitmap-vector nil nil 'center)

(define-fringe-bitmap 'scrollview-sign-delete-bitmap
  [0 0 0 126 126 0 0 0] nil nil 'center)

(define-fringe-bitmap 'scrollview-highlight-changes-bitmap
  [0 60 102 96 96 96 102 60] nil nil 'center)

(define-fringe-bitmap 'scrollview-highlight-changes-delete-bitmap
  [0 102 60 24 24 60 102 0] nil nil 'center)

(defconst scrollview--spell-bitmap-vector
  [0 0 0 54 126 108 0 0]
  "Bitmap vector for spell signs.")

(define-fringe-bitmap 'scrollview-spell-bitmap
  scrollview--spell-bitmap-vector nil nil 'center)

(defvar scrollview--sign-render-face-cache (make-hash-table :test #'equal)
  "Hash table mapping source sign faces to cached render face data.")

(defvar scrollview--face-generation 0
  "Generation incremented whenever synchronized scrollview faces change.")

(defvar scrollview--thumb-face-state nil
  "Cached state for `scrollview-thumb-face' synchronization.")

(defvar scrollview--diagnostic-face-state nil
  "Cached state for diagnostic face synchronization.")

(defvar scrollview--vc-face-state nil
  "Cached state for VC face synchronization.")

(defun scrollview--selection-color ()
  "Return the best available color for the current selection."
  (or (scrollview--face-color 'region :background)
      (scrollview--face-color 'highlight :background)))

(defun scrollview--usable-color-p (color)
  "Return non-nil if COLOR is suitable for a fringe face."
  (and color
       (not (eq color 'unspecified))
       (not (and (stringp color)
                 (string-prefix-p "unspecified-" color)))))

(defun scrollview--sync-thumb-face (&rest _)
  "Synchronize the scrollbar thumb with the current selection color."
  (let* ((color (scrollview--selection-color))
         (state (or color :fallback)))
    (unless (or (eq state scrollview--thumb-face-state)
                (equal state scrollview--thumb-face-state))
      (setq scrollview--thumb-face-state state)
      (if color
          (set-face-attribute 'scrollview-thumb-face nil
                              :inherit nil
                              :foreground color
                              :background color
                              :inverse-video nil)
        (set-face-attribute 'scrollview-thumb-face nil
                            :inherit 'region
                            :foreground 'unspecified
                            :background 'unspecified
                            :inverse-video t))
      (cl-incf scrollview--face-generation)
      (clrhash scrollview--sign-render-face-cache))))

(defun scrollview--face-color (face attribute)
  "Return FACE color from ATTRIBUTE, honoring inheritance."
  (let ((value (face-attribute face attribute nil t)))
    (when (scrollview--usable-color-p value)
      value)))

(defun scrollview--sync-three-source-faces
    (state-symbol t0 i0 s0 t1 i1 s1 t2 i2 s2)
  "Synchronize three sign faces from source faces without fast-path allocation.
T0/T1/T2 are target faces, I0/I1/I2 are inherited faces, and S0/S1/S2 are
source faces.  Cached foreground colors are stored in STATE-SYMBOL."
  (let ((c0 (or (scrollview--face-color s0 :foreground) 'unspecified))
        (c1 (or (scrollview--face-color s1 :foreground) 'unspecified))
        (c2 (or (scrollview--face-color s2 :foreground) 'unspecified))
        (state (symbol-value state-symbol)))
    (unless (and (vectorp state)
                 (= (length state) 3)
                 (or (eq c0 (aref state 0)) (equal c0 (aref state 0)))
                 (or (eq c1 (aref state 1)) (equal c1 (aref state 1)))
                 (or (eq c2 (aref state 2)) (equal c2 (aref state 2))))
      (if (and (vectorp state) (= (length state) 3))
          (progn
            (aset state 0 c0)
            (aset state 1 c1)
            (aset state 2 c2))
        (set state-symbol (vector c0 c1 c2)))
      (set-face-attribute t0 nil :inherit i0 :foreground c0
                          :background 'unspecified :inverse-video nil)
      (set-face-attribute t1 nil :inherit i1 :foreground c1
                          :background 'unspecified :inverse-video nil)
      (set-face-attribute t2 nil :inherit i2 :foreground c2
                          :background 'unspecified :inverse-video nil)
      (cl-incf scrollview--face-generation)
      (clrhash scrollview--sign-render-face-cache))))

(defun scrollview--sync-diagnostic-faces (&rest _)
  "Synchronize diagnostic sign faces with diagnostic source faces."
  (scrollview--sync-three-source-faces
   'scrollview--diagnostic-face-state
   'scrollview-diagnostic-error-face 'error 'error
   'scrollview-diagnostic-warning-face 'warning 'warning
   'scrollview-diagnostic-info-face 'success 'success))

(defun scrollview--sync-vc-faces (&rest _)
  "Synchronize VC sign faces with diff source faces."
  (scrollview--sync-three-source-faces
   'scrollview--vc-face-state
   'scrollview-vc-add-face 'diff-added 'diff-added
   'scrollview-vc-change-face 'diff-changed 'diff-changed
   'scrollview-vc-delete-face 'diff-removed 'diff-removed))

(defun scrollview--sync-faces (&rest _)
  "Synchronize scrollview faces with theme and source faces."
  (scrollview--sync-thumb-face)
  (scrollview--sync-diagnostic-faces)
  (scrollview--sync-vc-faces))

(defun scrollview--thumb-render-background ()
  "Return the current background color for highlighted sign faces."
  (or (scrollview--face-color 'scrollview-thumb-face :background)
      (scrollview--selection-color)
      'unspecified))

(defun scrollview--sign-render-face (face highlighted &optional thumb-background)
  "Return a render face for sign FACE.
When HIGHLIGHTED is non-nil, use the scrollbar thumb background (or
THUMB-BACKGROUND when precomputed).  Otherwise, render without painting a
background."
  (if (not (symbolp face))
      face
    (let* ((foreground (or (scrollview--face-color face :foreground)
                           'unspecified))
           (background (if highlighted
                           (or thumb-background
                               (scrollview--thumb-render-background))
                         'unspecified))
           (entry (gethash face scrollview--sign-render-face-cache)))
      (unless (vectorp entry)
        (setq entry (make-vector 5 nil))
        (puthash face entry scrollview--sign-render-face-cache))
      (if highlighted
          (let ((render-face (aref entry 4)))
            (if (and render-face
                     (or (eq foreground (aref entry 2))
                         (equal foreground (aref entry 2)))
                     (or (eq background (aref entry 3))
                         (equal background (aref entry 3))))
                render-face
              (unless render-face
                (setq render-face
                      (intern (format "scrollview--render-sign-%s-highlight"
                                      face)))
                (unless (facep render-face)
                  (make-face render-face))
                (aset entry 4 render-face))
              (set-face-attribute render-face nil
                                  :inherit nil
                                  :foreground foreground
                                  :background background
                                  :inverse-video nil)
              (aset entry 2 foreground)
              (aset entry 3 background)
              render-face))
        (let ((render-face (aref entry 1)))
          (if (and render-face
                   (or (eq foreground (aref entry 0))
                       (equal foreground (aref entry 0))))
              render-face
            (unless render-face
              (setq render-face
                    (intern (format "scrollview--render-sign-%s-plain" face)))
              (unless (facep render-face)
                (make-face render-face))
              (aset entry 1 render-face))
            (set-face-attribute render-face nil
                                :inherit nil
                                :foreground foreground
                                :background 'unspecified
                                :inverse-video nil)
            (aset entry 0 foreground)
            render-face))))))

(scrollview--sync-faces)
(advice-add 'enable-theme :after #'scrollview--sync-faces)

(with-eval-after-load 'flymake
  (scrollview--sync-diagnostic-faces))



(provide 'scrollview-faces)

;;; scrollview-faces.el ends here
