;;; scrollview-core.el --- Core rendering and modes for scrollview -*- lexical-binding: t; -*-

;; Copyright (C) 2026

;; This file is not part of GNU Emacs.

;;; Commentary:

;; Internal module for scrollview.el.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'scrollview-custom)
(require 'scrollview-faces)

(autoload 'scrollview--initialize-builtins "scrollview-signs")
(declare-function scrollview--after-eglot-post-command "scrollview-signs" ())
(defvar eglot--highlights)

(defvar-local scrollview-mode nil
  "Non-nil when `scrollview-mode' is enabled.")

(defconst scrollview--scrollbar-priority 0
  "Priority of the scrollbar when it conflicts with signs.")

(defconst scrollview--scrollbar-slot
  (list :type 'scrollbar
        :priority scrollview--scrollbar-priority
        :order most-positive-fixnum
        :bitmap 'filled-rectangle
        :face 'scrollview-thumb-face)
  "Immutable slot plist shared by scrollbar thumb rows.")

(defconst scrollview--overlay-priority 1000
  "Overlay priority used for rendered scrollview indicators.")

(defvar-local scrollview-margin--saved-area nil
  "Saved `scrollview-area' state before `scrollview-margin-local-mode'.")

;;; Internal state

(cl-defstruct (scrollview--sign-spec
               (:constructor scrollview--make-sign-spec))
  id group variant priority bitmap face collector)

(cl-defstruct (scrollview--sign-batch
               (:constructor scrollview--make-sign-batch))
  "Compact cached sign collection for rendering.
ENTRIES is a list of (SPEC . LINES) sorted by descending priority and
ascending spec id."
  entries)

(cl-defstruct (scrollview--window-state
               (:constructor scrollview--make-window-state))
  "Mutable render state for one window."
  buffer tick mod-tick point-min point-max start vscroll hscroll
  pixel-width pixel-height line-height
  mode major-mode area side visibility current-only selected-p fallback
  line-limit byte-limit spell-checker display-side
  sign-generation face-generation spell-generation diagnostic-generation
  highlight-changes-generation symbol-overlay-generation eglot-generation
  vc-generation bookmark-generation
  info slots
  top-line-tick top-line-pos top-line-num
  slots-sign-items slots-track-lines slots-buffer-lines
  slots-candidates slots-window-lines slots-thumb-top slots-thumb-size
  slots-face-gen slots-face-cache
  row-positions row-positions-len row-positions-tick
  row-positions-pmin row-positions-pmax
  row-positions-pwidth row-positions-pheight row-positions-hscroll
  row-positions-truncate row-positions-word-wrap row-positions-line-spacing
  row-positions-selective row-positions-invis row-positions-display-table
  scratch-positions
  applied-overlays applied-slots applied-lines applied-side applied-face-gen
  applied-slots-vec applied-count applied-last-row)

(defun scrollview--make-window-table ()
  "Return an eq hash table whose window keys are weak."
  (make-hash-table :test #'eq :weakness 'key))

(defvar scrollview--window-overlays (scrollview--make-window-table)
  "Hash table mapping windows to their scrollview overlays.")

(defvar scrollview--window-overlay-pools (scrollview--make-window-table)
  "Hash table mapping windows to detached reusable overlays.")

(defvar scrollview--window-margins (scrollview--make-window-table)
  "Hash table mapping windows to margins saved before scrollview changed them.")

(defvar scrollview--pending-windows (scrollview--make-window-table)
  "Hash table of windows queued for refresh.")

(defvar scrollview--pending-all nil
  "Non-nil means the next scheduled refresh should update all windows.")

(defvar scrollview--refresh-timer nil
  "Idle timer used to debounce scrollview refreshes.")

(defvar scrollview--scroll-refresh-timers (scrollview--make-window-table)
  "Hash table mapping windows to their pending throttled scroll timers.")

(defvar scrollview--last-selected-window nil
  "Selected window observed by `scrollview--post-command'.")

(defvar scrollview--global-hooks-installed nil
  "Non-nil when global refresh hooks have been installed.")

(defvar scrollview--enabled-buffers (make-hash-table :test #'eq :weakness 'key)
  "Buffers whose local scrollview mode owns the shared event hooks.")

(defvar scrollview--managed-windows (scrollview--make-window-table)
  "Windows showing registered buffers or retaining state to clean up.")

(defvar scrollview--builtins-initialized nil
  "Non-nil after built-in sign groups have been registered.")

(defvar scrollview--refreshing nil
  "Non-nil while scrollview is rebuilding overlays.")

(defvar scrollview--sign-groups (make-hash-table :test #'eq)
  "Hash table mapping sign group symbols to enabled state.")

(defvar scrollview--sign-specs (make-hash-table :test #'eql)
  "Hash table mapping sign specification ids to sign specs.")

(defvar scrollview--window-sign-cache (scrollview--make-window-table)
  "Hash table mapping windows to cached sign items.")

(defvar scrollview--window-sign-row-cache (scrollview--make-window-table)
  "Hash table mapping windows to cached sign-to-row candidates.
The expensive mapping and priority reduction only depends on the identity of
the cached sign item list and on track geometry, so scrolling can reuse it.")

(defvar scrollview--sign-cache-generation 0
  "Generation number for invalidating cached sign items.")

(defvar scrollview--next-sign-id 0
  "Next sign specification id.")

(defvar scrollview--last-search-pattern nil
  "Last isearch pattern used by retained search signs.")

(defvar scrollview--last-search-regexp nil
  "Non-nil when `scrollview--last-search-pattern' is a regexp.")

(defvar-local scrollview--search-cache nil
  "Buffer-local cache for built-in search signs.")

(defvar-local scrollview--collector-cache nil
  "Buffer-local cache used by built-in sign collectors.")

(defvar-local scrollview--spell-state-generation 0
  "Buffer-local generation incremented after known spelling updates.")

(defvar-local scrollview--diagnostic-state-generation 0
  "Buffer-local generation incremented after diagnostics updates.")

(defvar-local scrollview--highlight-changes-state-generation 0
  "Buffer-local generation incremented after Highlight Changes updates.")

(defvar-local scrollview--symbol-overlay-state-generation 0
  "Buffer-local generation incremented after symbol-overlay updates.")

(defvar-local scrollview--eglot-highlight-state-generation 0
  "Buffer-local generation incremented after Eglot highlight updates.")

(defvar-local scrollview--vc-state-generation 0
  "Buffer-local generation incremented after diff-hl updates.")

(defvar scrollview--bookmark-state-generation 0
  "Generation incremented after bookmark updates.")

(defvar scrollview--overlay-props-unchanged nil
  "Dynamically bound non-nil when an overlay's non-position properties match.")

(defvar-local scrollview--line-count-cache nil
  "Buffer-local cache of (TICK . COUNT) for the current line count.")

(defvar-local scrollview--line-change-state nil
  "Reusable vector [VALID-P PRE-TICK COUNT OLD-NEWLINES] for change hooks.")

(defvar-local scrollview--excluded-mode-cache nil
  "Buffer-local cache of [MAJOR-MODE EXCLUDED-LIST RESULT] for mode checks.")

(defvar-local scrollview--buffer-refresh-timer nil
  "Timer object for which the current buffer has already queued a refresh.")

(defvar scrollview--layout-checked-window nil
  "Dynamically bound window whose layout checks already passed in this pass.")

(defvar scrollview--sorted-active-specs-cache nil
  "Cached vector [GEN SPECS-TABLE GROUPS-TABLE SORTED-SPECS].")

(defvar-local scrollview--image-layout-cache nil
  "Cache of [TICK BEG END ALIASES DEFAULTS RESULT] for tall-image detection.
TICK includes text property changes.  RESULT is a position witnessing a
tall image, t when inherited properties prevent negative caching, or a list
of distinct mutable display specs to recheck after a complete scan.  A list
starting with :unchecked needs category validation before its first reuse.
The specs themselves are retained, not their heights: callers may mutate
an image spec without changing the buffer's modification tick.  ALIASES
and DEFAULTS are snapshots of the corresponding text property settings.")

(defvar-local scrollview--top-line-cache nil
  "Buffer-local cache vector [TICK POS LINE] for `scrollview--window-top-line'.
TICK is `buffer-chars-modified-tick', POS is a buffer position, and LINE is
the one-based line number at POS.  When the buffer is unmodified we can
compute the line number for a different POS by scanning only the delta
between POS values instead of rescanning from `point-min'.")

(defvar scrollview--window-render-state (scrollview--make-window-table)
  "Hash table mapping windows to mutable `scrollview--window-state' values.")

(defvar scrollview--display-string-cache (make-hash-table :test #'eq)
  "Nested cache of immutable overlay display strings.")

(defvar scrollview-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map [left-fringe mouse-1] #'scrollview-click)
    (define-key map [right-fringe mouse-1] #'scrollview-click)
    (define-key map [left-margin mouse-1] #'scrollview-click)
    (define-key map [right-margin mouse-1] #'scrollview-click)
    map)
  "Keymap for `scrollview-mode'.")


;;; Utilities

(defun scrollview--all-windows ()
  "Return all non-minibuffer live windows on all frames."
  (let (windows)
    (walk-windows (lambda (window)
                    (unless (window-minibuffer-p window)
                      (push window windows)))
                  'no-minibuf t)
    (nreverse windows)))

(defun scrollview--window-relevant-p (window)
  "Return non-nil if WINDOW needs rendering or cleanup of old state."
  (and (window-live-p window)
       (not (window-minibuffer-p window))
       (or (with-current-buffer (window-buffer window)
             (and scrollview-mode (gethash (current-buffer) scrollview--enabled-buffers)
                  (not (scrollview--excluded-mode-p))
                  (or (not scrollview-current-window-only)
                      (eq window (selected-window)))))
           (gethash window scrollview--window-overlays)
           (gethash window scrollview--window-overlay-pools)
           (gethash window scrollview--window-margins)
           (gethash window scrollview--window-render-state))))

(defun scrollview--remember-window (window)
  "Update the managed-window registry for WINDOW without scanning its text."
  (if (scrollview--window-relevant-p window)
      (puthash window t scrollview--managed-windows)
    (remhash window scrollview--managed-windows)))

(defun scrollview--discover-frame (frame)
  "Discover new or changed windows only on the live FRAME."
  (when (frame-live-p frame)
    (dolist (window (window-list frame 'no-minibuffer))
      (scrollview--remember-window window))))

(defun scrollview--relevant-windows (&optional frame)
  "Return enabled or previously rendered windows, optionally only on FRAME.
Use the managed-window registry rather than visiting all buffers or windows.
Keep windows with old state so switching to a disabled buffer still cleans up."
  (let (windows)
    (maphash
     (lambda (window _)
       (if (scrollview--window-relevant-p window)
           (when (or (null frame) (eq (window-frame window) frame))
             (cl-pushnew window windows :test #'eq))
         (remhash window scrollview--managed-windows)))
     scrollview--managed-windows)
    (dolist (table (list scrollview--window-overlays scrollview--window-overlay-pools
                         scrollview--window-margins scrollview--window-render-state))
      (maphash (lambda (window _)
                 (when (and (window-live-p window)
                            (or (null frame) (eq (window-frame window) frame)))
                   (cl-pushnew window windows :test #'eq)))
               table))
    windows))

(defun scrollview--line-count ()
  "Return the current buffer's line count."
  (let ((tick (buffer-chars-modified-tick))
        (cache scrollview--line-count-cache))
    (if (and cache (= (car cache) tick))
        (cdr cache)
      (let ((count (max 1 (line-number-at-pos (point-max) t))))
        (if cache
            (progn
              (setcar cache tick)
              (setcdr cache count))
          (setq scrollview--line-count-cache (cons tick count)))
        count))))

(defun scrollview--count-newlines (start end)
  "Return the number of newline characters between START and END."
  (let ((len (- end start)))
    (cond
     ((<= len 0) 0)
     ((and (= len 1)
           (<= (point-min) start)
           (< start (point-max)))
      (if (eq (char-after start) ?\n) 1 0))
     (t
      (save-excursion
        (save-restriction
          (widen)
          (if (= len 1)
              (if (eq (char-after start) ?\n) 1 0)
            (narrow-to-region start end)
            (goto-char start)
            (let ((moved (- len (forward-line len))))
              (if (eq (char-before end) ?\n)
                  moved
                (1- moved))))))))))

(defun scrollview--before-change (start end)
  "Capture cached line-count information before changing START through END."
  (let* ((tick (buffer-chars-modified-tick))
         (line-cache scrollview--line-count-cache)
         (line-valid (and line-cache (= tick (car line-cache))))
         (top-cache scrollview--top-line-cache)
         (top-valid (and (vectorp top-cache) (= tick (aref top-cache 0))))
         (state scrollview--line-change-state))
    (if (or line-valid top-valid)
        (let ((old-nl (if (or line-valid
                              (and top-valid (> (aref top-cache 1) start)))
                          (scrollview--count-newlines start end)
                        0)))
          (unless (vectorp state)
            (setq state (make-vector 4 nil)
                  scrollview--line-change-state state))
          (aset state 0 line-valid)
          (aset state 1 tick)
          (aset state 2 (and line-valid (cdr line-cache)))
          (aset state 3 old-nl))
      (when (vectorp state)
        (aset state 0 nil)
        (aset state 1 nil)))))

(defun scrollview--update-line-count-after-change (start end &optional old-length)
  "Update cached line counts after newly inserted text START through END.
OLD-LENGTH is the length of the replaced text when provided."
  (let ((state scrollview--line-change-state))
    (when (and (vectorp state) (aref state 1))
      (let* ((line-valid (aref state 0))
             (pre-tick (aref state 1))
             (old-count (aref state 2))
             (old-nl (aref state 3))
             (post-tick (buffer-chars-modified-tick))
             (top-cache scrollview--top-line-cache)
             (top-valid (and (vectorp top-cache) (= pre-tick (aref top-cache 0))))
             (need-new-nl (or line-valid
                              (and top-valid
                                   old-length
                                   (>= (aref top-cache 1) (+ start old-length)))))
             (new-nl (if need-new-nl
                         (scrollview--count-newlines start end)
                       0))
             (delta-nl (- new-nl old-nl)))
        (when line-valid
          (let ((count (max 1 (+ old-count delta-nl)))
                (cache scrollview--line-count-cache))
            (if cache
                (progn
                  (setcar cache post-tick)
                  (setcdr cache count))
              (setq scrollview--line-count-cache (cons post-tick count)))))
        (when top-valid
          (let ((top-pos (aref top-cache 1)))
            (cond
             ((<= top-pos start)
              (aset top-cache 0 post-tick))
             ((and old-length (>= top-pos (+ start old-length)))
              (aset top-cache 0 post-tick)
              (aset top-cache 1 (+ top-pos (- (- end start) old-length)))
              (aset top-cache 2 (max 1 (+ (aref top-cache 2) delta-nl)))))))
        (aset state 0 nil)
        (aset state 1 nil)))))

(defun scrollview--cached-collector-value (key token collector)
  "Return cached KEY value for TOKEN, or compute it with COLLECTOR."
  (let* ((cache (or scrollview--collector-cache
                    (setq scrollview--collector-cache
                          (make-hash-table :test #'eq))))
         (entry (gethash key cache)))
    (if (and entry (equal token (car entry)))
        (cdr entry)
      (let ((value (funcall collector)))
        (if entry
            (progn
              (setcar entry token)
              (setcdr entry value))
          (puthash key (cons token value) cache))
        value))))

(defun scrollview--dedupe-sorted-lines (lines)
  "Return sorted unique integer LINES."
  (let (filtered)
    (dolist (line lines)
      (when (integerp line)
        (push line filtered)))
    (when filtered
      (let* ((sorted (sort filtered #'<))
             (prev sorted)
             (tail (cdr sorted)))
        (while tail
          (if (= (car tail) (car prev))
              (setcdr prev (cdr tail))
            (setq prev tail))
          (setq tail (cdr tail)))
        sorted))))

(defun scrollview--make-line-tracker ()
  "Return mutable state for monotonically increasing position lookups."
  (cons (point-min) (line-number-at-pos (point-min) t)))

(defun scrollview--tracked-line-number (position tracker)
  "Return the absolute line at POSITION and advance mutable TRACKER.
POSITION values must be supplied in nondecreasing order.  Unlike repeated
calls to `line-number-at-pos', this scans each intervening buffer region at
most once."
  (let ((prev (car tracker)))
    (when (> position prev)
      (setcdr tracker (+ (cdr tracker)
                         (scrollview--count-newlines prev position)))
      (setcar tracker position)))
  (cdr tracker))

(defun scrollview--positions-to-lines (positions)
  "Convert buffer POSITIONS to sorted unique absolute line numbers.
Scans the intervening buffer text at most once instead of calling
`line-number-at-pos' for each position."
  (when positions
    (if (null (cdr positions))
        (when (integerp (car positions))
          (list (line-number-at-pos (car positions) t)))
      (let (filtered)
        (dolist (pos positions)
          (when (integerp pos)
            (push pos filtered)))
        (when filtered
          (let* ((sorted (sort filtered #'<))
                 (cur-pos (car sorted))
                 (cur-line (line-number-at-pos cur-pos t))
                 (lines (list cur-line))
                 (last-line cur-line))
            (dolist (pos (cdr sorted))
              (when (> pos cur-pos)
                (setq cur-line (+ cur-line
                                  (scrollview--count-newlines cur-pos pos))
                      cur-pos pos)
                (unless (= cur-line last-line)
                  (push cur-line lines)
                  (setq last-line cur-line))))
            (nreverse lines)))))))

(defun scrollview--clamp-lines (lines buffer-lines)
  "Clamp LINES to the one-based range of BUFFER-LINES."
  (let (clamped)
    (dolist (line lines)
      (when (integerp line)
        (push (min buffer-lines (max 1 line)) clamped)))
    (when clamped
      (let* ((sorted (sort clamped #'<))
             (prev sorted)
             (tail (cdr sorted)))
        (while tail
          (if (= (car tail) (car prev))
              (setcdr prev (cdr tail))
            (setq prev tail))
          (setq tail (cdr tail)))
        sorted))))

(defun scrollview--window-line-height (window)
  "Return WINDOW body height in screen lines."
  (max 1 (truncate (window-body-height window))))

(defun scrollview--window-top-line (window)
  "Return the line number at WINDOW's start.
Uses per-window and buffer-local caches to avoid the O(N) newline scan from
`point-min' that `line-number-at-pos' performs.  When the buffer is unmodified
since the previous call we walk only the delta between the cached and current
positions via C `forward-line'."
  (let* ((start (window-start window))
         (state (gethash window scrollview--window-render-state)))
    (with-current-buffer (window-buffer window)
      (let* ((tick (buffer-chars-modified-tick))
             (buf-cache scrollview--top-line-cache)
             (win-valid (and state
                             (eq (scrollview--window-state-buffer state)
                                 (current-buffer))
                             (eql (scrollview--window-state-top-line-tick state)
                                  tick)
                             (integerp (scrollview--window-state-top-line-pos state))))
             (buf-valid (and (vectorp buf-cache)
                             (= (aref buf-cache 0) tick)))
             (line
              (cond
               ((and win-valid (= (scrollview--window-state-top-line-pos state) start))
                (scrollview--window-state-top-line-num state))
               ((and buf-valid (= (aref buf-cache 1) start))
                (aref buf-cache 2))
               ((or win-valid buf-valid)
                (let* ((use-win
                        (cond
                         ((not buf-valid) t)
                         ((not win-valid) nil)
                         (t (<= (abs (- start (scrollview--window-state-top-line-pos state)))
                                (abs (- start (aref buf-cache 1)))))))
                       (cached-pos (if use-win
                                       (scrollview--window-state-top-line-pos state)
                                     (aref buf-cache 1)))
                       (cached-line (if use-win
                                        (scrollview--window-state-top-line-num state)
                                      (aref buf-cache 2))))
                  (if (>= start cached-pos)
                      (+ cached-line
                         (scrollview--count-newlines cached-pos start))
                    (max 1 (- cached-line
                              (scrollview--count-newlines start cached-pos))))))
               (t
                (line-number-at-pos start t)))))
        (if (vectorp buf-cache)
            (progn
              (aset buf-cache 0 tick)
              (aset buf-cache 1 start)
              (aset buf-cache 2 line))
          (setq scrollview--top-line-cache (vector tick start line)))
        (when (and state (eq (scrollview--window-state-buffer state) (current-buffer)))
          (setf (scrollview--window-state-top-line-tick state) tick
                (scrollview--window-state-top-line-pos state) start
                (scrollview--window-state-top-line-num state) line))
        line))))

(defun scrollview--restricted-p (&optional buffer)
  "Return non-nil when BUFFER should use restricted mode."
  (with-current-buffer (or buffer (current-buffer))
    (or (and (>= scrollview-byte-limit 0)
             (> (buffer-size) scrollview-byte-limit))
        (and (>= scrollview-line-limit 0)
             (> (scrollview--line-count) scrollview-line-limit)))))

(defun scrollview--fringe-available-p (window)
  "Return non-nil if WINDOW has a usable fringe on `scrollview-side'."
  (pcase-let ((`(,left-width ,right-width . ,_) (window-fringes window)))
    (pcase scrollview-side
      ('left (> (or left-width 0) 0))
      (_ (> (or right-width 0) 0)))))

(defun scrollview--margin-area-p ()
  "Return non-nil when scrollview renders in the window margin."
  (or (eq scrollview-area 'margin)
      (and scrollview-fallback-to-margin
           (eq scrollview-area 'fringe)
           (not (display-graphic-p)))))

(defun scrollview--display-area-available-p (window)
  "Return non-nil if WINDOW can display the configured scrollview area."
  (if (scrollview--margin-area-p)
      t
    (scrollview--fringe-available-p window)))

(defun scrollview--restore-window-margins (window)
  "Restore WINDOW margins saved by scrollview."
  (when (> (hash-table-count scrollview--window-margins) 0)
    (when-let* ((margins (gethash window scrollview--window-margins)))
      (when (window-live-p window)
        (set-window-margins window (car margins) (cdr margins)))
      (remhash window scrollview--window-margins))))

(defun scrollview--prepare-window-display-area (window)
  "Prepare WINDOW to display scrollview in the configured area."
  (if (and (window-live-p window)
           (with-current-buffer (window-buffer window)
             (scrollview--margin-area-p)))
      (pcase-let* ((`(,left . ,right) (window-margins window))
                   (target (if (eq scrollview-side 'left) left right)))
        (when (zerop (or target 0))
          (unless (gethash window scrollview--window-margins)
            (puthash window (cons left right) scrollview--window-margins))
          (if (eq scrollview-side 'left)
              (set-window-margins window 1 right)
            (set-window-margins window left 1))))
    (scrollview--restore-window-margins window)))

(defun scrollview--excluded-mode-p ()
  "Return non-nil if the current buffer's mode is excluded."
  (if (null scrollview-excluded-modes)
      nil
    (let ((cache scrollview--excluded-mode-cache))
      (if (and (vectorp cache)
               (eq (aref cache 0) major-mode)
               (eq (aref cache 1) scrollview-excluded-modes))
          (aref cache 2)
        (let ((result (and (apply #'derived-mode-p scrollview-excluded-modes) t)))
          (if (vectorp cache)
              (progn
                (aset cache 0 major-mode)
                (aset cache 1 scrollview-excluded-modes)
                (aset cache 2 result))
            (setq scrollview--excluded-mode-cache
                  (vector major-mode scrollview-excluded-modes result)))
          result)))))

(defun scrollview--pos-has-multiline-display-p (position)
  "Return non-nil when an overlay at POSITION has a multiline string display."
  (let ((overlays (overlays-at position))
        found)
    (while (and overlays (not found))
      (let ((display (overlay-get (car overlays) 'display)))
        (when (and (stringp display) (string-search "\n" display))
          (setq found t)))
      (setq overlays (cdr overlays)))
    found))

(defun scrollview--multiline-display-replacement-p (window)
  "Return non-nil when WINDOW contains a multiline display replacement.
A string-valued `display' overlay containing newlines decouples visual rows
from buffer lines.  In particular, a whole-buffer replacement can make
redisplay repeatedly adjust `window-start'.  Refreshing scrollview from
`window-scroll-functions' in that state feeds those adjustments back into
redisplay and can keep Emacs in an infinite redisplay loop."
  (when (window-live-p window)
    (with-current-buffer (window-buffer window)
      (let ((pmin (point-min))
            (pmax (point-max)))
        (when (< pmin pmax)
          (let* ((last-position (1- pmax))
                 (start-pos (min last-position (max pmin (window-start window))))
                 (point-pos (min last-position (max pmin (window-point window)))))
            (or (scrollview--pos-has-multiline-display-p start-pos)
                (and (/= point-pos start-pos)
                     (scrollview--pos-has-multiline-display-p point-pos)))))))))

(defun scrollview--tall-image-spec-p (display max-height)
  "Return non-nil if DISPLAY describes an image taller than MAX-HEIGHT."
  (let ((height (and (eq (car-safe display) 'image)
                     (plist-get (cdr display) :height))))
    (and (numberp height) (> height max-height))))

(defun scrollview--scan-image-layout (max-height &optional uncached)
  "Scan accessible text properties for an image taller than MAX-HEIGHT.
Cache a positive witness immediately, preserving early exit for images near
the beginning.  A complete negative scan retains mutable display specs.
Category properties can change without touching the buffer.  Defer checking
for them until the result is actually reused, keeping one-shot cold checks
to one traversal.  UNCACHED means categories are already known to be present."
  (let* ((beg (point-min))
         (end (point-max))
         (tick (buffer-modified-tick))
         (position beg)
         spec-list
         (spec-count 0)
         spec-table
         found)
    (while (and (< position end) (not found))
      (let ((display (get-text-property position 'display)))
        (cond
         ((scrollview--tall-image-spec-p display max-height)
          (setq found position))
         ((consp display)
          ;; Retain non-image conses too: `setcar' can turn one into an image.
          (if spec-table
              (puthash display t spec-table)
            (unless (memq display spec-list)
              (push display spec-list)
              (setq spec-count (1+ spec-count))
              (when (> spec-count 8)
                (setq spec-table (make-hash-table :test #'eq))
                (dolist (item spec-list)
                  (puthash item t spec-table))
                (setq spec-list nil)))))))
      (unless found
        (setq position (next-single-property-change position 'display nil end))))
    (let ((aliases (and char-property-alias-alist
                        (copy-tree char-property-alias-alist)))
          (defaults (and default-text-properties
                         (copy-tree default-text-properties)))
          (result (cond
                   (found)
                   (uncached t)
                   (t (cons :unchecked
                            (if spec-table
                                (hash-table-keys spec-table)
                              spec-list)))))
          (cache scrollview--image-layout-cache))
      (if (vectorp cache)
          (progn
            (aset cache 0 tick)
            (aset cache 1 beg)
            (aset cache 2 end)
            (aset cache 3 aliases)
            (aset cache 4 defaults)
            (aset cache 5 result))
        (setq scrollview--image-layout-cache
              (vector tick beg end aliases defaults result))))
    (and found t)))

(defun scrollview--image-layout-definitely-clean-p ()
  "Return non-nil when the current buffer is cached as free of tall images.
Only returns non-nil when no mutable display specs or categories are present."
  (let ((cache scrollview--image-layout-cache))
    (and (vectorp cache)
         (null (aref cache 5))
         (= (aref cache 0) (buffer-modified-tick))
         (= (aref cache 1) (point-min))
         (= (aref cache 2) (point-max))
         (or (eq (aref cache 3) char-property-alias-alist)
             (equal (aref cache 3) char-property-alias-alist))
         (or (eq (aref cache 4) default-text-properties)
             (equal (aref cache 4) default-text-properties)))))

(defun scrollview--tall-image-display-p (window)
  "Return non-nil when WINDOW's buffer contains an explicitly tall image.
Scrollview maps fringe rows to buffer screen lines.  An image whose declared
height is several text rows still occupies one screen line, so multiple
scrollview overlays can collapse onto the same buffer position and make
redisplay unstable.  Treat an image taller than two default text rows as an
unsupported display layout."
  (when (window-live-p window)
    (with-current-buffer (window-buffer window)
      (let* ((cache scrollview--image-layout-cache)
             (valid (and (vectorp cache)
                         (= (aref cache 0) (buffer-modified-tick))
                         (= (aref cache 1) (point-min))
                         (= (aref cache 2) (point-max))
                         (or (eq (aref cache 3) char-property-alias-alist)
                             (equal (aref cache 3) char-property-alias-alist))
                         (or (eq (aref cache 4) default-text-properties)
                             (equal (aref cache 4) default-text-properties))))
             (result (and valid (aref cache 5))))
        (if (and valid (null result))
            nil
          (let ((max-height (* 2 (window-default-font-height window))))
            (cond
             ((and valid (integerp result)
                   (scrollview--tall-image-spec-p
                    (get-text-property result 'display) max-height))
              t)
             ((and valid (eq (car-safe result) :unchecked))
              (if (text-property-not-all (point-min) (point-max) 'category nil)
                  ;; A category may have acquired a display spec since the scan.
                  (scrollview--scan-image-layout max-height t)
                (let ((specs (cdr result)))
                  (aset cache 5 specs)
                  (and specs
                       (let (tall)
                         (while (and specs (not tall))
                           (when (scrollview--tall-image-spec-p
                                  (car specs) max-height)
                             (setq tall t))
                           (setq specs (cdr specs)))
                         tall)))))
             ((and valid (listp result))
              (let ((specs result)
                    tall)
                (while (and specs (not tall))
                  (when (scrollview--tall-image-spec-p (car specs) max-height)
                    (setq tall t))
                  (setq specs (cdr specs)))
                tall))
             (t (scrollview--scan-image-layout
                 max-height (and valid (eq result t)))))))))))

(defun scrollview--window-eligible-p (window)
  "Return non-nil if WINDOW can display scrollview."
  (and (window-live-p window)
       (not (window-minibuffer-p window))
       (with-current-buffer (window-buffer window)
         (and scrollview-mode
              (or (not scrollview-current-window-only)
                  (eq window (selected-window)))
              (not (minibufferp))
              (not (scrollview--excluded-mode-p))
              (scrollview--display-area-available-p window)
              (or (eq window scrollview--layout-checked-window)
                  (and (not (scrollview--multiline-display-replacement-p window))
                       (not (scrollview--tall-image-display-p window))))))))

(defun scrollview--cleanup-dead-windows ()
  "Delete overlay state for dead windows."
  (let (dead)
    (dolist (table (list scrollview--window-overlays
                         scrollview--window-sign-cache
                         scrollview--window-sign-row-cache
                         scrollview--window-overlay-pools
                         scrollview--window-margins))
      (when (> (hash-table-count table) 0)
        (maphash (lambda (window _value)
                   (unless (window-live-p window)
                     (cl-pushnew window dead :test #'eq)))
                 table)))
    (dolist (window dead)
      (scrollview--delete-window-overlays window)
      (remhash window scrollview--window-sign-cache)
      (remhash window scrollview--window-sign-row-cache))))

(defun scrollview--delete-window-overlays (window)
  "Delete scrollview overlays for WINDOW."
  (when-let* ((timer (gethash window scrollview--scroll-refresh-timers)))
    (when (timerp timer)
      (cancel-timer timer))
    (remhash window scrollview--scroll-refresh-timers))
  (mapc #'delete-overlay (gethash window scrollview--window-overlays))
  (mapc #'delete-overlay (gethash window scrollview--window-overlay-pools))
  (remhash window scrollview--window-overlays)
  (remhash window scrollview--window-overlay-pools)
  (remhash window scrollview--window-render-state)
  (remhash window scrollview--window-sign-row-cache)
  (scrollview--restore-window-margins window)
  ;; An enabled window can temporarily have no overlays (short buffers or
  ;; unsupported image layouts).  Keep tracking it for subsequent updates.
  (scrollview--remember-window window))

(defun scrollview--delete-buffer-overlays (&optional buffer)
  "Delete state owned by BUFFER, including windows that changed buffers."
  (let ((buffer (or buffer (current-buffer)))
        windows)
    (dolist (table (list scrollview--window-overlays scrollview--window-overlay-pools
                         scrollview--window-margins scrollview--window-render-state
                         scrollview--managed-windows))
      (maphash (lambda (window _)
                 (let ((state (gethash window scrollview--window-render-state)))
                   (when (or (not (window-live-p window))
                             (eq (window-buffer window) buffer)
                             (and state (eq (scrollview--window-state-buffer state) buffer)))
                     (cl-pushnew window windows :test #'eq))))
               table))
    (dolist (window windows)
      (scrollview--delete-window-overlays window)
      (remhash window scrollview--window-sign-cache)
      (when (and (window-live-p window)
                 (not (eq (window-buffer window) buffer)))
        (scrollview--schedule-refresh window)))
    (scrollview--invalidate-buffer-sign-cache buffer)))

(defun scrollview--invalidate-sign-cache ()
  "Invalidate cached sign items for all windows."
  (cl-incf scrollview--sign-cache-generation)
  (setq scrollview--sorted-active-specs-cache nil)
  (clrhash scrollview--window-sign-cache)
  (clrhash scrollview--window-sign-row-cache)
  (clrhash scrollview--window-render-state))

(defun scrollview--invalidate-buffer-sign-cache (&optional buffer)
  "Invalidate cached sign items for windows showing BUFFER."
  (let ((buffer (or buffer (current-buffer)))
        windows)
    (when (> (hash-table-count scrollview--window-sign-cache) 0)
      (maphash (lambda (window _entry)
                 (when (or (not (window-live-p window))
                           (eq (window-buffer window) buffer))
                   (push window windows)))
               scrollview--window-sign-cache)
      (dolist (window windows)
        (remhash window scrollview--window-sign-cache)
        (remhash window scrollview--window-sign-row-cache)))
    (when (> (hash-table-count scrollview--window-render-state) 0)
      (maphash (lambda (window state)
                 (when (and state
                            (or (not (window-live-p window))
                                (eq (window-buffer window) buffer)
                                (eq (scrollview--window-state-buffer state) buffer)))
                   (setf (scrollview--window-state-sign-generation state) -1)))
               scrollview--window-render-state))))


;;; Position calculations

(defun scrollview--compute-thumb-size (window-lines buffer-lines)
  "Return scrollbar thumb size for WINDOW-LINES and BUFFER-LINES."
  (let ((window-lines (max 1 window-lines))
        (buffer-lines (max 1 buffer-lines)))
    (min window-lines
         (max 1 (ceiling (* window-lines
                            (/ (float window-lines) buffer-lines)))))))

(defun scrollview--compute-thumb-top
    (window-lines buffer-lines top-line thumb-size bottom-visible)
  "Return zero-based thumb top row.
WINDOW-LINES and BUFFER-LINES describe the track and document size.
TOP-LINE is one-based.  THUMB-SIZE is the thumb height.
BOTTOM-VISIBLE should be non-nil when point-max is visible."
  (let* ((window-lines (max 1 window-lines))
         (buffer-lines (max 1 buffer-lines))
         (thumb-size (max 1 thumb-size))
         (max-top (max 0 (- window-lines thumb-size))))
    (cond
     ((<= buffer-lines window-lines) 0)
     (bottom-visible max-top)
     (t (min max-top
             (max 0
                  (floor (* max-top
                            (/ (float (max 0 (1- top-line)))
                               (max 1 (1- buffer-lines)))))))))))

(defun scrollview--line-to-row (line window-lines buffer-lines)
  "Map one-based document LINE to a zero-based display row."
  (let* ((window-lines (max 1 window-lines))
         (buffer-lines (max 1 buffer-lines))
         (line (min buffer-lines (max 1 line))))
    (if (<= window-lines 1)
        0
      (min (1- window-lines)
           (max 0 (round (* (1- window-lines)
                            (/ (float (1- line))
                               (max 1 (1- buffer-lines))))))))))

(defun scrollview--row-to-line (row window-lines buffer-lines)
  "Map zero-based display ROW to a one-based document line."
  (let* ((window-lines (max 1 window-lines))
         (buffer-lines (max 1 buffer-lines))
         (row (min (1- window-lines) (max 0 row))))
    (if (<= window-lines 1)
        1
      (min buffer-lines
           (max 1 (1+ (round (* (1- buffer-lines)
                                (/ (float row)
                                   (max 1 (1- window-lines)))))))))))

(defun scrollview--fill-position-info (window state)
  "Compute position info for WINDOW in current buffer, reusing STATE's plist."
  (let* ((window-lines (scrollview--window-line-height window))
         (buffer-lines (scrollview--line-count))
         (top-line (scrollview--window-top-line window))
         (track-lines
          (min window-lines (max 1 (1+ (- buffer-lines top-line)))))
         (bottom-line (+ top-line window-lines -1))
         (bottom-visible (>= bottom-line buffer-lines))
         (overflow (or (> top-line 1)
                       (> buffer-lines window-lines)))
         (thumb-size (scrollview--compute-thumb-size track-lines buffer-lines))
         (thumb-top (scrollview--compute-thumb-top
                     track-lines buffer-lines top-line thumb-size
                     bottom-visible))
         (info (and state (scrollview--window-state-info state))))
    (if (and (consp info) (eq (car info) :window-lines))
        (let ((cell (cdr info)))
          (setcar cell window-lines)
          (setq cell (cddr cell)) (setcar cell track-lines)
          (setq cell (cddr cell)) (setcar cell buffer-lines)
          (setq cell (cddr cell)) (setcar cell top-line)
          (setq cell (cddr cell)) (setcar cell bottom-visible)
          (setq cell (cddr cell)) (setcar cell thumb-size)
          (setq cell (cddr cell)) (setcar cell thumb-top)
          (setq cell (cddr cell)) (setcar cell overflow)
          info)
      (list :window-lines window-lines
            :track-lines track-lines
            :buffer-lines buffer-lines
            :top-line top-line
            :bottom-visible bottom-visible
            :thumb-size thumb-size
            :thumb-top thumb-top
            :overflow overflow))))

(defun scrollview--position-info (window)
  "Return scrollbar position data for WINDOW."
  (with-current-buffer (window-buffer window)
    (scrollview--fill-position-info window nil)))


;;; Sign registration API

;;;###autoload
(defun scrollview-register-sign-group (group &optional enabled)
  "Register sign GROUP.
When ENABLED is non-nil, enable the group immediately."
  (puthash group (and enabled t) scrollview--sign-groups)
  (scrollview--invalidate-sign-cache)
  group)

;;;###autoload
(defun scrollview-register-sign-spec (&rest args)
  "Register a sign specification and return its id.
ARGS is a plist accepting:

  :group GROUP          Required sign group.
  :variant VARIANT      Optional variant name.
  :priority N           Larger values win row conflicts; default 50.
  :bitmap BITMAP        Fringe bitmap symbol; default
                        `scrollview-sign-dot-bitmap'.  Margin rendering maps
                        the bitmap and variant to a text indicator.
  :face FACE            Face used for the indicator.
  :collector FUNCTION   Called with a window and returns line numbers."
  (let* ((group (plist-get args :group))
         (collector (plist-get args :collector)))
    (unless (gethash group scrollview--sign-groups)
      (unless (memq group (scrollview--sign-group-list))
        (user-error "Sign group is not registered: %s" group)))
    (unless (functionp collector)
      (user-error "A sign collector function is required"))
    (cl-incf scrollview--next-sign-id)
    (let* ((id scrollview--next-sign-id)
           (spec (scrollview--make-sign-spec
                  :id id
                  :group group
                  :variant (plist-get args :variant)
                  :priority (or (plist-get args :priority) 50)
                  :bitmap (or (plist-get args :bitmap)
                              'scrollview-sign-dot-bitmap)
                  :face (or (plist-get args :face)
                            'scrollview-search-face)
                  :collector collector)))
      (puthash id spec scrollview--sign-specs)
      (scrollview--invalidate-sign-cache)
      id)))

;;;###autoload
(defun scrollview-deregister-sign-spec (id)
  "Deregister sign specification ID."
  (remhash id scrollview--sign-specs)
  (scrollview--invalidate-sign-cache)
  (scrollview--schedule-refresh))

(defun scrollview--sign-group-list ()
  "Return registered sign groups."
  (let (groups)
    (maphash (lambda (group _enabled) (push group groups))
             scrollview--sign-groups)
    (sort groups (lambda (a b)
                   (string< (symbol-name a) (symbol-name b))))))

(defun scrollview--startup-sign-enabled-p (group)
  "Return non-nil if GROUP should be enabled on startup."
  (or (eq scrollview-signs-on-startup 'all)
      (and (listp scrollview-signs-on-startup)
           (or (memq 'all scrollview-signs-on-startup)
               (memq group scrollview-signs-on-startup)))))

;;;###autoload
(defun scrollview-set-sign-group-state (group state)
  "Set sign GROUP state to STATE.
STATE should be non-nil to enable, nil to disable, or `:toggle' to toggle."
  (let* ((old (gethash group scrollview--sign-groups :missing))
         (new (and (if (eq state :toggle) (not old) state) t)))
    (when (eq old :missing)
      (user-error "Unknown scrollview sign group: %s" group))
    (unless (eq old new)
      (puthash group new scrollview--sign-groups)
      (scrollview--invalidate-sign-cache)
      (scrollview--schedule-refresh))))

;;;###autoload
(defun scrollview-sign-group-active-p (group)
  "Return non-nil if sign GROUP is enabled."
  (and (gethash group scrollview--sign-groups) t))

(defun scrollview--read-sign-group (&optional include-all)
  "Read a sign group, optionally allowing `all'."
  (let* ((groups (mapcar #'symbol-name (scrollview--sign-group-list)))
         (choices (if include-all (cons "all" groups) groups)))
    (intern (completing-read "Scrollview sign group: " choices nil t))))

;;;###autoload
(defun scrollview-enable-sign-group (group)
  "Enable scrollview sign GROUP."
  (interactive (list (scrollview--read-sign-group t)))
  (if (eq group 'all)
      (dolist (g (scrollview--sign-group-list))
        (scrollview-set-sign-group-state g t))
    (scrollview-set-sign-group-state group t)))

;;;###autoload
(defun scrollview-disable-sign-group (group)
  "Disable scrollview sign GROUP."
  (interactive (list (scrollview--read-sign-group t)))
  (if (eq group 'all)
      (dolist (g (scrollview--sign-group-list))
        (scrollview-set-sign-group-state g nil))
    (scrollview-set-sign-group-state group nil)))

;;;###autoload
(defun scrollview-toggle-sign-group (group)
  "Toggle scrollview sign GROUP."
  (interactive (list (scrollview--read-sign-group t)))
  (if (eq group 'all)
      (dolist (g (scrollview--sign-group-list))
        (scrollview-set-sign-group-state g :toggle))
    (scrollview-set-sign-group-state group :toggle)))


;;; Sign collection and rendering

(defun scrollview--sorted-active-specs ()
  "Return active sign specs sorted by descending priority and ascending id."
  (let ((cache scrollview--sorted-active-specs-cache))
    (if (and cache
             (= (aref cache 0) scrollview--sign-cache-generation)
             (eq (aref cache 1) scrollview--sign-specs)
             (eq (aref cache 2) scrollview--sign-groups))
        (aref cache 3)
      (let (specs)
        (maphash
         (lambda (_id spec)
           (when (scrollview-sign-group-active-p
                  (scrollview--sign-spec-group spec))
             (push spec specs)))
         scrollview--sign-specs)
        (setq specs
              (sort specs
                    (lambda (a b)
                      (let ((pa (scrollview--sign-spec-priority a))
                            (pb (scrollview--sign-spec-priority b)))
                        (if (/= pa pb)
                            (> pa pb)
                          (< (scrollview--sign-spec-id a)
                             (scrollview--sign-spec-id b)))))))
        (setq scrollview--sorted-active-specs-cache
              (vector scrollview--sign-cache-generation
                      scrollview--sign-specs
                      scrollview--sign-groups
                      specs))
        specs))))

(defun scrollview--collect-sign-batch (window)
  "Collect a compact, priority-sorted sign batch for WINDOW."
  (let ((buffer (window-buffer window)))
    (with-current-buffer buffer
      (unless (scrollview--restricted-p)
        (let ((specs (scrollview--sorted-active-specs)))
          (when specs
            (let ((buffer-lines (scrollview--line-count))
                  entries)
              (dolist (spec specs)
                (let ((tail (funcall (scrollview--sign-spec-collector spec)
                                     window))
                      found)
                  (while (and tail (not found))
                    (let ((item (car tail)))
                      (cond
                       ((and (integerp item) (<= 1 item) (<= item buffer-lines))
                        (setq found t))
                       ((markerp item)
                        (let ((pos (and (eq (marker-buffer item) buffer)
                                        (marker-position item))))
                          (if (and pos
                                   (<= 1 (line-number-at-pos pos t)
                                       buffer-lines))
                              (setq found t)
                            (setq tail (cdr tail)))))
                       (t
                        (setq tail (cdr tail))))))
                  (when found
                    (push (cons spec tail) entries))))
              (when entries
                (scrollview--make-sign-batch
                 :entries (nreverse entries))))))))))

(defun scrollview--collect-sign-items (window &optional groups)
  "Collect visible sign items for WINDOW.
GROUPS may be nil, a symbol, or a list of symbols."
  (let* ((groups (ensure-list groups))
         (buffer (window-buffer window))
         buffer-lines
         items)
    (with-current-buffer buffer
      (unless (scrollview--restricted-p)
        (setq buffer-lines (scrollview--line-count))
        (maphash
         (lambda (_id spec)
           (let ((group (scrollview--sign-spec-group spec)))
             (when (and (scrollview-sign-group-active-p group)
                        (or (null groups)
                            (memq 'all groups)
                            (memq group groups)))
               (dolist (line (funcall
                              (scrollview--sign-spec-collector spec)
                              window))
                 (when (markerp line)
                   (setq line (and (eq (marker-buffer line) (current-buffer))
                                   (marker-position line)
                                   (line-number-at-pos line t))))
                 (when (and (integerp line)
                            (<= 1 line buffer-lines))
                   (push (cons line spec) items))))))
         scrollview--sign-specs)))
    (nreverse items)))

(defun scrollview--collect-sign-items-cached (window)
  "Collect sign items for WINDOW, comparing cached fields without allocation."
  (let ((buffer (window-buffer window))
        (entry (gethash window scrollview--window-sign-cache)))
    (with-current-buffer buffer
      (let ((restricted (scrollview--restricted-p))
            (spell (and (scrollview-sign-group-active-p 'spell)
                        scrollview--spell-state-generation))
            (tick (buffer-chars-modified-tick)))
        (if (and (vectorp entry)
                 (= scrollview--sign-cache-generation (aref entry 0))
                 (eq buffer (aref entry 1))
                 (= tick (aref entry 2))
                 (eq restricted (aref entry 3))
                 (eql spell (aref entry 4)))
            (aref entry 5)
          (let ((items (unless restricted
                         (scrollview--collect-sign-batch window)))
                (post-tick (buffer-chars-modified-tick)))
            (if (vectorp entry)
                (progn
                  (aset entry 0 scrollview--sign-cache-generation)
                  (aset entry 1 buffer)
                  (aset entry 2 post-tick)
                  (aset entry 3 restricted)
                  (aset entry 4 spell)
                  (aset entry 5 items))
              (puthash window
                       (vector scrollview--sign-cache-generation
                               buffer post-tick restricted spell items)
                       scrollview--window-sign-cache))
            items))))))

(defun scrollview--sign-row-candidates (window info sign-items)
  "Return the winning sign item for every row described by INFO.
Cache the reduction for WINDOW while SIGN-ITEMS and track geometry remain
unchanged.  A cached sign list keeps its identity across scroll refreshes."
  (let* ((window-lines (plist-get info :window-lines))
         (track-lines (or (plist-get info :track-lines) window-lines))
         (buffer-lines (plist-get info :buffer-lines))
         (entry (and window (gethash window scrollview--window-sign-row-cache))))
    (if (and entry
             (eq sign-items (plist-get entry :sign-items))
             (= window-lines (plist-get entry :window-lines))
             (= track-lines (plist-get entry :track-lines))
             (= buffer-lines (plist-get entry :buffer-lines)))
        (plist-get entry :candidates)
      (let ((candidates (make-vector window-lines nil))
            active-rows)
        (if (scrollview--sign-batch-p sign-items)
            (let* ((track (max 1 track-lines))
                   (blines (max 1 buffer-lines))
                   (max-row (1- track))
                   (denom (max 1 (1- blines)))
                   (two-max-row (* 2 max-row))
                   (remaining (min window-lines track))
                   (buffer (and (window-live-p window) (window-buffer window)))
                   (entries (scrollview--sign-batch-entries sign-items)))
              (while (and entries (> remaining 0))
                (let* ((pair (car entries))
                       (spec (car pair))
                       (lines (cdr pair))
                       (last-lo 1)
                       (last-hi 0))
                  (setq entries (cdr entries))
                  (while (and lines (> remaining 0))
                    (let ((raw (car lines)))
                      (setq lines (cdr lines))
                      (unless (and (fixnump raw)
                                   (<= last-lo raw)
                                   (<= raw last-hi))
                        (let ((line (cond
                                     ((integerp raw) raw)
                                     ((and (markerp raw)
                                           buffer
                                           (eq (marker-buffer raw) buffer)
                                           (marker-position raw))
                                      (with-current-buffer buffer
                                        (line-number-at-pos raw t))))))
                          (when (and (integerp line)
                                     (<= 1 line)
                                     (<= line blines))
                            (let ((row (if (<= track 1)
                                           0
                                         (let ((r (round (* max-row
                                                            (/ (float (1- line))
                                                               denom)))))
                                           (cond ((< r 0) 0)
                                                 ((> r max-row) max-row)
                                                 (t r))))))
                              (when (< row window-lines)
                                (unless (aref candidates row)
                                  (aset candidates row (cons line spec))
                                  (push row active-rows)
                                  (setq remaining (1- remaining)))
                                (if (<= track 1)
                                    (setq last-lo 1 last-hi blines)
                                  (setq last-lo
                                        (if (= row 0)
                                            1
                                          (+ 2 (/ (* (1- (* 2 row)) denom)
                                                  two-max-row)))
                                        last-hi
                                        (if (= row max-row)
                                            blines
                                          (1+ (/ (1- (* (1+ (* 2 row)) denom))
                                                 two-max-row)))))))))))))))
          (dolist (item sign-items)
            (let* ((row (scrollview--line-to-row
                         (car item)
                         track-lines buffer-lines))
                   (old (aref candidates row))
                   (spec (cdr item))
                   (old-spec (cdr-safe old)))
              (when (or (null old)
                        (> (scrollview--sign-spec-priority spec)
                           (scrollview--sign-spec-priority old-spec))
                        (and (= (scrollview--sign-spec-priority spec)
                                (scrollview--sign-spec-priority old-spec))
                             (< (scrollview--sign-spec-id spec)
                                (scrollview--sign-spec-id old-spec))))
                (unless old
                  (push row active-rows))
                (aset candidates row item)))))
        (when window
          (puthash window
                   (list :sign-items sign-items
                         :window-lines window-lines
                         :track-lines track-lines
                         :buffer-lines buffer-lines
                         :candidates candidates
                         :active-rows (sort active-rows #'<))
                   scrollview--window-sign-row-cache))
        candidates))))

(defun scrollview--build-slots (window info sign-items)
  "Return display slots using INFO and SIGN-ITEMS."
  (let* ((window-lines (plist-get info :window-lines))
         (track-lines (or (plist-get info :track-lines) window-lines))
         (buffer-lines (plist-get info :buffer-lines))
         (thumb-top (plist-get info :thumb-top))
         (thumb-size (plist-get info :thumb-size))
         (state (and window (gethash window scrollview--window-render-state))))
    (if (and state
             (vectorp (scrollview--window-state-slots state))
             (eq sign-items (scrollview--window-state-slots-sign-items state))
             (eql window-lines (scrollview--window-state-slots-window-lines state))
             (eql track-lines (scrollview--window-state-slots-track-lines state))
             (eql buffer-lines (scrollview--window-state-slots-buffer-lines state))
             (eql thumb-top (scrollview--window-state-slots-thumb-top state))
             (eql thumb-size (scrollview--window-state-slots-thumb-size state))
             (eql scrollview--face-generation
                  (scrollview--window-state-slots-face-gen state))
             (eq scrollview--sign-render-face-cache
                 (scrollview--window-state-slots-face-cache state))
             (or (null sign-items)
                 (> (hash-table-count scrollview--sign-render-face-cache) 0)))
        (scrollview--window-state-slots state)
      (let* ((candidates (and sign-items
                              (scrollview--sign-row-candidates
                               window info sign-items)))
             (active-rows
              (when candidates
                (let ((entry (and window
                                  (gethash window
                                           scrollview--window-sign-row-cache))))
                  (if (and entry (eq candidates (plist-get entry :candidates)))
                      (plist-get entry :active-rows)
                    (cl-loop for row from 0 below (length candidates)
                             when (aref candidates row)
                             collect row)))))
             (slots (make-vector window-lines nil))
             (thumb-end (+ thumb-top thumb-size)))
        (dotimes (offset thumb-size)
          (let ((row (+ thumb-top offset)))
            (when (< row window-lines)
              (aset slots row scrollview--scrollbar-slot))))
        (when candidates
          (let ((thumb-bg nil)
                (last-plain-src nil)
                (last-plain-out nil)
                (last-hl-src nil)
                (last-hl-out nil))
            (dolist (row active-rows)
              (when-let* ((item (aref candidates row))
                          (line (car item)))
                (let* ((spec (cdr item))
                       (priority (scrollview--sign-spec-priority spec))
                       (order (scrollview--sign-spec-id spec))
                       (old (aref slots row)))
                  (when (or (null old)
                            (> priority scrollview--scrollbar-priority)
                            (and (= priority scrollview--scrollbar-priority)
                                 (< order most-positive-fixnum)))
                    (let* ((highlighted (and (<= thumb-top row)
                                             (< row thumb-end)))
                           (src-face (scrollview--sign-spec-face spec))
                           (render-face
                            (if highlighted
                                (if (and last-hl-out (eq src-face last-hl-src))
                                    last-hl-out
                                  (unless thumb-bg
                                    (setq thumb-bg
                                          (scrollview--thumb-render-background)))
                                  (setq last-hl-src src-face
                                        last-hl-out
                                        (scrollview--sign-render-face
                                         src-face t thumb-bg)))
                              (if (and last-plain-out
                                       (eq src-face last-plain-src))
                                  last-plain-out
                                (setq last-plain-src src-face
                                      last-plain-out
                                      (scrollview--sign-render-face
                                       src-face nil))))))
                      (aset slots row
                            (list :type 'sign
                                  :priority priority
                                  :order order
                                  :bitmap (scrollview--sign-spec-bitmap spec)
                                  :face render-face
                                  :line line
                                  :group (scrollview--sign-spec-group spec)
                                  :variant (scrollview--sign-spec-variant spec)
                                  :highlighted highlighted)))))))))
        (when state
          (setf (scrollview--window-state-slots-sign-items state) sign-items
                (scrollview--window-state-slots-track-lines state) track-lines
                (scrollview--window-state-slots-buffer-lines state) buffer-lines
                (scrollview--window-state-slots-candidates state) candidates
                (scrollview--window-state-slots-window-lines state) window-lines
                (scrollview--window-state-slots-thumb-top state) thumb-top
                (scrollview--window-state-slots-thumb-size state) thumb-size
                (scrollview--window-state-slots-face-gen state)
                scrollview--face-generation
                (scrollview--window-state-slots-face-cache state)
                scrollview--sign-render-face-cache))
        slots))))

(defun scrollview--overlay-display-side ()
  "Return the display side for `scrollview-area' and `scrollview-side'."
  (if (scrollview--margin-area-p)
      (if (eq scrollview-side 'left) 'left-margin 'right-margin)
    (if (eq scrollview-side 'left) 'left-fringe 'right-fringe)))

(defun scrollview--margin-glyph (slot)
  "Return a one-column margin glyph for SLOT."
  (let ((type (plist-get slot :type)))
    (if (eq type 'scrollbar)
        "|"
      (if (eq type 'sign)
          (or (let ((group (plist-get slot :group))
                    (variant (plist-get slot :variant)))
                (cond
                 ((eq group 'conflicts)
                  (cond ((eq variant 'top) "<")
                        ((eq variant 'middle) "=")
                        ((eq variant 'bottom) ">")))
                 ((eq group 'bookmarks) "%")
                 ((eq group 'spell) "~")
                 ((eq group 'vc)
                  (cond ((eq variant 'add) "+")
                        ((eq variant 'change) "|")
                        ((eq variant 'delete) "-")))
                 ((eq group 'highlight-changes)
                  (cond ((eq variant 'change) "C")
                        ((eq variant 'delete) "X")))))
              (pcase (plist-get slot :bitmap)
                ('scrollview-symbol-bitmap "+")
                ('scrollview-search-bitmap "=")
                ('scrollview-diagnostic-bitmap "!")
                ('scrollview-sign-bar-bitmap "|")
                ('scrollview-sign-delete-bitmap "-")
                (_ "*")))
        "*"))))

(defun scrollview--display-cache-level (table key test)
  "Return TABLE's nested hash for KEY, creating it with TEST if absent."
  (or (gethash key table)
      (let ((level (make-hash-table :test test)))
        (puthash key level table)
        level)))

(defun scrollview--overlay-after-string (slot &optional _target-line)
  "Return the cached, row-independent after-string for SLOT."
  (let* ((face (plist-get slot :face))
         (margin-p (scrollview--margin-area-p))
         (side (if margin-p
                   (if (eq scrollview-side 'left) 'left-margin 'right-margin)
                 (if (eq scrollview-side 'left) 'left-fringe 'right-fringe)))
         (visual (if margin-p
                     (scrollview--margin-glyph slot)
                   (plist-get slot :bitmap)))
         (side-cache (scrollview--display-cache-level
                      scrollview--display-string-cache side #'equal))
         (visual-cache (scrollview--display-cache-level
                        side-cache visual #'equal)))
    (or (gethash face visual-cache)
        (let* ((display
                (if margin-p
                    `((margin ,side)
                      ,(propertize visual
                                   'face face
                                   'mouse-face 'highlight))
                  `(,side ,visual ,face)))
               (string (propertize "."
                                   'face face
                                   'mouse-face 'highlight
                                   'display display)))
          (puthash face string visual-cache)
          string))))

(defun scrollview--overlay-help-echo (_window object _position)
  "Return help text for scrollview display OBJECT."
  (if (and (overlayp object)
           (eq (overlay-get object 'scrollview-target-type) 'sign))
      (format "scrollview %s sign at line %d"
              (overlay-get object 'scrollview-group)
              (overlay-get object 'scrollview-target-line))
    "scrollview scrollbar"))

(defun scrollview--update-overlay-at-point (overlay window row slot target-line)
  "Move and update OVERLAY for WINDOW, ROW, SLOT, and TARGET-LINE."
  (let* ((point (point))
         (ch (char-after point))
         (pos (if (or (null ch) (eq ch ?\n)) point (1+ point)))
         (buf (current-buffer)))
    (unless (and (eq (overlay-buffer overlay) buf)
                 (= (overlay-start overlay) pos)
                 (= (overlay-end overlay) pos))
      (move-overlay overlay pos pos buf))
    (unless scrollview--overlay-props-unchanged
      (let ((after-string (scrollview--overlay-after-string slot))
            (type (plist-get slot :type))
            (group (plist-get slot :group))
            (initialized (and (overlay-get overlay 'scrollview)
                              (eq window (overlay-get overlay 'window)))))
        (unless initialized
          (unless (eql scrollview--overlay-priority
                       (overlay-get overlay 'priority))
            (overlay-put overlay 'priority scrollview--overlay-priority))
          (unless (eq #'scrollview--overlay-help-echo
                      (overlay-get overlay 'help-echo))
            (overlay-put overlay 'help-echo #'scrollview--overlay-help-echo))
          (unless (eq window (overlay-get overlay 'window))
            (overlay-put overlay 'window window)))
        (unless (eq after-string (overlay-get overlay 'after-string))
          (overlay-put overlay 'after-string after-string))
        (unless (eq type (overlay-get overlay 'scrollview-target-type))
          (overlay-put overlay 'scrollview-target-type type))
        (unless (eq group (overlay-get overlay 'scrollview-group))
          (overlay-put overlay 'scrollview-group group))
        (let ((line (and (eq type 'sign) target-line)))
          (unless (eql line (overlay-get overlay 'scrollview-target-line))
            (overlay-put overlay 'scrollview-target-line line)))
        (unless (eql row (overlay-get overlay 'scrollview-row))
          (overlay-put overlay 'scrollview-row row))
        ;; Put `scrollview' last so Emacs prepends it to the plist head for
        ;; single-hop `overlay-get' checks during overlay scans.
        (unless initialized
          (unless (overlay-get overlay 'scrollview)
            (overlay-put overlay 'scrollview t)))))
    overlay))

(defun scrollview--slice-has-layout-overlay-p (beg end)
  "Return non-nil if any non-scrollview overlay in BEG..END alters row layout."
  (let ((overlays (overlays-in beg end))
        found)
    (while (and overlays (not found))
      (let ((ov (car overlays)))
        (unless (overlay-get ov 'scrollview)
          (when (or (overlay-get ov 'display)
                    (overlay-get ov 'invisible)
                    (overlay-get ov 'before-string)
                    (overlay-get ov 'after-string))
            (setq found t))))
      (setq overlays (cdr overlays)))
    found))

(defun scrollview--window-truncates-lines-p (window)
  "Return non-nil when WINDOW truncates long lines instead of wrapping them."
  (or truncate-lines
      (> (window-hscroll window) 0)
      (and truncate-partial-width-windows
           (< (window-total-width window)
              (frame-width (window-frame window)))
           (or (not (integerp truncate-partial-width-windows))
               (< (window-total-width window)
                  truncate-partial-width-windows)))))

(defun scrollview--last-occupied-slot (slots len)
  "Return the highest occupied index in SLOTS (length LEN), or -1 if empty."
  (let ((i (1- len)))
    (while (and (>= i 0) (null (aref slots i)))
      (setq i (1- i)))
    i))

(defun scrollview--scratch-positions-vector (state len)
  "Return a reusable positions vector of at least LEN elements for STATE."
  (let ((vec (and state (scrollview--window-state-scratch-positions state))))
    (if (and (vectorp vec) (>= (length vec) len))
        vec
      (let ((new (make-vector len nil)))
        (when state
          (setf (scrollview--window-state-scratch-positions state) new))
        new))))

(defun scrollview--fill-row-positions (window slots len last-row state positions)
  "Populate POSITIONS for rows 0..LAST-ROW of WINDOW in the current buffer.
Returns the vector containing the computed row positions (which may be a
swapped cached vector when the incremental visual-line cache is active).
Must be called inside `with-current-buffer', `save-restriction', and
`save-excursion'."
  (let ((ws (window-start window)))
    (if (= last-row 0)
        (progn
          (aset positions 0 ws)
          positions)
      (let* ((pmin (point-min))
             (pmax (point-max))
             (vscroll (window-vscroll window t))
             (plain-env (and (zerop vscroll)
                             (or (= ws pmin) (eq (char-before ws) ?\n))
                             (null selective-display)
                             (null line-prefix)
                             (null wrap-prefix)
                             (null buffer-display-table)
                             (null standard-display-table)
                             (null char-property-alias-alist)
                             (null default-text-properties)))
             (fast-done nil))
        (when plain-env
          (goto-char ws)
          (forward-line (1+ last-row))
          (let* ((slice-end (point))
                 (no-props (and (null (text-properties-at ws))
                                (null (next-property-change ws nil slice-end)))))
            (when (and (or no-props
                           (and (not (text-property-not-all ws slice-end 'display nil))
                                (not (text-property-not-all ws slice-end 'category nil))
                                (or (null buffer-invisibility-spec)
                                    (not (text-property-not-all ws slice-end 'invisible nil)))))
                       (not (scrollview--slice-has-layout-overlay-p ws slice-end)))
              (if (scrollview--window-truncates-lines-p window)
                  (progn
                    (goto-char ws)
                    (let ((current-row 0)
                          (row 0)
                          (eof nil))
                      (while (<= row last-row)
                        (if (and (not eof) (aref slots row))
                            (let ((distance (- row current-row)))
                              (if (or (zerop distance)
                                      (and (zerop (forward-line distance))
                                           (or (< (point) pmax)
                                               (eq (char-before pmax) ?\n))))
                                  (progn
                                    (aset positions row (point))
                                    (setq current-row row))
                                (aset positions row nil)
                                (setq eof t)))
                          (aset positions row nil))
                        (setq row (1+ row))))
                    (setq fast-done t))
                (let ((safe-cols (- (window-body-width window) 2)))
                  (when (and (> safe-cols 0)
                             (not (bound-and-true-p display-line-numbers))
                             (not (bound-and-true-p face-remapping-alist))
                             (or no-props
                                 (not (text-property-not-all ws slice-end 'face nil))))
                    (goto-char ws)
                    (let ((row 0)
                          (ok t)
                          (eof nil))
                      (while (and (<= row last-row) ok)
                        (if eof
                            (aset positions row nil)
                          (aset positions row (point))
                          (let ((skipped (skip-chars-forward " -~" slice-end)))
                            (if (and (< skipped safe-cols)
                                     (or (= (point) pmax)
                                         (eq (char-after (point)) ?\n)))
                                (if (< (point) pmax)
                                    (forward-char 1)
                                  (setq eof t))
                              (setq ok nil))))
                        (setq row (1+ row)))
                      (when ok
                        (setq fast-done t)))))))))
        (if fast-done
            positions
          ;; Incremental visual row-position cache for wrapped/styled buffers.
          (let* ((mod-tick (buffer-modified-tick))
                 (pwidth (window-body-width window t))
                 (pheight (window-body-height window t))
                 (hscroll (window-hscroll window))
                 (cache-ok
                  (and state
                       (zerop vscroll)
                       (vectorp (scrollview--window-state-row-positions state))
                       (eql (scrollview--window-state-row-positions-len state) len)
                       (eql (scrollview--window-state-row-positions-tick state) mod-tick)
                       (eql (scrollview--window-state-row-positions-pmin state) pmin)
                       (eql (scrollview--window-state-row-positions-pmax state) pmax)
                       (eql (scrollview--window-state-row-positions-pwidth state) pwidth)
                       (eql (scrollview--window-state-row-positions-pheight state) pheight)
                       (eql (scrollview--window-state-row-positions-hscroll state) hscroll)
                       (eq (scrollview--window-state-row-positions-truncate state) truncate-lines)
                       (eq (scrollview--window-state-row-positions-word-wrap state) word-wrap)
                       (equal (scrollview--window-state-row-positions-line-spacing state) line-spacing)
                       (equal (scrollview--window-state-row-positions-selective state) selective-display)
                       (eq (scrollview--window-state-row-positions-invis state) buffer-invisibility-spec)
                       (eq (scrollview--window-state-row-positions-display-table state) buffer-display-table)))
                 (old-pos (and cache-ok (scrollview--window-state-row-positions state))))
            (if (not (zerop vscroll))
                (progn
                  (goto-char ws)
                  (let ((current-row 0)
                        (row 0))
                    (while (<= row last-row)
                      (if (aref slots row)
                          (let ((distance (- row current-row)))
                            (if (or (zerop distance)
                                    (= (vertical-motion distance window) distance))
                                (aset positions row (point))
                              (aset positions row nil))
                            (setq current-row row))
                        (aset positions row nil))
                      (setq row (1+ row))))
                  positions)
              ;; Clear positions vector up to len before filling.
              (let ((i 0))
                (while (< i len)
                  (aset positions i nil)
                  (setq i (1+ i))))
              (if cache-ok
                  (let ((old-end (let ((i (1- len)) last)
                                   (while (and (>= i 0) (not last))
                                     (setq last (aref old-pos i))
                                     (setq i (1- i)))
                                   (or last ws))))
                    (if (scrollview--slice-has-layout-overlay-p
                         (min ws (or (aref old-pos 0) ws))
                         (max old-end ws))
                        (setq cache-ok nil)
                      (let ((shift nil)
                            (i 0))
                        (while (and (< i len) (not shift))
                          (when (eql (aref old-pos i) ws)
                            (setq shift i))
                          (setq i (1+ i)))
                        (cond
                         (shift
                          (let ((keep (- len shift))
                                (r 0))
                            (while (< r keep)
                              (aset positions r (aref old-pos (+ r shift)))
                              (setq r (1+ r)))
                            (when (and (> keep 0) (aref positions (1- keep)))
                              (goto-char (aref positions (1- keep)))
                              (let ((r keep)
                                    (ok t))
                                (while (and (< r len) ok)
                                  (if (= (vertical-motion 1 window) 1)
                                      (aset positions r (point))
                                    (setq ok nil))
                                  (setq r (1+ r)))))))
                         ((and (aref old-pos 0) (< ws (aref old-pos 0)))
                          (goto-char ws)
                          (aset positions 0 ws)
                          (let ((target0 (aref old-pos 0))
                                (r 1)
                                (ok t)
                                (merged nil))
                            (while (and (< r len) ok (not merged))
                              (if (= (vertical-motion 1 window) 1)
                                  (let ((pt (point)))
                                    (if (= pt target0)
                                        (let ((k 0))
                                          (while (< (+ r k) len)
                                            (aset positions (+ r k) (aref old-pos k))
                                            (setq k (1+ k)))
                                          (setq merged t))
                                      (aset positions r pt)))
                                (setq ok nil))
                              (setq r (1+ r)))))
                         (t
                          (setq cache-ok nil)))))))
              (unless cache-ok
                (goto-char ws)
                (aset positions 0 ws)
                (let ((r 1)
                      (ok t))
                  (while (and (< r len) ok)
                    (if (= (vertical-motion 1 window) 1)
                        (aset positions r (point))
                      (setq ok nil))
                    (setq r (1+ r)))))
              (when state
                ;; Swap `positions' into `row-positions' and recycle the old
                ;; `row-positions' vector as the next `scratch-positions' so
                ;; wrapped scrolling allocates zero vectors per frame.
                (let ((prev (scrollview--window-state-row-positions state)))
                  (setf (scrollview--window-state-row-positions state) positions
                        (scrollview--window-state-scratch-positions state)
                        (if (and (vectorp prev) (not (eq prev positions))
                                 (>= (length prev) len))
                            prev
                          nil)
                        (scrollview--window-state-row-positions-len state) len
                        (scrollview--window-state-row-positions-tick state) mod-tick
                        (scrollview--window-state-row-positions-pmin state) pmin
                        (scrollview--window-state-row-positions-pmax state) pmax
                        (scrollview--window-state-row-positions-pwidth state) pwidth
                        (scrollview--window-state-row-positions-pheight state) pheight
                        (scrollview--window-state-row-positions-hscroll state) hscroll
                        (scrollview--window-state-row-positions-truncate state) truncate-lines
                        (scrollview--window-state-row-positions-word-wrap state) word-wrap
                        (scrollview--window-state-row-positions-line-spacing state) line-spacing
                        (scrollview--window-state-row-positions-selective state) selective-display
                        (scrollview--window-state-row-positions-invis state) buffer-invisibility-spec
                        (scrollview--window-state-row-positions-display-table state) buffer-display-table)))
              positions)))))))

(defun scrollview--targets-from-positions (slots last-row positions info)
  "Build target vectors for SLOTS up to LAST-ROW using POSITIONS and INFO."
  (let ((track-lines (or (plist-get info :track-lines)
                         (plist-get info :window-lines)))
        (buffer-lines (plist-get info :buffer-lines))
        (r 0)
        targets)
    (while (<= r last-row)
      (let ((slot (aref slots r))
            (pos (aref positions r)))
        (when (and slot pos)
          (push
           (vector r pos slot
                   (or (plist-get slot :line)
                       (scrollview--row-to-line r track-lines buffer-lines)))
           targets)))
      (setq r (1+ r)))
    (nreverse targets)))

(defun scrollview--fast-reposition-overlays (window state slots info)
  "Reposition WINDOW's existing overlays in-place with zero allocations.
Must be called with WINDOW's buffer current.  Returns non-nil when all
existing overlays were repositioned directly; returns nil if full target
application is needed (e.g. slots or visible row count changed)."
  (let* ((len (length slots))
         (buffer (current-buffer)))
    (when (and (> len 0)
               state
               (eq slots (scrollview--window-state-applied-slots-vec state))
               (eq buffer (scrollview--window-state-buffer state))
               (eq (scrollview--overlay-display-side)
                   (scrollview--window-state-applied-side state))
               (eql scrollview--face-generation
                    (scrollview--window-state-applied-face-gen state))
               (gethash window scrollview--window-overlays))
      (let ((last-row (scrollview--window-state-applied-last-row state))
            (applied-ovs (scrollview--window-state-applied-overlays state)))
        (when (and (integerp last-row)
                   (>= last-row 0)
                   (< last-row len)
                   (vectorp applied-ovs)
                   (> (length applied-ovs) last-row))
          ;; Phase 1: read all target buffer positions before any overlay write.
          (let* ((scratch (scrollview--scratch-positions-vector state len))
                 (pos-vec (save-restriction
                            (save-excursion
                              (scrollview--fill-row-positions
                               window slots len last-row state scratch))))
                 (all-match t)
                 (r 0))
            ;; Verify that every occupied row still has a valid position and
            ;; live overlay in this buffer.
            (while (and (<= r last-row) all-match)
              (when (aref slots r)
                (let ((ov (aref applied-ovs r))
                      (pt (aref pos-vec r)))
                  (unless (and pt ov (eq (overlay-buffer ov) buffer))
                    (setq all-match nil))))
              (setq r (1+ r)))
            (if all-match
                ;; Phase 2: move overlays directly without cons/vector allocs.
                (progn
                  (setq r 0)
                  (while (<= r last-row)
                    (when (aref slots r)
                      (let* ((ov (aref applied-ovs r))
                             (pt (aref pos-vec r))
                             (ch (char-after pt))
                             (pos (if (or (null ch) (eq ch ?\n)) pt (1+ pt))))
                        (unless (and (= (overlay-start ov) pos)
                                     (= (overlay-end ov) pos))
                          (move-overlay ov pos pos buffer))))
                    (setq r (1+ r)))
                  t)
              ;; Fallback using already-computed `pos-vec' without rescanning.
              (puthash window
                       (scrollview--apply-overlay-targets
                        window
                        (scrollview--targets-from-positions
                         slots last-row pos-vec info)
                        slots)
                       scrollview--window-overlays)
              t)))))))

(defun scrollview--plan-overlay-targets-fast (window slots info)
  "Fast target planner for WINDOW, SLOTS, and INFO."
  (let* ((len (length slots))
         (last-row (scrollview--last-occupied-slot slots len)))
    (when (>= last-row 0)
      (let* ((state (gethash window scrollview--window-render-state))
             (scratch (scrollview--scratch-positions-vector state len))
             (pos-vec
              (with-current-buffer (window-buffer window)
                (save-restriction
                  (save-excursion
                    (scrollview--fill-row-positions
                     window slots len last-row state scratch))))))
        (scrollview--targets-from-positions slots last-row pos-vec info)))))

(defun scrollview--plan-overlay-targets (window slots info)
  "Return desired overlay targets for WINDOW, SLOTS, and INFO.
All display-position reads finish before any overlay is moved or modified."
  (let ((len (length slots))
        (track-lines (or (plist-get info :track-lines)
                         (plist-get info :window-lines)))
        (buffer-lines (plist-get info :buffer-lines))
        targets)
    (with-current-buffer (window-buffer window)
      (save-restriction
        (save-excursion
          (goto-char (window-start window))
          (let ((current-row 0)
                (row 0))
            (while (< row len)
              (let ((slot (aref slots row)))
                (when slot
                  (let ((distance (- row current-row)))
                    (when (or (zerop distance)
                              (= (vertical-motion distance window) distance))
                      (push
                       (vector
                        row (point) slot
                        (or (plist-get slot :line)
                            (scrollview--row-to-line
                             row track-lines buffer-lines)))
                       targets))
                    (setq current-row row))))
              (setq row (1+ row)))))))
    (nreverse targets)))

(defun scrollview--apply-overlay-targets (window targets &optional slots)
  "Apply precomputed TARGETS to WINDOW and return its active overlays.
When SLOTS is non-nil, record it so identical-slot scrolls can reposition
existing overlays in-place with zero allocations."
  (let* ((buffer (window-buffer window))
         (state (gethash window scrollview--window-render-state))
         (max-row -1)
         (spare (gethash window scrollview--window-overlay-pools))
         overlays)
    (remhash window scrollview--window-overlay-pools)
    (dolist (target targets)
      (let ((r (aref target 0)))
        (when (> r max-row)
          (setq max-row r))))
    (let* ((vec-len (max 1 (1+ max-row)))
           (by-row (make-vector vec-len nil))
           (extra-by-row nil)
           (prev-ovs (and state (scrollview--window-state-applied-overlays state)))
           (prev-slots (and state (scrollview--window-state-applied-slots state)))
           (prev-lines (and state (scrollview--window-state-applied-lines state)))
           (prev-side (and state (scrollview--window-state-applied-side state)))
           (prev-fg (and state (scrollview--window-state-applied-face-gen state)))
           (cur-side (with-current-buffer buffer
                       (scrollview--overlay-display-side)))
           (can-skip-props (and state
                                (vectorp prev-ovs)
                                (vectorp prev-slots)
                                (vectorp prev-lines)
                                (eq cur-side prev-side)
                                (eql scrollview--face-generation prev-fg)))
           (new-ovs (and state (make-vector vec-len nil)))
           (new-slots (and state (make-vector vec-len nil)))
           (new-lines (and state (make-vector vec-len nil)))
           (count 0))
      (dolist (overlay (gethash window scrollview--window-overlays))
        (if (eq (overlay-buffer overlay) buffer)
            (let ((row (overlay-get overlay 'scrollview-row)))
              (if (and (integerp row) (<= 0 row) (< row vec-len))
                  (let ((existing (aref by-row row)))
                    (when existing
                      (delete-overlay existing)
                      (push existing spare))
                    (aset by-row row overlay))
                (push overlay extra-by-row)))
          (delete-overlay overlay)
          (push overlay spare)))
      (with-current-buffer buffer
        (save-excursion
          (dolist (target targets)
            (let* ((row (aref target 0))
                   (position (aref target 1))
                   (slot (aref target 2))
                   (target-line (aref target 3))
                   (same-row-overlay (aref by-row row))
                   (overlay (or same-row-overlay
                                (pop spare)
                                (make-overlay position position buffer)))
                   (scrollview--overlay-props-unchanged
                    (and can-skip-props
                         same-row-overlay
                         (< row (length prev-ovs))
                         (eq same-row-overlay (aref prev-ovs row))
                         (eq slot (aref prev-slots row))
                         (eql target-line (aref prev-lines row)))))
              (when same-row-overlay
                (aset by-row row nil))
              (goto-char position)
              (push (scrollview--update-overlay-at-point
                     overlay window row slot target-line)
                    overlays)
              (setq count (1+ count))
              (when new-ovs
                (aset new-ovs row overlay)
                (aset new-slots row slot)
                (aset new-lines row target-line))))))
      (when state
        (let ((expected-count 0))
          (when (vectorp slots)
            (let ((i 0) (slen (length slots)))
              (while (< i slen)
                (when (aref slots i)
                  (setq expected-count (1+ expected-count)))
                (setq i (1+ i)))))
          (setf (scrollview--window-state-applied-overlays state) new-ovs
                (scrollview--window-state-applied-slots state) new-slots
                (scrollview--window-state-applied-lines state) new-lines
                (scrollview--window-state-applied-side state) cur-side
                (scrollview--window-state-applied-face-gen state)
                scrollview--face-generation
                (scrollview--window-state-applied-slots-vec state)
                (and (vectorp slots) (= count expected-count) slots)
                (scrollview--window-state-applied-count state) count
                (scrollview--window-state-applied-last-row state) max-row)))
      (let (pool
            (i 0))
        (while (< i vec-len)
          (let ((ov (aref by-row i)))
            (when ov
              (delete-overlay ov)
              (push ov pool)))
          (setq i (1+ i)))
        (dolist (overlay extra-by-row)
          (delete-overlay overlay)
          (push overlay pool))
        (dolist (overlay spare)
          (delete-overlay overlay)
          (push overlay pool))
        (if pool
            (puthash window pool scrollview--window-overlay-pools)
          (remhash window scrollview--window-overlay-pools)))
      overlays)))

(defun scrollview--should-render-p (info sign-items)
  "Return non-nil if INFO and SIGN-ITEMS should be rendered."
  (pcase scrollview-visibility
    ('always t)
    ('info (or (plist-get info :overflow) sign-items))
    (_ (plist-get info :overflow))))

(defun scrollview--same-render-state-p (window)
  "Return non-nil when WINDOW's render inputs match its recorded state.
Only constant-time window fields are read.  In particular, this deliberately
avoids an exact `window-end', whose computation depends on redisplay."
  (when-let* ((state (and (window-live-p window)
                          (gethash window scrollview--window-render-state)))
              (buffer (window-buffer window)))
    (and (eq buffer (scrollview--window-state-buffer state))
         (eql (window-start window)
              (scrollview--window-state-start state))
         (eql (window-vscroll window t)
              (scrollview--window-state-vscroll state))
         (eql (window-hscroll window)
              (scrollview--window-state-hscroll state))
         (eql (window-body-width window t)
              (scrollview--window-state-pixel-width state))
         (eql (window-body-height window t)
              (scrollview--window-state-pixel-height state))
         (eql (scrollview--window-line-height window)
              (scrollview--window-state-line-height state))
         (eql scrollview--sign-cache-generation
              (scrollview--window-state-sign-generation state))
         (eql scrollview--face-generation
              (scrollview--window-state-face-generation state))
         (eql scrollview--bookmark-state-generation
              (scrollview--window-state-bookmark-generation state))
         (or (null (scrollview--window-state-slots state))
             (gethash window scrollview--window-overlays))
         (with-current-buffer buffer
           (and (eql (buffer-chars-modified-tick)
                     (scrollview--window-state-tick state))
                (eql (buffer-modified-tick)
                     (scrollview--window-state-mod-tick state))
                (eql (point-min)
                     (scrollview--window-state-point-min state))
                (eql (point-max)
                     (scrollview--window-state-point-max state))
                (eq scrollview-mode
                    (scrollview--window-state-mode state))
                (eq major-mode
                    (scrollview--window-state-major-mode state))
                (eq scrollview-area
                    (scrollview--window-state-area state))
                (eq scrollview-side
                    (scrollview--window-state-side state))
                (eq scrollview-visibility
                    (scrollview--window-state-visibility state))
                (eq scrollview-current-window-only
                    (scrollview--window-state-current-only state))
                (or (not scrollview-current-window-only)
                    (eq (eq window (selected-window))
                        (scrollview--window-state-selected-p state)))
                (eq scrollview-fallback-to-margin
                    (scrollview--window-state-fallback state))
                (eql scrollview-line-limit
                     (scrollview--window-state-line-limit state))
                (eql scrollview-byte-limit
                     (scrollview--window-state-byte-limit state))
                (eq scrollview-spell-checker
                    (scrollview--window-state-spell-checker state))
                (eq (scrollview--overlay-display-side)
                    (scrollview--window-state-display-side state))
                (eql scrollview--spell-state-generation
                     (scrollview--window-state-spell-generation state))
                (eql scrollview--diagnostic-state-generation
                     (scrollview--window-state-diagnostic-generation state))
                (eql scrollview--highlight-changes-state-generation
                     (scrollview--window-state-highlight-changes-generation state))
                (eql scrollview--symbol-overlay-state-generation
                     (scrollview--window-state-symbol-overlay-generation state))
                (eql scrollview--eglot-highlight-state-generation
                     (scrollview--window-state-eglot-generation state))
                (eql scrollview--vc-state-generation
                     (scrollview--window-state-vc-generation state))
                (or (null (scrollview--window-state-slots-candidates state))
                    (and (eq scrollview--sign-render-face-cache
                             (scrollview--window-state-slots-face-cache state))
                         (> (hash-table-count scrollview--sign-render-face-cache)
                            0))))))))

(defun scrollview--render-state-layout-valid-p (window)
  "Return non-nil when WINDOW's dynamic layout checks still permit reuse."
  (let ((state (gethash window scrollview--window-render-state)))
    (with-current-buffer (window-buffer window)
      (and (not (scrollview--excluded-mode-p))
           (scrollview--display-area-available-p window)
           (or (not (and state (scrollview--window-state-slots state)
                         (scrollview--margin-area-p)))
               (let ((margins (window-margins window)))
                 (> (or (if (eq scrollview-side 'left)
                            (car margins)
                          (cdr margins))
                        0)
                    0)))
           (or (eq window scrollview--layout-checked-window)
               (and (not (scrollview--multiline-display-replacement-p window))
                    (or (scrollview--image-layout-definitely-clean-p)
                        (not (scrollview--tall-image-display-p window)))))))))

(defun scrollview--record-render-state (window &optional info slots)
  "Record WINDOW's current render inputs without allocating a signature list.
Keep INFO and SLOTS so throttled scrolls can reposition the current display."
  (when (window-live-p window)
    (let* ((buffer (window-buffer window))
           (state (or (gethash window scrollview--window-render-state)
                      (let ((new (scrollview--make-window-state)))
                        (puthash window new scrollview--window-render-state)
                        new))))
      (with-current-buffer buffer
        (setf (scrollview--window-state-buffer state) buffer
              (scrollview--window-state-tick state)
              (buffer-chars-modified-tick)
              (scrollview--window-state-mod-tick state)
              (buffer-modified-tick)
              (scrollview--window-state-point-min state) (point-min)
              (scrollview--window-state-point-max state) (point-max)
              (scrollview--window-state-start state) (window-start window)
              (scrollview--window-state-vscroll state) (window-vscroll window t)
              (scrollview--window-state-hscroll state) (window-hscroll window)
              (scrollview--window-state-pixel-width state)
              (window-body-width window t)
              (scrollview--window-state-pixel-height state)
              (window-body-height window t)
              (scrollview--window-state-line-height state)
              (scrollview--window-line-height window)
              (scrollview--window-state-mode state) scrollview-mode
              (scrollview--window-state-major-mode state) major-mode
              (scrollview--window-state-area state) scrollview-area
              (scrollview--window-state-side state) scrollview-side
              (scrollview--window-state-visibility state) scrollview-visibility
              (scrollview--window-state-current-only state)
              scrollview-current-window-only
              (scrollview--window-state-selected-p state)
              (eq window (selected-window))
              (scrollview--window-state-fallback state)
              scrollview-fallback-to-margin
              (scrollview--window-state-line-limit state) scrollview-line-limit
              (scrollview--window-state-byte-limit state) scrollview-byte-limit
              (scrollview--window-state-spell-checker state)
              scrollview-spell-checker
              (scrollview--window-state-display-side state)
              (scrollview--overlay-display-side)
              (scrollview--window-state-sign-generation state)
              scrollview--sign-cache-generation
              (scrollview--window-state-face-generation state)
              scrollview--face-generation
              (scrollview--window-state-spell-generation state)
              scrollview--spell-state-generation
              (scrollview--window-state-diagnostic-generation state)
              scrollview--diagnostic-state-generation
              (scrollview--window-state-highlight-changes-generation state)
              scrollview--highlight-changes-state-generation
              (scrollview--window-state-symbol-overlay-generation state)
              scrollview--symbol-overlay-state-generation
              (scrollview--window-state-eglot-generation state)
              scrollview--eglot-highlight-state-generation
              (scrollview--window-state-vc-generation state)
              scrollview--vc-state-generation
              (scrollview--window-state-bookmark-generation state)
              scrollview--bookmark-state-generation
              (scrollview--window-state-info state) info
              (scrollview--window-state-slots state) slots)))))

(defun scrollview--invalidate-render-state (&optional window)
  "Drop cached render signatures.
With WINDOW non-nil, only forget that one window."
  (if window
      (remhash window scrollview--window-render-state)
    (clrhash scrollview--window-render-state)))

(defun scrollview--refresh-window (window &optional state-checked)
  "Refresh scrollview overlays for WINDOW.
When STATE-CHECKED is non-nil, the caller already verified that WINDOW's
render state changed.  Sign items come from the token-keyed cache, which
self-invalidates when the buffer changes."
  (if (and (not state-checked)
           (scrollview--same-render-state-p window)
           (scrollview--render-state-layout-valid-p window))
      (when (with-current-buffer (window-buffer window) scrollview-mode)
        (puthash window t scrollview--managed-windows))
    (if (scrollview--window-eligible-p window)
        (let ((buffer (window-buffer window)))
          (puthash window t scrollview--managed-windows)
          ;; Ensure a per-window state exists before building slots and targets
          ;; so cold refreshes immediately populate row/slot/overlay caches.
          (let ((state (or (gethash window scrollview--window-render-state)
                           (let ((new (scrollview--make-window-state)))
                             (puthash window new scrollview--window-render-state)
                             new))))
            (with-current-buffer buffer
              (let* ((info (scrollview--fill-position-info window state))
                     (sign-items (scrollview--collect-sign-items-cached window))
                     (slots (and (scrollview--should-render-p info sign-items)
                                 (scrollview--build-slots window info sign-items))))
                (if slots
                    (progn
                      (scrollview--prepare-window-display-area window)
                      (unless (scrollview--fast-reposition-overlays
                               window state slots info)
                        (puthash window
                                 (scrollview--apply-overlay-targets
                                  window
                                  (scrollview--plan-overlay-targets-fast
                                   window slots info)
                                  slots)
                                 scrollview--window-overlays)))
                  (scrollview--delete-window-overlays window))
                (scrollview--record-render-state window info slots)))))
      (scrollview--delete-window-overlays window))))

(defun scrollview--reanchor-window-overlays (window)
  "Reposition WINDOW's cached display before redisplay, returning non-nil.
Leave the render signature unchanged so a pending throttled refresh still
updates the thumb and signs using the latest scroll position."
  (when-let* ((state (gethash window scrollview--window-render-state))
              (slots (scrollview--window-state-slots state))
              (info (scrollview--window-state-info state)))
    (when (and (scrollview--window-eligible-p window)
               (eq (window-buffer window) (scrollview--window-state-buffer state))
               (= (window-body-width window t)
                  (scrollview--window-state-pixel-width state))
               (= (window-body-height window t)
                  (scrollview--window-state-pixel-height state))
               (= (scrollview--window-line-height window)
                  (scrollview--window-state-line-height state)))
      (let ((scrollview--refreshing t)
            (inhibit-redisplay t))
        (with-current-buffer (window-buffer window)
          (unless (scrollview--fast-reposition-overlays
                   window state slots info)
            (puthash window
                     (scrollview--apply-overlay-targets
                      window
                      (scrollview--plan-overlay-targets-fast window slots info)
                      slots)
                     scrollview--window-overlays))))
      t)))

(defun scrollview--refresh-windows (windows)
  "Refresh WINDOWS with one shared preparation pass."
  (unless scrollview--refreshing
    (let ((scrollview--refreshing t)
          (inhibit-redisplay t))
      (scrollview--sync-faces)
      (scrollview--initialize-builtins)
      (scrollview--cleanup-dead-windows)
      (dolist (window windows)
        (when (window-live-p window)
          (scrollview--refresh-window window))))))

(defun scrollview--refresh-now (&optional window scroll)
  "Refresh scrollview overlays now.
When WINDOW is non-nil, refresh only that window.  When SCROLL is non-nil
this is a scroll-driven refresh, which skips the global setup work
\(face sync, builtin registration, dead-window cleanup) that does not
depend on scroll position and short-circuits when WINDOW's render
signature is unchanged from the previous refresh."
  (if (and scroll window)
      (unless scrollview--refreshing
        (let ((scrollview--refreshing t)
              (inhibit-redisplay t))
          (unless (scrollview--same-render-state-p window)
            (scrollview--refresh-window window t))))
    (scrollview--refresh-windows
     (if window (list window) (scrollview--relevant-windows)))))

;;;###autoload
(defun scrollview-refresh (&optional window)
  "Refresh scrollview overlays.
When WINDOW is non-nil, refresh only that window.  Interactively, refresh all
eligible windows."
  (interactive)
  ;; An explicit full refresh also discovers windows created before their
  ;; configuration event has been delivered.  Background flushes use the
  ;; registry directly and do not take this discovery path.
  (unless window
    (dolist (frame (frame-list)) (scrollview--discover-frame frame)))
  (scrollview--refresh-now window))


;;; Scheduling and hooks

(defun scrollview--flush-refresh ()
  "Run a pending debounced refresh."
  (let ((all scrollview--pending-all)
        (windows (hash-table-keys scrollview--pending-windows)))
    (when (timerp scrollview--refresh-timer) (cancel-timer scrollview--refresh-timer))
    ;; A refresh can schedule more work.  Do not erase those new requests.
    (setq scrollview--refresh-timer nil scrollview--pending-all nil)
    (clrhash scrollview--pending-windows)
    (if all
        (scrollview--refresh-now)
      (scrollview--refresh-windows
       (cl-remove-if-not #'scrollview--window-relevant-p windows)))))

(defun scrollview--schedule-refresh (&optional window)
  "Schedule a refresh for WINDOW, or all windows when WINDOW is nil."
  (if window
      (when (scrollview--window-relevant-p window)
        (puthash window t scrollview--managed-windows)
        (puthash window t scrollview--pending-windows))
    (when (scrollview--relevant-windows)
      (setq scrollview--pending-all t)))
  (when (and (or scrollview--pending-all
                 (> (hash-table-count scrollview--pending-windows) 0))
             (not (timerp scrollview--refresh-timer)))
    (setq scrollview--refresh-timer
          (run-with-idle-timer scrollview-refresh-delay nil
                               #'scrollview--flush-refresh))))

(defun scrollview--schedule-frame-refresh (frame)
  "Queue only relevant windows on the live FRAME."
  (when (frame-live-p frame)
    (scrollview--discover-frame frame)
    (scrollview--cleanup-dead-windows)
    (dolist (window (scrollview--relevant-windows frame))
      (scrollview--schedule-refresh window))))

(defun scrollview--schedule-buffer-refresh (&optional buffer)
  "Schedule a refresh for windows showing BUFFER."
  (let ((target (or buffer (current-buffer))))
    (dolist (window (get-buffer-window-list target nil t))
      (scrollview--schedule-refresh window))
    (when (buffer-live-p target)
      (with-current-buffer target
        (setq scrollview--buffer-refresh-timer scrollview--refresh-timer)))))

(defun scrollview--flush-scroll-refresh (window)
  "Run WINDOW's throttled scroll refresh using its latest state."
  (remhash window scrollview--scroll-refresh-timers)
  (when (window-live-p window)
    (scrollview--refresh-now window 'scroll)))

(defun scrollview--schedule-scroll-refresh (window)
  "Ensure WINDOW has at most one pending throttled scroll refresh."
  (unless (timerp (gethash window scrollview--scroll-refresh-timers))
    (puthash window
             (run-with-timer scrollview-update-interval nil
                             #'scrollview--flush-scroll-refresh window)
             scrollview--scroll-refresh-timers)))

(defun scrollview--after-window-scroll (window _start)
  "Refresh WINDOW immediately after it scrolls.
Always reposition indicators synchronously so they cannot ride along with
the text before a throttled refresh corrects them.  When throttling, reuse
the last rendered slots until the timer updates the thumb and signs.

Performance: `window-scroll-functions' fires on every redisplay step during
scrolling, so this delegates to `scrollview--refresh-now' with SCROLL
non-nil, which skips the global setup work and short-circuits when nothing
relevant has changed since the last refresh."
  (unless (or scrollview--refreshing
              (scrollview--multiline-display-replacement-p window)
              (scrollview--tall-image-display-p window))
    (let ((scrollview--layout-checked-window window))
      (if (> scrollview-update-interval 0)
          (progn
            (unless (scrollview--reanchor-window-overlays window)
              (scrollview--refresh-now window 'scroll))
            (scrollview--schedule-scroll-refresh window))
        (scrollview--refresh-now window 'scroll)))))

(defun scrollview--after-change (start end old-length)
  "Refresh windows showing the current buffer after buffer changes."
  (scrollview--update-line-count-after-change start end old-length)
  (when (> (hash-table-count scrollview--window-sign-cache) 0)
    (scrollview--invalidate-buffer-sign-cache))
  (unless (and (timerp scrollview--refresh-timer)
               (eq scrollview--buffer-refresh-timer scrollview--refresh-timer)
               (or scrollview--pending-all
                   (> (hash-table-count scrollview--pending-windows) 0)))
    (scrollview--schedule-buffer-refresh)))

(defun scrollview--window-configuration-change ()
  "Refresh after window configuration changes."
  (scrollview--schedule-frame-refresh (selected-frame)))

(defun scrollview--window-size-change (frame)
  "Refresh after window size changes."
  (scrollview--schedule-frame-refresh frame))

(defun scrollview--selection-sensitive-p (window)
  "Return non-nil if WINDOW's display depends on window selection."
  (and (window-live-p window)
       (buffer-local-value 'scrollview-current-window-only (window-buffer window))))

(defun scrollview--focus-change ()
  "Update selection-dependent displays, including changes between frames."
  (let ((window (selected-window)))
    (unless (eq window scrollview--last-selected-window)
      (let ((old scrollview--last-selected-window))
        (setq scrollview--last-selected-window window)
        ;; A highlight may have been removed before the selection event.
        ;; Check that data directly; do not invalidate unrelated sign caches.
        (dolist (buffer (delete-dups
                        (delq nil (list (and (window-live-p old) (window-buffer old))
                                        (window-buffer window)))))
          (with-current-buffer buffer
            (scrollview--after-eglot-post-command)))
        (when (scrollview--selection-sensitive-p old)
          (scrollview--schedule-refresh old))
        (when (scrollview--selection-sensitive-p window)
          (scrollview--schedule-refresh window))))))

(defun scrollview--selection-change (frame)
  "Handle selection changes on the selected FRAME."
  (when (eq frame (selected-frame))
    (scrollview--focus-change)))

(defun scrollview--eglot-highlight-buffers ()
  "Return buffers owning live Eglot highlight overlays."
  (let (buffers)
    (when (and (boundp 'eglot--highlights) (listp eglot--highlights))
      (dolist (overlay eglot--highlights)
        (when-let* ((buffer (and (overlayp overlay) (overlay-buffer overlay))))
          (cl-pushnew buffer buffers :test #'eq))))
    buffers))

(defun scrollview--eglot-request (original server method params &rest args)
  "Observe completed highlight replies, notifying old and new owner buffers."
  (let ((callback (plist-get args :success-fn)))
    (if (not (and (eq method :textDocument/documentHighlight) callback
                  (> (hash-table-count scrollview--enabled-buffers) 0)))
        (apply original server method params args)
      (apply original server method params
             (plist-put
              (copy-sequence args) :success-fn
              (lambda (&rest reply)
                ;; A pending response may outlive a package unload.
                (if (not (fboundp 'scrollview--eglot-highlight-buffers))
                    (apply callback reply)
                  (let ((buffers (scrollview--eglot-highlight-buffers)))
                    (prog1 (apply callback reply)
                      (dolist (buffer (delete-dups
                                       (append buffers (scrollview--eglot-highlight-buffers))))
                        (when (and (buffer-live-p buffer)
                                   (gethash buffer scrollview--enabled-buffers))
                          (with-current-buffer buffer
                            (scrollview--after-eglot-post-command)))))))))))))

(defun scrollview--maybe-integrate-eglot (&optional _file)
  "Install reply notifications if this Eglot version exposes its request API."
  (when (and scrollview--global-hooks-installed (fboundp 'eglot--async-request)
             (not (advice-member-p #'scrollview--eglot-request 'eglot--async-request)))
    (advice-add 'eglot--async-request :around #'scrollview--eglot-request)))

(defun scrollview--install-global-hooks ()
  "Install global hooks used by scrollview."
  (unless scrollview--global-hooks-installed
    (setq scrollview--global-hooks-installed t)
    (setq scrollview--last-selected-window (selected-window))
    (remove-hook 'post-command-hook 'scrollview--post-command)
    (add-hook 'window-configuration-change-hook
              #'scrollview--window-configuration-change)
    (add-hook 'window-size-change-functions
              #'scrollview--window-size-change)
    (add-hook 'window-selection-change-functions #'scrollview--selection-change)
    (add-function :after after-focus-change-function #'scrollview--focus-change)
    (add-hook 'after-load-functions #'scrollview--maybe-integrate-eglot)
    (scrollview--maybe-integrate-eglot)
    (add-hook 'clone-indirect-buffer-hook #'scrollview--register-clone)))

(defun scrollview--register-buffer ()
  "Register the current buffer and acquire shared event hooks."
  (puthash (current-buffer) t scrollview--enabled-buffers)
  (dolist (window (get-buffer-window-list (current-buffer) nil t))
    (scrollview--remember-window window))
  (add-hook 'kill-buffer-hook #'scrollview--release-buffer nil t)
  (add-hook 'change-major-mode-hook #'scrollview--release-buffer nil t)
  (scrollview--install-global-hooks))

(defun scrollview--register-clone ()
  "Register an indirect buffer that inherited an enabled local mode."
  (when scrollview-mode (scrollview--register-buffer)))

(defun scrollview--release-buffer ()
  "Release resources when disabling, killing or changing the buffer's mode."
  (setq scrollview--buffer-refresh-timer nil)
  (remhash (current-buffer) scrollview--enabled-buffers)
  (scrollview--delete-buffer-overlays)
  (dolist (window (hash-table-keys scrollview--pending-windows))
    (when (or (not (window-live-p window))
              (eq (window-buffer window) (current-buffer)))
      (remhash window scrollview--pending-windows)
      (scrollview--delete-window-overlays window)))
  (scrollview--maybe-uninstall-global-hooks))

(defun scrollview--maybe-uninstall-global-hooks ()
  "Release shared hooks and queued work after the last registered buffer."
  (when (zerop (hash-table-count scrollview--enabled-buffers))
    (remove-hook 'window-configuration-change-hook #'scrollview--window-configuration-change)
    (remove-hook 'window-size-change-functions #'scrollview--window-size-change)
    (remove-hook 'window-selection-change-functions #'scrollview--selection-change)
    (remove-hook 'post-command-hook 'scrollview--post-command)
    (remove-function after-focus-change-function #'scrollview--focus-change)
    (remove-hook 'after-load-functions #'scrollview--maybe-integrate-eglot)
    (when (fboundp 'eglot--async-request)
      (advice-remove 'eglot--async-request #'scrollview--eglot-request))
    (remove-hook 'clone-indirect-buffer-hook #'scrollview--register-clone)
    (when (timerp scrollview--refresh-timer) (cancel-timer scrollview--refresh-timer))
    (maphash (lambda (_window timer) (when (timerp timer) (cancel-timer timer)))
             scrollview--scroll-refresh-timers)
    (clrhash scrollview--scroll-refresh-timers)
    (dolist (window (scrollview--relevant-windows))
      (scrollview--delete-window-overlays window))
    (clrhash scrollview--pending-windows)
    (clrhash scrollview--managed-windows)
    (setq scrollview--refresh-timer nil scrollview--pending-all nil
          scrollview--global-hooks-installed nil scrollview--last-selected-window nil)))


;;; Mouse navigation

;;;###autoload
(defun scrollview-click (event)
  "Jump to the scrollview position clicked by mouse EVENT."
  (interactive "e")
  (let* ((position (event-start event))
         (window (posn-window position))
         (area (posn-area position)))
    (if (and (window-live-p window)
             (eq area (with-current-buffer (window-buffer window)
                        (scrollview--overlay-display-side))))
        (with-current-buffer (window-buffer window)
          (let* ((row (when-let* ((row (cdr-safe (posn-col-row position))))
                        (and (numberp row) (max 0 (truncate row)))))
                 (overlay
                  (and row
                       (cl-find-if
                        (lambda (overlay)
                          (eql row (overlay-get overlay 'scrollview-row)))
                        (gethash window scrollview--window-overlays))))
                 (type (and overlay
                            (overlay-get overlay 'scrollview-target-type)))
                 (line (or (and (eq type 'sign)
                                (overlay-get overlay
                                             'scrollview-target-line))
                           (when (and row
                                      (scrollview--window-eligible-p window))
                             (let* ((info (scrollview--position-info window))
                                    (sign-items
                                     (scrollview--collect-sign-items-cached
                                      window)))
                               (when (scrollview--should-render-p info sign-items)
                                 (scrollview--row-to-line
                                  row
                                  (or (plist-get info :track-lines)
                                      (plist-get info :window-lines))
                                  (plist-get info :buffer-lines))))))))
            (if line
                (progn
                  (select-window window)
                  (setq line (min (scrollview--line-count) (max 1 line)))
                  (goto-char (point-min))
                  (forward-line (1- line))
                  (unless (eq type 'sign)
                    (set-window-start window (point) t)))
              (mouse-set-point event))))
      (mouse-set-point event))))

;;; Navigation and legend

(defun scrollview--visible-sign-lines (&optional groups window)
  "Return sorted visible sign lines for GROUPS in WINDOW."
  (let ((window (or window (selected-window)))
        lines)
    (when (scrollview--window-eligible-p window)
      (dolist (item (scrollview--collect-sign-items window groups))
        (push (car item) lines)))
    (scrollview--dedupe-sorted-lines lines)))

(defun scrollview--goto-sign-line (location &optional count groups)
  "Move point to a sign line.
LOCATION is one of `next', `prev', `first', or `last'."
  (let* ((count (or count 1))
         (lines (scrollview--visible-sign-lines groups))
         (current (line-number-at-pos nil t)))
    (unless lines
      (user-error "No scrollview signs are visible"))
    (let ((target
           (pcase location
             ('first (car lines))
             ('last (car (last lines)))
             ('next
              (let ((tail lines)
                    (remaining count)
                    found)
                (while (and tail (not found))
                  (let ((line (car tail)))
                    (when (> line current)
                      (setq remaining (1- remaining))
                      (when (<= remaining 0)
                        (setq found line))))
                  (setq tail (cdr tail)))
                (or found (user-error "No next scrollview sign"))))
             ('prev
              (let ((tail lines)
                    before)
                (while (and tail (< (car tail) current))
                  (push (car tail) before)
                  (setq tail (cdr tail)))
                (or (nth (1- count) before)
                    (user-error "No previous scrollview sign")))))))
      (goto-char (point-min))
      (forward-line (1- target)))))

;;;###autoload
(defun scrollview-next (&optional count groups)
  "Move to the COUNT-th next visible sign line.
When GROUPS is non-nil, only those sign groups are considered."
  (interactive "p")
  (scrollview--goto-sign-line 'next count groups))

;;;###autoload
(defun scrollview-prev (&optional count groups)
  "Move to the COUNT-th previous visible sign line.
When GROUPS is non-nil, only those sign groups are considered."
  (interactive "p")
  (scrollview--goto-sign-line 'prev count groups))

;;;###autoload
(defun scrollview-first (&optional groups)
  "Move to the first visible sign line.
When GROUPS is non-nil, only those sign groups are considered."
  (interactive)
  (scrollview--goto-sign-line 'first 1 groups))

;;;###autoload
(defun scrollview-last (&optional groups)
  "Move to the last visible sign line.
When GROUPS is non-nil, only those sign groups are considered."
  (interactive)
  (scrollview--goto-sign-line 'last 1 groups))

;;;###autoload
(defun scrollview-legend ()
  "Show a legend for registered scrollview signs."
  (interactive)
  (scrollview--initialize-builtins)
  (with-help-window "*scrollview legend*"
    (princ "scrollview\n\n")
    (princ (format "%-14s %-12s %-8s %-24s %s\n"
                   "group" "variant" "priority" "face" "state"))
    (princ (make-string 74 ?-))
    (princ "\n")
    (maphash
     (lambda (_id spec)
       (princ
        (format "%-14s %-12s %-8d %-24s %s\n"
                (scrollview--sign-spec-group spec)
                (or (scrollview--sign-spec-variant spec) "")
                (scrollview--sign-spec-priority spec)
                (scrollview--sign-spec-face spec)
                (if (scrollview-sign-group-active-p
                     (scrollview--sign-spec-group spec))
                    "enabled"
                  "disabled"))))
     scrollview--sign-specs)))

(provide 'scrollview-core)

;;; scrollview-core.el ends here
