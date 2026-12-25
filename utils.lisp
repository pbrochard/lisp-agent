(defpackage :utils
  (:use :cl :cl-ansi-text :sb-thread)
  (:export #:grey #:colored #:obj #:hash-table-keys #:hash-table-values #:obj-to-string #:lisp-eval #:run-lisp-eval-tool #:lisp-eval-tool-name #:lisp-eval-tool-description #:lisp-eval-tool-parameters #:replace-all #:ref #:add-usage #:without-backquotes #:cut-to-width #:print-tool-trace #:remove-prefix #:round-to-1-decimal #:format-count
           #:with-timing #:format-timing #:reset-timings #:report-timings
           #:plain-text #:make-log-tee-stream #:flush-log-tee-stream #:print-secondary #:print-terminal-and-log
           #:print-rule #:*log-rule* #:begin-log-fence #:end-log-fence #:*log-fence*
           #:*timezone* #:find-timezone #:display-timezone))

(in-package :utils)

(defun colored (string color)
  "STRING in COLOR, a \"#rrggbb\" string. cl-ansi-text only ships the 8 basic
ANSI colors, so this needs a wider palette. :24bit (truecolor, 38;2;r;g;b)
looks right in a directly-attached terminal but many terminal
emulators/multiplexers -- tmux or screen without an explicit Tc/RGB override,
older terminal apps, some SSH/web terminals -- don't understand it and
silently render the default foreground color instead. :8bit (the 256-color
palette, 38;5;n) has been near-universally supported since the late 90s, so
COLOR is drawn from it, at its nearest."
  (let ((*color-mode* :8bit))
    (with-output-to-string (s)
      (with-color (color :stream s)
        (write-string string s)))))

(defun grey (string)
  (colored string "#808080"))

;;; --- local time -------------------------------------------------------
;;; The container runs in UTC; times shown to the user are in *TIMEZONE*.

(defparameter *timezone* "Europe/Paris"
  "IANA zone the times shown to the user are rendered in, resolved against
local-time's bundled zoneinfo. A fixed UTC offset would be wrong half the
year anywhere that keeps DST.")

(defparameter *timezone-repository-loaded* nil)

(defun load-timezone-repository-once ()
  "local-time answers NIL for every zone name until its repository is read,
rather than complaining, so read it on first use -- it costs ~50ms."
  (unless *timezone-repository-loaded*
    (local-time:reread-timezone-repository)
    (setf *timezone-repository-loaded* t)))

(defun find-timezone (name)
  "The local-time timezone object for IANA NAME, or NIL if there is no such zone."
  (load-timezone-repository-once)
  (ignore-errors (local-time:find-timezone-by-location-name name)))

(defun display-timezone ()
  (or (find-timezone *timezone*) local-time:+utc-zone+))

;;; --- tiny JSON helpers -------------------------------------------------
;;; shasht reads JSON objects as hash tables; OBJ builds them going out.

(defun obj (&rest kvs)
  (loop with h = (make-hash-table :test #'equal)
        for (k v) on kvs by #'cddr
        do (setf (gethash k h) v)
        finally (return h)))

(defun hash-table-keys (hash-table)
  (loop for key being the hash-keys of hash-table collect key))

(defun hash-table-values (hash-table)
  (loop for value being the hash-values of hash-table collect value))

(defun obj-to-string (obj)
  (with-output-to-string (str)
	(maphash (lambda (k v)
			   (format str "~&  ~a: ~a" k
					   (if (equal (type-of v) 'HASH-TABLE)
						   (obj-to-string v)
						   v)))
			 obj)))

;;; --- the tool: a Lisp REPL ---------------------------------------------
(defparameter *tool-output-limit* 20000
  "The most characters of what a form prints that LISP-EVAL hands back to
the model, so a form dumping a large file does not flood its context.")

(defun eval-form-string (form-string)
  "FORM-STRING read and evaluated, its value printed, or the error it raised."
  (handler-case
      (format nil "~s" (eval (read-from-string form-string)))
    (error (e) (format nil "ERROR: ~a" e))))

(defun lisp-eval (form-string)
  "The agent's hands. Read a form, eval it, print what came back. What the
form prints is captured rather than let through to the terminal, and so to
the session log, where it ran unbounded and unfenced: the model gets it
above the value, cut to *TOOL-OUTPUT-LIMIT* characters, and the terminal
only the few lines PRINT-TOOL-TRACE shows."
  (let* ((value nil)
         (output (with-output-to-string (out)
                   (let ((*standard-output* out)
                         (*error-output* out)
                         (*trace-output* out))
                     (setf value (eval-form-string form-string))))))
    (if (zerop (length output))
        value
        (format nil "Printed output:~%~a~@[~%... (cut, ~a characters in all)~]~%Returned value: ~a"
                (subseq output 0 (min (length output) *tool-output-limit*))
                (and (> (length output) *tool-output-limit*) (length output))
                value))))


;;; --- the tool, shared across agents ------------------------------------
;;; Each provider's EXECUTE extracts the tool name and args differently,
;;; but they all dispatch to the same LISP-EVAL tool. This is that common
;;; core: NAME is the requested tool, ARGS a hash-table of its arguments.

(defun run-lisp-eval-tool (name args)
  "Dispatch one tool call to LISP-EVAL; return its printed result."
  (if (string= name "lisp-eval")
      (lisp-eval (gethash "form" args))
      (format nil "ERROR: unknown tool ~a" name)))


;;; --- the lisp-eval tool, as advertised to the model ---------------------
;;; Every agent exposes the same single tool. Its name, description and
;;; JSON parameter schema are shared here; each agent wraps them in its
;;; own provider-specific envelope ("function"/"parameters", Gemini's
;;; "function_declarations", Claude's "input_schema", ...).

(defun lisp-eval-tool-name ()
  "The name the model calls to run Lisp."
  "lisp-eval")

(defun lisp-eval-tool-description ()
  "What LISP-EVAL does, in words the model understands."
  "Evaluate a Common Lisp form and return the printed result. Use this for computation, list manipulation, anything.")

(defun lisp-eval-tool-parameters ()
  "The JSON-schema object describing LISP-EVAL's single FORM argument."
  (obj "type" "object"
       "properties"
       (obj "form"
            (obj "type" "string"
                 "description"
                 "A single Common Lisp form, e.g. (reduce #'+ (loop for i from 1 to 100 collect i))"))
       "required" (vector "form")))

;;; --- String helpers ----------------------------------------------------
(defun replace-all (string part replacement)
  "Replace all occurrences of PART in STRING with REPLACEMENT."
  (with-output-to-string (out)
    (loop with part-len = (length part)
          for old-pos = 0 then (+ pos part-len)
          for pos = (search part string :start2 old-pos)
          do (write-string string out :start old-pos :end (or pos (length string)))
          when pos do (write-string replacement out)
          while pos)))

(defun remove-prefix (string prefix)
  "Removes PREFIX from the start of STRING if it exists."
  (let ((len-p (length prefix))
        (len-s (length string)))
    (if (and (<= len-p len-s)
             (string= prefix string :end2 len-p))
        (subseq string len-p) ; Return string starting after the prefix
        string)))             ; Return the original string untouched

;;; --- numeric helpers -----------------------------------------------------

(defun round-to-1-decimal (x)
  (/ (round (* x 10)) 10.0))

(defun format-count (n)
  "N as a human-readable count, e.g. 1000000 => \"1M\", 985882 => \"985.9K\",
342 => \"342\". Mirrors how the Claude Code CLI abbreviates its own token
counts in its /context report."
  (flet ((trimmed (x)
           (let ((r (round-to-1-decimal x)))
             (if (= r (round r))
                 (format nil "~d" (round r))
                 (format nil "~,1f" r)))))
    (cond
      ((>= n 1000000) (format nil "~aM" (trimmed (/ n 1000000.0))))
      ((>= n 1000) (format nil "~aK" (trimmed (/ n 1000.0))))
      (t (format nil "~d" n)))))

;;; --- nested access helper ----------------------------------------------
;;; Walk nested hash tables / vectors. shasht reads JSON objects as hash
;;; tables and arrays as vectors; REF handles a mix of string keys
;;; (hash lookups) and integer indices (vector lookups).
;;;   (ref x "choices" 0 "message")   ; Gemini: (ref x "candidates" 0 "content")

(defun ref (table &rest keys)
  "Walk nested hash tables / vectors: (ref x \"choices\" 0 \"message\")"
  (reduce (lambda (acc key)
            (etypecase key
              (string (gethash key acc))
              (integer (aref acc key))))
          keys :initial-value table))
;;; --- token usage of a turn -------------------------------------------------
;;; A turn that runs tools calls the model once per round, and each call is
;;; billed for the whole history it resends, so what a turn cost is the sum
;;; of its calls' usage, not the last one's. Every provider reports usage in
;;; its own shape; summing it field by field keeps that shape, so each
;;; agent's own formatter reads the total as it reads a single reply.

(defun add-usage (total usage)
  "A new usage object: TOTAL with USAGE added field by field. Numbers are
summed, nested objects summed the same way, and any other value taken from
USAGE. Missing or null values in USAGE leave TOTAL's alone, and a USAGE that
is not an object (NIL, or a JSON null) returns TOTAL unchanged. TOTAL may be
NIL, for the first call of a turn."
  (if (not (hash-table-p usage))
      total
      (let ((sum (make-hash-table :test #'equal)))
        (when (hash-table-p total)
          (maphash (lambda (key value) (setf (gethash key sum) value)) total))
        (maphash (lambda (key value)
                   (let ((old (gethash key sum)))
                     (cond ((or (null value) (eq value :null)))
                           ((numberp value)
                            (setf (gethash key sum) (+ (if (numberp old) old 0) value)))
                           ((hash-table-p value)
                            (setf (gethash key sum) (add-usage old value)))
                           (t (setf (gethash key sum) value)))))
                 usage)
        sum)))

;;; --- timing ----------------------------------------------------------------
;;; Measure how long each agent's model work takes, per invocation, so the
;;; cost of a RUN can be compared across agent types. The agent type is passed
;;; in by the caller (each agent's RUN knows its own RECORDED-AGENT-NAME);
;;; utils loads before any agent, so it must not depend on common.
;;;
;;; Two clocks are kept, per invocation:
;;;   :wall  get-internal-real-time  -- everything, including waiting on the
;;;                                     network, which is most of a turn
;;;   :run   get-internal-run-time   -- CPU only, GC and blocking excluded
;;; Invocations are recorded rather than aggregated in place: a sum cannot be
;;; un-summed back into a distribution, and the raw samples are cheap.

(defparameter *timings* (make-hash-table :test #'equal)
  "Agent type (a string) -> a list of invocations, newest first, each
(:wall UNITS :run UNITS).")

(defparameter *timings-lock* (make-mutex :name "utils-timings")
  "Serializes pushes into *TIMINGS*: agent-claudecode's RUN can be reached
from more than one thread, so there is no single-threaded assumption here.")

(defun record-timing (agent-type wall run)
  "Add one invocation of AGENT-TYPE, both times in internal time units."
  (with-mutex (*timings-lock*)
    (push (list :wall wall :run run)
          (gethash agent-type *timings*))))

(defun reset-timings ()
  "Discard every recorded invocation."
  (with-mutex (*timings-lock*)
    (clrhash *timings*)))

(defun seconds (units)
  "Internal time UNITS as seconds, a float."
  (/ units (float internal-time-units-per-second 1.0)))

(defun format-duration (seconds)
  "SECONDS as a short readable string: a whole-second count above one
second, milliseconds below it, so a fast call does not read as 0.46s and a
slow one does not read as 8321ms."
  (if (>= seconds 1.0)
      (format nil "~,2fs" seconds)
      (format nil "~dms" (round (* seconds 1000)))))

(defmacro with-timing ((agent-type) &body body)
  "Run BODY as one invocation of AGENT-TYPE (a string), timing it with both
clocks, and return BODY's value unchanged."
  (let ((type (gensym "TYPE")) (t0 (gensym "T0")) (r0 (gensym "R0")))
    `(let ((,type ,agent-type)
           (,t0 (get-internal-real-time))
           (,r0 (get-internal-run-time)))
       (multiple-value-prog1
           (progn ,@body)
         (record-timing ,type
                        (- (get-internal-real-time) ,t0)
                        (- (get-internal-run-time) ,r0))))))

(defun format-timing (agent-type)
  "The last invocation of AGENT-TYPE as one line -- wall then cpu time -- or
NIL when it has never been timed. What a RUN prints on its closing line."
  (let ((samples (gethash agent-type *timings*)))
    (when samples
      (let* ((latest (first samples))
             (wall (seconds (getf latest :wall)))
             (run (seconds (getf latest :run))))
        (format nil "Times: ~a wall, ~a cpu"
                (format-duration wall) (format-duration run))))))

(defun sample-line (agent-type)
  "A compact summary of AGENT-TYPE's invocations: count, wall total/mean/
min/max, and mean cpu."
  (let* ((samples (gethash agent-type *timings*))
         (n (length samples)))
    (when (plusp n)
      (let* ((walls (mapcar (lambda (s) (seconds (getf s :wall))) samples))
             (runs  (mapcar (lambda (s) (seconds (getf s :run))) samples))
             (sum (lambda (xs) (reduce #'+ xs)))
             (mean (lambda (xs) (/ (funcall sum xs) n))))
        (format nil "~a: ~d run~:p, wall ~a total, ~a mean, ~a min, ~a max | cpu ~a mean"
                agent-type n
                (format-duration (funcall sum walls))
                (format-duration (funcall mean walls))
                (format-duration (apply #'min walls))
                (format-duration (apply #'max walls))
                (format-duration (funcall mean runs)))))))

(defun report-timings (&key (prefix "Times: "))
  "Print one summary line per agent type that has been timed; return the
count of agent types reported. PREFIX goes before each line -- the
manual call keeps its default, while the exit hook passes \"\" and
frames the block with a header of its own instead."
  (let ((types (sort (hash-table-keys *timings*) #'string<)))
    (if types
        (progn
          (dolist (type types) (format t "~&~a~a~%" prefix (sample-line type)))
          (length types))
        (progn (format t "~&No timings recorded.~%") 0))))

;;; --- timings at exit --------------------------------------------------------
;;; The timing table lives only in memory, so it is gone the moment the image
;;; exits. Print the summary once, on the way out, when anything was recorded
;;; -- otherwise every bare REPL exit would print an empty report. SBCL runs
;;; *EXIT-HOOKS* from EXIT, so this fires for (quit), (sb-ext:exit) and a plain
;;; end-of-input alike; a SIGKILL (docker rm -f) is the one case it cannot
;;; cover, and nothing can.

(defun report-timings-at-exit ()
  "Print the timing summary on the way out, but only when something was
recorded: a session that timed nothing exits quietly. Failures are swallowed,
since a reporting problem must never keep SBCL from exiting."
  (ignore-errors
    (unless (zerop (hash-table-count *timings*))
      (format t "~&~a~%Times:~%"
              "___________________________________________________________________________")
      (report-timings :prefix "")
      (finish-output))))

(pushnew #'report-timings-at-exit sb-ext:*exit-hooks*)

;;; --- plain text ---------------------------------------------------------
;;; What a terminal shows, minus everything only a terminal understands:
;;; colours, cursor moves, titles. For files read in an editor, where an
;;; escape sequence is noise rather than colour.

(defun escape-sequence-end (string start)
  "The index just past the escape sequence whose ESC is at START: a CSI
\(ESC [ ... final byte), an OSC (ESC ] ... BEL or ESC \\), or ESC plus one
character. The end of STRING when the sequence is cut short."
  (let ((len (length string))
        (introducer (and (< (1+ start) (length string)) (char string (1+ start)))))
    (case introducer
      (#\[ (let ((final (position-if (lambda (ch) (char<= #\@ ch #\~)) string :start (+ start 2))))
             (if final (1+ final) len)))
      (#\] (let ((bel (position (code-char 7) string :start (+ start 2)))
                 (st (search (coerce '(#\Escape #\\) 'string) string :start2 (+ start 2))))
             (cond ((and bel (or (null st) (< bel st))) (1+ bel))
                   (st (+ st 2))
                   (t len))))
      ((nil) len)
      (t (+ start 2)))))

(defun control-char-p (ch)
  "A character a terminal acts on instead of showing; tab and newline are
kept since they are layout, not control."
  (let ((code (char-code ch)))
    (and (not (member ch '(#\Tab #\Newline)))
         (or (< code 32) (= code 127)))))

(defun plain-text (string)
  "STRING without its escape sequences and control characters."
  (if (notany #'control-char-p string)
      string
      (with-output-to-string (out)
        (loop with i = 0
              while (< i (length string))
              do (let ((ch (char string i)))
                   (cond ((char= ch #\Escape) (setf i (escape-sequence-end string i)))
                         ((control-char-p ch) (incf i))
                         (t (write-char ch out) (incf i))))))))

;;; --- log tee stream ---------------------------------------------------------
;;; An output stream that shows everything on the terminal as it comes and
;;; copies it, as plain text, to a log file. The log is written a whole line
;;; at a time: an escape sequence is never split across two writes, and a
;;; `tail -F` of the log sees the text live, a line behind the terminal.

(defclass log-tee-stream (sb-gray:fundamental-character-output-stream)
  ((terminal :initarg :terminal :reader tee-terminal)
   (log :initarg :log :reader tee-log)
   (line :initform (make-string-output-stream) :reader tee-line)
   (fence :initform nil :accessor tee-fence)
   (log-last :initform nil :accessor tee-log-last
             :documentation "What the last line copied to the log is: :TEXT,
:BLANK, :FENCE or :RULE, NIL before the first one.")))

(defun make-log-tee-stream (terminal log)
  (make-instance 'log-tee-stream :terminal terminal :log log))

(defparameter *log-fence* "`````"
  "The line opening and closing a fenced block in the log. Output streams in,
so its longest run of backticks is not known when the fence opens: this one
is longer than markdown's own fences.")

(defun write-fence-line (stream)
  (write-string (format nil "~a~%" *log-fence*) (tee-log stream))
  (finish-output (tee-log stream))
  (setf (tee-log-last stream) :fence))

(defun last-line-kind (text)
  "Whether the last line TEXT ends with is :BLANK or :TEXT."
  (let* ((end (if (char= #\Newline (char text (1- (length text)))) (1- (length text)) (length text)))
         (start (let ((newline (position #\Newline text :end end :from-end t)))
                  (if newline (1+ newline) 0))))
    (if (every (lambda (ch) (member ch '(#\Space #\Tab))) (subseq text start end)) :blank :text)))

(defun write-log-line (stream line)
  (when (eq (tee-fence stream) :wanted)
    (setf (tee-fence stream) :open)
    (write-fence-line stream))
  (let ((text (plain-text line)))
    (write-string text (tee-log stream))
    (finish-output (tee-log stream))
    (when (plusp (length text))
      (setf (tee-log-last stream) (last-line-kind text)))))

(defun flush-log-tee-stream (stream)
  "Copy the unfinished last line to the log, ended with a newline so what
the log gets next starts on its own line."
  (let ((rest (get-output-stream-string (tee-line stream))))
    (when (plusp (length rest))
      (write-log-line stream (format nil "~a~%" rest)))))

(defmethod sb-gray:stream-write-char ((stream log-tee-stream) ch)
  (write-char ch (tee-terminal stream))
  (write-char ch (tee-line stream))
  (when (char= ch #\Newline)
    (write-log-line stream (get-output-stream-string (tee-line stream))))
  ch)

(defmethod sb-gray:stream-write-string ((stream log-tee-stream) string &optional (start 0) end)
  (loop for i from start below (or end (length string))
        do (sb-gray:stream-write-char stream (char string i)))
  string)

;; The terminal knows its column; the log does not need one.
(defmethod sb-gray:stream-line-column ((stream log-tee-stream))
  (sb-kernel:charpos (tee-terminal stream)))

(defmethod sb-gray:stream-finish-output ((stream log-tee-stream))
  (finish-output (tee-terminal stream)))

(defmethod sb-gray:stream-force-output ((stream log-tee-stream))
  (force-output (tee-terminal stream)))

;;; --- log fences -------------------------------------------------------------
;;; Lisp output copied to the log goes in a fenced block, or the rendered
;;; markdown mashes its lines together. The fence opens on the first line
;;; written after BEGIN-LOG-FENCE, so output-less code leaves no empty block.

(defun begin-log-fence (stream)
  "Copy what STREAM writes next to its log inside a fenced block."
  (when (and (typep stream 'log-tee-stream) (null (tee-fence stream)))
    (flush-log-tee-stream stream)
    (setf (tee-fence stream) :wanted)))

(defun end-log-fence (stream)
  "Close the block BEGIN-LOG-FENCE opened, if anything was written in it."
  (when (typep stream 'log-tee-stream)
    (flush-log-tee-stream stream)
    (when (eq (tee-fence stream) :open)
      (write-fence-line stream))
    (setf (tee-fence stream) nil)))

;;; --- secondary notes ----------------------------------------------------------
;;; What is grey on the terminal (usage, timing) is secondary. The session log
;;; is read both raw in vi and rendered as markdown, so there it becomes a
;;; blockquote: a light "> " prefix in vi, muted grey once rendered, kept apart
;;; so it neither merges with the answer above nor with the separator below.

(defparameter *markdown-specials* "\\`*_<>[]~#|")

(defun escape-markdown (string)
  (with-output-to-string (out)
    (loop for ch across string
          do (when (find ch *markdown-specials*) (write-char #\\ out))
             (write-char ch out))))

(defun markdown-quote (lines)
  "LINES as one markdown blockquote, one line each: two trailing spaces break
the line, invisible in vi where a trailing backslash is not. The last line
breaks too, so a line written right under the quote, which markdown joins to
it, still starts a line of its own."
  (format nil "~{> ~a  ~%~}"
          (mapcar #'escape-markdown lines)))

(defun write-terminal-only (stream string)
  (write-string string (tee-terminal stream)))

(defun write-log-only (stream string)
  (flush-log-tee-stream stream)
  (write-log-line stream string))

(defun print-terminal-and-log (terminal-text log-text &optional (stream *standard-output*))
  "TERMINAL-TEXT on a fresh line of the terminal, and LOG-TEXT in its place
in the session log when STREAM copies to it."
  (fresh-line stream)
  (if (typep stream 'log-tee-stream)
      (progn (write-terminal-only stream terminal-text)
             (write-log-only stream log-text))
      (write-string terminal-text stream)))

(defun log-gap (stream)
  "The blank line a block about to be copied to STREAM's log needs above it,
when the line there is text, which markdown would join the block to. Nothing
under a blank line, a fence or a rule, so the log stays compact around its
separators."
  (if (and (typep stream 'log-tee-stream) (eq (tee-log-last stream) :text))
      (string #\Newline)
      ""))

(defun print-secondary (lines &optional (stream *standard-output*))
  "LINES, NILs and blanks skipped, in grey on the terminal and as a
markdown blockquote in the session log when STREAM copies to it."
  (let ((lines (remove-if (lambda (line) (zerop (length line)))
                          (mapcar (lambda (line) (string-trim " " (or line ""))) lines))))
    (when lines
      (fresh-line stream)
      (print-terminal-and-log (format nil "~{~a~%~}" (mapcar #'grey lines))
                              (format nil "~a~a" (log-gap stream) (markdown-quote lines))
                              stream))))

(defparameter *log-rule* (format nil "~{~a~^ ~}" (make-list 38 :initial-element "-"))
  "The rule separating the parts of a run in the session log, a markdown
thematic break of spaced dashes: unlike a solid line of dashes, it never
underlines the line of text above it as a heading, in markdown as in vim, so
it needs no blank line on either side.")

(defun print-rule (terminal-text &optional (stream *standard-output*))
  "TERMINAL-TEXT on a fresh line of the terminal, and *LOG-RULE* in its place
in the session log, right under what precedes it."
  (fresh-line stream)
  (print-terminal-and-log terminal-text (format nil "~a~%" *log-rule*) stream)
  (when (typep stream 'log-tee-stream)
    (setf (tee-log-last stream) :rule)))

;;; --- the tool call on the terminal and in the session log ----------------
;;; A form and its result can run to hundreds of lines, and the terminal is
;;; copied to session.md: each call shows a few lines of both, in a fenced
;;; block of the log, with no backquote a markdown viewer could pair with the
;;; log's fences. The model still gets the result in full.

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

(defun cut-to-width (line width)
  "LINE cut to WIDTH characters, the last one an ellipsis when it was longer."
  (if (> (length line) width)
      (concatenate 'string (subseq line 0 (1- width)) "…")
      line))

(defparameter *tool-trace-lines* 3
  "The most lines of a tool call's form, and of its result, the trace shows.")

(defparameter *tool-trace-width* 100
  "The most characters a tool trace line takes, its indentation included.")

(defun preview-lines (text)
  "TEXT's lines without control characters or backquotes, at most
*TOOL-TRACE-LINES* of them: past that, the first ones, a line counting those
left out, and the last one, which for a result is the value returned."
  (let* ((lines (uiop:split-string
                 (string-trim '(#\Newline #\Space)
                              (without-backquotes (plain-text (remove #\Return (substitute #\Space #\Tab text)))))
                 :separator '(#\Newline)))
         (hidden (- (length lines) *tool-trace-lines*)))
    (if (plusp hidden)
        (append (subseq lines 0 (1- *tool-trace-lines*))
                (list (format nil "... (~a more line~:p)" (1+ hidden))
                      (car (last lines))))
        lines)))

(defun trace-block (first-prefix prefix text)
  "TEXT's preview lines, the first behind FIRST-PREFIX and the others behind
PREFIX, each cut to *TOOL-TRACE-WIDTH*."
  (loop for line in (preview-lines text)
        for lead = first-prefix then prefix
        collect (cut-to-width (concatenate 'string lead line) *tool-trace-width*)))

(defun print-tool-trace (form result)
  "Show a tool call: a few lines of FORM, then of RESULT, greyed, in their own
fenced block of the session log."
  (begin-log-fence *standard-output*)
  (fresh-line)
  (dolist (line (append (trace-block "  ⤷ " "    " (princ-to-string form))
                        (trace-block "    => " "       " (princ-to-string result))))
    (format t "~a~%" (grey line)))
  (end-log-fence *standard-output*))
