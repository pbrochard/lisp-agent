;;;; agent.lisp — a recursive agent loop in Common Lisp
;;;;
;;;; The agent's only tool is EVAL. Homoiconicity does the rest:
;;;; the model writes Lisp, the loop runs it, the result flows back.
;;;;
;;;; Usage:
;;;;   export KEYPROXY_URL=http://keyproxy:8080   ; see keyproxy/, run.sh
;;;;   sbcl --load agent.lisp --eval '(agent:run "What is the 30th Fibonacci number? Compute it.")'
;;;;
;;;; Memory: the full conversation persists to memory.json between runs.
;;;;   (agent:run "My name is Jamie.")
;;;;   ...later, in a fresh process...
;;;;   (agent:run "What is my name?")   ; => it remembers
;;;;   (agent:forget)                   ; wipe the slate

(defpackage :agent-claude
  (:use :cl :utils :http-utils :common)
  (:export #:run #:use #:forget #:model #:*models* #:llm #:usage)
  (:nicknames :cd :claude))

(in-package :agent-claude)

(defparameter *endpoint* (proxy-url "anthropic/v1/messages"))
(defparameter *model* "claude-sonnet-5-6")
(defparameter *max-tokens* 4096)
(defparameter *api-version* "2023-06-01")
(defparameter *fallback-beta* "server-side-fallback-2026-07-01")

(defparameter *models* nil)

(defparameter *turn-usage* nil
  "The token usage of the last turn, summed over all its model calls with
ADD-USAGE, kept so USAGE can show what the turn cost. NIL until a turn has
run.")

(defconstant MEMORY-FILE "/agent/data/memory-claude.json")

;;; --- the tool: a Lisp REPL ---------------------------------------------

(defparameter *tools*
  (vector
   (obj "name" (lisp-eval-tool-name)
        "description" (lisp-eval-tool-description)
        "input_schema" (lisp-eval-tool-parameters))))

(defun execute (tool-use)
  "Turn one tool_use block from the model into a tool_result block."
  (let* ((name (gethash "name" tool-use))
         (args (gethash "input" tool-use))
         (result (run-lisp-eval-tool name args)))
    (print-tool-trace (gethash "form" args) result)
    (obj "type" "tool_result"
         "tool_use_id" (gethash "id" tool-use)
         "content" result)))

;;; --- talking to the model ----------------------------------------------

(defun call-model (messages)
  (http-post-json
   *endpoint*
   `(("anthropic-version" . ,*api-version*)
     ("anthropic-beta" . ,*fallback-beta*)
     ("content-type" . "application/json"))
   (obj "model" *model*
        "max_tokens" *max-tokens*
        "fallbacks" "default"
        "cache_control" (obj "type" "ephemeral")
        "system" system-prompt
        "messages" (coerce messages 'vector)
        "tools" *tools*)
   :read-timeout 120000))

(defun signal-refusal (response)
  "An error when RESPONSE is a refusal, the fallback models having declined
too. It leaves the turn out of memory: a refused reply can be empty or hold a
half-written tool call, neither of which can be sent back."
  (when (equal (gethash "stop_reason" response) "refusal")
    (let* ((details (gethash "stop_details" response))
           (category (and (hash-table-p details) (gethash "category" details))))
      (error "Claude declined this request~@[ (~a)~]." (and (stringp category) category)))))

;;; --- the loop itself ----------------------------------------------------
;;; An agent is a recursive function over a growing list of messages.
;;; Base case: the model answers in words. Recursive case: it asks
;;; for tools, we run them, and recur with the enriched history.

(defun agent-loop (messages)
  "Returns the complete message history, final answer included."
  (let* ((response (call-model messages))
         (content (progn (signal-refusal response) (gethash "content" response)))
         (assistant (obj "role" "assistant" "content" content))
         (tool-uses (remove-if-not
                     (lambda (b) (string= (gethash "type" b) "tool_use"))
                     (coerce content 'list))))
    (setf *turn-usage* (add-usage *turn-usage* (gethash "usage" response)))
    (if tool-uses
        (agent-loop (append messages
                            (list assistant)
                            (list (obj "role" "user"
                                       "content" (map 'vector #'execute tool-uses)))))
        (append messages (list assistant)))))

;;; --- entry point ------------------------------------------------------------

(defun final-text (message)
  "Concatenate the text blocks of an assistant message."
  (with-output-to-string (s)
    (loop for b across (gethash "content" message)
          when (string= (gethash "type" b) "text")
            do (write-string (gethash "text" b) s))))

(defun use () nil)

;;; --- usage & token reporting ------------------------------------------
;;; Claude reports a call's token counts in a top-level USAGE object:
;;; input_tokens and output_tokens, the cache read/creation counts, and any
;;; thinking tokens under output_tokens_details. A regular API key cannot
;;; read the organization usage report (that needs an admin key), so there is
;;; no account balance to add the way DeepSeek and OpenAI allow -- only what
;;; a call cost.

(defun format-claude-tokens (usage)
  "USAGE as one readable line, or NIL when there is nothing to show. The
style matches openai-utils:FORMAT-USAGE-TOKENS so a run reads the same
whichever agent ran it. A count Claude left out is not printed rather than
shown as zero."
  (when usage
    (let* ((input (gethash "input_tokens" usage))
           (output (gethash "output_tokens" usage))
           (cache-read (gethash "cache_read_input_tokens" usage))
           (cache-creation (gethash "cache_creation_input_tokens" usage))
           (details (gethash "output_tokens_details" usage))
           (thinking (and details (gethash "thinking_tokens" details)))
           (total (and (or input output) (+ (or input 0) (or output 0)))))
      (with-output-to-string (s)
        (write-string "Tokens:" s)
        (when input  (format s " ~a in" input))
        (when output (format s "~:[, ~; ~]~a out" (not input) output))
        (when (and total (/= total (or output 0))) (format s " (~a total)" total))
        (when (and cache-read (plusp cache-read)) (format s ", ~a cache read" cache-read))
        (when (and cache-creation (plusp cache-creation)) (format s ", ~a cache creation" cache-creation))
        (when (and thinking (plusp thinking)) (format s ", ~a reasoning" thinking))))))

(defun print-claude-tokens (usage)
  "Print FORMAT-CLAUDE-TOKENS of USAGE, silent when there is nothing to say."
  (let ((line (format-claude-tokens usage)))
    (when line (format t "~&~a~%" line))))

(defun usage (&optional date)
  "Report usage. The last turn's token counts come first, summed over its
model calls, when there was one -- what that turn cost. A regular Claude API
key cannot read the organization usage report (that needs an admin key), so
there is no account balance to add the way the OpenAI-compatible agents do.
DATE is accepted so (usage) is uniform across agents and ignored."
  (declare (ignore date))
  (let ((line (format-claude-tokens *turn-usage*)))
    (if line
        (format t "~&~a~%" (grey line))
        (format t "~&No model call yet in this session.~%"))
    (format t "~&~a~%" (grey "No account usage over the API without an admin key."))))


(defun run (prompt)
  (use)
  (set-status status-thinking)
  (setf *turn-usage* nil)
  (let ((history
         (with-timing ((recorded-agent-name))
          (remember
           (agent-loop
            (append (recall) (list (obj "role" "user" "content" prompt))))))))
    (print-answer (final-text (car (last history))))
    (print-run-footer *model* (format-claude-tokens *turn-usage*))
    (set-status status-ok)))

(defun use ()
  (setf *current-run-fn* #'run
		*current-model* *model*
		*memory-file* (pathname MEMORY-FILE)
		*system-message* '())
  (remember-agent "AGENT-CLAUDE")
  (set-status STATUS-OK)
  *model*)

(defun forget ()
  (forget-mem MEMORY-FILE))

(defun list-models ()
  (unless *models*
    (setf *models*
            (gethash "data"
                     (http-get-json (proxy-url "anthropic/v1/models")
                                    :headers `(("content-type" . "application/json")
                                               ("anthropic-version" . ,*api-version*)))))))

(defun model (&optional num)
  "List this agent's models, numbered, marking the one in use, or --
with NUM -- switch to model number NUM. One entry point, like EFFORT."
  (list-models)
  (when num
    (setf *model* (model-id *models* num))
    (use))
  (print-model-ids *models* :current *model*)
  *model*)

(defun llm ()
  (list-models)
  (loop for p across *models*
		for index from 1
		do
		   (maphash (lambda (k v)
					  (format t "~&~a~a: ~a~%"
							  (if (string-equal k "name") (format nil "[~a] " index) "")
							  k
							  (if (equal (type-of v) 'HASH-TABLE)
								  (format nil "~%~a" (obj-to-string v))
								  v)))
					p)
		   (format t "~&__________~%")))
