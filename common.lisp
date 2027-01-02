(defpackage :common
  (:use :cl :utils :cl-ansi-text :uiop)
  (:export #:SYSTEM-PROMPT #:*CURRENT-RUN-FN* #:*current-model* #:*MEMORY-FILE* #:*SYSTEM-MESSAGE* #:SEP #:PRINT-SEP #:RECALL
		   #:REMEMBER #:FORGET-MEM #:FORGET-ALL #:BASH #:CD #:LS #:SET-STATUS #:STATUS-THINKING #:STATUS-OK #:print-model-ids #:model-id
		   #:RVI #:*SESSION-LOG* #:GET-PROMPT #:EP #:RP #:P #:ENP #:NP #:R #:HELP #:REMEMBER-AGENT #:RECALL-AGENT #:USE-RECORDED-AGENT #:RECORDED-AGENT-NAME #:TIMINGS #:PRINT-RUN-FOOTER #:PRINT-ANSWER #:*SECTION-SEP* #:SESSION-NAME
		   #:HANDOFF #:PICKUP #:PURPOSE #:PU #:RECALL-SESSION-STATUS)
  (:nicknames :c :co))

(in-package :common)

(defconstant SYSTEM-PROMPT "You are a helpful agent with a live Common Lisp REPL. Prefer computing answers with lisp-eval over guessing. Your conversation history persists across sessions. You live in a Docker container without sudo or root access. Ask if you need a software to perform a task.")

(defparameter *current-run-fn* nil)
(defparameter *current-model* "")

(defparameter *editor* "/usr/bin/vi")
(defconstant PROMP_PATH "/agent/data/prompt.md")

(defconstant SEP (green  "___________________________________________________________________________"))
;; Opens a section inside a run -- the reply, then the usage report -- so the
;; reply stands out from the thinking or tool calls before it, in the session
;; log too, where the thinking loses its grey. Written with PRINT-RULE, which
;; puts the log's own rule in its place.
(defparameter *section-sep* (green (make-string 75 :initial-element #\-)))
(defconstant STATUS-THINKING " thinking...")
(defconstant STATUS-OK "")

(defmacro defalias (alias original)
  "Make ALIAS share ORIGINAL's function object, so calling ALIAS doesn't add an extra funcall."
  `(setf (fdefinition ',alias) (fdefinition ',original)))

;; TIMINGS is a shortcut for REPORT-TIMINGS, the same way EP/RP/NP
;; shorten the prompt commands.
(defalias timings report-timings)

(defun print-sep ()
  (format t "~&~a~%" SEP))

(defun print-prompt (prompt)
  "PROMPT in yellow, a blank line away from the separator naming the agent
and model that ends the run before."
  (print-terminal-and-log (string #\Newline) "")
  (format t "~a~%" (yellow prompt)))

;;; --- memory ---------------------------------------------------------------
;;; Messages are already a list of hash tables, i.e. already JSON.
;;; So memory is nothing more than writing that list down and reading it back.

(defparameter *memory-file*
  (pathname (or (uiop:getenv "AGENT_MEMORY") "/agent/data/memory.json")))

(defparameter *system-message* '())

(defun remember (messages)
  (with-open-file (out *memory-file* :direction :output :if-exists :supersede)
    (shasht:write-json (coerce messages 'vector) out))
  messages)

(defun recall ()
  (if (probe-file *memory-file*)
      (coerce (with-open-file (in *memory-file*) (shasht:read-json in)) 'list)
      *system-message*))

(defun forget-mem (&optional (memory-file *memory-file*))
  (let ((memory-file (pathname memory-file)))
    (when (probe-file memory-file) (delete-file memory-file))
    (format t "~&Memory wiped: ~a.~%~a~%" memory-file SEP)))

;;; --- current agent ---------------------------------------------------------
;;; Which agent USE last selected is remembered across processes, so a fresh
;;; LOAD.LISP comes back up on the agent you were just talking to instead of
;;; a hard-coded one. Only the package name is written: the agent's own USE
;;; rebuilds everything else (run function, model, memory file) on the way
;;; back in, so nothing but a name needs to survive.

(defparameter *agent-file*
  (pathname (or (uiop:getenv "AGENT_STATE") "/agent/data/agent"))
  "Where the name of the last agent selected with USE is kept.")

(defparameter *session-log*
  (pathname (or (uiop:getenv "AGENT_SESSION_LOG") "/agent/data/session.md")))

(defparameter *current-log-name* "current-log"
  "The symlink follow-claude-tools.sh follows, next to the session log.")

(defun agent-log-name (package-name)
  "The name of the file PACKAGE-NAME's tool calls are written in: its own
TOOLS-FILE when it has one, otherwise the session log."
  (let ((tools-file (find-symbol "TOOLS-FILE" package-name)))
    (file-namestring (if (and tools-file (boundp tools-file))
                         (symbol-value tools-file)
                         *session-log*))))

;; A relative target, so the link also resolves on the host, where the data
;; directory has another path.
(defun link-current-log (package-name)
  (uiop:run-program (list "ln" "-sfn" (agent-log-name package-name)
                          (format nil "~a~a" (directory-namestring *session-log*)
                                  *current-log-name*))))

(defun remember-agent (package-name)
  "Record PACKAGE-NAME as the current agent. Called by each agent's USE."
  (link-current-log package-name)
  (with-open-file (out *agent-file* :direction :output :if-exists :supersede
                                   :if-does-not-exist :create)
    (format out "~a~%" package-name)))

(defun recall-agent ()
  "The package of the last agent selected, or NIL when none was ever
recorded (or the recorded name no longer names a package). FIND-PACKAGE
takes a nickname too, so a file hand-edited to \"cc\" still resolves."
  (when (probe-file *agent-file*)
    (with-open-file (in *agent-file*)
      (let ((name (string-trim '(#\Space #\Tab #\Newline)
                               (read-line in nil ""))))
        (and (plusp (length name)) (find-package name))))))

(defun recorded-agent-name (&optional (default "AGENT-CLAUDECODE"))
  "The name of the agent USE-RECORDED-AGENT would select, as a short
lower-case label: the package name with its leading AGENT- dropped, so
AGENT-DEEPSEEK reads as \"deepseek\". Read non-destructively from the same
source USE-RECORDED-AGENT uses (the agent file), so SET-STATUS can label the
status with the recorded agent without re-selecting it -- calling
USE-RECORDED-AGENT here would recurse, since every agent's USE calls
SET-STATUS."
  (flet ((short (name)
           (let ((name (string-downcase name)))
             (if (and (> (length name) 6) (string= "agent-" name :end2 6))
                 (subseq name 6)
                 name))))
    (short (if (recall-agent) (package-name (recall-agent)) default))))

(defun use-recorded-agent (&optional (default "AGENT-CLAUDECODE"))
  "Select the agent last chosen with USE, falling back to DEFAULT (by name)
when nothing is recorded or the recorded one is gone. Print the agent
that ends up current, with the model USE returned, so a fresh load
says which agent it came up on. Returns the package now current."
  (let* ((package (or (recall-agent) (find-package default)))
         (use (and package (find-symbol "USE" package))))
    (if (and use (fboundp use))
        (progn (format t "~&~a~%~a ~a~%" SEP (grey (string-downcase (package-name package))) (funcall use))
               package)
        (let ((fallback (find-symbol "USE" (find-package default))))
          (warn "No usable agent recorded; falling back to ~a." default)
          (format t "~&~a~%~a ~a~%" SEP (grey (string-downcase default)) (funcall fallback))
          (find-package default)))))

;; Package names, not literal SYMBOL-QUALIFIED::NAMES: common.lisp loads
;; before any agent package exists, so the reader would choke on a
;; package-qualified symbol at load time. FIND-PACKAGE/FIND-SYMBOL resolve
;; by name at call time instead, once everything is actually loaded.
(defparameter *agent-packages* '("AGENT-CLAUDE" "AGENT-GEMINI" "AGENT-OLLAMA" "AGENT-CLAUDECODE" "AGENT-DEEPSEEK" "AGENT-MISTRAL" "AGENT-THAURA" "AGENT-CHATGPT"))

;;; --- help ---------------------------------------------------------------
;;; A short catalogue of what you can type at the REPL: first the commands
;;; common.lisp adds to every agent, then the agents themselves with the
;;; aliases that select each one. The aliases are read from each package's
;;; own nickname list at call time, so adding a nickname to an agent's
;;; DEFPACKAGE is enough to have it show up here.

(defparameter *agent-blurbs*
  '(("AGENT"            . "OpenRouter -- any model it front-ends")
    ("AGENT-CLAUDE"     . "Anthropic API, straight")
    ("AGENT-GEMINI"     . "Google Gemini API")
    ("AGENT-OLLAMA"     . "Local models via the Ollama server")
    ("AGENT-CLAUDECODE" . "Drives the `claude` CLI (subscription auth)")
    ("AGENT-DEEPSEEK"   . "DeepSeek API")
    ("AGENT-MISTRAL"    . "Mistral API")
    ("AGENT-THAURA"     . "Thaura API")
    ("AGENT-CHATGPT"    . "OpenAI API"))
  "One line about what each agent talks to, keyed by package name.")

(defparameter *command-groups*
  '(("Prompts"
     ("ep"   . "edit the pending prompt")
     ("enp"  . "edit a fresh prompt (discard any pending one)")
     ("rp"   . "run the pending prompt as it stands")
     ("p"    . "edit the prompt, then run it (type `!no!` in the prompt to prevent running)")
     ("np"   . "edit a fresh prompt, then run it")
     ("r"    . "alias of np")
     ("rvi"  . "write prompts in vi under the session log: :wq runs, :q skips, :cq or !q leaves")
     ("(...)" . "a prompt starting with ( is evaluated as Lisp, e.g. (model 3), never sent"))
    ("Models"
     ("model" . "list this agent's models, numbered, or switch to model N: (model 3)")
     ("llm"   . "list this agent's models with full details"))
    ("Session"
     ("run"    . "send a prompt straight to the current agent: (run \"...\")")
     ("use"    . "make this agent the current one and report its model")
     ("forget" . "wipe this agent's conversation memory")
     ("usage"   . "report this account's usage: cost, balance or tokens")
     ("handoff" . "have the agent write where its work stands, for another session: (handoff \"topic\")")
     ("pickup"  . "take over a handoff note: (pickup \"topic\"), or list the notes: (pickup)")
     ("purpose" . "show what this session works on in its status: (purpose \"Work on KPI\"), (pu \"KPI\") for short, (purpose \"\") to clear")
     ("recall-session-status" . "go back to the directory, model and effort the session was left with"))
    ("Timing"
     ("timings"        . "shortcut for report-timings")
     ("report-timings" . "how long each agent type's last run took: wall and cpu")
     ("reset-timings"  . "discard the recorded run timings"))
    ("Shell"
     ("bash" . "drop into a bash shell")
     ("cd"   . "change directory: (cd \"/tmp\")")
	 ("ls"   . "list directory")))
  "REPL commands shared by every agent, grouped by what they are for.
Each entry is (COMMAND . DESCRIPTION); COMMAND is the short name to type.")

;;; Some commands are aliases for the same function (R is NP, etc.), so the
;;; catalogue shows the canonical names and notes the aliases in their
;;; descriptions rather than listing a line for each spelling.
(defun agent-aliases (package-name)
  "The nicknames of PACKAGE-NAME that name an agent to type at the REPL,
sorted, or NIL when the package is not loaded. The package's full name is
excluded: it is shown separately, with the aliases listed under it."
  (let ((package (find-package package-name)))
    (when package
      (sort (remove (string-downcase package-name)
                    (mapcar #'string-downcase (package-nicknames package))
                    :test #'string=)
            #'string<))))

(defun print-agent-help (package-name)
  "Print one line for PACKAGE-NAME: its aliases, then the package's
blurb. A package that is not loaded at all is noted rather than
silently dropped."
  (let ((aliases (agent-aliases package-name))
        (blurb (cdr (assoc package-name *agent-blurbs* :test #'string=))))
    (cond
      ((null (find-package package-name))
       (format t "~&  ?  ~a (not loaded)~%" package-name))
      (t
       (format t "~&  ~a~@[  (~{~a~^, ~})~]~%"
               (string-downcase package-name) aliases)
       (when blurb (format t "       ~a~%" blurb))))))

(defun print-command-group (group)
  "Print one GROUP: its heading, then each command and what it does."
  (format t "~&  ~a:~%" (car group))
  (dolist (entry (cdr group))
    (format t "    ~a~16t~a~%" (car entry) (cdr entry))))

(defun print-commands ()
  "Print every shared command, grouped by what it is for."
  (format t "~&~a~%Commands:~%" SEP)
  (dolist (group *command-groups*)
    (print-command-group group)))

;;; Every agent exports the shared verbs above; a few export more of their
;;; own (only agent-claudecode so far). Those are read from the package's
;;; exports at call time -- minus the shared set -- so nothing here needs
;;; updating when an agent gains a command.

(defparameter *shared-exports*
  '("RUN" "USE" "FORGET" "MODEL" "LLM" "USAGE")
  "The verbs every agent exports; a command in this list is common
interface, not an agent's own, and so is left out of its extras.")

(defparameter *agent-command-blurbs*
  '(("EFFORT"        . "list or switch to effort number N: (effort 3)")
    ("SET-TIMEZONE"  . "zone prompt headers and usage reset times show in: (set-timezone \"Asia/Tokyo\")")
    ("VERBOSE"       . "toggle the live tool trace")
    ("SET-VERBOSE"   . "turn the live tool trace on or off")
    ("FORK"          . "next run continues a copy of another session's conversation: (fork \"b\")")
    ("SESSIONS"      . "list the conversation each session resumes, to FORK one")
    ("USAGE"       . "report this account's usage: cost, balance or tokens"))
  "One line about an agent's own command, keyed by exported symbol name.")

(defun variable-name-p (name)
  "True for a symbol name that names a variable -- *FOO* or +FOO+ -- rather
than a function to call. Those are exported alongside an agent's commands but
are not things to type on their own, so HELP leaves them out."
(let ((n (length name)))
  (and (> n 1)
       (let ((first (char name 0)) (last (char name (1- n))))
         (or (and (char= first #\*) (char= last #\*))
             (and (char= first #\+) (char= last #\+)))))))

(defun agent-extras (package-name)
  "The symbols PACKAGE-NAME exports beyond the shared set, sorted, as
lower-case strings -- the commands this agent has and the others do not."
  (let ((package (find-package package-name)))
    (when package
      (sort (set-difference
             (loop for s being the external-symbols of package
                   for name = (symbol-name s)
                   unless (or (member name *shared-exports* :test #'string=)
                              (variable-name-p name))
                     collect (string-downcase name))
             *shared-exports* :test #'string=)
            #'string<))))

(defun print-agent-extras (package-name)
  "Print PACKAGE-NAME's own commands, one per line. Silence when it has
none: most agents are exactly the shared interface."
  (let ((extras (agent-extras package-name)))
    (when extras
      ;;(format t "~&~%  ~a:~%" (string-downcase package-name))
      (dolist (name extras)
        (let ((blurb (cdr (assoc (string-upcase name)
                                 *agent-command-blurbs* :test #'string=))))
          (format t "       ~a~@[~20t~a~]~%" name blurb))))))

(defun help ()
  "List the shared commands, then the agents available with the aliases
command at the REPL -- e.g. (r), (model 3) -- or an agent
alias -- e.g. (cc), (claude), (g)."
  (print-commands)
  (format t "~&~%~a~%Agents (call an alias to switch):~%" SEP)
  (dolist (package-name (cons "AGENT" *agent-packages*))
    (print-agent-help package-name)
    (print-agent-extras package-name))
  (format t "~a~%" SEP)
  (values))

(defun forget-all ()
  "Calls FORGET in every agent package instead of duplicating each one's own
cleanup by deleting /agent/data/memory-*.json files directly: that missed
whatever extra state a given agent also needs to clear, e.g.
agent-claudecode's own session file alongside its memory."
  (dolist (package-name *agent-packages*)
    (let* ((package (find-package package-name))
           (fn (and package (find-symbol "FORGET" package))))
      (when (and fn (fboundp fn))
        (funcall fn)))))

;;; Shell helper
(defun bash ()
  (sb-ext:run-program "/bin/bash" nil :output t :input t :search t))

(defun ls ()
  (sb-ext:run-program "/bin/ls" '("-p") :output t :input nil :search nil)
  (getcwd))

;;; --- session log -----------------------------------------------------------
;;; Every RUN goes to one log: a marker line, the prompt under it, then
;;; what the run printed, as plain text. RVI is a loop around that file: you
;;; write the next prompt under the last marker in vi, its run is appended,
;;; and vi opens again. run.sh moves data/ aside on exit, so each container
;;; session starts a fresh log.

(defparameter *prompt-marker*
  "# >>>>>>>>>> prompt -- :wq run | :q skip | :cq or !q leave"
  "The line the prompt is typed under, a level 1 markdown heading like the
header above it, so the prompt under it is a paragraph of its own instead of
the lazy continuation of a blockquote.")

(defparameter *prompt-box-width* 75)

(defun prompt-box-line (left right)
  (format nil "~c~a~c" left (make-string (- *prompt-box-width* 2) :initial-element #\─) right))

(defparameter *prompt-box-top* (prompt-box-line #\╭ #\╮)
  "The top of the box drawn around an entry's header and marker.")

(defparameter *prompt-box-bottom* (prompt-box-line #\╰ #\╯)
  "The bottom of that box, right under the marker, the prompt typed on the
line after it. It only has these two lines: a side would push the header
and the marker off the start of their lines, where they must stay to be
markdown headings.")

(defparameter *prompt-header-prefix* "# "
  "What the header line above each marker starts with: a level 1 markdown
heading, so it stands out in vim's highlighting and in a markdown viewer.")

(defparameter *leave-command* "!q")

(defun read-session-log ()
  (if (probe-file *session-log*)
      (uiop:read-file-string *session-log* :external-format :utf-8)
      ""))

(defun write-session-log (content &key (if-exists :append))
  (with-open-file (out *session-log* :direction :output :external-format :utf-8
                                     :if-exists if-exists :if-does-not-exist :create)
    (write-string content out)))

(defun last-marker-end (content &key (end (length content)))
  "The index just past the newline ending the last marker line of CONTENT
before END, or NIL when it has none. Only a whole line counts as a marker."
  (let* ((marker-line (format nil "~a~%" *prompt-marker*))
         (after-newline (search (format nil "~%~a" marker-line) content :from-end t :end2 end)))
    (cond (after-newline (+ after-newline 1 (length marker-line)))
          ((and (<= (length marker-line) end) (uiop:string-prefix-p marker-line content))
           (length marker-line)))))

(defun blank-p (string)
  (zerop (length (string-trim '(#\Space #\Tab #\Newline #\Return) string))))

(defun log-separation (content)
  "What to write after CONTENT so what comes next stands apart: nothing for
an empty log or one already ending with a blank line, otherwise enough
newlines to leave one blank line."
  (cond ((or (zerop (length content))
             (uiop:string-suffix-p content (format nil "~%~%")))
         "")
        ((char/= (char content (1- (length content))) #\Newline) (format nil "~%~%"))
        (t (format nil "~%"))))

(defun last-line (content)
  "The last line of CONTENT, without its newline."
  (let* ((end (if (uiop:string-suffix-p content (string #\Newline)) (1- (length content)) (length content)))
         (newline (position #\Newline content :end end :from-end t)))
    (subseq content (if newline (1+ newline) 0) end)))

(defun entry-separation (content)
  "What to write after CONTENT before the box of a new entry: nothing under a
fence or under the usage blockquote closing a run, the box being separation
enough, otherwise LOG-SEPARATION."
  (let ((line (last-line content)))
    (if (and (uiop:string-suffix-p content (string #\Newline))
             (or (string= line *log-fence*) (uiop:string-prefix-p "> " line)))
        ""
        (log-separation content))))

(defun prompt-slot-start (content marker-end)
  "Where the prompt of the marker ending at MARKER-END starts in CONTENT:
after the bottom of the box under the marker, or right after the marker in a
log written before the box ended there."
  (let ((bottom-line (format nil "~a~%" *prompt-box-bottom*)))
    (if (and marker-end (uiop:string-prefix-p bottom-line (subseq content marker-end)))
        (+ marker-end (length bottom-line))
        marker-end)))

(defun last-prompt-slot-start (content)
  "Where the prompt under the last marker of CONTENT starts, or NIL when it
has no marker."
  (prompt-slot-start content (last-marker-end content)))

(defparameter *empty-prompt-slot* (format nil "~%")
  "What follows the bottom of the box while no prompt is written: the empty
line the prompt is typed on, right under it.")

(defun empty-prompt-slot ()
  "Drop whatever is under the last marker, leaving the empty slot."
  (let ((content (read-session-log)))
    (write-session-log (format nil "~a~a" (subseq content 0 (last-prompt-slot-start content)) *empty-prompt-slot*)
                       :if-exists :supersede)))

(defun recorded-agent-symbol (name)
  "The symbol called NAME in the recorded agent's package, or NIL."
  (let ((package (or (recall-agent) (find-package "AGENT-CLAUDECODE"))))
    (and package (find-symbol name package))))

(defparameter *default-effort* "default"
  "What an agent's effort reads as while it is unset.")

(defun recorded-agent-effort ()
  "The effort of the recorded agent: its *EFFORT*, *DEFAULT-EFFORT* while
unset, or NIL for an agent without an effort setting."
  (let ((effort (recorded-agent-symbol "*EFFORT*")))
    (and effort (boundp effort) (or (symbol-value effort) *default-effort*))))

(defparameter *main-session* "main"
  "The name of the session run.sh starts when given none.")

(defun session-name ()
  "The name of this session, given to run.sh: *MAIN-SESSION* when it was
given none, or for a container started before run.sh passed it on."
  (let ((name (uiop:getenv "AGENT_SESSION_NAME")))
    (if (and name (plusp (length name))) name *main-session*)))

(defun named-session ()
  "This session's name, or NIL for the main session."
  (let ((name (session-name)))
    (and (string/= name *main-session*) name)))

(defun prompt-header ()
  "The line written above a marker: when the slot was opened, the session
when it is not the main one, and the agent, model and effort the prompt
will run with."
  (format nil "~a~a ~@[[~a] ~]~a:~a~@[ ~a~]"
          *prompt-header-prefix*
          (local-time:format-timestring nil (local-time:now)
                                        :format '((:year 4) #\- (:month 2) #\- (:day 2) #\Space
                                                  (:hour 2) #\: (:min 2))
                                        :timezone (display-timezone))
          (named-session) (recorded-agent-name) *current-model* (recorded-agent-effort)))

(defun prompt-header-p (line)
  "True when LINE starts the way PROMPT-HEADER does: the header prefix, then
YYYY-MM-DD HH:MM."
  (let ((shape (format nil "~a0000-00-00 00:00 " *prompt-header-prefix*)))
    (and (>= (length line) (length shape))
         (string= shape (map 'string (lambda (c) (if (digit-char-p c) #\0 c))
                             (subseq line 0 (length shape)))))))

(defun prompt-directory-line ()
  "The line between the header and the marker: the directory the prompt will
run in."
  (format nil "~a~a" *prompt-header-prefix* (native-namestring (getcwd))))

(defun previous-line-start (content start)
  "Where the line before the one starting at START begins in CONTENT, or
NIL when that line is the first."
  (when (plusp start)
    (let ((newline (position #\Newline content :end (1- start) :from-end t)))
      (if newline (1+ newline) 0))))

(defun line-at (content start)
  (subseq content start (or (position #\Newline content :start start) (length content))))

(defun header-line-start (content marker-start)
  "Where the header line of the marker starting at MARKER-START starts in
CONTENT, above the directory line, or right above the marker in a log written
before that line. NIL in a log written before headers."
  (let* ((above (previous-line-start content marker-start))
         (two-above (and above (previous-line-start content above))))
    (find-if (lambda (start) (and start (prompt-header-p (line-at content start))))
             (list above two-above))))

(defun last-entry-start (content marker-end)
  "Where the entry of the marker ending at MARKER-END starts in CONTENT: at
the top of its box, at its header line in a log written before boxes, or at
the marker itself in a log written before headers."
  (let* ((marker-start (- marker-end (length *prompt-marker*) 1))
         (header-start (header-line-start content marker-start))
         (box-start (and header-start (previous-line-start content header-start))))
    (cond ((not header-start) marker-start)
          ((and box-start (string= *prompt-box-top* (line-at content box-start))) box-start)
          (t header-start))))

(defun open-prompt-slot ()
  "Leave the log ending with a header line, a directory line and a marker line
boxed between a top and a bottom line, then the empty slot the next prompt is
typed in. The last entry is reused while nothing was written under its marker,
so skipped prompts don't pile markers up, with its header and directory
written again, so it never shows a stale time, model or directory."
  (let* ((content (read-session-log))
         (marker-end (last-marker-end content))
         (kept (if (and marker-end (blank-p (subseq content (prompt-slot-start content marker-end))))
                   (subseq content 0 (last-entry-start content marker-end))
                   content)))
    (write-session-log (format nil "~a~a~a~%~a~%~a~%~a~%~a~%~a"
                               kept (entry-separation kept) *prompt-box-top* (prompt-header) (prompt-directory-line)
                               *prompt-marker* *prompt-box-bottom* *empty-prompt-slot*)
                       :if-exists :supersede)))

(defun log-prompt (prompt)
  "Write PROMPT, typed at the REPL, in the prompt slot, as if typed in RVI."
  (open-prompt-slot)
  (let ((content (read-session-log)))
    (write-session-log (format nil "~a~a~%" (subseq content 0 (1- (length content))) prompt)
                       :if-exists :supersede)))

(defun separate-prompt-from-run ()
  "Leave a blank line under the prompt, so markdown does not join what the
run writes to the prompt's last line."
  (write-session-log (log-separation (read-session-log))))

(defun log-note (note)
  "Append NOTE to the log on its own line, and show it on the terminal."
  (format t "~&~a~%" (grey note))
  (write-session-log (format nil "~a~%" note)))

(defvar *session-log-tee* nil
  "The stream copying output to the session log while a RUN is under way, so
a RUN made by a Lisp prompt's code writes in it instead of rewriting the log
the stream has open.")

(defun call-with-session-log (thunk)
  "Call THUNK with *STANDARD-OUTPUT* also copied, as plain text, to the end
of the session log."
  (with-open-file (log *session-log* :direction :output :external-format :utf-8
                                     :if-exists :append :if-does-not-exist :create)
    (let ((tee (make-log-tee-stream *standard-output* log)))
      (unwind-protect
           (let ((*standard-output* tee) (*session-log-tee* tee)) (funcall thunk))
        (end-log-fence tee)))))

;;; --- lisp prompts ----------------------------------------------------------
;;; A prompt starting with ( is Lisp, evaluated as the REPL would: (model 3) or
;;; (effort 2) can then be typed in RVI. It never goes to the agent, even when
;;; it does not read or fails: the error is written in the session log instead.

(defun lisp-prompt-p (prompt)
  (let ((start (position-if-not (lambda (c) (member c '(#\Space #\Tab #\Newline #\Return))) prompt)))
    (and start (char= #\( (char prompt start)))))

(defun print-values (values)
  (begin-log-fence *standard-output*)
  (let ((*print-circle* t))
    (format t "~&~{=> ~s~%~}" values)))

(defun print-lisp-prompt-error (condition)
  (begin-log-fence *standard-output*)
  (format t "~&[error] ~a: ~a~%" (type-of condition) condition))

(defun eval-lisp-prompt (prompt)
  "Read and evaluate the forms of PROMPT one after the other, as the REPL
would, printing the values of each. A reader error, an incomplete form or an
error while evaluating stops there and is printed, so it lands in the session
log, instead of entering the debugger, which would leave RVI's vi loop stuck
in it. Warnings go to the log as well."
  (begin-log-fence *standard-output*)
  (let ((*error-output* *standard-output*))
    (handler-case
        (with-input-from-string (in prompt)
          (loop with eof = in
                for form = (read in nil eof)
                until (eq form eof)
                do (print-values (multiple-value-list (eval form)))))
      ((or error storage-condition) (condition)
        (print-lisp-prompt-error condition))))
  (values))

(defun run-in-session-log (prompt)
  (if (lisp-prompt-p prompt)
      (eval-lisp-prompt prompt)
      (progn (end-log-fence *standard-output*)
             (funcall *current-run-fn* prompt))))

;;; Generic run
(defun run (prompt &key (log-prompt t))
  "Send PROMPT to the current agent, or evaluate it when it is Lisp code,
logging the exchange. LOG-PROMPT NIL is for RVI, whose prompt is already in
the log, written there in vi. A RUN made by the code of a Lisp prompt goes
in that prompt's entry of the log."
  (if *session-log-tee*
      (progn (end-log-fence *session-log-tee*)
             (print-prompt prompt)
             (run-in-session-log prompt))
      (progn (print-prompt prompt)
             (when log-prompt (log-prompt prompt))
             (separate-prompt-from-run)
             (call-with-session-log (lambda () (run-in-session-log prompt))))))

(defun memo ()
  (run "Write down in the /agent/data/knowledge.md file what you have learned so far to share it with other IA. Acknowledge and output nothing else."))

(defun learn-from-knowledge ()
  (run "Learn what you should know so far from the file /agent/data/knowledge.md. Acknowledge and output nothing else."))

(defun learn-from-skill (skill)
  (let ((skill-str (string-downcase skill)))
	(run (format nil "Learn what you should know on skill `~a` from the file ./skills/~a/SKILL.md. Acknowledge and output nothing else." skill-str skill-str))))

(defun learn (&optional skill)
  (if (not skill)
	  (learn-from-knowledge)
	  (learn-from-skill skill)))

;;; Run answer and footer
(defun print-answer (answer)
  "Open a RUN's reply with the section separator, one blank line on either
side on the terminal, then print ANSWER."
  (print-rule (format nil "~%~a~%~%" *section-sep*))
  (format t "~a~%" answer))

(defun print-run-footer (model &rest usage-lines)
  "Close a RUN: the section separator, USAGE-LINES and its timing as
secondary notes, then the separator naming the agent and MODEL. In the
session log, the one naming the agent is left out: the next entry's box comes
right under the notes."
  (print-rule (format nil "~%~a~%" *section-sep*))
  (print-secondary (append usage-lines (list (format-timing (recorded-agent-name)))))
  (print-terminal-and-log (format nil "~a ~a:~a~%" SEP (grey (recorded-agent-name)) (grey model)) ""))

;;; --- status and purpose ------------------------------------------------------
;;; The first line of the status file is what agent-status.sh shows in a status
;;; bar. The next ones are for RECALL-SESSION-STATUS: the working directory, the
;;; model, and the effort for an agent that has one. PURPOSE
;;; adds what the session works on to it, and is kept in a file of the data
;;; directory, so a reload or run.sh -r comes back with it.

(defparameter *purpose-file*
  (pathname (or (uiop:getenv "AGENT_PURPOSE") "/agent/data/purpose"))
  "Where the purpose set with PURPOSE is kept.")

(defparameter *status-file*
  (pathname (or (uiop:getenv "AGENT_STATUS") "/agent/data/status"))
  "Where SET-STATUS writes.")

;; Read while this file loads: the first USE, right after, overwrites it.
(defparameter *left-status*
  (and (probe-file *status-file*) (uiop:read-file-lines *status-file*))
  "The lines of the status file as the session was left.")

(defparameter *last-status* STATUS-OK
  "The status SET-STATUS wrote last, so PURPOSE can rewrite it with the new purpose.")

(defun recall-purpose ()
  "The purpose set with PURPOSE, or \"\" when none is."
  (if (probe-file *purpose-file*)
      (string-trim '(#\Space #\Tab #\Newline)
                   (with-open-file (in *purpose-file*) (or (read-line in nil) "")))
      ""))

(defun single-line (text)
  "TEXT trimmed, with its line breaks and tabs turned into spaces."
  (string-trim " " (substitute-if #\Space (lambda (c) (member c '(#\Newline #\Return #\Tab))) text)))

(defun set-status (status)
  (setf *last-status* status)
  (with-open-file (out *status-file* :direction :output :if-exists :supersede)
	(format out "[AI:~a:~a~@[:~a~]~a]~%" (recorded-agent-name) *current-model*
	        (let ((purpose (recall-purpose))) (and (plusp (length purpose)) purpose))
	        status)
	(format out "~a~%~a~%~@[~a~%~]" (native-namestring (getcwd)) *current-model* (recorded-agent-effort))))

(defun cd (&optional path)
  (when path
	(chdir path)
	(set-status *last-status*))
  (getcwd))

(defun status-of-recorded-agent-p (status-line)
  (string-prefix-p (format nil "[AI:~a:" (recorded-agent-name)) status-line))

(defun recall-directory (directory)
  (if (directory-exists-p (ensure-directory-pathname directory))
      (cd directory)
      (format t "~&~a no longer exists, staying in ~a~%" directory (getcwd))))

(defun recall-model (model effort)
  "Put the recorded agent back on MODEL and EFFORT, by name."
  (setf (symbol-value (recorded-agent-symbol "*MODEL*")) model)
  (when (and effort (recorded-agent-effort))
    (setf (symbol-value (recorded-agent-symbol "*EFFORT*"))
          (if (string= effort *default-effort*) nil effort)))
  (funcall (recorded-agent-symbol "USE")))

(defun recall-session-status ()
  "Go back to the directory, model and effort the session was left with, and
print them. Meant for ~/startup.lisp. Returns NIL, changing nothing, when there
is nothing to recall: a new session, or another agent selected since."
  (destructuring-bind (&optional status directory model effort &rest ignored) *left-status*
    (declare (ignore ignored))
    (when (and model (status-of-recorded-agent-p status))
      (recall-directory directory)
      (recall-model model effort)
      (format t "~&Recalled ~a:~a~@[ ~a~] in ~a~%"
              (recorded-agent-name) *current-model* (recorded-agent-effort) (getcwd))
      t)))

(defun purpose (&optional text)
  "Show what this session works on in its status, [AI:agent:model:TEXT]:
(purpose \"Work on KPI\"). (purpose \"\") clears it, (purpose) prints it."
  (when text
    (let ((purpose (single-line text)))
      (if (plusp (length purpose))
          (with-open-file (out *purpose-file* :direction :output :if-exists :supersede
                                              :if-does-not-exist :create)
            (format out "~a~%" purpose))
          (when (probe-file *purpose-file*) (delete-file *purpose-file*))))
    (set-status *last-status*))
  (recall-purpose))

(defalias pu purpose)

;; Prompt helpers
(defun get-prompt ()
  (let ((prompt ""))
	(when (probe-file PROMP_PATH)
	  (with-open-file (in PROMP_PATH :direction :input)
		(loop for line = (read-line in nil nil)
			  while line
			  do (setf prompt (format nil "~a~&~a" prompt line)))))
	prompt))

(defconstant CANCEL-MARKER "!no!")

;; Lets a prompt written to the prompt file veto its own run: typing !no!
;; anywhere in it (e.g. after editing and changing your mind) skips RUN
;; instead of deleting the whole prompt.
(defun run-unless-cancelled (prompt)
  (if (search CANCEL-MARKER prompt)
	  (format t "~&Cancelled: prompt contains `~a`.~%~a~%" CANCEL-MARKER SEP)
	  (run prompt)))

;; Edit prompt
(defun edit-prompt ()
  (sb-ext:run-program *editor* `(,PROMP_PATH) :output t :input t :search t))

(defalias ep edit-prompt)

;; Edit new prompt
(defun edit-new-prompt ()
  (when (probe-file PROMP_PATH)
	(delete-file PROMP_PATH))
  (edit-prompt))

(defalias enp edit-new-prompt)

;; Run prompt
(defun run-prompt ()
  (let ((prompt (get-prompt)))
	(run-unless-cancelled prompt)))

(defalias rp run-prompt)

;; Edit and run prompt
(defun edit-run-prompt ()
  (edit-prompt)
  (run-unless-cancelled (get-prompt)))

(defalias p edit-run-prompt)

;; Edit and run new prompt
(defun edit-run-new-prompt ()
  (edit-new-prompt)
  (run-unless-cancelled (get-prompt)))

(defalias np edit-run-new-prompt)
(defalias r edit-run-new-prompt)

;;; --- handing work to another session ---------------------------------------
;;; Sessions started with run.sh NAME share the home but not /agent/data, so
;;; what one hands the other goes through a note in the shared home: HANDOFF
;;; has the current agent write it, PICKUP has the other session's read it.

(defparameter *handoff-dir*
  (merge-pathnames "src/claude-files/handoffs/" (user-homedir-pathname))
  "Where handoff notes are written, one TOPIC.md per piece of work.")

(defun handoff-file (topic)
  "The note of TOPIC, a name kept to [a-z0-9_-] so it is a plain file name."
  (unless (and (stringp topic) (plusp (length topic))
               (every (lambda (c) (or (digit-char-p c) (char<= #\a c #\z) (find c "_-"))) topic))
    (error "A handoff topic is made of a-z, 0-9, _ and -: ~s" topic))
  (merge-pathnames (format nil "~a.md" topic) *handoff-dir*))

(defun handoff (topic)
  "Have the current agent write where its work stands to TOPIC's note, for
another session, which knows nothing of this conversation, to PICKUP."
  (run (format nil "Write a handoff note to ~a, so that another session, which knows nothing of this conversation, can take this work over. If the file exists, read it first, then rewrite it whole with the current state. Cover: the goal; where things stand (done, in progress, not started); the decisions made and why; what was tried and ruled out; the open questions; the exact next steps; and every repo, branch, worktree, file, command and id involved, ids in full. Keep what you checked apart from what you assume. Then reply with the path and a one-line summary only."
               (namestring (handoff-file topic)))))

(defun handoff-notes ()
  "The handoff notes, newest first."
  (sort (directory (merge-pathnames "*.md" *handoff-dir*)) #'> :key #'file-write-date))

(defun print-handoff-notes ()
  (let ((notes (handoff-notes)))
    (if notes
        (dolist (note notes)
          (format t "~&~a  ~a~%"
                  (local-time:format-timestring nil (local-time:universal-to-timestamp (file-write-date note))
                                                :format '((:year 4) #\- (:month 2) #\- (:day 2) #\Space (:hour 2) #\: (:min 2))
                                                :timezone (display-timezone))
                  (pathname-name note)))
        (format t "~&No handoff note in ~a~%" (namestring *handoff-dir*)))
    (values)))

(defun pickup (&optional topic)
  "Have the current agent take over TOPIC's handoff note, checking that what
it says still holds before acting. Without TOPIC, list the notes."
  (if topic
      (run (format nil "Another session left a handoff note in ~a. Read it, check against the repos and files it names that its state still holds (git status, branches, worktrees), then summarize what you take over and propose the next step. Don't change anything yet."
                   (namestring (handoff-file topic))))
      (print-handoff-notes)))

;;; --- rvi: the vi loop ----------------------------------------------------------

(defun previous-entry-lines ()
  "The line numbers of the first line (the top of its box) and of the marker
of the entry before the prompt slot, the last prompt and what was said to it, as two values, or NIL
when the slot is the first entry."
  (let* ((content (read-session-log))
         (slot-marker-end (last-marker-end content))
         (previous-marker-end (and slot-marker-end
                                   (last-marker-end content :end (last-entry-start content slot-marker-end)))))
    (when previous-marker-end
      (values (1+ (count #\Newline content :end (last-entry-start content previous-marker-end)))
              (count #\Newline content :end previous-marker-end)))))

(defun editor-position-arguments ()
  "Vi arguments scrolling the last prompt to the top of the screen, so its
whole reply is read from the start, with the cursor at the start of its marker
line. Without a last prompt, the slot.
'scrolloff' is cleared in that window, otherwise vim would scroll the box top
back down to keep lines above the cursor."
  (multiple-value-bind (first-line marker-line) (previous-entry-lines)
    (if first-line
        (list "-c" "setlocal scrolloff=0"
              "-c" (format nil "call winrestview({'topline': ~d, 'lnum': ~d, 'col': 0})" first-line marker-line))
        (list "+"))))

(defun editor-syntax-arguments ()
  "Vi arguments making every redraw parse the syntax from the top of the log.
On a long log vim's default sync, which only looks a little above the
window, can lose track of an open fence and colour the screen wrongly."
  (list "-c" "syntax sync fromstart"))

(defun editor-search-arguments ()
  "Vi arguments making the *LOG-RULE* line the last search pattern, and the
latest entry of the search history, so n and N jump from rule to rule."
  (list "-c" (format nil "let @/ = '^~a$' | call histadd('search', @/)" *log-rule*)))

(defun edit-session-log ()
  "Open the log in vi in command mode, positioned by EDITOR-POSITION-ARGUMENTS.
True when vi was left normally, NIL on :cq. -n: no swap file, so an
interrupted session leaves no recovery prompt behind."
  (zerop (sb-ext:process-exit-code
          (sb-ext:run-program *editor* (append (list "-n") (editor-syntax-arguments) (editor-search-arguments)
                                               (editor-position-arguments)
                                               (list (namestring *session-log*)))
                              :output t :input t :search t))))

(defun prompt-in-slot ()
  "The text under the last marker of the log and the bottom of its box,
trimmed, or \"\" when the marker is gone."
  (let* ((content (read-session-log))
         (slot-start (last-prompt-slot-start content)))
    (if slot-start
        (string-trim '(#\Space #\Tab #\Newline #\Return) (subseq content slot-start))
        "")))

(defun run-from-vi (prompt)
  "RUN PROMPT, logging an error or a Ctrl-C instead of entering the
debugger, so the vi loop goes on either way."
  (handler-case (run prompt :log-prompt nil)
    (sb-sys:interactive-interrupt ()
      (set-status STATUS-OK)
      (log-note "[interrupted]"))
    (error (e)
      (set-status STATUS-OK)
      (log-note (format nil "[error] ~a" e)))))

(defun rvi ()
  "Write prompts in vi, under the last marker of the session log: :wq runs
the prompt and opens vi again on its output, an empty prompt just opens vi
again, :cq or a prompt of !q leaves."
  (when *session-log-tee*
    (format t "~&rvi cannot be started from a prompt.~%")
    (return-from rvi (values)))
  (loop
    (open-prompt-slot)
    (unless (edit-session-log) (return))
    (let ((prompt (prompt-in-slot)))
      (cond ((string= prompt *leave-command*) (empty-prompt-slot) (return))
            ((blank-p prompt))
            ((search CANCEL-MARKER prompt)
             (separate-prompt-from-run)
             (log-note (format nil "[cancelled: prompt contains ~a]" CANCEL-MARKER)))
            (t (run-from-vi prompt)))))
  (values))


;;; --- model pickers -----------------------------------------------------
;;; Each agent exposes ONE entry point, MODEL: with no argument it lists
;;; the models, numbered, marking the current one; with a number it
;;; switches to that model. That mirrors the single EFFORT entry point.
;;; Providers differ only in how a model entry exposes its id: OpenAI-
;;; style agents use the "id" field, Gemini uses "name" (with a
;;; "models/" prefix to strip). The helpers below take that accessor as
;;; arguments; each agent keeps its own fetch-and-list logic.

(defun print-model-ids (models &key (id-key "id") (id-fn #'identity) current)
  "Print \"[n] id\" for each model in MODELS (a vector of JSON
objects), appending a marker after the one equal to CURRENT -- the
model in use -- so it is obvious which is selected."
  (loop for m across models
        for index from 1
        for id = (funcall id-fn (gethash id-key m))
        do (format t "~&[~a] ~a~a~%" index id
                   (if (equal id current) " <--" ""))))

(defun model-id (models num &key (id-key "id") (id-fn #'identity))
  "Return the id of the NUM-th (1-based) model in MODELS."
  (funcall id-fn (gethash id-key (aref models (1- num)))))
