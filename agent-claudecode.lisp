;;;; agent-claudecode.lisp — drive the Claude Code CLI as the model backend
;;;;
;;;; Where agent-claude.lisp pays per token straight to the Anthropic API,
;;;; this one shells out to the `claude` CLI already sitting on the box and
;;;; rides whatever auth it's logged in with (subscription, not API key).
;;;; No HTTP, no hand-rolled tool loop: the CLI has its own tools (Bash,
;;;; Edit, Read, ...) and its own agent loop. We just feed it a prompt and
;;;; print what comes back.
;;;;
;;;; Usage:
;;;;   sbcl --load agent-claudecode.lisp --eval '(agent-claudecode:run "...")'
;;;;
;;;; Verbose: (cc:verbose) toggles a live trace of the work itself -- every
;;;; tool the CLI runs, with its arguments, and a preview of what came back --
;;;; printed in grey alongside the usual thinking/answer stream.
;;;;
;;;; Tool history: every tool the CLI runs -- with its arguments and a
;;;; preview of its result -- is written to /agent/data/claudecode-tools.md
;;;; as the turn happens, whether or not the verbose trace is on. Each
;;;; (run ...) that used tools is closed by a rule, and the file is only
;;;; emptied by (forget).
;;;;
;;;; Memory: Claude Code keeps its own session transcript on disk. We only
;;;; remember the session id between runs so --resume picks the same
;;;; conversation back up; a copy of the exchange is also appended to
;;;; memory-claudecode.json for consistency with the other agents.
;;;;   (agent:run "My name is Jamie.")
;;;;   ...later, in a fresh process...
;;;;   (agent:run "What is my name?")   ; => it remembers
;;;;   (agent:forget)                   ; wipe the slate

