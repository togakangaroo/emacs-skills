;;; pr-review-mode.el --- Send review comments from a PR code-review org document -*- lexical-binding: t; -*-

;;; Commentary:

;; A minor mode for the org documents that pr_code_review_org.py writes under
;; .reviews/.  It turns on by itself for files named
;; .reviews/pr-<n>-code-changes.org; elsewhere, use M-x pr-review-mode.
;;
;; Write an outgoing comment as a special block:
;;
;;   #+begin_outgoing-pr-comment :line 42
;;   Consider a timeout here.
;;   #+end_outgoing-pr-comment
;;
;; With :line, the comment goes on that line of the file whose heading it is
;; under.  Optional arguments: :side LEFT for a line the PR deletes (the line
;; number is then from the base version), :start-line for a range, and :path
;; to name another file.
;;
;; Without :line, the comment covers the lines of the diff block just before
;; it in the same heading.  With neither :line nor a diff block before it, it
;; is a comment on the whole file.
;;
;; `pr-review-send-comments' adds every outgoing block to your pending review,
;; creating the review if needed, removes the sent blocks, and rebuilds the
;; document so the comments come back as quotes.  A pending review is visible
;; only to you.  `pr-review-submit' submits it, which makes it public.

;;; Code:

(require 'org)
(require 'org-element)
(require 'ob-core)
(require 'seq)
(require 'subr-x)

(defgroup pr-review nil
  "Review GitHub pull requests from org documents."
  :group 'org)

(defcustom pr-review-gh-program "gh"
  "The GitHub CLI program."
  :type 'string)

(defcustom pr-review-uv-program "uv"
  "The uv program, used to rerun the document script."
  :type 'string)

(defconst pr-review-script
  (expand-file-name "pr_code_review_org.py"
                    (file-name-directory (or load-file-name buffer-file-name)))
  "The script that builds review documents.")

(defconst pr-review-block-type "outgoing-pr-comment"
  "The special block type of an outgoing comment.")

(defconst pr-review-file-regexp "/\\.reviews/pr-[0-9]+-code-changes\\.org\\'"
  "File names that turn on `pr-review-mode'.")

(defconst pr-review-events
  '(("Comment" . "COMMENT")
    ("Approve" . "APPROVE")
    ("Request changes" . "REQUEST_CHANGES"))
  "Review events offered by `pr-review-submit'.")

;;;; GitHub

(defconst pr-review--state-query
  "query($pr: ID!) {
  viewer { login }
  node(id: $pr) {
    ... on PullRequest {
      number
      headRefOid
      reviews(states: PENDING, first: 10) { nodes { id author { login } } }
    }
  }
}")

(defconst pr-review--create-mutation
  "mutation($pr: ID!, $commit: GitObjectID, $event: PullRequestReviewEvent, $body: String) {
  addPullRequestReview(input: {pullRequestId: $pr, commitOID: $commit, event: $event, body: $body}) {
    pullRequestReview { id url state }
  }
}")

(defconst pr-review--thread-mutation
  "mutation($review: ID!, $path: String!, $body: String!, $line: Int, $side: DiffSide,
          $startLine: Int, $startSide: DiffSide, $subjectType: PullRequestReviewThreadSubjectType) {
  addPullRequestReviewThread(input: {pullRequestReviewId: $review, path: $path, body: $body,
                                     line: $line, side: $side, startLine: $startLine,
                                     startSide: $startSide, subjectType: $subjectType}) {
    thread { id }
  }
}")

(defconst pr-review--submit-mutation
  "mutation($review: ID!, $event: PullRequestReviewEvent!, $body: String) {
  submitPullRequestReview(input: {pullRequestReviewId: $review, event: $event, body: $body}) {
    pullRequestReview { url state }
  }
}")

(defun pr-review--gh (&rest args)
  "Run gh with ARGS in this buffer's directory and return its output.
Signal an error with gh's output when it fails."
  (let ((program (or (executable-find pr-review-gh-program)
                     (user-error "Cannot find %s; set `pr-review-gh-program'"
                                 pr-review-gh-program)))
        (stderr (make-temp-file "pr-review-gh")))
    (unwind-protect
        (with-temp-buffer
          (let ((status (apply #'call-process program nil (list t stderr) nil args)))
            (unless (eql status 0)
              (error "gh %s failed: %s %s" (car args)
                     (with-temp-buffer
                       (insert-file-contents stderr)
                       (string-trim (buffer-string)))
                     (string-trim (buffer-string))))
            (buffer-string)))
      (delete-file stderr))))

(defun pr-review--graphql (query &rest variables)
  "Run the GraphQL QUERY with VARIABLES and return its data.
VARIABLES is a plist such as (:pr ID :line 42).  Integers are sent as
numbers, other values as strings, and nil values are left out."
  (let ((args (list "api" "graphql" "-f" (concat "query=" query))))
    (while variables
      (let ((name (substring (symbol-name (pop variables)) 1))
            (value (pop variables)))
        (when value
          ;; -F would read a value starting with @ as a file, so only integers use it.
          (setq args (append args (list (if (integerp value) "-F" "-f")
                                        (format "%s=%s" name value)))))))
    (let ((reply (json-parse-string (apply #'pr-review--gh args)
                                    :object-type 'alist :null-object nil)))
      (when-let* ((errors (alist-get 'errors reply)))
        (error "GitHub: %s" (mapconcat (lambda (e) (alist-get 'message e)) errors "; ")))
      (alist-get 'data reply))))

;;;; Document

(defun pr-review--property (name)
  "Return the value of the document's #+property: NAME line, or nil."
  (let ((case-fold-search t))
    (seq-some (lambda (value)
                (and (string-match (concat "\\`" (regexp-quote name) "[ \t]+\\(.+\\)\\'") value)
                     (string-trim (match-string 1 value))))
              (cdar (org-collect-keywords '("PROPERTY"))))))

(defun pr-review--number ()
  "Return the PR number this document reviews."
  (or (pr-review--property "PR_NUMBER")
      (user-error "No PR_NUMBER property; rebuild this document with the current script")))

(defun pr-review--node-id ()
  "Return the GraphQL id of the PR this document reviews."
  (or (pr-review--property "PR_NODE_ID")
      (string-trim (pr-review--gh "pr" "view" (pr-review--number) "--json" "id" "--jq" ".id"))))

(defun pr-review--int (value)
  "Return VALUE as an integer, or nil when it is not one."
  (cond ((integerp value) value)
        ((and (stringp value) (string-match-p "\\`[0-9]+\\'" (string-trim value)))
         (string-to-number value))))

(defun pr-review--outgoing-blocks ()
  "Return the outgoing comment blocks in this buffer, in buffer order."
  (org-element-map (org-element-parse-buffer) 'special-block
    (lambda (block)
      (and (string= (org-element-property :type block) pr-review-block-type) block))))

(defun pr-review--preceding-diff-args (pos)
  "Return the header arguments of the src block before POS.
Only a block in the same heading counts.  Return nil when there is none."
  (save-excursion
    (goto-char pos)
    (let ((bound (save-excursion
                   (if (org-before-first-heading-p)
                       (point-min)
                     (org-back-to-heading t)
                     (point))))
          (case-fold-search t))
      (when (re-search-backward "^[ \t]*#\\+begin_src\\b" bound t)
        (let ((src (org-element-at-point)))
          (when (eq (org-element-type src) 'src-block)
            (org-babel-parse-header-arguments
             (or (org-element-property :parameters src) ""))))))))

(defun pr-review--resolve (block)
  "Return a plist of where BLOCK's comment goes and what it says.
The plist holds the GraphQL variables for `addPullRequestReviewThread'
plus :where, a description.  Signal a `user-error' when it can't be placed."
  (let* ((begin (org-element-property :begin block))
         (at (format "comment block at line %d" (line-number-at-pos begin)))
         (args (org-babel-parse-header-arguments
                (or (org-element-property :parameters block) "")))
         (start (org-element-property :contents-begin block))
         (body (if start
                   (string-trim (org-unescape-code-in-string
                                 (buffer-substring-no-properties
                                  start (org-element-property :contents-end block))))
                 ""))
         (path (or (alist-get :path args) (org-entry-get begin "PR_PATH" t))))
    (when (string-empty-p body)
      (user-error "The %s is empty" at))
    (unless path
      (user-error "The %s isn't under a file heading; give it a :path" at))
    (if-let* ((raw (assq :line args)))
        (let ((line (or (pr-review--int (cdr raw))
                        (user-error "The %s has :line %S, which isn't a line number; use :key value pairs only"
                                    at (cdr raw))))
              (start-line (pr-review--int (alist-get :start-line args)))
              (side (upcase (format "%s" (or (alist-get :side args) "RIGHT")))))
          (pr-review--placement path body line side start-line))
      (let ((diff (pr-review--preceding-diff-args begin)))
        (cond
         ((null diff)
          (list :path path :body body :subjectType "FILE" :where (format "%s (whole file)" path)))
         ((pr-review--int (alist-get :pr-line diff))
          (pr-review--placement path body
                                (pr-review--int (alist-get :pr-line diff))
                                (format "%s" (or (alist-get :pr-side diff) "RIGHT"))
                                (pr-review--int (alist-get :pr-start-line diff))))
         (t (user-error "The diff block before the %s has no :pr-line; rebuild the document or give the comment a :line"
                        at)))))))

(defun pr-review--placement (path body line side start-line)
  "Return the thread variables for a comment with BODY on LINE of PATH.
SIDE is RIGHT or LEFT.  START-LINE, when before LINE, makes it a range."
  (let ((range (and start-line (< start-line line))))
    (list :path path :body body :line line :side side
          :startLine (and range start-line) :startSide (and range side)
          :where (format "%s:%s%s" path (if range (format "%d-" start-line) "") line))))

(defun pr-review--without (key plist)
  "Return a copy of PLIST without KEY."
  (let (out)
    (while plist
      (let ((k (pop plist)) (v (pop plist)))
        (unless (eq k key)
          (setq out (append out (list k v))))))
    out))

(defun pr-review--pending-review (state)
  "Return the id of the viewer's pending review in STATE, or nil."
  (let ((me (alist-get 'login (alist-get 'viewer state))))
    (seq-some (lambda (review)
                (and (equal (alist-get 'login (alist-get 'author review)) me)
                     (alist-get 'id review)))
              (alist-get 'nodes (alist-get 'reviews (alist-get 'node state))))))

(defun pr-review--check-head (state)
  "Ask before going on when the PR head in STATE has moved.
It has moved when it differs from the head the document was built at."
  (let ((head (alist-get 'headRefOid (alist-get 'node state)))
        (built (pr-review--property "PR_HEAD_SHA")))
    (when (and head built (not (equal head built))
               (not (y-or-n-p (format "The PR head is now %s but this document was built at %s, so line numbers may be off. Go on? "
                                      (substring head 0 12) (substring built 0 (min 12 (length built)))))))
      (user-error "Cancelled; `pr-review-refresh' rebuilds the document at the new head"))))

;;;; Commands

(defun pr-review-insert-outgoing (line)
  "Insert an outgoing comment block after the element at point.
With a prefix argument, prompt for the LINE it comments on.  Without one,
it comments on the diff block before it."
  (interactive (list (and current-prefix-arg (read-number "Line: "))))
  (let ((element (org-element-at-point)))
    (when (memq (org-element-type element) '(src-block quote-block special-block))
      (goto-char (org-element-property :end element))))
  (unless (bolp)
    (end-of-line)
    (newline))
  (insert (format "#+begin_%s%s\n\n#+end_%s\n\n"
                  pr-review-block-type (if line (format " :line %d" line) "") pr-review-block-type))
  (forward-line -3))

(defvar-local pr-review--edit-target nil
  "Where the comment in this edit buffer goes.
A plist of :origin, the marker to return to; :insert, the marker to
insert the block at; :window, the review window; :params, the block's
header arguments; and :where, a description.")

(defun pr-review--diff-line-at-point (src)
  "Return (LINE . SIDE) for the diff line at point in the src block SRC.
Return nil when point is on the block's begin or end line."
  (let ((args (org-babel-parse-header-arguments
               (or (org-element-property :parameters src) "")))
        (target (line-beginning-position)))
    (unless (or (assq :pr-new-start args) (assq :pr-old-start args))
      (user-error "This diff block has no :pr-new-start or :pr-old-start; rebuild the document"))
    (save-excursion
      (goto-char (org-element-property :begin src))
      (forward-line 1)
      (let ((new (pr-review--int (alist-get :pr-new-start args)))
            (old (pr-review--int (alist-get :pr-old-start args)))
            found)
        (while (and (not found) (<= (point) target)
                    (not (looking-at-p "^[ \t]*#\\+end_src")))
          (let ((here (= (point) target))
                (kind (char-after)))
            (cond
             ((eq kind ?\\))
             ((eq kind ?-)
              (when here (setq found (cons old "LEFT")))
              (setq old (and old (1+ old))))
             (t
              (when here (setq found (cons new "RIGHT")))
              (setq new (and new (1+ new)))
              (unless (eq kind ?+)
                (setq old (and old (1+ old)))))))
          (forward-line 1))
        found))))

(defun pr-review--comment-target ()
  "Return where a comment written at point goes, as a plist.
In a diff block, the comment goes after the block, on the diff line at
point.  In a quote or other block, it goes after that block and covers
the diff block above.  Elsewhere it goes at point, on the diff block above."
  (let* ((element (org-element-at-point))
         (type (org-element-type element))
         (path (org-entry-get nil "PR_PATH" t)))
    (unless path
      (user-error "Point isn't under a file heading"))
    (cond
     ((eq type 'src-block)
      (let ((line (pr-review--diff-line-at-point element)))
        (list :insert (org-element-property :end element)
              :params (cond ((null line) "")
                            ((equal (cdr line) "LEFT") (format " :line %d :side LEFT" (car line)))
                            (t (format " :line %d" (car line))))
              :where (if line
                         (format "%s:%d%s" path (car line)
                                 (if (equal (cdr line) "LEFT") " (deleted line)" ""))
                       (format "%s, the diff block at point" path)))))
     ((memq type '(quote-block special-block))
      (list :insert (org-element-property :end element) :params ""
            :where (format "%s, the diff block above" path)))
     (t
      (list :insert (save-excursion
                      (beginning-of-line)
                      (unless (looking-at-p "[ \t]*$")
                        (forward-line 1))
                      (point))
            :params ""
            :where (format "%s, the diff block above" path))))))

(defun pr-review-comment ()
  "Write an outgoing comment in a separate buffer.
In a diff block, the comment is on the diff line at point and goes after
the block.  Elsewhere it goes at point and covers the diff block above.
In the edit buffer, \\<pr-review-comment-edit-mode-map>\\[pr-review-comment-finish] \
adds the block and \\[pr-review-comment-abort] cancels.
Afterwards, `avy-pop-mark' returns to where you were."
  (interactive)
  (let* ((target (pr-review--comment-target))
         (origin (point-marker))
         (insert (save-excursion
                   (goto-char (plist-get target :insert))
                   (point-marker)))
         (window (selected-window))
         (buffer (generate-new-buffer "*pr-review comment*")))
    (with-current-buffer buffer
      (cond ((fboundp 'gfm-mode) (gfm-mode))
            ((fboundp 'markdown-mode) (markdown-mode))
            (t (text-mode)))
      (pr-review-comment-edit-mode 1)
      (setq pr-review--edit-target
            (list :origin origin :insert insert :window window
                  :params (plist-get target :params) :where (plist-get target :where)))
      (setq header-line-format
            (substitute-command-keys
             (format "Comment on %s.  \\<pr-review-comment-edit-mode-map>\\[pr-review-comment-finish] adds it, \\[pr-review-comment-abort] cancels"
                     (plist-get target :where)))))
    (pop-to-buffer buffer)))

(defun pr-review--close-edit-buffer ()
  "Kill the current edit buffer, restoring the window that showed it."
  (if-let* ((window (get-buffer-window (current-buffer))))
      (quit-window t window)
    (kill-buffer (current-buffer))))

(defun pr-review-comment-finish ()
  "Add this buffer's text as an outgoing comment block in the review."
  (interactive)
  (let* ((target pr-review--edit-target)
         (text (string-trim (buffer-string)))
         (insert (plist-get target :insert))
         (review (marker-buffer insert)))
    (when (string-empty-p text)
      (user-error "The comment is empty; %s cancels"
                  (substitute-command-keys "\\[pr-review-comment-abort]")))
    (unless (buffer-live-p review)
      (user-error "The review buffer is gone"))
    (pr-review--close-edit-buffer)
    (let ((window (plist-get target :window)))
      (if (and (window-live-p window) (eq (window-buffer window) review))
          (select-window window)
        (pop-to-buffer review)))
    ;; Record where we were, so `avy-pop-mark' comes back here.
    (goto-char (plist-get target :origin))
    (if (fboundp 'avy-push-mark)
        (avy-push-mark)
      (push-mark))
    (goto-char insert)
    (insert (format "#+begin_%s%s\n%s\n#+end_%s\n\n"
                    pr-review-block-type (plist-get target :params)
                    (org-escape-code-in-string text) pr-review-block-type))
    (goto-char insert)
    (set-marker insert nil)
    (set-marker (plist-get target :origin) nil)
    (message "Added an outgoing comment on %s; %s sends it"
             (plist-get target :where)
             (substitute-command-keys "\\[pr-review-send-comments]"))))

(defun pr-review-comment-abort ()
  "Discard this comment and close its buffer."
  (interactive)
  (let ((target pr-review--edit-target))
    (pr-review--close-edit-buffer)
    (set-marker (plist-get target :insert) nil)
    (set-marker (plist-get target :origin) nil)
    (message "Comment discarded")))

(defvar-keymap pr-review-comment-edit-mode-map
  :doc "Keymap for `pr-review-comment-edit-mode'."
  "C-c C-c" #'pr-review-comment-finish
  "C-c C-k" #'pr-review-comment-abort)

(define-minor-mode pr-review-comment-edit-mode
  "Minor mode for the buffer where `pr-review-comment' takes a comment."
  :lighter " PR-Comment"
  :keymap pr-review-comment-edit-mode-map)

(defun pr-review-send-comments ()
  "Add each outgoing comment block to your pending review, then refresh.
The pending review is created if you don't have one.  It stays visible
only to you until `pr-review-submit'.  Sent blocks are removed; after
the refresh they come back as quotes marked pending."
  (interactive)
  (let* ((blocks (or (pr-review--outgoing-blocks)
                     (user-error "No %s blocks in this buffer" pr-review-block-type)))
         ;; Resolve every block before sending any, so a bad one stops the whole batch.
         (comments (mapcar (lambda (block)
                             (list (pr-review--resolve block)
                                   (copy-marker (org-element-property :begin block))
                                   (copy-marker (org-element-property :end block))))
                           blocks))
         (number (pr-review--number)))
    (unless (y-or-n-p (format "Add %d comment(s) to your pending review on PR #%s?\n%s\n"
                              (length comments) number
                              (mapconcat (lambda (c) (concat "  " (plist-get (car c) :where)))
                                         comments "\n")))
      (user-error "Cancelled"))
    (let* ((pr (pr-review--node-id))
           (state (pr-review--graphql pr-review--state-query :pr pr))
           (review (progn
                     (pr-review--check-head state)
                     (or (pr-review--pending-review state)
                         (alist-get 'id (alist-get 'pullRequestReview
                                                   (alist-get 'addPullRequestReview
                                                              (pr-review--graphql pr-review--create-mutation
                                                                                  :pr pr
                                                                                  :commit (pr-review--property "PR_HEAD_SHA"))))))))
           (sent 0))
      (condition-case err
          (dolist (comment comments)
            (let ((vars (car comment)))
              (apply #'pr-review--graphql pr-review--thread-mutation :review review
                     (pr-review--without :where vars))
              (delete-region (nth 1 comment) (nth 2 comment))
              (setq sent (1+ sent))))
        (error
         (save-buffer)
         (user-error "Sent %d of %d comment(s); %s failed: %s. The unsent blocks are still in the buffer"
                     sent (length comments)
                     (plist-get (car (nth sent comments)) :where)
                     (error-message-string err))))
      (save-buffer)
      (message "Added %d comment(s) to your pending review on PR #%s; refreshing" sent number)
      (pr-review-refresh))))

(defun pr-review-submit (event body)
  "Submit your pending review on this PR as EVENT, with an optional BODY.
EVENT is COMMENT, APPROVE or REQUEST_CHANGES.  Without a pending review,
this submits a review with only BODY.  The review becomes public."
  (interactive
   (list (cdr (assoc (completing-read "Submit review as: " pr-review-events nil t)
                     pr-review-events))
         (read-string "Review summary (optional): ")))
  (let ((unsent (length (pr-review--outgoing-blocks)))
        (number (pr-review--number))
        (body (unless (string-empty-p (string-trim body)) body)))
    (when (and (> unsent 0)
               (not (yes-or-no-p (format "%d outgoing comment(s) aren't sent and won't be in this review. Submit anyway? "
                                         unsent))))
      (user-error "Cancelled; `pr-review-send-comments' adds them first"))
    (unless (yes-or-no-p (format "Submit your review on PR #%s as %s? Everyone on the PR will see it. "
                                 number event))
      (user-error "Cancelled"))
    (let* ((pr (pr-review--node-id))
           (state (pr-review--graphql pr-review--state-query :pr pr))
           (pending (pr-review--pending-review state))
           (result (if pending
                       (alist-get 'submitPullRequestReview
                                  (pr-review--graphql pr-review--submit-mutation
                                                      :review pending :event event :body body))
                     (alist-get 'addPullRequestReview
                                (pr-review--graphql pr-review--create-mutation
                                                    :pr pr :event event :body body
                                                    :commit (pr-review--property "PR_HEAD_SHA")))))
           (review (alist-get 'pullRequestReview result)))
      (message "Submitted review on PR #%s (%s): %s"
               number (alist-get 'state review) (alist-get 'url review))
      (pr-review-refresh))))

(defun pr-review-refresh ()
  "Refetch this PR from GitHub and rebuild the document.
Cached summaries are reused, so Haiku is only called when there are
none.  The rebuild replaces the file, so unsent outgoing comments and
other edits are lost; you are asked first when there are any."
  (interactive)
  (let ((file (or buffer-file-name (user-error "This buffer isn't visiting a file")))
        (number (pr-review--number))
        (unsent (length (pr-review--outgoing-blocks)))
        (buffer (current-buffer))
        (uv (or (executable-find pr-review-uv-program)
                (user-error "Cannot find %s; set `pr-review-uv-program'" pr-review-uv-program)))
        (output (get-buffer-create "*pr-review-refresh*")))
    (when (and (> unsent 0)
               (not (yes-or-no-p (format "The rebuild drops %d unsent outgoing comment(s). Refresh anyway? "
                                         unsent))))
      (user-error "Cancelled"))
    (when (and (buffer-modified-p)
               (not (yes-or-no-p "Discard unsaved changes and refresh? ")))
      (user-error "Cancelled"))
    (with-current-buffer output
      (let ((inhibit-read-only t))
        (erase-buffer)))
    (message "Refreshing PR #%s..." number)
    (make-process
     :name "pr-review-refresh"
     :buffer output
     :command (list uv "run" pr-review-script number
                    "--out" file "--reuse-enrichment" "--no-open")
     :sentinel
     (lambda (process _event)
       (when (memq (process-status process) '(exit signal))
         (if (and (eq (process-status process) 'exit)
                  (zerop (process-exit-status process)))
             (when (buffer-live-p buffer)
               (with-current-buffer buffer
                 (revert-buffer t t))
               (message "Refreshed PR #%s" number))
           (display-buffer output)
           (message "Refreshing PR #%s failed; see %s" number (buffer-name output))))))))

;;;; Mode

(defvar-keymap pr-review-mode-map
  :doc "Keymap for `pr-review-mode'."
  "C-c C-. c" #'pr-review-comment
  "C-c C-. i" #'pr-review-insert-outgoing
  "C-c C-. s" #'pr-review-send-comments
  "C-c C-. S" #'pr-review-submit
  "C-c C-. g" #'pr-review-refresh)

;;;###autoload
(define-minor-mode pr-review-mode
  "Comment on a GitHub pull request from its code-review org document.

\\{pr-review-mode-map}"
  :lighter " PR-Review"
  :keymap pr-review-mode-map)

(defun pr-review-maybe-enable ()
  "Turn on `pr-review-mode' when this buffer visits a review document."
  (when (and buffer-file-name (string-match-p pr-review-file-regexp buffer-file-name))
    (pr-review-mode 1)))

(add-hook 'org-mode-hook #'pr-review-maybe-enable)

;; Turn it on in review documents that were already open when this file loaded.
(dolist (buffer (buffer-list))
  (with-current-buffer buffer
    (when (derived-mode-p 'org-mode)
      (pr-review-maybe-enable))))

(provide 'pr-review-mode)
;;; pr-review-mode.el ends here