(defpackage :agent-claudecode
  (:use :cl :utils :common :cl-ansi-text)
  (:export #:run #:use #:forget #:model #:*models*
           #:effort #:usage
           #:set-timezone #:*timezone*
           #:verbose #:set-verbose #:*verbose*
           #:fork #:sessions
		   #:xlow #:low #:med #:high)
  (:nicknames :cc :claudecode :ccode))

(in-package :agent-claudecode)

(defparameter *claude-bin* "claude")
(defparameter *model* "sonnet")
(defparameter *permission-mode* "bypassPermissions")

;;; The CLI has no models endpoint. The catalog its model picker caches is the
;;; closest thing, and it only exists once the CLI has run under this $HOME.
(defparameter *fallback-models* (vector "sonnet" "opus" "fable" "haiku" "mythos"))
(defparameter *fallback-efforts* (vector "low" "medium" "high" "xhigh" "max"))

(defun claude-config-dir ()
  (let ((override (sb-ext:posix-getenv "CLAUDE_CONFIG_DIR")))
    (if (and override (plusp (length override)))
        (pathname (format nil "~a/" (string-right-trim "/" override)))
        (merge-pathnames ".claude/" (user-homedir-pathname)))))

(defun model-catalog-cache-files ()
  (directory (merge-pathnames "cache/model-catalog/*.json" (claude-config-dir))))

(defun cli-model-catalog ()
  "The newest cached catalog for the CLI's own (\"cc\") surface, or NIL."
  (let ((catalogs (loop for file in (model-catalog-cache-files)
                         for parsed = (ignore-errors (with-open-file (in file) (shasht:read-json in)))
                         for catalog = (and parsed (gethash "catalog" parsed))
                         when (and catalog (equal (gethash "surface" catalog) "cc"))
                           collect parsed)))
    (first (sort catalogs #'> :key (lambda (parsed) (or (gethash "fetchedAt" parsed) 0))))))

(defparameter *cli-model-catalog* (ignore-errors (cli-model-catalog)))

(defun catalog-models (catalog)
  (gethash "models" (gethash "config" (gethash "catalog" catalog))))

(defun unique-in-order (names)
  (remove-duplicates names :test #'string= :from-end t))

(defun model-aliases (catalog)
  (unique-in-order
   (loop for model across (catalog-models catalog)
         for short-name = (gethash "short_name" model)
         when short-name collect (string-downcase short-name))))

(defun model-effort-options (model)
  (let ((thinking (gethash "thinking" model)))
    (and thinking (gethash "effort_options" thinking))))

(defun effort-levels (catalog)
  (unique-in-order
   (loop for model across (catalog-models catalog)
         append (loop for option across (or (model-effort-options model) #())
                      collect (gethash "id" option)))))

(defun from-cli-catalog-or (extract fallback)
  (let ((found (and *cli-model-catalog* (ignore-errors (funcall extract *cli-model-catalog*)))))
    (if found (coerce found 'vector) fallback)))

(defparameter *models* (from-cli-catalog-or #'model-aliases *fallback-models*))

(defparameter *effort* nil)
(defparameter *efforts* (from-cli-catalog-or #'effort-levels *fallback-efforts*))

;;; stdout (streamed deltas, main thread) and stderr (DRAIN-STDERR, its own
;;; thread) share one terminal; without this lock their writes interleave
;;; mid-line and look like a garbled, truncated line.
(defparameter *output-lock* (sb-thread:make-mutex :name "claude-output"))

(defparameter *last-rate-limit* nil
  "rate_limit_info from the last real call, kept because /usage is answered
locally by the CLI and carries no rate-limit payload of its own.")

(defparameter *verbose* t
  "Whether every tool the CLI runs is echoed as it happens. See SET-VERBOSE.")

(defconstant MEMORY-FILE "/agent/data/memory-claudecode.json")
(defconstant SESSION-FILE "/agent/data/session-claudecode.txt")
(defconstant TOOLS-FILE "/agent/data/claudecode-tools.md")
;; Holds the id FORK copied into SESSION-FILE until the first run made from it
;; gives the copy an id of its own.
(defconstant FORK-FILE "/agent/data/session-claudecode.fork")

;;; --- session id persistence ---------------------------------------------
;;; The CLI keeps the transcript itself; all we carry across processes is
;;; which session id to --resume.

(defun read-first-line (file)
  (when (probe-file file)
    (with-open-file (in file)
      (read-line in nil nil))))

(defun write-line-to (file line)
  (with-open-file (out file :direction :output
                            :if-exists :supersede
                            :if-does-not-exist :create)
    (write-line line out)))

(defun read-session-id ()
  (read-first-line SESSION-FILE))

;;; Sessions started with run.sh NAME see each other's home but not each
;;; other's /agent/data: each publishes there the id it resumes, under its
;;; name, for another session to FORK.

(defparameter *published-sessions-dir*
  (merge-pathnames ".local/state/lisp-agent/sessions/" (user-homedir-pathname)))

(defun published-session-file (name)
  (merge-pathnames (make-pathname :name name) *published-sessions-dir*))

(defun publish-session-id (id)
  (let ((file (published-session-file (session-name))))
    (ensure-directories-exist file)
    (write-line-to file id)))

(defun unpublish-session-id ()
  (let ((file (published-session-file (session-name))))
    (when (probe-file file)
      (delete-file file))))

(defun fork-pending-p ()
  (probe-file FORK-FILE))

(defun write-session-id (id)
  "Make ID the conversation the next run resumes, and publish it. ID comes
from a run, so a fork waiting for one is done."
  (write-line-to SESSION-FILE id)
  (publish-session-id id)
  (when (fork-pending-p)
    (delete-file FORK-FILE)))

(defun session-id-p (string)
  (and (= (length string) 36)
       (every (lambda (c) (or (digit-char-p c 16) (char= c #\-))) string)))

(defun session-name-p (string)
  (and (plusp (length string))
       (every (lambda (c) (or (digit-char-p c) (char<= #\a c #\z) (find c "_-"))) string)))

(defun source-session-id (source)
  "The conversation id SOURCE names: SOURCE itself when it is an id, the one
published under it when it is a session name."
  (cond ((session-id-p source) source)
        ((session-name-p source)
         (or (read-first-line (published-session-file source))
             (error "Session ~s has published no conversation, see (sessions)." source)))
        (t (error "Neither a session name nor a session id: ~s" source))))

(defun fork (source)
  "Make the next run continue a copy of SOURCE's conversation, which this
session then takes its own way while SOURCE's stays untouched. SOURCE is a
session name -- run.sh NAME, \"main\" for the one started without, see
SESSIONS -- or a session id. The conversation this session had is
printed, not deleted."
  (let ((id (source-session-id source))
        (previous (read-session-id)))
    (write-line-to SESSION-FILE id)
    (write-line-to FORK-FILE id)
    (format t "~&Next run forks ~a~%" id)
    (when (and previous (string/= previous id))
      (format t "~&Conversation left: ~a~%" previous))
    id))

(defun format-file-date (file)
  (local-time:format-timestring nil (local-time:universal-to-timestamp (file-write-date file))
                                :format '((:year 4) #\- (:month 2) #\- (:day 2) #\Space (:hour 2) #\: (:min 2))
                                :timezone (display-timezone)))

(defun sessions ()
  "List the conversation each session published, newest first: its name,
id and last run, this session's marked."
  (let ((files (sort (directory (merge-pathnames "*" *published-sessions-dir*)) #'> :key #'file-write-date)))
    (if files
        (dolist (file files)
          (format t "~&~a~12t~a  ~a~:[~;  <-- this session~]~%"
                  (pathname-name file) (read-first-line file) (format-file-date file)
                  (string= (pathname-name file) (session-name))))
        (format t "~&No session has published a conversation yet.~%"))
    (values)))

;;; --- talking to the model -------------------------------------------------
;;; The "call" is a subprocess in print mode, JSON in, JSON out.

(defconstant +UNIX-EPOCH-UNIVERSAL-TIME+ (encode-universal-time 0 0 0 1 1 1970 0))

(defun c0-control-but-newline-or-tab-p (code)
  (and (< code 32) (not (member code '(9 10)))))

(defun delete-char-p (code)
  (= code 127))

(defun c1-control-p (code)
  "The 8-bit equivalents of the ESC-introduced CSI/OSC sequences some
terminals honor."
  (<= #x80 code #x9F))

(defun bidi-formatting-char-p (code)
  "Embeddings, overrides and isolates, which a terminal honoring bidi can be
made to visually reorder displayed text with."
  (or (<= #x202A code #x202E)
      (<= #x2066 code #x2069)))

(defun unsafe-terminal-char-p (ch)
  "True for a character that could rewrite, erase or visually spoof
already-printed terminal output. Newlines and tabs are left alone."
  (let ((code (char-code ch)))
    (or (delete-char-p code)
        (c1-control-p code)
        (bidi-formatting-char-p code)
        (c0-control-but-newline-or-tab-p code))))

(defun sgr-parameters-end (string start)
  "The index just past the #\\m closing the SGR parameters that begin at
START (the #\\[), NIL when something else is there, or :INCOMPLETE when the
string runs out while the sequence could still be well-formed."
  (loop for i from (1+ start) below (length string)
        for ch = (char string i)
        do (cond
             ((or (digit-char-p ch) (char= ch #\;)))
             ((char= ch #\m) (return (1+ i)))
             (t (return nil)))
        finally (return :incomplete)))

(defun sgr-sequence-end (string start)
  "The index just past a complete SGR sequence ESC[<params>m starting at
START, or NIL. SGR is the one escape shape that only changes how later text
is rendered -- it cannot move the cursor, erase anything or touch the screen
-- so it is safe to let through even though model output is untrusted."
  (when (and (< (1+ start) (length string))
             (char= (char string (1+ start)) #\[))
    (let ((end (sgr-parameters-end string (1+ start))))
      (and (integerp end) end))))

(defun strip-terminal-control-chars (string)
  "STRING with every UNSAFE-TERMINAL-CHAR-P character removed and every
well-formed SGR colour sequence left intact. Model output is untrusted and
must not be able to manipulate the terminal it is printed to. STRING itself
is returned when nothing needs stripping -- the common case on the streaming
hot path."
  (if (find-if #'unsafe-terminal-char-p string)
      (with-output-to-string (out)
        (loop with len = (length string)
              with i = 0
              while (< i len)
              do (let ((sgr-end (and (char= (char string i) #\Escape)
                                      (sgr-sequence-end string i))))
                   (cond
                     (sgr-end
                      (write-string string out :start i :end sgr-end)
                      (setf i sgr-end))
                     ((unsafe-terminal-char-p (char string i))
                      (incf i))
                     (t
                      (write-char (char string i) out)
                      (incf i))))))
      string))

;;; --- the verbose tool trace ----------------------------------------------
;;; Each tool the CLI runs arrives as a tool_use content block and what it
;;; answered as a tool_result block in the message after; with *VERBOSE* on
;;; each becomes a grey line between the model's own paragraphs, a call that
;;; gives a description two: its name and description, then its arguments.

(defparameter *verbose-value-width* 160
  "How much of a single tool argument the trace shows.")

(defparameter *verbose-result-width* 160
  "How much of a tool's output the trace shows.")

(defparameter *tool-input-key-order*
  '("command" "file_path" "pattern" "glob" "path" "url" "query" "prompt"
    "description" "subagent_type" "old_string" "new_string" "content")
  "Argument names printed first, in this order, the rest alphabetically after
them. Hash table iteration order is unspecified in Common Lisp, so without a
fixed order the same call would list its arguments differently from one run
to the next.")

(defun collapse-whitespace (string)
  "STRING with every run of whitespace -- including the newlines of a
multi-line command or of file content -- squeezed to a single space, and no
leading or trailing space left."
  (string-right-trim
   " "
   (with-output-to-string (out)
     (loop with previous-space = t
           for ch across string
           for space = (member ch '(#\Space #\Tab #\Newline))
           do (if space
                  (unless previous-space (write-char #\Space out))
                  (write-char ch out))
              (setf previous-space (and space t))))))

(defun truncate-with-ellipsis (string width)
  (if (> (length string) width)
      (concatenate 'string (subseq string 0 width) "…")
      string))

(defun one-line (string width)
  "STRING sanitized, flattened onto one line and cut to WIDTH. Staying on one
line keeps a tool argument from swamping the trace, and keeps every coloured
span free of the newline that GREY-MULTILINE exists to work around."
  (truncate-with-ellipsis
   (collapse-whitespace (strip-terminal-control-chars string))
   width))

(defun render-value (value)
  "A tool argument rendered as text: strings as they stand, anything else
(numbers, booleans, nested objects and arrays) written back out as JSON.
shasht parses JSON true/false/null as the keywords :TRUE/:FALSE/:NULL, which
~a would print as \":TRUE\"; sending them back through shasht shows them as
the tool was actually handed them."
  (if (stringp value)
      value
      (with-output-to-string (s) (shasht:write-json value s))))

(defun tool-input-keys (input)
  "INPUT's argument names, *TOOL-INPUT-KEY-ORDER* first and all the rest
alphabetically."
  (sort (hash-table-keys input)
        (lambda (a b)
          (let ((rank-a (position a *tool-input-key-order* :test #'equal))
                (rank-b (position b *tool-input-key-order* :test #'equal)))
            (cond ((and rank-a rank-b) (< rank-a rank-b))
                  (rank-a t)
                  (rank-b nil)
                  (t (string< a b)))))))

(defun tool-description (block width)
  "A tool_use BLOCK's own description argument on one line cut off at WIDTH,
or NIL when the tool takes none. The call's entry and its result's both carry
it, since a long body can sit between the two."
  (let* ((input (gethash "input" block))
         (description (and (hash-table-p input) (gethash "description" input))))
    (and description
         (one-line (render-value description) width))))

(defun keys-shown-in-body (input)
  "The arguments a call's body lists: all of them but \"description\", which
is already on the headline."
  (and (hash-table-p input)
       (remove "description" (tool-input-keys input) :test #'equal)))

(defparameter *trace-args-indent* "    "
  "What a call's arguments are indented by on the line below its description.")

(defun tool-arg-strings (input width)
  "A tool_use's arguments but its description, as a list of key=\"value\"
strings for the terminal trace, each flattened onto one line and cut off at
WIDTH. The history file keeps the lines a value really has instead, see
TOOL-VALUE-LINES."
  (loop for key in (keys-shown-in-body input)
        collect (format nil "~a=\"~a\"" key
                        (one-line (render-value (gethash key input)) width))))

(defun format-tool-use (block)
  "The trace lines of a tool_use BLOCK: the tool's name and its arguments as
key=\"value\" pairs on one line, or, when the call says what it is for, the
name with that description in brackets, and the arguments on a line of their
own below, where a long command can't push the description out of sight."
  (let ((name (gethash "name" block))
        (description (tool-description block *verbose-value-width*))
        (args (tool-arg-strings (gethash "input" block) *verbose-value-width*)))
    (if description
        (cons (format nil "~a [~a]" name description)
              (and args (list (format nil "~a~{~a~^  ~}" *trace-args-indent* args))))
        (list (format nil "~a~{  ~a~}" name args)))))

(defun tool-result-text (block)
  "The text a tool_result BLOCK carries: its \"content\" is a plain string for
most tools, and an array of content blocks when a tool answers in several
parts (text alongside an image, say), of which only the text can be shown."
  (let ((content (gethash "content" block)))
    (cond
      ((stringp content) content)
      ((vectorp content)
       (format nil "~{~a~^ ~}"
               (loop for part across content
                     when (and (hash-table-p part)
                               (equal (gethash "type" part) "text"))
                       collect (gethash "text" part))))
      (t ""))))

(defun json-true-p (value)
  "True for a JSON true, which shasht parses as :TRUE rather than as T."
  (and (member value '(:true t)) t))

(defun format-tool-result (tool-name description block)
  "The trace lines of a tool_result BLOCK, laid out like its call's: the
TOOL-NAME of the call it answers with a preview of the output as
result=\"...\", or, when the call gave a DESCRIPTION, the name with that
description in brackets and the result on a line of its own below. Results come
back in the order their calls finish, after every call of the batch, so the
description is what tells two of them apart."
  (let ((headline (format nil "~a~@[ [~a]~]~:[~; failed~]"
                          tool-name description
                          (json-true-p (gethash "is_error" block))))
        (result (format nil "result=\"~a\""
                        (one-line (tool-result-text block) *verbose-result-width*))))
    (if description
        (list headline (format nil "~a~a" *trace-args-indent* result))
        (list (format nil "~a  ~a" headline result)))))

;;; --- tool history ---------------------------------------------------------
;;; The trace scrolls past and, with *VERBOSE* off, is never shown at all, so
;;; every tool is written down in a markdown file as the turn happens. A RUN
;;; that used tools is closed by END-TOOL-HISTORY-RUN's rule, and the file is
;;; truncated by RESET-TOOL-HISTORY when the session is forgotten.

(defparameter *tool-history-value-width* 2000
  "How much of a tool argument the history file keeps. Far wider than
*VERBOSE-VALUE-WIDTH*, which has a terminal line to fit inside, but still
bounded so a Write of a large file cannot run away with the file.")

(defparameter *tool-history-result-width* 2000
  "How much of a tool's output the history file keeps.")

(defparameter *tool-history-max-lines* 60
  "How many lines of a single command or result the history keeps, so a Read
of a long file cannot bury the turn it is meant to describe.")

(defparameter +clock-format+ '((:hour 2) #\: (:min 2) #\: (:sec 2)))

(defparameter +date-and-clock-format+
  '((:year 4) #\- (:month 2) #\- (:day 2) #\Space
    (:hour 2) #\: (:min 2) #\: (:sec 2) #\Space :timezone))

(defun tool-history-time (&optional (format +clock-format+))
  "Now, in *TIMEZONE*, so a history entry lines up with what was on screen."
  (local-time:format-timestring nil (local-time:now)
                                :format format
                                :timezone (display-timezone)))

(defmacro with-tool-history ((stream &key (if-exists :append)) &body body)
  "Run BODY with STREAM open on TOOLS-FILE. Failures are swallowed on
purpose: the history is a side record, and an unwritable /agent/data must not
take down the turn that is producing the output actually asked for."
  `(ignore-errors
     (with-open-file (,stream TOOLS-FILE :direction :output
                                         :if-exists ,if-exists
                                         :if-does-not-exist :create)
       ,@body)))

(defvar *tool-history-entries-since-rule-p* nil
  "Whether an entry was written since the last rule closing a run, so a run
calling no tool adds no rule under the one before.")

(defun append-tool-history (entry)
  "Append ENTRY, followed by the blank line separating it from the next one."
  (setf *tool-history-entries-since-rule-p* t)
  (with-tool-history (out)
    (format out "~a~%~%" entry)))

(defun end-tool-history-run ()
  "Close the tools of the run just finished with the session log's rule, so
someone following the file sees where a prompt's work ends."
  (when *tool-history-entries-since-rule-p*
    (setf *tool-history-entries-since-rule-p* nil)
    (with-tool-history (out)
      (format out "~a~%~%" *log-rule*))))

(defun reset-tool-history ()
  "Truncate the history back to its heading, for a forgotten session's
tools not to sit above the next one's."
  (setf *tool-history-entries-since-rule-p* nil)
  (with-tool-history (out :if-exists :supersede)
    (format out "# Claude Code tool history~%~%Run started ~a.~%~%"
            (tool-history-time +date-and-clock-format+))))

(defun split-lines (string)
  "STRING's lines, each right-trimmed, with leading and trailing blank lines
dropped -- tool output routinely arrives wrapped in them."
  (let ((lines (loop with start = 0
                     for newline = (position #\Newline string :start start)
                     collect (string-right-trim '(#\Space #\Tab #\Return)
                                                (subseq string start (or newline (length string))))
                     while newline
                     do (setf start (1+ newline)))))
    (loop while (and lines (zerop (length (first lines))))
          do (pop lines))
    (loop while (and lines (zerop (length (car (last lines)))))
          do (setf lines (butlast lines)))
    lines))

(defun lines-omitted-note (count)
  (format nil "… (~a more line~:p)" count))

(defun history-lines (string width &optional (max-lines *tool-history-max-lines*))
  "STRING as the body lines of a history entry, keeping the lines it really
has -- a heredoc or a listing rolled into one line is what nobody can read --
within MAX-LINES lines and WIDTH characters across them all. Whatever is cut
is announced, so the file never quietly misrepresents what a tool said."
  (let ((budget width)
        (kept '()))
    (loop for rest on (split-lines (strip-terminal-control-chars string))
          for line = (first rest)
          for index from 0
          do (cond
               ((or (>= index max-lines) (not (plusp budget)))
                (push (lines-omitted-note (length rest)) kept)
                (return))
               ((> (length line) budget)
                (push (truncate-with-ellipsis line budget) kept)
                (setf budget 0))
               (t
                (push line kept)
                (decf budget (length line)))))
    (nreverse kept)))

(defparameter *language-by-extension*
  '(("lisp" . "lisp") ("asd" . "lisp") ("cl" . "lisp") ("el" . "elisp")
    ("scm" . "scheme") ("clj" . "clojure")
    ("sh" . "bash") ("bash" . "bash") ("zsh" . "bash") ("fish" . "fish")
    ("py" . "python") ("rb" . "ruby") ("pl" . "perl") ("lua" . "lua")
    ("js" . "javascript") ("mjs" . "javascript") ("cjs" . "javascript")
    ("jsx" . "jsx") ("ts" . "typescript") ("tsx" . "tsx")
    ("json" . "json") ("yaml" . "yaml") ("yml" . "yaml") ("toml" . "toml")
    ("xml" . "xml") ("html" . "html") ("css" . "css") ("scss" . "scss")
    ("md" . "markdown") ("markdown" . "markdown") ("org" . "org")
    ("sql" . "sql") ("csv" . "csv") ("diff" . "diff") ("patch" . "diff")
    ("c" . "c") ("h" . "c") ("cpp" . "cpp") ("cc" . "cpp") ("hpp" . "cpp")
    ("go" . "go") ("rs" . "rust") ("java" . "java") ("kt" . "kotlin")
    ("php" . "php") ("swift" . "swift") ("r" . "r") ("ex" . "elixir")
    ("mk" . "makefile") ("dockerfile" . "dockerfile"))
  "File extension -> the name a markdown renderer highlights it under. A
missing extension costs nothing but plain text.")

(defun file-name-of (path)
  (subseq path (1+ (or (position #\/ path :from-end t) -1))))

(defun file-extension-of (name)
  (let ((dot (position #\. name :from-end t)))
    (and dot (subseq name (1+ dot)))))

(defun language-for-path (path)
  "The highlighting language for the file at PATH, from its extension or --
for the few carrying none -- from its whole name. NIL when PATH is not a
string or names nothing recognised."
  (when (stringp path)
    (let ((name (string-downcase (file-name-of path))))
      (cond
        ((string= name "dockerfile") "dockerfile")
        ((string= name "makefile") "makefile")
        (t (cdr (assoc (file-extension-of name) *language-by-extension*
                       :test #'equal)))))))

(defparameter *backquote-lookalike* #\MODIFIER_LETTER_GRAVE_ACCENT
  "What a trace line or a tool history entry shows instead of a backquote.")

(defun without-backquotes (line)
  "LINE with its backquotes replaced by a lookalike. A trace line or a
history body is cut at any width, so its backquotes come unpaired, and a
markdown highlighter following the file as it grows (batcat in
follow-claude-tools.sh, session.md's viewer) takes them for the start of
inline code or the end of the fenced block, colouring everything after them
wrongly. Built with MAP rather than SUBSTITUTE, which keeps LINE's type: the
lookalike does not fit in the BASE-STRING that FORMAT NIL makes of plain
ASCII."
  (map 'string (lambda (ch) (if (char= ch #\`) *backquote-lookalike* ch)) line))

(defun fenced (lines &optional language)
  "LINES as a markdown fenced code block, tagged with LANGUAGE when one is
known. Fenced rather than indented because an indented block may not
interrupt a paragraph, which left every body folded into its headline."
  (append (list (concatenate 'string "```" (or language "")))
          (mapcar #'without-backquotes lines)
          (list "```")))

(defun tool-history-entry (headline body-lines)
  "A HEADLINE saying what happened, with the command or output on the lines
straight below it. The only blank line in an entry is the one
APPEND-TOOL-HISTORY puts after it, so each call reads as a single block."
  (format nil "~a~%~{~a~^~%~}" headline body-lines))

(defun tool-value-lines (value &optional language)
  "One argument's value as a fenced block, bounded like every other body."
  (fenced (history-lines (render-value value) *tool-history-value-width*) language))

(defun tool-arg-language (key value input)
  "What a renderer should highlight one argument as. Anything not clearly a
command, a structured value or file content is left plain: guessing wrong
colours a value as something it is not."
  (cond
    ((equal key "command") "bash")
    ((not (stringp value)) (and (or (hash-table-p value) (vectorp value)) "json"))
    ((member key '("content" "new_string" "old_string") :test #'equal)
     (language-for-path (gethash "file_path" input)))))

(defun labelled-arg-lines (key input)
  (let ((value (gethash key input)))
    (cons (format nil "~a:" key)
          (tool-value-lines value (tool-arg-language key value input)))))

(defun tool-use-body (input)
  "A call's arguments as body lines. A call whose only argument is a command
is written as the bare command: the headline already names the tool, so a
\"command:\" label above it would be noise."
  (let ((keys (keys-shown-in-body input)))
    (cond
      ((null keys) (fenced (list "(no arguments)")))
      ((equal keys '("command")) (tool-value-lines (gethash "command" input) "bash"))
      (t (loop for key in keys append (labelled-arg-lines key input))))))

(defun history-headline (subagent-name tool-name description &optional outcome)
  "An entry's headline: the time, who called TOOL-NAME, its DESCRIPTION in
brackets as on the terminal trace, and the OUTCOME of a result. The
backquotes the agent wrote in a name or a description, cut at any width, are
replaced like a body's; only the time's are kept."
  (format nil "`~a` ~a" (tool-history-time)
          (without-backquotes
           (format nil "~@[*~a* ~]**~a**~@[ [~a]~]~@[ ⤶ ~a~]"
                   subagent-name tool-name description outcome))))

(defun record-tool-use (subagent-name block description)
  "Write a tool call down: who called what, with its DESCRIPTION in brackets
as on the terminal trace, and what it was handed."
  (append-tool-history
   (tool-history-entry
    (history-headline subagent-name (gethash "name" block) description)
    (tool-use-body (gethash "input" block)))))

(defun record-tool-result (subagent-name tool-name description block)
  "Write what a tool answered down as its own entry. Results arrive after
their call and parallel calls interleave, so the headline repeats the tool's
name and DESCRIPTION, in brackets as on the terminal trace, to say which call
came back."
  (let ((lines (history-lines (tool-result-text block) *tool-history-result-width*)))
    (append-tool-history
     (tool-history-entry
      (history-headline subagent-name tool-name description
                        (if (json-true-p (gethash "is_error" block)) "failed" "result"))
      (fenced (or lines (list "(no output)")))))))

(defun subagent-spawning-tool-p (name)
  "This CLI build calls it \"Agent\", older and other builds \"Task\"; match
either so subagents do not silently stop being named if it changes back."
  (member name '("Agent" "Task") :test #'equal))

(defun spawned-subagent-name (block)
  "The name the subagent a tool_use BLOCK spawns goes by in the trace: its
task description, else its type. NIL when BLOCK spawns none."
  (when (subagent-spawning-tool-p (gethash "name" block))
    (let ((input (gethash "input" block)))
      (and (hash-table-p input)
           (or (gethash "description" input)
               (gethash "subagent_type" input))))))

(defparameter *subagent-colors*
  '(("#3399ff" . "🔵") ("#9966ff" . "🟣") ("#66cc33" . "🟢")
    ("#cccc33" . "🟡") ("#ff9933" . "🟠"))
  "Each subagent's name is shown in the next of these colours, in the order
they are spawned, so parallel subagents whose lines interleave stay apart.
The markdown files carry no colour, so there the name is marked with the
circle of the same colour instead. Each component is a multiple of #33:
cl-ansi-text maps it to the 256-colour cube linearly, so xterm's own values
(#5f, #87...) would each land a shade lighter.")

(defparameter *top-level-color* "#33cccc"
  "The colour of the top-level agent's tool descriptions, apart from every
subagent's in *SUBAGENT-COLORS*.")

(defun color-of-nth-subagent (n)
  (nth (mod n (length *subagent-colors*)) *subagent-colors*))

(defun bracketed-name-bounds (line name &optional (from 0))
  "Where NAME starts and ends in LINE, in the first [NAME] of it at or after
FROM, or NIL when there is none, NAME being cut off by the end of the line."
  (let* ((name (without-backquotes name))
         (start (search (format nil "[~a]" name) line :start2 from)))
    (and start (values (1+ start) (+ 1 start (length name))))))

(defun grey-but-spans (line spans)
  "LINE in grey, but for each (TEXT . COLOR) of SPANS, in order, the TEXT of
the first [TEXT] after the one before, which is in COLOR."
  (with-output-to-string (out)
    (let ((from 0))
      (flet ((grey-up-to (end)
               (when (< from end)
                 (write-string (grey (subseq line from end)) out))))
        (loop for (text . color) in spans
              do (multiple-value-bind (start end) (bracketed-name-bounds line text from)
                   (when start
                     (grey-up-to start)
                     (write-string (colored (subseq line start end) color) out)
                     (setf from end))))
        (grey-up-to (length line))))))

(defun name-marked (line name marker)
  "LINE with MARKER before NAME in the first [NAME] in it."
  (let ((start (bracketed-name-bounds line name)))
    (if start
        (concatenate 'string (subseq line 0 start) marker " " (subseq line start))
        line)))

(defun subagent-report-already-shown-p (tool-name block)
  "A subagent's report is printed in full as its last ⤷ narration, so the
spawning tool's result, the harness's hand-back preamble around that same
report, adds nothing; a failed spawn has no report, so its result is kept."
  (and (subagent-spawning-tool-p tool-name)
       (not (json-true-p (gethash "is_error" block)))))

(defun forwarded-subagent-id (event)
  "The tool_use id EVENT was forwarded from, or NIL for the top-level agent's
own messages. shasht parses JSON null as the truthy keyword :NULL, so the
top level's explicit \"parent_tool_use_id\":null has to be excluded by hand."
  (let ((parent (gethash "parent_tool_use_id" event)))
    (and parent (not (eq parent :null)) parent)))

(defun init-event-p (event)
  (and (equal (gethash "type" event) "system")
       (equal (gethash "subtype" event) "init")))

(defun message-event-p (event)
  (member (gethash "type" event) '("assistant" "user") :test #'equal))

(defun message-blocks (event)
  (or (gethash "content" (gethash "message" event)) #()))

(defun narration-block-p (block-type)
  (member block-type '("text" "thinking") :test #'equal))

(defun delta-text (delta)
  "The renderable text a content_block_delta carries, or NIL for a delta of
some other kind. Many thinking deltas arrive genuinely empty."
  (let ((delta-type (gethash "type" delta)))
    (cond
      ((equal delta-type "thinking_delta") (gethash "thinking" delta))
      ((equal delta-type "text_delta") (gethash "text" delta)))))

(defun thinking-delta-p (delta)
  (equal (gethash "type" delta) "thinking_delta"))

(defun text-block-start-p (inner)
  (and (equal (gethash "type" inner) "content_block_start")
       (equal (gethash "type" (gethash "content_block" inner)) "text")))

(defun init-trace-line (event)
  (let ((tools (gethash "tools" event)))
    (format nil "⚙ init~@[ · model ~a~]~@[ · cwd ~a~]~@[ · ~a tools~]"
            (gethash "model" event)
            (gethash "cwd" event)
            (and (vectorp tools) (length tools)))))

;;; --- stream printer -------------------------------------------------------
;;; The state MAKE-STREAM-PRINTER threads between events (SP-STATE), and the
;;; primitives that read and write it: SGR repair and blank-line spacing.
;;; Kept out of MAKE-STREAM-PRINTER so its body reads as behaviour rather
;;; than buffer bookkeeping.

(defstruct (sp-state (:constructor make-sp-state) (:conc-name sp-))
  (trailing-newlines 2)          ; 0 = mid-line, 1 = one newline, 2 = blank line ready
  (pending-bracket "")            ; an SGR sequence that could still complete
  (subagent-names (make-hash-table :test #'equal))
  (subagent-colors (make-hash-table :test #'equal)) ; name -> (colour . circle) of *SUBAGENT-COLORS*
  (tool-names (make-hash-table :test #'equal))
  (tool-descriptions (make-hash-table :test #'equal))
  (last-trace-p nil)
  (streamed-p nil)
  (rule-last-p t))                ; nothing but newlines since RUN's opening rule or the last section-sep

(defun sp-track (state str)
  (when (find #\Newline str :test-not #'char=)
    (setf (sp-rule-last-p state) nil))
  (loop for ch across str
        do (setf (sp-trailing-newlines state)
                 (if (char= ch #\Newline)
                     (min 2 (1+ (sp-trailing-newlines state)))
                     0))))

(defun sp-write (state rendered plain)
  (write-string rendered)
  (sp-track state plain))

(defun sp-ensure-blank-line (state)
  (loop while (< (sp-trailing-newlines state) 2)
        do (write-char #\Newline)
           (incf (sp-trailing-newlines state))))

(defun sp-ensure-line-start (state)
  (when (zerop (sp-trailing-newlines state))
    (write-char #\Newline)
    (incf (sp-trailing-newlines state))))

(defun sp-restore-sgr (state str)
  "Put back the ESC the CLI strips from colour sequences, holding a trailing
sequence that could still complete across the next chunk."
  (let* ((full (concatenate 'string (sp-pending-bracket state) str))
         (len (length full)))
    (setf (sp-pending-bracket state) "")
    (with-output-to-string (out)
      (loop with i = 0
            while (< i len)
            do (let ((end (and (char= (char full i) #\[) (sgr-parameters-end full i))))
                 (cond
                   ((eq end :incomplete) (setf (sp-pending-bracket state) (subseq full i)) (setf i len))
                   ((integerp end)
                    (unless (and (plusp i) (char= (char full (1- i)) #\Escape)) (write-char #\Escape out))
                    (write-string full out :start i :end end)
                    (setf i end))
                   (t (write-char (char full i) out) (incf i))))))))

(defparameter *trace-gutter* (format nil "~c " #\BOX_DRAWINGS_LIGHT_QUADRUPLE_DASH_VERTICAL)
  "What starts every trace line, so a run of them stands out as one column
between its fences in the session log. A light dotted bar rather than |,
which markdown reads as a table and draws the eye.")

(defparameter *trace-width* 100
  "The most characters a trace line takes, gutter included, so the trace of
a session still fits when it shares a split screen with another.")

(defun trace-text-width ()
  "What a trace line has room for after *TRACE-GUTTER*."
  (- *trace-width* (length *trace-gutter*)))

(defun cut-to-width (line width)
  "LINE cut to WIDTH characters, the last one an ellipsis when it was longer."
  (if (> (length line) width)
      (concatenate 'string (subseq line 0 (1- width)) "…")
      line))

(defun wrap-words (text width)
  "TEXT, a single line, broken at its spaces into lines of at most WIDTH
characters, a word longer than WIDTH split across as many as it needs."
  (let ((lines '())
        (current nil))
    (flet ((end-line ()
             (when current
               (push current lines)
               (setf current nil))))
      (dolist (word (remove "" (uiop:split-string text :separator " ") :test #'string=))
        (loop while (> (length word) width)
              do (end-line)
                 (push (subseq word 0 width) lines)
                 (setf word (subseq word width)))
        (cond ((null current) (setf current word))
              ((<= (+ (length current) 1 (length word)) width)
               (setf current (concatenate 'string current " " word)))
              (t (end-line) (setf current word))))
      (end-line))
    (or (nreverse lines) (list ""))))

(defun leading-spaces (line)
  (or (position #\Space line :test-not #'char=) (length line)))

(defun wrap-to-width (text width)
  "TEXT's lines, each wrapped by WRAP-WORDS into lines of at most WIDTH
characters that keep its indentation, so a list or a code block still reads
as one."
  (loop for line in (uiop:split-string (string-trim '(#\Newline)
                                                    (substitute #\Space #\Tab (remove #\Return text)))
                                       :separator '(#\Newline))
        for indent = (min (leading-spaces line) (floor width 2))
        for margin = (make-string indent :initial-element #\Space)
        append (mapcar (lambda (part) (concatenate 'string margin part))
                       (wrap-words (subseq line (leading-spaces line)) (- width indent)))))

(defun sp-assign-subagent-color (state name)
  (let ((colors (sp-subagent-colors state)))
    (unless (gethash name colors)
      (setf (gethash name colors) (color-of-nth-subagent (hash-table-count colors))))))

(defun sp-subagent-color (state name)
  "The (colour . circle) of subagent NAME, NIL for the top-level agent or a
subagent whose spawn was not seen."
  (and name (gethash name (sp-subagent-colors state))))

(defun sp-marked (state name &optional (text name))
  "TEXT, NAME itself by default, behind the circle of subagent NAME's colour,
for the markdown files; TEXT as it stands when NAME has no colour."
  (let ((color (sp-subagent-color state name)))
    (if (and color text)
        (format nil "~a ~a" (cdr color) text)
        text)))

(defun sp-colored-spans (state name description)
  "The (TEXT . COLOR) spans of a trace line about subagent NAME, or about the
top-level agent when NAME is NIL: NAME in its colour, then the DESCRIPTION of
its tool in the same one."
  (let ((color (car (sp-subagent-color state name))))
    (remove-if-not (lambda (span) (and (car span) (cdr span)))
                   (list (cons name color)
                         (cons description (if name color *top-level-color*))))))

(defun sp-print-grey-line (state line &optional name description)
  "LINE behind *TRACE-GUTTER*, greyed and terminated, without backquotes. The
subagent NAME, in the first [NAME] of LINE, and the [DESCRIPTION] after it
are in its colour on the terminal, and NAME is behind its circle in the
session log."
  (let* ((line (string-right-trim " " (concatenate 'string *trace-gutter* (without-backquotes line))))
         (spans (sp-colored-spans state name description))
         (circle (cdr (sp-subagent-color state name))))
    (cond
      (circle
       (print-terminal-and-log (format nil "~a~%" (grey-but-spans line spans))
                               (format nil "~a~%" (name-marked line name circle)))
       (sp-track state (format nil "~a~%" line)))
      (t (sp-write state (format nil "~a~%" (grey-but-spans line spans)) (format nil "~a~%" line))))))

(defun sp-print-trace-line (state line &optional name description)
  "LINE as a single trace line, cut to *TRACE-WIDTH*: a tool call or result
is only previewed here, the tool history file has it in full."
  (sp-print-grey-line state (cut-to-width line (trace-text-width)) name description))

(defun sp-print-trace-text (state text &optional name)
  "TEXT as trace lines wrapped to *TRACE-WIDTH*, each behind the gutter: a
subagent's narration is read in full, not previewed. NAME is coloured on the
first line only, the one it starts."
  (loop for line in (wrap-to-width text (trace-text-width))
        for first = t then nil
        do (sp-print-grey-line state line (and first name))))

(defun sp-begin-trace-group (state)
  "Start a run of trace lines: apart from what precedes it on the terminal,
and in a fenced block in the session log, so a markdown viewer keeps its
lines apart and vim colours them as code."
  (sp-ensure-blank-line state)
  (begin-log-fence *standard-output*)
  (setf (sp-last-trace-p state) t))

(defun sp-end-trace-group (state)
  "Close the fenced block of the trace lines just written, before anything
else is."
  (when (sp-last-trace-p state)
    (end-log-fence *standard-output*)
    (setf (sp-last-trace-p state) nil)))

(defun sp-write-streamed (state str grey)
  (sp-write state (if grey (grey str) str) str))

(defun sp-flush-text (state)
  "Put out an SGR sequence the text stream held back that can no longer
complete."
  (let ((bracket (sp-pending-bracket state)))
    (setf (sp-pending-bracket state) "")
    (sp-write state bracket bracket)))

(defun sp-remember-call (state block)
  (setf (gethash (gethash "id" block) (sp-tool-names state)) (gethash "name" block)
        (gethash (gethash "id" block) (sp-tool-descriptions state))
        (tool-description block *tool-history-value-width*)))

(defun make-stream-printer ()
  "Return (values ON-EVENT FLUSH-REMAINING-OUTPUT) for CALL-CLAUDE. ON-EVENT
renders a stream_event live: grey for thinking, plain for the reply text, and
-- with *VERBOSE* on -- a grey line per tool call and per tool result, each
run of them fenced in the session log. Each text block opens with
*SECTION-SEP*, one blank line on either side on the terminal, so the reply
stands apart from the thinking before it, and compact in the session log --
unless nothing was shown since the one RUN opens with. FLUSH-REMAINING-OUTPUT
runs once CALL-CLAUDE returns, to release a colour sequence the CLI's stream
ended in the middle of."
  (let ((state (make-sp-state)))
    (labels ((out (rendered plain)
               (sp-write state rendered plain))
             (blank-line ()
               (sp-ensure-blank-line state))
             (section-sep ()
               (unless (sp-rule-last-p state)
                 (sp-ensure-line-start state)
                 (print-rule (format nil "~v%~a~%~%" (- 2 (sp-trailing-newlines state)) *section-sep*))
                 (setf (sp-trailing-newlines state) 2
                       (sp-rule-last-p state) t)))
             (flush-text! ()
               (sp-flush-text state))
             (delta (d)
               (let* ((raw (delta-text d))
                      (clean
                       (and raw
                            (strip-terminal-control-chars
                             (if (thinking-delta-p d)
                                 raw
                                 (sp-restore-sgr state raw))))))
                 (when (and clean (plusp (length clean)))
                   (unless (thinking-delta-p d) (setf (sp-streamed-p state) t))
                   (sp-end-trace-group state)
                   (sp-write-streamed state clean (thinking-delta-p d))
                   (finish-output))))
             (trace-line (line &optional subagent-name description)
               (flush-text!)
               (if (sp-last-trace-p state)
                   (sp-ensure-line-start state)
                   (sp-begin-trace-group state))
               (sp-print-trace-line state line subagent-name description)
               (finish-output))
             (subagent-block (key name block)
               (let ((clean (strip-terminal-control-chars (gethash key block))))
                 (unless (zerop (length clean))
                   (sp-end-trace-group state)
                   (flush-text!)
                   (blank-line)
                   (sp-print-trace-text state
                    (format nil "⤷ [~a] ~a" name clean) name)
                   (finish-output))))
             (tool-use (name block)
               (sp-remember-call state block)
               (let ((spawned (spawned-subagent-name block)))
                 (record-tool-use (sp-marked state name) block
                                  (sp-marked state spawned
                                             (tool-description block *tool-history-value-width*)))
                 (when *verbose*
                   (destructuring-bind (headline &rest arg-lines) (format-tool-use block)
                     (trace-line (format nil "⚒ ~@[[~a] ~]~a" name headline) (or name spawned)
                                 (tool-description block *verbose-value-width*))
                     (mapc #'trace-line arg-lines)))))
             (tool-result (name block)
               (let* ((id (gethash "tool_use_id" block))
                      (tool-name (or (gethash id (sp-tool-names state)) "tool"))
                      (description (gethash id (sp-tool-descriptions state)))
                      (spawned (gethash id (sp-subagent-names state))))
                 (record-tool-result (sp-marked state name) tool-name
                                     (sp-marked state spawned description) block)
                 (when (and *verbose*
                            (not (subagent-report-already-shown-p tool-name block)))
                   (destructuring-bind (headline &rest result-lines)
                       (format-tool-result tool-name description block)
                     (trace-line (format nil "⤶ ~@[[~a] ~]~a" name headline) (or name spawned)
                                 description)
                     (mapc #'trace-line result-lines)))))
             (remember-subagent (block)
               (let ((name (spawned-subagent-name block)))
                 (when name
                   (sp-assign-subagent-color state name)
                   (setf (gethash (gethash "id" block)
                                  (sp-subagent-names state))
                         name))))
             (subagent-name-of (event)
               (let ((parent (forwarded-subagent-id event)))
                 (and parent
                      (or (gethash parent (sp-subagent-names state))
                          "subagent"))))
             (message-block (name block)
               (let ((type (gethash "type" block)))
                 (cond
                  ((and name (narration-block-p type))
                   (subagent-block type name block))
                  ((and (null name) (equal type "text")
                        (not (sp-streamed-p state)))
                   (setf (sp-streamed-p state) t)
                   (subagent-block "text" "answer" block))
                  ((equal type "tool_use") (remember-subagent block)
                   (tool-use name block))
                  ((equal type "tool_result") (tool-result name block)))))
             (message (event)
               (let ((name (subagent-name-of event)))
                 (loop for block across (message-blocks event)
                       do (message-block name block))))
             (stream-event (inner)
               (let ((type (gethash "type" inner)))
                 (cond
                  ((text-block-start-p inner) (sp-end-trace-group state)
                   (flush-text!) (section-sep)
                   (finish-output))
                  ((equal type "content_block_stop") (flush-text!)
                   (finish-output))
                  ((equal type "content_block_delta")
                   (delta (gethash "delta" inner)))))))
      (values
       (lambda (event)
         (cond
          ((equal (gethash "type" event) "stream_event")
           (sb-thread:with-mutex (*output-lock*)
             (stream-event (gethash "event" event))))
          ((and *verbose* (init-event-p event))
           (sb-thread:with-mutex (*output-lock*)
             (trace-line (init-trace-line event))))
          ((message-event-p event)
           (sb-thread:with-mutex (*output-lock*)
             (message event)))))
       (lambda ()
         (sb-thread:with-mutex (*output-lock*)
           (sp-end-trace-group state)
           (flush-text!)
           (finish-output)))))))

(defun drain-stderr (process)
  "Forward the child's stderr to *error-output*, sanitizing each line, on its
own thread. :error t would instead inherit the terminal directly and let the
CLI's raw progress output bypass sanitization entirely."
  (loop for line = (ignore-errors (read-line (sb-ext:process-error process) nil nil))
        while line
        do (sb-thread:with-mutex (*output-lock*)
             (format *error-output* "[error] ~a~%" (strip-terminal-control-chars line))
             (finish-output *error-output*))))

(defun claude-cli-args (prompt session-id &key persist)
  "The CLI invocation for PROMPT. stream-json is the only output format that
reports rate_limit_event lines alongside the result, and partial messages are
what break a reply into deltas we can render as they arrive. Unless PERSIST,
the exchange is left out of the session's saved history."
  (append (list "-p" prompt
                "--output-format" "stream-json"
                "--include-partial-messages"
                "--verbose"
                "--model" *model*
                "--permission-mode" *permission-mode*
                ;; Stops the CLI writing its own spinners and borders straight
                ;; to the terminal, bypassing our pipes and our sanitizing.
                "--ax-screen-reader"
                ;; Without it a subagent-heavy turn stays silent until the
                ;; subagent finishes.
                "--forward-subagent-text")
          (when *effort* (list "--effort" *effort*))
          (unless persist (list "--no-session-persistence"))
          (when session-id (list "--resume" session-id))
          (when (and session-id (fork-pending-p)) (list "--fork-session"))))

(defun answer-texts (event)
  "The non-empty text blocks of a top-level assistant EVENT, NIL for any other
event. Subagent text forwarded into the stream is not part of the answer."
  (and (equal (gethash "type" event) "assistant")
       (not (forwarded-subagent-id event))
       (loop for block across (message-blocks event)
             for text = (and (equal (gethash "type" block) "text")
                             (gethash "text" block))
             when (and (stringp text) (plusp (length text)))
               collect text)))

(defun answer-text (answer-parts result)
  "The whole reply: every text block the turn wrote, one paragraph each. The
CLI's own result text cannot stand in for it -- it holds only the last text
block, dropping everything written before the last tool call, and a turn
woken again by a background task ends in a second result that replaces the
first. RESULT's text is only the fallback for a turn that wrote no text
block: an error, or a slash command the CLI answered locally."
  (if answer-parts
      (format nil "~{~a~^~%~%~}" answer-parts)
      (and result (gethash "result" result))))

(defun stop-abandoned-cli (process)
  "Terminate the CLI when its turn is left before it ended, e.g. on Ctrl-C.
RUN-PROGRAM puts it in a process group of its own, so the terminal's SIGINT
never reaches it and it would otherwise run on unseen."
  (when (sb-ext:process-alive-p process)
    (sb-ext:process-kill process sb-unix:sigterm)))

(defun call-claude (prompt on-event &key persist)
  "Run the claude CLI on PROMPT, calling ON-EVENT with each parsed JSON event
as it arrives, so the caller can render the turn while it is still working.
Only a PERSIST call is saved to the session the next turn resumes.
Returns (values answer-text session-id total-cost-usd rate-limit-info usage
context-usage)."
  (let* ((session-id (read-session-id))
         (args (claude-cli-args prompt session-id :persist persist))
         (process (sb-ext:run-program *claude-bin* args
                                       :output :stream :error :stream
                                       :external-format '(:utf-8 :replacement #\?)
                                       :wait nil :search t))
         (result nil)
         (answer-parts '())
         (rate-limit nil)
         (context-usage nil))
    (sb-thread:make-thread (lambda () (drain-stderr process)) :name "claude-stderr")
    (let ((finished nil))
      (unwind-protect
           (progn
             (loop for line = (read-line (sb-ext:process-output process) nil nil)
                   while line
                   unless (zerop (length line))
                     do (ignore-errors
                          (let* ((event (shasht:read-json line))
                                 (type (gethash "type" event)))
                            (funcall on-event event)
                            (setf answer-parts (append answer-parts (answer-texts event)))
                            (cond
                              ((equal type "rate_limit_event")
                               (setf rate-limit (gethash "rate_limit_info" event)))
                              ((equal type "result") (setf result event)))
                            ;; Only a "/context" reply carries this, straight from the
                            ;; CLI's own accounting -- the model-facing events never do.
                            (let ((cu (gethash "context_usage" event)))
                              (when cu (setf context-usage cu))))))
             (setf finished t))
        (unless finished (stop-abandoned-cli process))))
    (sb-ext:process-wait process)
    (values (answer-text answer-parts result)
            (gethash "session_id" result)
            (gethash "total_cost_usd" result)
            rate-limit
            (gethash "usage" result)
            context-usage)))

;;; --- usage reporting ---------------------------------------------------
;;; Printed just above the separator: where the account stands on the rolling
;;; 5h/7d rate-limit windows, and what the call cost.

(defparameter +reset-time-format+
  '((:year 4) #\- (:month 2) #\- (:day 2) #\Space
    (:hour 2) #\: (:min 2) #\Space :timezone))

(defun format-reset-time (epoch-seconds)
  "Reset instant in *TIMEZONE*, e.g. \"2026-09-23 03:59 CEST\"."
  (local-time:format-timestring nil (local-time:unix-to-timestamp epoch-seconds)
                                :format +reset-time-format+
                                :timezone (display-timezone)))

(defun format-remaining (epoch-seconds)
  "Human-readable countdown from now until EPOCH-SECONDS, e.g. \"2d 3h\" or
\"45m\"."
  (let* ((now (- (get-universal-time) +UNIX-EPOCH-UNIVERSAL-TIME+))
         (remaining (max 0 (- epoch-seconds now)))
         (days (floor remaining 86400))
         (hours (floor (mod remaining 86400) 3600))
         (minutes (floor (mod remaining 3600) 60)))
    (cond
      ((plusp days) (format nil "~dd ~dh" days hours))
      ((plusp hours) (format nil "~dh ~dm" hours minutes))
      (t (format nil "~dm" minutes)))))

(defun format-window (label window)
  (when window
    (let ((utilization (gethash "utilization" window))
          (resets-at (gethash "resetsAt" window)))
      (format nil "~a: ~,1f% used - resets ~a (in ~a)"
              label (* 100 utilization)
              (format-reset-time resets-at)
              (format-remaining resets-at)))))

(defun format-windows (rate-limit)
  "The Session(5h)/Week(7d) lines alone, empty string when RATE-LIMIT is nil."
  (let* ((windows (and rate-limit (gethash "unifiedWindows" rate-limit)))
         (five-hour (format-window "Session (5h)" (and windows (gethash "five_hour" windows))))
         (seven-day (format-window "Week (7d)" (and windows (gethash "seven_day" windows)))))
    (with-output-to-string (s)
      (when five-hour (format s "~a~%" five-hour))
      (when seven-day (format s "~a~%" seven-day)))))

(defun format-tokens (usage)
  "One line of per-call token counts: input and output, plus cache read and
creation when present."
  (when usage
    (let ((input (gethash "input_tokens" usage))
          (output (gethash "output_tokens" usage))
          (cache-read (gethash "cache_read_input_tokens" usage))
          (cache-creation (gethash "cache_creation_input_tokens" usage)))
      (format nil "Tokens: ~a in, ~a out~@[, ~a cache read~]~@[, ~a cache creation~]"
              (or input 0) (or output 0)
              (and cache-read (plusp cache-read) cache-read)
              (and cache-creation (plusp cache-creation) cache-creation)))))

(defun format-context (context-usage)
  "One line reporting the CLI's own /context read on the session's
context-window fill, e.g. \"Context: 1.4% used (14.1K / 1M tokens | 985.9K
tokens left)\". Fed by FETCH-CONTEXT-USAGE rather than derived from per-call
token counts, since the model-facing events never say how big the window
actually is -- guessing that window size is exactly the mistake this
replaces."
  (when context-usage
    (let ((percentage (gethash "percentage" context-usage))
          (total (gethash "total_tokens" context-usage))
          (window (gethash "raw_max_tokens" context-usage)))
      (format nil "Context: ~,1f% used (~a / ~a tokens | ~a tokens left)"
              percentage
              (format-count total)
              (format-count window)
              (format-count (max 0 (- window total)))))))

(defun usage-lines (cost rate-limit usage context-usage)
  (append (uiop:split-string (format-windows rate-limit) :separator '(#\Newline))
          (list (format-tokens usage)
                (format-context context-usage)
                (format nil "Cost: $~,4f this session" (or cost 0)))))

;;; --- authentication preflight -------------------------------------------
;;; The CLI owns the OAuth session; this only reads it back so a dead one
;;; reports what to do instead of surfacing as a NIL turn. expiresAt is epoch
;;; milliseconds and the refresh token has its own, later expiry: once even
;;; that is past, no retry can help -- only a fresh `claude /login` will.

(defun oauth-status ()
  "Return (values OK-P MESSAGE) for the CLI's stored OAuth session.
OK-P is NIL only when the access token is dead AND its refresh token has
expired too. Reads only, and never signals."
  (let ((path (merge-pathnames ".claude/.credentials.json" (user-homedir-pathname))))
    (cond
      ((not (probe-file path))
       (values nil "no credentials file; run `claude /login`"))
      (t
       (handler-case
           (with-open-file (s path)
             (let* ((j (shasht:read-json s))
                    (o (gethash "claudeAiOauth" j))
                    (access-exp  (or (gethash "expiresAt" o) 0))
                    (refresh-exp (or (gethash "refreshTokenExpiresAt" o) 0))
                    (now-ms (* 1000 (- (get-universal-time) +UNIX-EPOCH-UNIVERSAL-TIME+))))
               (cond
                 ((> access-exp now-ms) (values t "ok"))
                 ((> refresh-exp now-ms) (values t "access token stale but refresh token still valid"))
                 (t (values nil "OAuth session expired and could not be refreshed; run `claude /login`")))))
         (error (e) (values nil (format nil "could not read credentials: ~a" e))))))))

;;; --- entry point ------------------------------------------------------------

;;; Redefined below, once RUN exists for it to point at: this placeholder is
;;; only here so RUN can call USE without a forward reference.
(defun use () nil)

(defun fetch-context-usage ()
  "The CLI's own /context read on the just-resumed session's context-window
fill. Like /usage, /context is answered locally rather than by the model, so
this costs nothing and does not touch the conversation history. Works even
with no session started yet -- CALL-CLAUDE only adds --resume when there is
one, so this then just reports a fresh, empty session."
  (nth-value 5 (call-claude "/context" (lambda (event) (declare (ignore event))))))

(defun usage ()
  "Print the CLI's own /usage report, the exact reset countdown from the last
real call, and the current context-window fill. /usage and /context are both
answered locally by the CLI rather than by the model, so this costs nothing
and does not touch the conversation history -- and /usage carries no
rate-limit payload of its own, hence *LAST-RATE-LIMIT*."
  (multiple-value-bind (text) (call-claude "/usage" (lambda (event) (declare (ignore event))))
    (let ((context (format-context (fetch-context-usage))))
      (sb-thread:with-mutex (*output-lock*)
        (format t "~&~a~%" (strip-terminal-control-chars text))
        (let ((windows (format-windows *last-rate-limit*)))
          (when (plusp (length windows))
            (format t "~&~a" (grey windows))))
        (when context (format t "~&~a~%" (grey context)))
		(format t "~&~a ~a:~a~%" SEP (grey (recorded-agent-name)) (grey *model*))))))

(defun run (prompt)
  (use)
  (multiple-value-bind (authenticated message) (oauth-status)
    (unless authenticated
      (sb-thread:with-mutex (*output-lock*)
        (format t "~&~a~%~a~%~a~%" SEP (grey (format nil "Authentication: ~a" message)) SEP))
      (set-status STATUS-OK)
      (return-from run nil)))
  (set-status STATUS-THINKING)
  (print-rule (format nil "~a~%~%" *section-sep*))
  (multiple-value-bind (on-event flush-remaining-output) (make-stream-printer)
    (multiple-value-bind (text session-id cost rate-limit usage)
        (with-timing ((recorded-agent-name))
          (unwind-protect (call-claude prompt on-event :persist t)
            (end-tool-history-run)))
      (funcall flush-remaining-output)
      (unless session-id
        ;; The CLI answered without a session id: it failed before the model
        ;; ran -- auth, quota, or a crashed CLI. Show what it said rather than
        ;; committing an empty exchange to memory and printing NIL.
        (sb-thread:with-mutex (*output-lock*)
          (format t "~&~a~%~a~%~a~%" SEP
                  (grey (if (and text (plusp (length text))) text "[no response from the claude CLI]"))
                  SEP))
        (set-status STATUS-OK)
        (return-from run nil))
      (when session-id (write-session-id session-id))
      (when rate-limit (setf *last-rate-limit* rate-limit))
      (remember (append (recall)
                        (list (obj "role" "user" "content" prompt)
                              (obj "role" "assistant" "content" (strip-terminal-control-chars text)))))
      (let ((context-usage (fetch-context-usage)))
        (sb-thread:with-mutex (*output-lock*)
          (apply #'print-run-footer *model* (usage-lines cost rate-limit usage context-usage))))
      (set-status STATUS-OK))))

(defun use ()
  (setf *current-run-fn* #'run
        *current-model* *model*
        *memory-file* (pathname MEMORY-FILE)
        *system-message* '())
  (remember-agent "AGENT-CLAUDECODE")
  (set-status STATUS-OK)
  *model*)

(defun forget ()
  (forget-mem MEMORY-FILE)
  (reset-tool-history)
  (unpublish-session-id)
  (dolist (file (list SESSION-FILE FORK-FILE))
    (when (probe-file file)
      (delete-file file))))

(defun list-models ()
  (loop for name across *models*
        for index from 1
        do (format t "~&[~a] ~a~a~%" index name
				   (if (equal name *model*) " <--" ""))))

(defun set-model (num)
  (setf *model* (aref *models* (- num 1)))
  (use)
  *model*)

(defun model (&optional num)
  (when num
	(set-model num))
  (list-models)
  (or *model* "default"))

(defun list-efforts ()
  (loop for name across *efforts*
        for index from 1
        do (format t "~&[~a] ~a~a~%" index name
				   (if (equal name *effort*) " <--" ""))))

(defun set-effort (num)
  (setf *effort* (aref *efforts* (- num 1)))
  (use)
  *effort*)

(defun effort (&optional num)
  (when num
	(set-effort num))
  (list-efforts)
  (or *effort* "default"))

(defun set-timezone (name)
  "Set the timezone prompt headers and usage reset times are shown in, e.g.
\(set-timezone \"Asia/Tokyo\"). Unknown names are rejected rather than stored,
since rendering would silently fall back to UTC later on."
  (if (find-timezone name)
      (setf *timezone* name)
      (progn
        (format t "~&Unknown timezone: ~a (keeping ~a)~%" name *timezone*)
        *timezone*)))

(defun set-verbose (&optional (on (not *verbose*)))
  "Turn the verbose tool trace on or off, toggling when called with no
argument. With it on, every tool the CLI runs prints a grey line as it
happens -- name and arguments when it starts, a preview when it answers --
so a long turn shows what it is doing instead of going quiet."
  (setf *verbose* (and on t))
  (format t "~&Verbose: ~:[off~;on~]~%" *verbose*)
  *verbose*)

(defun verbose (&optional (on (not *verbose*)))
  "Shorthand for SET-VERBOSE, to type at the REPL."
  (set-verbose on))

(defun set-model-effort (model effort)
  (cc:model model)
  (format t "~a" common:SEP)
  (cc:effort effort))

(defun xlow ()
  (set-model-effort 4 2))

(defun low ()
  (set-model-effort 2 1))

(defun med ()
  (set-model-effort 2 2))

(defun high ()
  (set-model-effort 1 3))
